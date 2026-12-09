-module(gakudan_checkpointer_kura).
-moduledoc """
Default `gakudan_checkpointer` impl backed by `kura`.

Works against any kura backend (`kura_postgres`, `kura_sqlite`, future
`kura_mysql`). Runs, step records and tool results are held in
`gakudan_runs`, `gakudan_steps` and `gakudan_tool_results`, each as a
`term_to_binary` blob.

Configuration:

```erlang
{checkpointer, {gakudan_checkpointer_kura, #{
    repo => my_repo,
    key => {env, "GAKUDAN_CHECKPOINT_KEY"}   %% or {my_secrets, checkpoint_key}
}}}
```

`my_repo` must be a module implementing `kura_repo`, configured under
the `kura` application env in the host application's `sys.config`.

## Authenticated blobs

A snapshot is the run's whole config: its guardrails, its audit sink and the
key references in it. Resuming one an attacker wrote would run their config,
so every blob is stored with an HMAC-SHA256 under `key`, a reference resolved
as `m:gakudan_key` describes, and the MAC is checked before a byte is decoded.
Each kind has its own domain tag (`gakudan_snapshot/v1`, `gakudan_step/v1`,
`gakudan_tool_result/v1`) and binds the run id and the record id, so a blob
moved to another run or row does not verify. A blob that verifies is decoded
with `binary_to_term/2` `[safe]`.

Loads fail with `{error, snapshot_tampered}` (or `step_tampered`,
`tool_result_tampered`) on a MAC mismatch or a blob over `max_bytes`
(default 8 MiB, also refused on save), `{error, snapshot_unauthenticated}`
on a row written before this, and `{error, snapshot_undecodable}` on an
intact blob naming an atom this node does not have. `init/1` fails without a
usable key.

A MAC does not stop an older verified snapshot of the same run being put
back. A snapshot load also fails with `{error, snapshot_status_mismatch}`
when the blob's status differs from the row's `status` column, and with
`{error, snapshot_rolled_back}` when a verified step record of the run is
later than the snapshot can account for.

`claim_runs/3` only considers rows with a MAC. A claimed row that fails
verification is quarantined: its owner becomes `!unverified` with a lease
that never expires, so no node claims it again, and `data` and `mac` are
left as evidence.

Rows written before the key: seal them with `seal_legacy/2` during the
upgrade. See [ADR 0027](docs/adr/0027-authenticated-snapshots.md).
""".

-behaviour(gakudan_checkpointer).

-include_lib("kernel/include/logger.hrl").

-export([
    init/1,
    save_snapshot/2,
    load_snapshot/2,
    list_active/1,
    delete_run/2,
    save_step/2,
    load_step/3,
    save_tool_result/2,
    load_tool_result/3,
    claim_runs/3,
    renew_leases/4,
    release_run/3,
    seal_legacy/2
]).

-export_type([state/0]).

-type state() :: #{repo := module(), key := gakudan_key:ref(), max_bytes := pos_integer()}.
-type kind() :: snapshot | step | tool_result.

-define(MAX_BYTES, 8388608).
-define(PAGE, 64).
-define(QUARANTINE_OWNER, ~"!unverified").
-define(QUARANTINE_UNTIL, {{9999, 12, 31}, {23, 59, 59}}).
-define(ACTIVE, [~"running", ~"idle", ~"awaiting_human"]).

