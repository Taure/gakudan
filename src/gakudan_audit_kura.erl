-module(gakudan_audit_kura).
-moduledoc """
Default `gakudan_audit` sink backed by `kura`.

Works against any kura backend (`kura_postgres`, `kura_sqlite`). Each event
is one append-only row in the `gakudan_audit` table. `actor.id` and
`actor.tenant` are lifted into their own columns for direct querying; the
full event is stored as a deterministic `term_to_binary` blob.

## The keyed chain

Rows are chained per run with HMAC-SHA256 under a key the host supplies and
the database never holds. Each row stores:

- `seq` - the run's write order, assigned under the chain lock;
- `event_hash` - SHA-256 of the stored blob, as bytes;
- `prev_hash` - the previous row's `row_hash`;
- `row_hash` - the HMAC of every column above plus `id`, `run_id`, `type`,
  the lifted actor columns, `turn` and `inserted_at`.

An edit, deletion, reordering or mid-chain insertion breaks the chain, and
without the key nobody can recompute it, so a full rewrite by someone with
UPDATE on the table is detected too.

> ### What this does NOT detect
>
> A row appended to the tail of a chain by someone holding the key, or rows
> deleted from the tail, or a whole run deleted. Catching those needs an
> external anchor of each chain's length and last `row_hash`.

`verify/2` never decodes the blob: it hashes the stored bytes. `list/2`
decodes with `binary_to_term/2` `[safe]`, refuses a compressed or oversized
blob, and fails with `{undecodable, Id}` rather than creating atoms.

## The key

```erlang
audit => {gakudan_audit_kura, #{repo => my_repo, key => {env, "GAKUDAN_AUDIT_KEY"}}}
%% or a zero-arity callback returning the key
audit => {gakudan_audit_kura, #{repo => my_repo, key => {my_secrets, audit_key}}}
```

The key must be at least 32 bytes. It is given by reference and resolved on
every write and verify, so it never sits in the run's state, its snapshot or
a crash report. A literal binary is refused for that reason. `init/1` fails
without a usable key: there is no unkeyed mode.

The same key must be configured wherever `verify/2` runs, for as long as the
rows are kept. Rotation is not supported: rows written under an old key
verify as tampered under a new one.

## Rows written before the chain was keyed

They have no `seq`. `verify/2` reports them as `{unverifiable, Ids}`, never as
`ok`, and checks every keyed row after them. A run that started after the
upgrade has no such rows, so for it `unverifiable` means someone cleared
`seq`, and should be treated as tampering.

## Concurrency

Writes for a run queue on a `FOR UPDATE` lock of the run's first row, then
read the chain head. A unique index on `(run_id, seq)` turns any writer that
still chains off a stale head (two first writes racing, say) into a conflict,
and the write is retried against the new head. See [ADR 0012](docs/adr/0012-audit-logging.md).
""".

-behaviour(gakudan_audit).

-include_lib("kura/include/kura.hrl").

-export([init/1, record/2]).
-export([list/2, verify/2]).

-ifdef(TEST).
-export([
    tampered_rows/2,
    content_hash/1,
    row_mac/2,
    genesis/0,
    decode/1,
    chain_order/1
]).
-endif.

-export_type([state/0, key_ref/0]).

-type key_ref() :: {env, string() | binary()} | {module(), atom()}.
-type state() :: #{repo := module(), key := key_ref()}.

-define(MIN_KEY_BYTES, 32).
-define(MAX_EVENT_BYTES, 1048576).
-define(WRITE_ATTEMPTS, 10).
-define(DOMAIN, ~"gakudan_audit_kura/v1").
-define(SEQ_INDEX, ~"gakudan_audit_run_id_seq_index").
-define(MAC_FIELDS, [
    id,
    run_id,
    seq,
    type,
    actor_id,
    tenant,
    agent_id,
    turn,
    inserted_at,
    event_hash,
    prev_hash
]).

