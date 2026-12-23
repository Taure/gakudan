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
`{error, snapshot_rolled_back}` when one of the run's latest 64 step records
verifies and its turn, read from the verified blob, is later than the
snapshot can account for. That catches an accidental rollback and edited
columns; it does not stop a writer of the database who also deletes the
step rows.

## Claims

`claim_runs/3` first selects candidate run ids with the size of their blob,
oldest first, without reading any blob. Each candidate is then taken in its
own short transaction: the row is locked (`FOR UPDATE SKIP LOCKED`), and a
blob over `max_bytes` is refused unread; otherwise it is read and verified.
A valid snapshot is leased to the caller. A refused one is leased for the
same TTL to the owner `!refused`, with `data` and `mac` untouched, so it
drops out of the next claims and is retried once the lease expires: an edit
that is undone, or a node that gets the right key, heals on its own. Each
refusal emits `[gakudan, claim, refused]` with the run id and the reason.

A call reads at most `claim_max_bytes` of blobs (default 64 MiB) and stops
taking new candidates after `claim_max_ms` (default 5000 ms); both are
options to `init/1`.

The row stores `key_id`, a fingerprint of the key that wrote it
(`gakudan_key:key_id/1`). A claim skips rows written under another key
without refusing them, so a node deployed with the wrong key leaves good
runs to the nodes that can verify them; it logs once at warning when it
sees one.

## Upgrading

Rows written before the key: take `inventory/2` of the runs before deploying
the key, then seal them with `seal_legacy/2`. See
[ADR 0027](docs/adr/0027-authenticated-snapshots.md).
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
    inventory/2,
    seal_legacy/2
]).

-export_type([state/0]).

-type state() :: #{
    repo := module(),
    key := gakudan_key:ref(),
    max_bytes := pos_integer(),
    claim_max_bytes := pos_integer(),
    claim_max_ms := pos_integer()
}.
-type kind() :: snapshot | step | tool_result.
-type inventory() :: #{gakudan:run_id() => binary()}.

-export_type([inventory/0]).

-define(MAX_BYTES, 8388608).
-define(CLAIM_MAX_BYTES, 67108864).
-define(CLAIM_MAX_MS, 5000).
-define(PAGE, 64).
-define(REFUSED_OWNER, ~"!refused").
-define(ACTIVE, [~"running", ~"idle", ~"awaiting_human"]).

-spec init(map()) -> {ok, state()} | {error, term()}.
init(#{repo := Repo, key := Ref} = Opts) when is_atom(Repo) ->
    MaxBytes = maps:get(max_bytes, Opts, ?MAX_BYTES),
    ClaimMaxBytes = maps:get(claim_max_bytes, Opts, ?CLAIM_MAX_BYTES),
    ClaimMaxMs = maps:get(claim_max_ms, Opts, ?CLAIM_MAX_MS),
    Limits = [
        {max_bytes, MaxBytes},
        {claim_max_bytes, ClaimMaxBytes},
        {claim_max_ms, ClaimMaxMs}
    ],
    case {gakudan_key:resolve(Ref), [{K, V} || {K, V} <- Limits, not pos_int(V)]} of
        {{ok, _}, []} ->
            {ok, #{
                repo => Repo,
                key => Ref,
                max_bytes => MaxBytes,
                claim_max_bytes => ClaimMaxBytes,
                claim_max_ms => ClaimMaxMs
            }};
        {{ok, _}, [{K, V} | _]} ->
            {error, {bad_config, {bad_limit(K), V}}};
        {{error, Reason}, _} ->
            {error, {bad_config, Reason}}
    end;