-spec init(map()) -> {ok, state()} | {error, term()}.
init(#{repo := Repo, key := Ref} = Opts) when is_atom(Repo) ->
    case {gakudan_key:resolve(Ref), maps:get(max_bytes, Opts, ?MAX_BYTES)} of
        {{ok, _}, Max} when is_integer(Max), Max > 0 ->
            {ok, #{repo => Repo, key => Ref, max_bytes => Max}};
        {{ok, _}, Max} ->
            {error, {bad_config, {bad_max_bytes, Max}}};
        {{error, Reason}, _} ->
            {error, {bad_config, Reason}}
    end;
init(#{repo := Repo}) when is_atom(Repo) ->
    {error, {bad_config, missing_key}};
init(_) ->
    {error, {bad_config, missing_repo}}.

-spec save_snapshot(state(), gakudan_checkpointer:run_snapshot()) ->
    ok | {error, lease_lost | term()}.
save_snapshot(#{repo := Repo} = State, #{run_id := RunId} = Snapshot) ->
    case pack(State, snapshot, [RunId], Snapshot) of
        {ok, Blob} ->
            case maps:get(owner, Snapshot, undefined) of
                undefined -> save_snapshot_plain(Repo, Snapshot, Blob);
                Owner -> save_snapshot_owned(Repo, Snapshot, Blob, Owner)
            end;
        {error, _} = Err ->
            Err
    end.

save_snapshot_plain(Repo, Snapshot, Blob) ->
    #{
        run_id := RunId,
        status := Status,
        last_step := LastStep,
        updated_at := UpdatedAt
    } = Snapshot,
    Now = system_time_datetime(UpdatedAt),
    Changes = Blob#{
        run_id => RunId,
        status => status_to_binary(Status),
        last_step => LastStep,
        updated_at => Now
    },
    case kura_repo_worker:get(Repo, gakudan_run_schema, RunId) of
        {ok, Existing} ->
            CS = kura_changeset:cast(
                gakudan_run_schema,
                Existing,
                Changes,
                [status, last_step, data, mac, updated_at]
            ),
            normalise(kura_repo_worker:update(Repo, CS));
        {error, not_found} ->
            FullChanges = Changes#{inserted_at => Now},
            CS = kura_changeset:cast(
                gakudan_run_schema,
                #{},
                FullChanges,
                [run_id, status, last_step, data, mac, updated_at, inserted_at]
            ),
            normalise(kura_repo_worker:insert(Repo, CS));
        {error, _} = Err ->
            Err
    end.

%% Lease-aware write. Locks the run row FOR UPDATE; an existing row owned by
%% another node fails the ownership check and the write is refused with
%% `lease_lost`. A successful write also renews the lease. The expiry is
%% second-resolution (utc_datetime) and derived from the writer's clock, so
%% across nodes the fence margin absorbs clock skew; keep TTL well above the
%% renew interval. See ADR 0023.
save_snapshot_owned(Repo, Snapshot, Blob, Owner) ->
    #{run_id := RunId, updated_at := UpdatedAt} = Snapshot,
    Ttl = maps:get(lease_ttl_ms, Snapshot, 30000),
    ExpDt = system_time_datetime(UpdatedAt + Ttl),
    Fun = fun() ->
        Q0 = kura_query:from(gakudan_run_schema),
        Q1 = kura_query:where(Q0, {run_id, '=', RunId}),
        Q2 = kura_query:lock(Q1, ~"FOR UPDATE"),
        case kura_repo_worker:all(Repo, Q2) of
            {ok, []} ->
                insert_owned(Repo, Snapshot, Blob, Owner, ExpDt);
            {ok, [Existing]} ->
                case owns(maps:get(owner_id, Existing, undefined), Owner) of
                    true -> update_owned(Repo, Existing, Snapshot, Blob, Owner, ExpDt);
                    false -> lease_lost
                end;
            {error, _} = Err ->
                Err
        end
    end,
    try kura_repo_worker:transaction(Repo, Fun) of
        ok -> ok;
        lease_lost -> {error, lease_lost};
        {error, _} = Err -> Err;
        Other -> {error, {save_snapshot_failed, Other}}
    catch
        Class:Reason -> {error, {save_snapshot_failed, {Class, Reason}}}
    end.

insert_owned(Repo, Snapshot, Blob, Owner, ExpDt) ->
    #{run_id := RunId, status := Status, last_step := LastStep, updated_at := UpdatedAt} = Snapshot,
    Now = system_time_datetime(UpdatedAt),
    Changes = Blob#{
        run_id => RunId,
        status => status_to_binary(Status),
        last_step => LastStep,
        updated_at => Now,
        inserted_at => Now,
        owner_id => Owner,
        lease_expires_at => ExpDt
    },
    CS = kura_changeset:cast(
        gakudan_run_schema,
        #{},
        Changes,
        [run_id, status, last_step, data, mac, updated_at, inserted_at, owner_id, lease_expires_at]
    ),
    normalise(kura_repo_worker:insert(Repo, CS)).

update_owned(Repo, Existing, Snapshot, Blob, Owner, ExpDt) ->
    #{status := Status, last_step := LastStep, updated_at := UpdatedAt} = Snapshot,
    Now = system_time_datetime(UpdatedAt),
    Changes = Blob#{
        status => status_to_binary(Status),
        last_step => LastStep,
        updated_at => Now,
        owner_id => Owner,
        lease_expires_at => ExpDt
    },
    CS = kura_changeset:cast(
        gakudan_run_schema,
        Existing,
        Changes,
        [status, last_step, data, mac, updated_at, owner_id, lease_expires_at]
    ),
    normalise(kura_repo_worker:update(Repo, CS)).