-spec init(map()) -> {ok, state()} | {error, term()}.
init(#{repo := Repo, key := Ref}) when is_atom(Repo) ->
    case resolve(Ref) of
        {ok, _} -> {ok, #{repo => Repo, key => Ref}};
        {error, Reason} -> {error, {bad_config, Reason}}
    end;
init(#{repo := Repo}) when is_atom(Repo) ->
    {error, {bad_config, missing_key}};
init(_) ->
    {error, {bad_config, missing_repo}}.

-spec record(state(), gakudan_audit:event()) -> ok | {error, term()}.
record(#{repo := Repo, key := Ref}, Event) ->
    case {resolve(Ref), encode(Event)} of
        {{ok, Key}, {ok, Data}} -> write(Repo, Key, Event, Data, ?WRITE_ATTEMPTS);
        {{error, _} = Err, _} -> Err;
        {_, {error, _} = Err} -> Err
    end.

write(_Repo, _Key, _Event, _Data, 0) ->
    {error, chain_contended};
write(Repo, Key, Event, Data, Attempts) ->
    case transact(Repo, fun() -> insert_chained(Repo, Key, Event, Data) end) of
        {error, fork} -> write(Repo, Key, Event, Data, Attempts - 1);
        Result -> Result
    end.

%% A failed statement aborts a Postgres transaction, so an insert error is
%% thrown to roll it back rather than returned into a COMMIT that would raise.
%% Any other raise from the repo layer must also come back as a value: it
%% would otherwise escape past the caller's on_error policy and crash the run.
transact(Repo, Fun) ->
    try kura_repo_worker:transaction(Repo, Fun) of
        ok -> ok;
        {ok, _} -> ok;
        {error, _} = Err -> Err;
        Other -> {error, Other}
    catch
        throw:{?MODULE, Err} -> Err;
        Class:Reason -> {error, {transaction_failed, Class, Reason}}
    end.

insert_chained(Repo, Key, Event, Data) ->
    #{type := Type, run_id := RunId, timestamp := Ts} = Event,
    case head(Repo, RunId) of
        {ok, {Prev, Seq}} ->
            Actor = maps:get(actor, Event, #{}),
            Row0 = add_optional(
                #{
                    id => new_id(Ts),
                    run_id => RunId,
                    seq => Seq,
                    type => atom_to_binary(Type),
                    data => Data,
                    event_hash => content_hash(Data),
                    prev_hash => Prev,
                    inserted_at => system_time_datetime(Ts)
                },
                [
                    {actor_id, opt_binary(maps:get(id, Actor, undefined))},
                    {tenant, opt_binary(maps:get(tenant, Actor, undefined))},
                    {agent_id, opt_agent(maps:get(agent_id, Event, undefined))},
                    {turn, maps:get(turn, Event, undefined)}
                ]
            ),
            Row = Row0#{row_hash => row_mac(Key, Row0)},
            CS0 = kura_changeset:cast(gakudan_audit_schema, #{}, Row, maps:keys(Row)),
            CS = kura_changeset:unique_constraint(CS0, seq, #{name => ?SEQ_INDEX}),
            insert(Repo, CS);
        {error, _} = Err ->
            throw({?MODULE, Err})
    end.

insert(Repo, CS) ->
    case kura_repo_worker:insert(Repo, CS) of
        {ok, _} ->
            ok;
        {error, #kura_changeset{errors = Errors}} = Err ->
            %% kura names the violated (run_id, seq) index by its first
            %% column when the schema declares it, by seq otherwise.
            case lists:keymember(seq, 1, Errors) orelse lists:keymember(run_id, 1, Errors) of
                true -> throw({?MODULE, {error, fork}});
                false -> throw({?MODULE, Err})
            end;
        {error, _} = Err ->
            throw({?MODULE, Err})
    end.

%% Every writer for a run first locks the same row - the run's first row - so
%% they queue behind each other, then reads the head in a fresh statement that
%% sees whatever the writer before it committed. Locking the latest row
%% instead would not serialise: a writer that read the head after a commit
%% locks a different row from one still queued on the old head. A run with
%% only rows from before the chain was keyed continues from the last of those.
%% The lock is a no-op on SQLite, which serialises writers anyway.
head(Repo, RunId) ->
    case first(Repo, RunId, keyed) of
        {ok, []} -> legacy_head(Repo, RunId);
        {ok, _} -> keyed_head(Repo, RunId);
        {error, _} = Err -> Err
    end.

keyed_head(Repo, RunId) ->
    case kura_repo_worker:all(Repo, by_run(RunId, keyed, desc)) of
        {ok, [#{seq := Seq} = Row]} when is_integer(Seq) -> {ok, {tail_hash(Row), Seq + 1}};
        {ok, _} -> {error, chain_head_missing};
        {error, _} = Err -> Err
    end.

legacy_head(Repo, RunId) ->
    case first(Repo, RunId, legacy) of
        {ok, []} ->
            {ok, {genesis(), 1}};
        {ok, _} ->
            case kura_repo_worker:all(Repo, by_run(RunId, legacy, desc)) of
                {ok, [Row]} -> {ok, {tail_hash(Row), 1}};
                {ok, _} -> {error, chain_head_missing};
                {error, _} = Err -> Err
            end;
        {error, _} = Err ->
            Err
    end.

first(Repo, RunId, Kind) ->
    kura_repo_worker:all(Repo, kura_query:lock(by_run(RunId, Kind, asc), ~"FOR UPDATE")).

by_run(RunId, keyed, Dir) ->
    Q = kura_query:where(kura_query:from(gakudan_audit_schema), {run_id, '=', RunId}),
    kura_query:limit(kura_query:order_by(kura_query:where(Q, {seq, is_not_nil}), [{seq, Dir}]), 1);
by_run(RunId, legacy, Dir) ->
    Q = kura_query:where(kura_query:from(gakudan_audit_schema), {run_id, '=', RunId}),
    kura_query:limit(kura_query:order_by(Q, [{id, Dir}]), 1).

-doc """
All audit events for a run, in write order. Fails with `{undecodable, Id}`
on a blob that is compressed, larger than 1 MiB, not a map, or names an atom
this node does not have.
""".
-spec list(state(), gakudan:run_id()) -> {ok, [gakudan_audit:event()]} | {error, term()}.
list(#{repo := Repo}, RunId) ->
    case rows(Repo, RunId) of
        {ok, Rows} -> decode_all(Rows, []);
        {error, _} = Err -> Err
    end.

decode_all([], Acc) ->
    {ok, lists:reverse(Acc)};
decode_all([Row | Rest], Acc) ->
    case decode(Row) of
        {ok, Event} -> decode_all(Rest, [Event | Acc]);
        {error, _} = Err -> Err
    end.

-spec decode(map()) -> {ok, dynamic()} | {error, {undecodable, term()}}.
decode(#{data := <<131, Tag, _/binary>> = Data} = Row) when
    Tag =/= 80, byte_size(Data) =< ?MAX_EVENT_BYTES
->
    try binary_to_term(Data, [safe]) of
        Event when is_map(Event) -> {ok, Event};
        _ -> undecodable(Row)
    catch
        error:badarg -> undecodable(Row)
    end;
decode(Row) ->
    undecodable(Row).

undecodable(Row) ->
    {error, {undecodable, maps:get(id, Row, undefined)}}.

-doc """
Walk a run's chain with the configured key. `ok` means every row is keyed
and intact. `{tampered, Ids}` lists keyed rows whose content hash, link or
HMAC no longer matches. `{unverifiable, Ids}` lists rows written before the
chain was keyed, when no keyed row is tampered.
""".
-spec verify(state(), gakudan:run_id()) ->
    ok | {tampered, [binary()]} | {unverifiable, [binary()]} | {error, term()}.
verify(#{repo := Repo, key := Ref}, RunId) ->
    case resolve(Ref) of
        {ok, Key} ->
            case rows(Repo, RunId) of
                {ok, Rows} -> verdict(tampered_rows(Key, Rows), legacy(Rows));
                {error, _} = Err -> Err
            end;
        {error, _} = Err ->
            Err
    end.

verdict([], []) -> ok;
verdict([], Legacy) -> {unverifiable, Legacy};
verdict(Tampered, _) -> {tampered, Tampered}.

rows(Repo, RunId) ->
    Q = kura_query:where(kura_query:from(gakudan_audit_schema), {run_id, '=', RunId}),
    case kura_repo_worker:all(Repo, Q) of
        {ok, Rows} -> {ok, chain_order(Rows)};
        {error, _} = Err -> Err
    end.

%% Rows from before the chain was keyed come first, in id order; keyed rows
%% follow in seq order.
chain_order(Rows) ->
    {Keyed, Legacy} = lists:partition(fun is_keyed/1, Rows),
    [R || {_, R} <- lists:sort([{Id, R} || #{id := Id} = R <- Legacy])] ++
        [R || {_, R} <- lists:sort([{Seq, R} || #{seq := Seq} = R <- Keyed])].

is_keyed(#{seq := Seq}) -> is_integer(Seq);
is_keyed(_) -> false.

legacy(Rows) ->
    [Id || #{id := Id} = R <- Rows, not is_keyed(R)].

%% Rows must be in chain order. Linking each row to its predecessor's
%% *stored* row_hash flags an edited, deleted or inserted row without
%% cascading onto the rows after it.
tampered_rows(Key, Rows) ->
    {Legacy, Keyed} = lists:splitwith(fun(R) -> not is_keyed(R) end, Rows),
    Prev =
        case Legacy of
            [] -> genesis();
            _ -> tail_hash(lists:last(Legacy))
        end,
    walk(Key, Keyed, Prev, []).

walk(_Key, [], _Prev, Bad) ->
    lists:reverse(Bad);
walk(Key, [Row | Rest], Prev, Bad) ->
    Bad1 =
        case intact(Key, Row, Prev) of
            true -> Bad;
            false -> [maps:get(id, Row) | Bad]
        end,
    walk(Key, Rest, tail_hash(Row), Bad1).

intact(Key, #{data := Data, event_hash := Hash, prev_hash := P, row_hash := Mac} = Row, Prev) when
    is_binary(Data), is_binary(Hash), is_binary(P), is_binary(Mac)
->
    equal(Hash, content_hash(Data)) andalso
        equal(P, Prev) andalso
        equal(Mac, row_mac(Key, Row));
intact(_Key, _Row, _Prev) ->
    false.

equal(A, B) ->
    byte_size(A) =:= byte_size(B) andalso crypto:hash_equals(A, B).

tail_hash(#{row_hash := H}) when is_binary(H) -> H;
tail_hash(_) -> genesis().

resolve({env, Var}) when is_binary(Var) ->
    resolve({env, binary_to_list(Var)});
resolve({env, Var}) when is_list(Var) ->
    case os:getenv(Var) of
        false -> {error, {bad_key, unset}};
        Value -> check_key(unicode:characters_to_binary(Value))
    end;
resolve({Mod, Fun}) when is_atom(Mod), is_atom(Fun) ->
    try Mod:Fun() of
        Key -> check_key(Key)
    catch
        Class:_ -> {error, {bad_key, {unavailable, Class}}}
    end;
resolve(Key) when is_binary(Key) ->
    {error, {bad_key, literal}};
resolve(_) ->
    {error, {bad_key, bad_ref}}.

check_key(Key) when is_binary(Key), byte_size(Key) >= ?MIN_KEY_BYTES -> {ok, Key};
check_key(Key) when is_binary(Key) -> {error, {bad_key, too_short}};
check_key(_) -> {error, {bad_key, not_binary}}.

encode(Event) ->
    Data = term_to_binary(Event, [deterministic]),
    case byte_size(Data) =< ?MAX_EVENT_BYTES of
        true -> {ok, Data};
        false -> {error, {event_too_large, byte_size(Data)}}
    end.

add_optional(Changes, []) ->
    Changes;
add_optional(Changes, [{_Key, undefined} | Rest]) ->
    add_optional(Changes, Rest);
add_optional(Changes, [{Key, Value} | Rest]) ->
    add_optional(Changes#{Key => Value}, Rest).

opt_binary(B) when is_binary(B) -> B;
opt_binary(_) -> undefined.

opt_agent(Id) when is_atom(Id), Id =/= undefined -> atom_to_binary(Id);
opt_agent(_) -> undefined.

genesis() -> ~"genesis".

content_hash(Data) ->
    binary:encode_hex(crypto:hash(sha256, Data), lowercase).

row_mac(Key, Row) ->
    Input = [?DOMAIN | [field(mac_value(F, Row)) || F <- ?MAC_FIELDS]],
    binary:encode_hex(crypto:mac(hmac, sha256, Key, Input), lowercase).

mac_value(inserted_at, #{inserted_at := {{_, _, _} = Date, {H, M, S}}}) when is_number(S) ->
    calendar:datetime_to_gregorian_seconds({Date, {H, M, trunc(S)}});
mac_value(Field, Row) ->
    maps:get(Field, Row, undefined).

field(B) when is_binary(B) -> [<<1, (byte_size(B)):32>>, B];
field(I) when is_integer(I) -> field_int(integer_to_binary(I));
field(_) -> <<0>>.

field_int(B) -> [<<2, (byte_size(B)):32>>, B].

new_id(Ts) ->
    Bytes = crypto:strong_rand_bytes(8),
    Hex = binary:encode_hex(Bytes, lowercase),
    iolist_to_binary(io_lib:format("aud-~13..0b-~s", [Ts, Hex])).

system_time_datetime(Ms) when is_integer(Ms) ->
    calendar:system_time_to_universal_time(Ms, millisecond).