init(#{repo := Repo}) when is_atom(Repo) ->
    {error, {bad_config, missing_key}};
init(_) ->
    {error, {bad_config, missing_repo}}.

pos_int(V) -> is_integer(V) andalso V > 0.

bad_limit(max_bytes) -> bad_max_bytes;
bad_limit(claim_max_bytes) -> bad_claim_max_bytes;
bad_limit(claim_max_ms) -> bad_claim_max_ms.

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
                [status, last_step, data, mac, key_id, updated_at]
            ),
            normalise(kura_repo_worker:update(Repo, CS));
        {error, not_found} ->
            FullChanges = Changes#{inserted_at => Now},
            CS = kura_changeset:cast(
                gakudan_run_schema,
                #{},
                FullChanges,
                [run_id, status, last_step, data, mac, key_id, updated_at, inserted_at]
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
        [
            run_id,
            status,
            last_step,
            data,
            mac,
            key_id,
            updated_at,
            inserted_at,
            owner_id,
            lease_expires_at
        ]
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
        [status, last_step, data, mac, key_id, updated_at, owner_id, lease_expires_at]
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
claim_runs(#{key := Ref} = State, OwnerId, #{lease_ttl_ms := Ttl, limit := Limit}) ->
    case gakudan_key:resolve(Ref) of
        {ok, Key} ->
            #{claim_max_bytes := MaxBytes, claim_max_ms := MaxMs} = State,
            Ctx = #{
                owner => OwnerId,
                ttl => Ttl,
                key_id => gakudan_key:key_id(Key),
                deadline => erlang:monotonic_time(millisecond) + MaxMs,
                budget => MaxBytes
            },
            try
                ok = foreign_key(State, Ctx),
                claim(State, Ctx, Limit, start, [])
            catch
                Class:Reason -> {error, {claim_failed, {Class, Reason}}}
            end;
        {error, _} = Err ->
            Err
    end.

claim(State, Ctx, Want, Cursor, Acc) ->
    case kura_repo_worker:all(maps:get(repo, State), candidates(Ctx, Cursor)) of
        {ok, []} ->
            {ok, lists:reverse(Acc)};
        {ok, Rows} ->
            case visit(State, Ctx, Rows, Want, Acc) of
                {more, Ctx1, Want1, Acc1} when length(Rows) =:= ?PAGE ->
                    #{updated_at := At, run_id := Id} = lists:last(Rows),
                    claim(State, Ctx1, Want1, {At, Id}, Acc1);
                {_, _Ctx, _Want, Acc1} ->
                    {ok, lists:reverse(Acc1)}
            end;
        {error, _} = Err ->
            Err
    end.

%% Ids and blob sizes only: no blob is read until its row is locked.
candidates(#{key_id := KeyId}, Cursor) ->
    Q0 = kura_query:where(
        claimable(kura_query:from(gakudan_run_schema), utc_now()), {mac, is_not_nil}
    ),
    Q1 = kura_query:where(Q0, {'or', [{key_id, is_nil}, {key_id, '=', KeyId}]}),
    Q2 = after_cursor(Q1, Cursor),
    Q3 = kura_query:order_by(Q2, [{updated_at, asc}, {run_id, asc}]),
    Size = {fragment, ~"length(data)", []},
    Cols = [{run_id, run_id}, {updated_at, updated_at}, {size, Size}],
    kura_query:limit(kura_query:select_expr(Q3, Cols), ?PAGE).

claimable(Q, Now) ->
    Q1 = kura_query:where(Q, {status, in, ?ACTIVE}),
    kura_query:where(Q1, {'or', [{lease_expires_at, is_nil}, {lease_expires_at, '<', Now}]}).

after_cursor(Q, start) ->
    Q;
after_cursor(Q, {At, Id}) ->
    kura_query:where(
        Q, {'or', [{updated_at, '>', At}, {'and', [{updated_at, '=', At}, {run_id, '>', Id}]}]}
    ).

visit(_State, Ctx, _Rows, 0, Acc) ->
    {done, Ctx, 0, Acc};
visit(_State, Ctx, [], Want, Acc) ->
    {more, Ctx, Want, Acc};
visit(State, #{deadline := Deadline, budget := Budget} = Ctx, [Row | Rest], Want, Acc) ->
    #{run_id := RunId, size := Size} = Row,
    #{max_bytes := Max, claim_max_bytes := MaxBytes} = State,
    Started = Budget < MaxBytes,
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            {done, Ctx, Want, Acc};
        false when is_integer(Size), Size > Max ->
            _ = attempt(State, Ctx, RunId, too_large),
            visit(State, Ctx, Rest, Want, Acc);
        false when Started, is_integer(Size), Size > Budget ->
            {done, Ctx, Want, Acc};
        false ->
            Ctx1 = Ctx#{budget := Budget - bytes(Size)},
            case attempt(State, Ctx1, RunId, read) of
                {ok, Snap} -> visit(State, Ctx1, Rest, Want - 1, [Snap | Acc]);
                _ -> visit(State, Ctx1, Rest, Want, Acc)
            end
    end.

bytes(Size) when is_integer(Size) -> Size;
bytes(_) -> 0.

%% One candidate, one short transaction. The lease condition is checked again
%% under the lock: another node may have taken the row since it was listed.
attempt(#{repo := Repo} = State, #{owner := Owner, ttl := Ttl} = Ctx, RunId, Mode) ->
    Fun = fun() ->
        Q0 = kura_query:where(kura_query:from(gakudan_run_schema), {run_id, '=', RunId}),
        Q1 = kura_query:where(claimable(Q0, utc_now()), {mac, is_not_nil}),
        Q2 = kura_query:select_expr(Q1, [{owner_id, owner_id} | columns(State, snapshot)]),
        Q = kura_query:lock(Q2, ~"FOR UPDATE SKIP LOCKED"),
        case kura_repo_worker:all(Repo, Q) of
            {ok, []} ->
                {done, skipped};
            {ok, [Row]} ->
                Expires = system_time_datetime(erlang:system_time(millisecond) + Ttl),
                case judge(State, Row, Mode) of
                    {ok, Snap} ->
                        ok = set_owner(Repo, RunId, Owner, Expires),
                        {done, {ok, Snap#{prior_owner => prior_owner(Row)}}};
                    {error, Reason} ->
                        ok = set_owner(Repo, RunId, ?REFUSED_OWNER, Expires),
                        {done, {refused, Reason}}
                end;
            {error, _} = Err ->
                Err
        end
    end,
    case transact(Repo, Fun) of
        {refused, Reason} = Refused ->
            refused(Ctx, RunId, Reason),
            Refused;
        Other ->
            Other
    end.

%% Drivers differ on whether a transaction's value comes back wrapped in ok.
transact(Repo, Fun) ->
    case kura_repo_worker:transaction(Repo, Fun) of
        {ok, {done, Value}} -> Value;
        {done, Value} -> Value;
        {error, _} = Err -> Err;
        Other -> {error, {transaction_failed, Other}}
    end.

prior_owner(#{owner_id := Owner}) when is_binary(Owner) -> Owner;
prior_owner(_Row) -> undefined.

judge(_State, _Row, too_large) -> {error, snapshot_too_large};
judge(State, Row, read) -> open_snapshot(State, Row).

refused(#{owner := Owner}, RunId, Reason) ->
    ?LOG_NOTICE(#{event => gakudan_claim_refused, run_id => RunId, reason => Reason}),
    telemetry:execute(
        [gakudan, claim, refused], #{count => 1}, #{
            run_id => RunId, reason => Reason, owner_id => Owner
        }
    ).

set_owner(Repo, RunId, Owner, Exp) ->
    Q = kura_query:where(kura_query:from(gakudan_run_schema), {run_id, '=', RunId}),
    case kura_repo_worker:update_all(Repo, Q, #{owner_id => Owner, lease_expires_at => Exp}) of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    end.

%% Rows under another key are skipped, not refused: this node is the one
%% that is wrong. Said once per node, the first time one is seen.
foreign_key(#{repo := Repo}, #{key_id := KeyId}) ->
    case persistent_term:get({?MODULE, foreign_key}, false) of
        true ->
            ok;
        false ->
            Q0 = kura_query:where(kura_query:from(gakudan_run_schema), {status, in, ?ACTIVE}),
            Q1 = kura_query:where(Q0, {key_id, is_not_nil}),
            Q2 = kura_query:where(Q1, {key_id, '!=', KeyId}),
            Q = kura_query:limit(kura_query:select(Q2, [run_id, key_id]), 1),
            case kura_repo_worker:all(Repo, Q) of
                {ok, [#{run_id := RunId, key_id := Other}]} ->
                    ?LOG_WARNING(#{
                        event => gakudan_claim_foreign_key,
                        run_id => RunId,
                        key_id => Other,
                        own_key_id => KeyId
                    }),
                    persistent_term:put({?MODULE, foreign_key}, true);
                _ ->
                    ok
            end
    end.

utc_now() ->
    system_time_datetime(erlang:system_time(millisecond)).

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
The content inventory `seal_legacy/2` needs, for each of `RunIds`: the
lowercase hex SHA-256 over the run's snapshot row, then its step records by
`step_id`, then its tool results by `tool_step_id`, each framed as
`<<Kind:8, IdSize:16, Id/binary, DataSize:32, Data/binary>>` (`Kind` 1, 2, 3;
a blob over `max_bytes` is framed with `DataSize` `16#FFFFFFFF` and no data).

Take it before deploying the key, while the runs are not running, and keep it
where the database's writers cannot reach. Only `repo` (and `max_bytes`) is
read from `Opts`, so it runs before a key exists. A run with no snapshot row
is left out.
""".
-spec inventory(#{repo := module(), _ => _}, [gakudan:run_id()]) ->
    {ok, inventory()} | {error, term()}.
inventory(#{repo := Repo} = Opts, RunIds) when is_list(RunIds) ->
    State = #{repo => Repo, max_bytes => maps:get(max_bytes, Opts, ?MAX_BYTES)},
    try
        {ok,
            #{
                RunId => Digest
             || RunId <- RunIds,
                {ok, Digest} <- [digest(State, RunId)]
            }}
    catch
        throw:{?MODULE, Err} -> Err
    end.

digest(State, RunId) ->
    case walk(State, undefined, RunId, snapshot, start, crypto:hash_init(sha256), #{}) of
        {_, #{snapshot := 0}} ->
            not_found;
        {Ctx, Seen} ->
            Ctx1 = walk_rest(State, undefined, RunId, [step, tool_result], Ctx, Seen),
            {ok, binary:encode_hex(crypto:hash_final(element(1, Ctx1)), lowercase)}
    end.

walk_rest(_State, _Key, _RunId, [], Ctx, Seen) ->
    {Ctx, Seen};
walk_rest(State, Key, RunId, [Kind | Rest], Ctx, Seen) ->
    {Ctx1, Seen1} = walk(State, Key, RunId, Kind, start, Ctx, Seen),
    walk_rest(State, Key, RunId, Rest, Ctx1, Seen1).

%% Pages through one kind of a run's rows in pk order, hashing each into the
%% digest and, with a key, sealing the ones without a MAC.
walk(#{repo := Repo} = State, Key, RunId, Kind, Cursor, Ctx, Seen) ->
    Pk = pk(Kind),
    Q0 = kura_query:where(kura_query:from(schema(Kind)), {run_id, '=', RunId}),
    Q1 =
        case Cursor of
            start -> Q0;
            _ -> kura_query:where(Q0, {Pk, '>', Cursor})
        end,
    Q2 = kura_query:order_by(Q1, [{Pk, asc}]),
    Q = kura_query:limit(kura_query:select_expr(Q2, columns(State, Kind)), ?PAGE),
    Rows = unwrap(kura_repo_worker:all(Repo, Q)),
    {Ctx1, Seen1} = hash_rows(State, Key, Kind, Rows, Ctx, Seen#{Kind => maps:get(Kind, Seen, 0)}),
    case length(Rows) < ?PAGE of
        true ->
            {Ctx1, Seen1};
        false ->
            #{Pk := Last} = lists:last(Rows),
            walk(State, Key, RunId, Kind, Last, Ctx1, Seen1)
    end.

hash_rows(_State, _Key, _Kind, [], Ctx, Seen) ->
    {Ctx, Seen};
hash_rows(State, Key, Kind, [Row | Rest], Ctx, Seen) ->
    Id = maps:get(pk(Kind), Row),
    Data = maps:get(data, Row, null),
    Frame =
        case is_binary(Data) of
            true -> <<(byte_size(Data)):32, Data/binary>>;
            false -> <<16#FFFFFFFF:32>>
        end,
    Ctx1 = crypto:hash_update(Ctx, [<<(kind_tag(Kind)):8, (byte_size(Id)):16>>, Id, Frame]),
    Seen1 = seal_row(State, Key, Kind, Row, Seen#{Kind := maps:get(Kind, Seen) + 1}),
    hash_rows(State, Key, Kind, Rest, Ctx1, Seen1).

seal_row(_State, undefined, _Kind, _Row, Seen) ->
    Seen;
seal_row(#{repo := Repo}, Key, Kind, Row, Seen) ->
    Id = maps:get(pk(Kind), Row),
    case {maps:get(mac, Row, null), maps:get(data, Row, null)} of
        {Mac, _} when is_binary(Mac) ->
            Seen;
        {_, Blob} when is_binary(Blob) ->
            Mac = gakudan_key:mac(Key, domain(Kind), ids(Kind, Row) ++ [Blob]),
            Q = kura_query:where(kura_query:from(schema(Kind)), {pk(Kind), '=', Id}),
            _ = unwrap(kura_repo_worker:update_all(Repo, Q, keyed(Kind, Key, #{mac => Mac}))),
            Seen#{sealed => [{Kind, Id} | maps:get(sealed, Seen, [])]};
        _ ->
            Seen#{skipped => [{Kind, Id} | maps:get(skipped, Seen, [])]}
    end.

kind_tag(snapshot) -> 1;
kind_tag(step) -> 2;
kind_tag(tool_result) -> 3.

unwrap({ok, Value}) -> Value;
unwrap({error, _} = Err) -> throw({?MODULE, Err}).

-doc """
Authenticate the rows of the runs in `Inventory` that were written before
the checkpointer was keyed. A one-off upgrade step: take `inventory/2` of the
runs before deploying the key, then run this after deploying it and before
any of them starts or resumes on the new version.

Each run is sealed in its own transaction, under a lock on its run row. The
digest of its rows is computed again as they are sealed, and the run is
rolled back and refused unless it equals the inventory's, so a row edited
after the inventory was taken is never keyed. Rows that already have a MAC
are left alone; a blob over `max_bytes` is left unsealed and listed under
`skipped`. Each sealed row is logged at warning.

Returns `{ok, #{sealed := [{Kind, Id}], skipped := [{Kind, Id}],
refused := [{RunId, Reason}]}}`, `Reason` being `inventory_mismatch` or
`not_found`. See [ADR 0027](docs/adr/0027-authenticated-snapshots.md).
""".
-spec seal_legacy(state(), inventory()) ->
    {ok, #{
        sealed := [{kind(), binary()}],
        skipped := [{kind(), binary()}],
        refused := [{gakudan:run_id(), term()}]
    }}
    | {error, term()}.
seal_legacy(#{key := Ref} = State, Inventory) when is_map(Inventory), map_size(Inventory) > 0 ->
    Valid = [ok || RunId := Digest <- Inventory, is_binary(RunId), is_binary(Digest)],
    case {length(Valid) =:= map_size(Inventory), gakudan_key:resolve(Ref)} of
        {false, _} ->
            {error, {bad_inventory, Inventory}};
        {true, {ok, Key}} ->
            Results = [{RunId, seal_run(State, Key, RunId, D)} || RunId := D <- Inventory],
            {ok, #{
                sealed => [E || {_, {ok, #{sealed := S}}} <- Results, E <- S],
                skipped => [E || {_, {ok, #{skipped := S}}} <- Results, E <- S],
                refused => [{RunId, R} || {RunId, {error, R}} <- Results]
            }};
        {true, {error, _} = Err} ->
            Err
    end;
seal_legacy(_State, Inventory) ->
    {error, {bad_inventory, Inventory}}.

-spec seal_run(state(), binary(), gakudan:run_id(), binary()) ->
    {ok, #{sealed := [{kind(), binary()}], skipped := [{kind(), binary()}]}} | {error, term()}.
seal_run(#{repo := Repo} = State, Key, RunId, Expected) ->
    Fun = fun() ->
        Q0 = kura_query:where(kura_query:from(gakudan_run_schema), {run_id, '=', RunId}),
        case
            unwrap(
                kura_repo_worker:all(
                    Repo, kura_query:lock(kura_query:select(Q0, [run_id]), ~"FOR UPDATE")
                )
            )
        of
            [] ->
                throw({?MODULE, {error, not_found}});
            [_] ->
                Seen0 = #{sealed => [], skipped => []},
                {Ctx, Seen} = walk(
                    State, Key, RunId, snapshot, start, crypto:hash_init(sha256), Seen0
                ),
                {Ctx1, Seen1} = walk_rest(State, Key, RunId, [step, tool_result], Ctx, Seen),
                Found = binary:encode_hex(crypto:hash_final(Ctx1), lowercase),
                case gakudan_key:equal(Found, Expected) of
                    true -> {done, {ok, Seen1}};
                    false -> throw({?MODULE, {error, inventory_mismatch}})
                end
        end
    end,
    try transact(Repo, Fun) of
        {ok, #{sealed := Sealed} = Seen} ->
            lists:foreach(
                fun({K, Id}) ->
                    ?LOG_WARNING(#{
                        event => gakudan_checkpoint_sealed, kind => K, run_id => RunId, id => Id
                    })
                end,
                Sealed
            ),
            {ok, #{sealed => entries(Sealed), skipped => entries(maps:get(skipped, Seen))}};
        {error, _} = Err ->
            Err
    catch
        throw:{?MODULE, Err} -> Err
    end.

%% Seen lists are built newest first; this also puts them back in order.
-spec entries(term()) -> [{kind(), binary()}].
entries(Rows) when is_list(Rows) ->
    entries(Rows, []);
entries(_) ->
    [].

entries([], Acc) -> Acc;
entries([R | Rest], Acc) -> entries(Rest, entry(R) ++ Acc).

-spec entry(term()) -> [{kind(), binary()}].
entry({snapshot, Id}) when is_binary(Id) -> [{snapshot, Id}];
entry({step, Id}) when is_binary(Id) -> [{step, Id}];
entry({tool_result, Id}) when is_binary(Id) -> [{tool_result, Id}];
entry(_) -> [].

ids(snapshot, #{run_id := RunId}) -> [RunId];
ids(step, #{run_id := RunId, step_id := Id}) -> [RunId, Id];
ids(tool_result, #{run_id := RunId, tool_step_id := Id}) -> [RunId, Id].

pack(#{key := Ref, max_bytes := Max}, Kind, Ids, Term) ->
    Blob = term_to_binary(Term),
    case {byte_size(Blob) =< Max, gakudan_key:resolve(Ref)} of
        {false, _} ->
            {error, {too_large(Kind), byte_size(Blob)}};
        {true, {ok, Key}} ->
            {ok,
                keyed(Kind, Key, #{
                    data => Blob, mac => gakudan_key:mac(Key, domain(Kind), Ids ++ [Blob])
                })};
        {true, {error, _} = Err} ->
            Err
    end.

keyed(snapshot, Key, Blob) -> Blob#{key_id => gakudan_key:key_id(Key)};
keyed(_Kind, _Key, Blob) -> Blob.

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
%% an older snapshot was put back. Steps are selected by run id alone and the
%% turn is read from the verified blob, so an edited turn column hides
%% nothing. The latest ?PAGE steps are checked, reading at most twice
%% max_bytes of blobs; a step past that budget comes back without data and is
%% skipped. This does not stop a writer who deletes the later steps too.
not_rolled_back(
    #{repo := Repo, max_bytes := Max} = State, #{run_id := RunId, turn := Turn} = Snap
) when
    is_integer(Turn)
->
    Bound = Turn + fanout_width(maps:get(fanout, Snap, undefined)),
    Q0 = kura_query:where(kura_query:from(gakudan_step_schema), {run_id, '=', RunId}),
    Q1 = kura_query:order_by(Q0, [{inserted_at, desc}, {step_id, desc}]),
    Data = {
        fragment,
        ~"CASE WHEN length(data) <= ? AND sum(length(data)) OVER (ORDER BY inserted_at DESC, step_id DESC) <= ? THEN data END",
        [Max, 2 * Max]
    },
    Cols = [{run_id, run_id}, {step_id, step_id}, {mac, mac}, {data, Data}],
    Q = kura_query:limit(kura_query:select_expr(Q1, Cols), ?PAGE),
    case kura_repo_worker:all(Repo, Q) of
        {ok, Rows} ->
            Ahead = [
                Id
             || #{step_id := Id} = Row <- Rows,
                {ok, #{turn := T}} <- [unpack(State, step, [RunId, Id], Row)],
                is_integer(T),
                T > Bound
            ],
            case Ahead of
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