owns(undefined, _Owner) -> true;
owns(null, _Owner) -> true;
owns(nil, _Owner) -> true;
owns(Owner, Owner) -> true;
owns(_Other, _Owner) -> false.

-spec load_snapshot(state(), gakudan:run_id()) ->
    {ok, gakudan_checkpointer:run_snapshot()} | {error, not_found | term()}.
load_snapshot(State, RunId) ->
    case fetch(State, snapshot, RunId) of
        {ok, Row} -> open_snapshot(State, Row);
        {error, _} = Err -> Err
    end.

-spec list_active(state()) -> {ok, [gakudan:run_id()]} | {error, term()}.
list_active(#{repo := Repo}) ->
    Q0 = kura_query:from(gakudan_run_schema),
    Q1 = kura_query:where(Q0, {status, in, ?ACTIVE}),
    Q2 = kura_query:select(Q1, [run_id]),
    case kura_repo_worker:all(Repo, Q2) of
        {ok, Rows} -> {ok, [RunId || #{run_id := RunId} <- Rows]};
        {error, _} = Err -> Err
    end.

-spec delete_run(state(), gakudan:run_id()) -> ok | {error, term()}.
delete_run(#{repo := Repo}, RunId) ->
    StepQ = kura_query:where(kura_query:from(gakudan_step_schema), {run_id, '=', RunId}),
    _ = kura_repo_worker:delete_all(Repo, StepQ),
    ToolQ = kura_query:where(kura_query:from(gakudan_tool_result_schema), {run_id, '=', RunId}),
    _ = kura_repo_worker:delete_all(Repo, ToolQ),
    RunQ = kura_query:where(kura_query:from(gakudan_run_schema), {run_id, '=', RunId}),
    case kura_repo_worker:delete_all(Repo, RunQ) of
        {ok, _N} -> ok;
        {error, _} = Err -> Err
    end.

-spec save_step(state(), gakudan_checkpointer:step_record()) -> ok | {error, term()}.
save_step(#{repo := Repo} = State, Step) ->
    #{
        run_id := RunId,
        step_id := StepId,
        agent_id := AgentId,
        turn := Turn,
        usage := Usage,
        inserted_at := InsertedAt
    } = Step,
    case pack(State, step, [RunId, StepId], Step) of
        {ok, Blob} ->
            Changes = Blob#{
                step_id => StepId,
                run_id => RunId,
                agent_id => atom_to_binary(AgentId),
                turn => Turn,
                tokens_in => maps:get(input_tokens, Usage, 0),
                tokens_out => maps:get(output_tokens, Usage, 0),
                inserted_at => system_time_datetime(InsertedAt)
            },
            CS = kura_changeset:cast(gakudan_step_schema, #{}, Changes, maps:keys(Changes)),
            normalise(kura_repo_worker:insert(Repo, CS));
        {error, _} = Err ->
            Err
    end.

-spec load_step(state(), gakudan:run_id(), binary()) ->
    {ok, gakudan_checkpointer:step_record()} | {error, term()}.
load_step(State, RunId, StepId) ->
    case fetch(State, step, StepId) of
        {ok, Row} -> unpack(State, step, [RunId, StepId], Row);
        {error, _} = Err -> Err
    end.

-spec save_tool_result(state(), gakudan_checkpointer:tool_result_record()) -> ok | {error, term()}.
save_tool_result(#{repo := Repo} = State, Record) ->
    #{
        run_id := RunId,
        tool_step_id := ToolStepId,
        agent_id := AgentId,
        turn := Turn,
        tool_name := ToolName,
        inserted_at := InsertedAt
    } = Record,
    case pack(State, tool_result, [RunId, ToolStepId], Record) of
        {ok, Blob} ->
            Changes = Blob#{
                tool_step_id => ToolStepId,
                run_id => RunId,
                agent_id => atom_to_binary(AgentId),
                turn => Turn,
                tool_name => ToolName,
                inserted_at => system_time_datetime(InsertedAt)
            },
            CS = kura_changeset:cast(gakudan_tool_result_schema, #{}, Changes, maps:keys(Changes)),
            normalise(kura_repo_worker:insert(Repo, CS));
        {error, _} = Err ->
            Err
    end.

-spec load_tool_result(state(), gakudan:run_id(), binary()) ->
    {ok, gakudan_checkpointer:tool_result_record()} | {error, term()}.
load_tool_result(State, RunId, ToolStepId) ->
    case fetch(State, tool_result, ToolStepId) of
        {ok, Row} -> unpack(State, tool_result, [RunId, ToolStepId], Row);
        {error, _} = Err -> Err
    end.

-spec claim_runs(state(), gakudan_checkpointer:owner_id(), gakudan_checkpointer:claim_opts()) ->
    {ok, [gakudan_checkpointer:run_snapshot()]} | {error, term()}.
claim_runs(#{repo := Repo} = State, OwnerId, #{lease_ttl_ms := Ttl, limit := Limit}) ->
    NowMs = erlang:system_time(millisecond),
    Lease = #{
        owner => OwnerId,
        now => system_time_datetime(NowMs),
        expires => system_time_datetime(NowMs + Ttl)
    },
    Fun = fun() -> claim(State, Lease, Limit, []) end,
    try kura_repo_worker:transaction(Repo, Fun) of
        {ok, Snaps} -> {ok, Snaps};
        {error, _} = Err -> Err;
        Other -> {error, {claim_failed, Other}}
    catch
        Class:Reason -> {error, {claim_failed, {Class, Reason}}}
    end.

%% Every row a pass reads is either claimed, leased without being returned
%% (undecodable here, maybe not on another node) or quarantined, so none
%% qualifies for the next pass and refused rows cannot fill every batch.
claim(#{repo := Repo} = State, #{now := Now} = Lease, Want, Acc) ->
    Q0 = kura_query:from(gakudan_run_schema),
    Q1 = kura_query:where(Q0, {status, in, ?ACTIVE}),
    Q2 = kura_query:where(Q1, {mac, is_not_nil}),
    Q3 = kura_query:where(Q2, {'or', [{lease_expires_at, is_nil}, {lease_expires_at, '<', Now}]}),
    Q4 = kura_query:order_by(Q3, [{updated_at, asc}]),
    Q5 = kura_query:limit(kura_query:select_expr(Q4, columns(State, snapshot)), Want),
    Q = kura_query:lock(Q5, ~"FOR UPDATE SKIP LOCKED"),
    case kura_repo_worker:all(Repo, Q) of
        {ok, []} ->
            {ok, lists:reverse(Acc)};
        {ok, Rows} ->
            Sorted = [{Row, claimable(State, Row)} || Row <- Rows],
            Snaps = [Snap || {_, {ok, Snap}} <- Sorted],
            Leased = [Id || {#{run_id := Id}, R} <- Sorted, leased(R)],
            Refused = [Id || {#{run_id := Id}, R} <- Sorted, not leased(R)],
            maybe
                ok ?= take(Repo, Leased, Lease),
                ok ?= quarantine(Repo, Refused),
                Acc1 = lists:reverse(Snaps, Acc),
                case length(Rows) < Want orelse length(Snaps) =:= Want of
                    true -> {ok, lists:reverse(Acc1)};
                    false -> claim(State, Lease, Want - length(Snaps), Acc1)
                end
            end;
        {error, _} = Err ->
            Err
    end.

claimable(State, #{run_id := RunId} = Row) ->
    case open_snapshot(State, Row) of
        {ok, _} = Ok ->
            Ok;
        {error, snapshot_undecodable} = Err ->
            ?LOG_WARNING(#{
                event => gakudan_claim_undecodable, run_id => RunId, reason => snapshot_undecodable
            }),
            Err;
        {error, Reason} = Err ->
            ?LOG_WARNING(#{event => gakudan_claim_quarantined, run_id => RunId, reason => Reason}),
            Err
    end.

leased({ok, _}) -> true;
leased({error, snapshot_undecodable}) -> true;
leased({error, _}) -> false.

take(_Repo, [], _Lease) ->
    ok;
take(Repo, RunIds, #{owner := Owner, expires := Exp}) ->
    set_owner(Repo, RunIds, Owner, Exp).

quarantine(_Repo, []) ->
    ok;
quarantine(Repo, RunIds) ->
    set_owner(Repo, RunIds, ?QUARANTINE_OWNER, ?QUARANTINE_UNTIL).

set_owner(Repo, RunIds, Owner, Exp) ->
    Q = kura_query:where(kura_query:from(gakudan_run_schema), {run_id, in, RunIds}),
    case kura_repo_worker:update_all(Repo, Q, #{owner_id => Owner, lease_expires_at => Exp}) of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    end.

-spec renew_leases(state(), gakudan_checkpointer:owner_id(), [gakudan:run_id()], pos_integer()) ->
    {ok, [gakudan:run_id()]} | {error, term()}.
renew_leases(_State, _OwnerId, [], _Ttl) ->
    {ok, []};
renew_leases(#{repo := Repo}, OwnerId, RunIds, Ttl) ->
    ExpDt = system_time_datetime(erlang:system_time(millisecond) + Ttl),
    UQ0 = kura_query:from(gakudan_run_schema),
    UQ1 = kura_query:where(UQ0, {run_id, in, RunIds}),
    UQ2 = kura_query:where(UQ1, {owner_id, '=', OwnerId}),
    case kura_repo_worker:update_all(Repo, UQ2, #{lease_expires_at => ExpDt}) of
        {ok, _} ->
            HQ0 = kura_query:from(gakudan_run_schema),
            HQ1 = kura_query:where(HQ0, {run_id, in, RunIds}),
            HQ2 = kura_query:where(HQ1, {owner_id, '=', OwnerId}),
            HQ3 = kura_query:select(HQ2, [run_id]),
            case kura_repo_worker:all(Repo, HQ3) of
                {ok, Rows} -> {ok, [R || #{run_id := R} <- Rows]};
                {error, _} = Err -> Err
            end;
        {error, _} = Err ->
            Err
    end.

-spec release_run(state(), gakudan_checkpointer:owner_id(), gakudan:run_id()) ->
    ok | {error, term()}.
release_run(#{repo := Repo}, OwnerId, RunId) ->
    Q0 = kura_query:from(gakudan_run_schema),
    Q1 = kura_query:where(Q0, {run_id, '=', RunId}),
    Q2 = kura_query:where(Q1, {owner_id, '=', OwnerId}),
    case kura_repo_worker:update_all(Repo, Q2, #{lease_expires_at => {{1970, 1, 1}, {0, 0, 0}}}) of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    end.

-doc """
Authenticate the rows of `runs` that were written before the checkpointer was
keyed, trusting them as they are. A one-off upgrade step: run it after
deploying the key and before any run starts or resumes on the new version.

It is never a fix for `snapshot_unauthenticated` on a live system. Once any
run row carries a MAC the upgrade has happened, and a row without one was
written by something other than gakudan, so sealing is refused with
`{error, already_keyed}` unless `force => true`. Each sealed row is logged
at warning. Rows whose blob is over `max_bytes` are left unsealed and listed
under `skipped`. See [ADR 0027](docs/adr/0027-authenticated-snapshots.md).
""".
-spec seal_legacy(state(), #{runs := [gakudan:run_id()], force => boolean()}) ->
    {ok, #{kind() => non_neg_integer(), skipped := [{kind(), binary()}]}} | {error, term()}.
seal_legacy(#{key := Ref} = State, #{runs := [_ | _] = Runs} = Opts) ->
    case lists:all(fun is_binary/1, Runs) of
        true -> seal_runs(State#{runs => Runs}, Ref, maps:get(force, Opts, false));
        false -> {error, {bad_runs, Runs}}
    end;
seal_legacy(_State, Opts) ->
    {error, {bad_runs, maps:get(runs, Opts, undefined)}}.

seal_runs(State, Ref, Force) ->
    case {unkeyed(State, Force), gakudan_key:resolve(Ref)} of
        {ok, {ok, Key}} -> seal_kinds(State, Key, [snapshot, step, tool_result], #{skipped => []});
        {ok, {error, _} = Err} -> Err;
        {{error, _} = Err, _} -> Err
    end.

unkeyed(_State, true) ->
    ok;
unkeyed(#{repo := Repo}, _Force) ->
    Q0 = kura_query:where(kura_query:from(gakudan_run_schema), {mac, is_not_nil}),
    Q = kura_query:limit(kura_query:select(Q0, [run_id]), 1),
    case kura_repo_worker:all(Repo, Q) of
        {ok, []} -> ok;
        {ok, [_]} -> {error, already_keyed};
        {error, _} = Err -> Err
    end.

seal_kinds(_State, _Key, [], Acc) ->
    {ok, Acc};
seal_kinds(State, Key, [Kind | Rest], Acc) ->
    case seal_pages(State, Key, Kind, start, Acc#{Kind => 0}) of
        {ok, Acc1} -> seal_kinds(State, Key, Rest, Acc1);
        {error, _} = Err -> Err
    end.

seal_pages(#{repo := Repo, runs := Runs} = State, Key, Kind, Cursor, Acc) ->
    Pk = pk(Kind),
    Q00 = kura_query:where(kura_query:from(schema(Kind)), {mac, is_nil}),
    Q0 = kura_query:where(Q00, {run_id, in, Runs}),
    Q1 =
        case Cursor of
            start -> Q0;
            _ -> kura_query:where(Q0, {Pk, '>', Cursor})
        end,
    Q2 = kura_query:order_by(Q1, [{Pk, asc}]),
    Q = kura_query:limit(kura_query:select_expr(Q2, columns(State, Kind)), ?PAGE),
    case kura_repo_worker:all(Repo, Q) of
        {ok, []} ->
            {ok, Acc};
        {ok, Rows} ->
            case seal_rows(Repo, Key, Kind, Rows, Acc) of
                {ok, Acc1} ->
                    #{Pk := Last} = lists:last(Rows),
                    seal_pages(State, Key, Kind, Last, Acc1);
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

seal_rows(_Repo, _Key, _Kind, [], Acc) ->
    {ok, Acc};
seal_rows(Repo, Key, Kind, [Row | Rest], #{skipped := Skipped} = Acc) ->
    Pk = pk(Kind),
    #{Pk := Id} = Row,
    case Row of
        #{data := Blob} when is_binary(Blob) ->
            Mac = gakudan_key:mac(Key, domain(Kind), ids(Kind, Row) ++ [Blob]),
            Q0 = kura_query:where(kura_query:from(schema(Kind)), {Pk, '=', Id}),
            Q = kura_query:where(Q0, {mac, is_nil}),
            case kura_repo_worker:update_all(Repo, Q, #{mac => Mac}) of
                {ok, _} ->
                    ?LOG_WARNING(#{
                        event => gakudan_checkpoint_sealed,
                        kind => Kind,
                        run_id => maps:get(run_id, Row),
                        id => Id
                    }),
                    seal_rows(Repo, Key, Kind, Rest, Acc#{Kind := maps:get(Kind, Acc) + 1});
                {error, _} = Err ->
                    Err
            end;
        _ ->
            seal_rows(Repo, Key, Kind, Rest, Acc#{skipped := [{Kind, Id} | Skipped]})
    end.

ids(snapshot, #{run_id := RunId}) -> [RunId];
ids(step, #{run_id := RunId, step_id := Id}) -> [RunId, Id];
ids(tool_result, #{run_id := RunId, tool_step_id := Id}) -> [RunId, Id].

pack(#{key := Ref, max_bytes := Max}, Kind, Ids, Term) ->
    Blob = term_to_binary(Term),
    case {byte_size(Blob) =< Max, gakudan_key:resolve(Ref)} of
        {false, _} ->
            {error, {too_large(Kind), byte_size(Blob)}};
        {true, {ok, Key}} ->
            {ok, #{data => Blob, mac => gakudan_key:mac(Key, domain(Kind), Ids ++ [Blob])}};
        {true, {error, _} = Err} ->
            Err
    end.

fetch(#{repo := Repo} = State, Kind, Id) ->
    Q0 = kura_query:where(kura_query:from(schema(Kind)), {pk(Kind), '=', Id}),
    Q = kura_query:limit(kura_query:select_expr(Q0, columns(State, Kind)), 1),
    case kura_repo_worker:all(Repo, Q) of
        {ok, [Row]} -> {ok, Row};
        {ok, []} -> {error, not_found};
        {error, _} = Err -> Err
    end.

%% A blob over max_bytes comes back null rather than being read into memory.
columns(#{max_bytes := Max}, Kind) ->
    Data = {fragment, ~"CASE WHEN length(data) <= ? THEN data END", [Max]},
    [{F, F} || F <- lists:usort([run_id, pk(Kind) | extra(Kind)])] ++
        [{mac, mac}, {data, Data}].

extra(snapshot) -> [status];
extra(step) -> [turn];
extra(tool_result) -> [].

open_snapshot(State, #{run_id := RunId, status := Column} = Row) ->
    maybe
        {ok, #{status := Status} = Snap} ?= unpack(State, snapshot, [RunId], Row),
        true ?= stored_as(Status, Column) orelse {error, snapshot_status_mismatch},
        ok ?= not_rolled_back(State, Snap),
        {ok, Snap}
    end.

%% A run's steps never run ahead of its latest snapshot by more than the
%% fanout that snapshot records, so a verified step beyond that bound means
%% an older snapshot was put back. Unverified rows beyond it are ignored, but
%% a full page of them is treated as a rollback rather than read on.
not_rolled_back(#{repo := Repo} = State, #{run_id := RunId, turn := Turn} = Snap) ->
    Bound = Turn + fanout_width(maps:get(fanout, Snap, undefined)),
    Q0 = kura_query:where(kura_query:from(gakudan_step_schema), {run_id, '=', RunId}),
    Q1 = kura_query:where(Q0, {turn, '>', Bound}),
    Q = kura_query:limit(kura_query:select_expr(Q1, columns(State, step)), ?PAGE),
    case kura_repo_worker:all(Repo, Q) of
        {ok, Rows} when length(Rows) >= ?PAGE ->
            {error, snapshot_rolled_back};
        {ok, Rows} ->
            Verified = [
                Id
             || #{step_id := Id} = Row <- Rows,
                {ok, _} <- [unpack(State, step, [RunId, Id], Row)]
            ],
            case Verified of
                [] -> ok;
                [_ | _] -> {error, snapshot_rolled_back}
            end;
        {error, _} = Err ->
            Err
    end;
not_rolled_back(_State, _Snap) ->
    {error, snapshot_undecodable}.

fanout_width(#{agents := Agents}) when is_list(Agents) -> length(Agents);
fanout_width(_) -> 0.

unpack(#{key := Ref}, Kind, Ids, Row) ->
    case gakudan_key:resolve(Ref) of
        {ok, Key} -> open(Key, Kind, Ids, Row);
        {error, _} = Err -> Err
    end.

open(Key, Kind, Ids, #{data := Blob, mac := Mac}) when is_binary(Blob), is_binary(Mac) ->
    case gakudan_key:equal(Mac, gakudan_key:mac(Key, domain(Kind), Ids ++ [Blob])) of
        true -> decode(Kind, Blob);
        false -> {error, failure(Kind, tampered)}
    end;
open(_Key, Kind, _Ids, #{mac := Mac}) when is_binary(Mac) ->
    {error, failure(Kind, tampered)};
open(_Key, Kind, _Ids, _Row) ->
    {error, failure(Kind, unauthenticated)}.

decode(Kind, <<131, Tag, _/binary>> = Blob) when Tag =/= 80 ->
    try binary_to_term(Blob, [safe]) of
        Term when is_map(Term) -> {ok, Term};
        _ -> {error, failure(Kind, undecodable)}
    catch
        error:badarg -> {error, failure(Kind, undecodable)}
    end;
decode(Kind, _Blob) ->
    {error, failure(Kind, undecodable)}.

failure(snapshot, tampered) -> snapshot_tampered;
failure(snapshot, unauthenticated) -> snapshot_unauthenticated;
failure(snapshot, undecodable) -> snapshot_undecodable;
failure(step, tampered) -> step_tampered;
failure(step, unauthenticated) -> step_unauthenticated;
failure(step, undecodable) -> step_undecodable;
failure(tool_result, tampered) -> tool_result_tampered;
failure(tool_result, unauthenticated) -> tool_result_unauthenticated;
failure(tool_result, undecodable) -> tool_result_undecodable.

too_large(snapshot) -> snapshot_too_large;
too_large(step) -> step_too_large;
too_large(tool_result) -> tool_result_too_large.

domain(snapshot) -> ~"gakudan_snapshot/v1";
domain(step) -> ~"gakudan_step/v1";
domain(tool_result) -> ~"gakudan_tool_result/v1".

schema(snapshot) -> gakudan_run_schema;
schema(step) -> gakudan_step_schema;
schema(tool_result) -> gakudan_tool_result_schema.

pk(snapshot) -> run_id;
pk(step) -> step_id;
pk(tool_result) -> tool_step_id.

normalise({ok, _}) -> ok;
normalise({error, _} = Err) -> Err.

status_to_binary(pending) -> ~"pending";
status_to_binary(running) -> ~"running";
status_to_binary(idle) -> ~"idle";
status_to_binary(awaiting_human) -> ~"awaiting_human";
status_to_binary(completed) -> ~"completed";
status_to_binary({error, _}) -> ~"error".

stored_as({error, _}, Column) ->
    Column =:= ~"error";
stored_as(Status, Column) when
    Status =:= pending;
    Status =:= running;
    Status =:= idle;
    Status =:= awaiting_human;
    Status =:= completed
->
    atom_to_binary(Status) =:= Column;
stored_as(_Status, _Column) ->
    false.

system_time_datetime(Ms) when is_integer(Ms) ->
    calendar:system_time_to_universal_time(Ms, millisecond).
