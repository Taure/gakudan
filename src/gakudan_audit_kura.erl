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
- `event_hash` - SHA-256 of the stored blob, as lowercase hex;
- `prev_hash` - the previous row's `row_hash`;
- `row_hash` - the HMAC of every column above plus `id`, `run_id`, `type`,
  the lifted actor columns, `turn` and `inserted_at`.

The chain authenticates the content and the order of the rows it holds. An
edit, a reordering, or a row inserted or deleted inside the chain breaks it,
and without the key nobody can recompute it, so a full rewrite by someone with
UPDATE on the table is detected too.

> ### The chain does not prove completeness
>
> Rows deleted from the end of a chain, a whole run deleted, and events that
> were never written (a sink error under `on_error => log`) all leave a chain
> that verifies. A holder of the key can append. Anchor each run's head
> outside the database to catch those: `verify/2` returns the row count and
> head `row_hash`, and every append emits `[gakudan, audit, appended]` with
> both.

`verify/2` never decodes the blob: it hashes the stored bytes. Rows are read
in pages of 64, and a blob over 1 MiB is never fetched, so a row an attacker
inflated counts as tampered rather than filling memory. `list/2` verifies the
chain first and only decodes a run whose every row passed, with
`binary_to_term/2` `[safe]`; a compressed or oversized blob fails with
`{undecodable, Id}` rather than creating atoms.

## The key

```erlang
audit => {gakudan_audit_kura, #{repo => my_repo, key => {env, "GAKUDAN_AUDIT_KEY"}}}
%% or a zero-arity callback returning the key
audit => {gakudan_audit_kura, #{repo => my_repo, key => {my_secrets, audit_key}}}
```

The key must be at least 32 bytes; generate one with
`openssl rand -base64 48`. It is given by reference and resolved on every
write and verify, so it never sits in the run's state, its snapshot or a crash
report. A literal binary is refused for that reason. `init/1` fails without a
usable key: there is no unkeyed mode.

Use one key per deployment. The MAC does not bind the deployment, so rows
copied between two databases chained under the same key verify in both.

The same key must be configured wherever `verify/2` runs, for as long as the
rows are kept. Rotation is not supported: rows written under an old key
verify as tampered under a new one.

## Rows written before the chain was keyed

They have no `seq`, and neither does a row whose `seq` someone cleared, so by
default `verify/2` reports every row without `seq` as tampered. After deploying
the key, run `seal_legacy/2` once for each existing run: it trusts the rows as
they are and keys them. A run that wrote keyed rows before it was sealed
cannot be sealed; verify it with `verify/3` and `#{legacy => allow}`, which
reports its old rows as `{unverifiable, Ids}`.

## Concurrency

Writes for a run queue on a `FOR UPDATE` lock of the run's first row, then
read and authenticate the chain head. A unique index on `(run_id, seq)` turns
any writer that still chains off a stale head (two first writes racing, say)
into a conflict, and the write is retried against the new head. See
[ADR 0025](docs/adr/0025-keyed-audit-chain.md).
""".

-behaviour(gakudan_audit).

-include_lib("kura/include/kura.hrl").

-export([init/1, record/2]).
-export([list/2, list/3, verify/2, verify/3, seal_legacy/2]).

-ifdef(TEST).
-export([
    tampered_rows/2,
    content_hash/1,
    row_mac/2,
    genesis/0,
    decode/1,
    retryable/1
]).
-endif.

-export_type([state/0, key_ref/0, opts/0, summary/0]).

-type key_ref() :: {env, string() | binary()} | {module(), atom()}.
-type state() :: #{repo := module(), key := key_ref()}.
-type opts() :: #{legacy => deny | allow}.
-type summary() :: #{rows := pos_integer(), head := binary()}.

-define(MIN_KEY_BYTES, 32).
-define(MAX_EVENT_BYTES, 1048576).
-define(PAGE, 64).
-define(WRITE_ATTEMPTS, 10).
-define(DOMAIN, ~"gakudan_audit_kura/v1").
-define(TAKEN, ~"has already been taken").
-define(DATA, {fragment, ~"CASE WHEN length(data) <= 1048576 THEN data END", []}).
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
record(#{repo := Repo, key := Ref}, #{run_id := RunId} = Event) ->
    case {resolve(Ref), encode(Event)} of
        {{ok, Key}, {ok, Data}} -> appended(RunId, write(Repo, Key, Event, Data, ?WRITE_ATTEMPTS));
        {{error, _} = Err, _} -> Err;
        {_, {error, _} = Err} -> Err
    end.

appended(RunId, {ok, {Seq, Mac}}) ->
    telemetry:execute(
        [gakudan, audit, appended], #{seq => Seq}, #{run_id => RunId, row_hash => Mac}
    ),
    ok;
appended(_RunId, {error, _} = Err) ->
    Err.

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
        {ok, {done, Value}} -> {ok, Value};
        {done, Value} -> {ok, Value};
        {error, _} = Err -> Err;
        Other -> {error, Other}
    catch
        throw:{?MODULE, Err} -> Err;
        Class:Reason -> {error, {transaction_failed, Class, Reason}}
    end.

insert_chained(Repo, Key, Event, Data) ->
    #{type := Type, run_id := RunId, timestamp := Ts} = Event,
    {Prev, Seq} = unwrap(head(Repo, Key, RunId)),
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
    Mac = row_mac(Key, Row0),
    Row = Row0#{row_hash => Mac},
    insert(Repo, kura_changeset:cast(gakudan_audit_schema, #{}, Row, maps:keys(Row))),
    {done, {Seq, Mac}}.

insert(Repo, CS) ->
    case kura_repo_worker:insert(Repo, CS) of
        {ok, _} ->
            ok;
        {error, #kura_changeset{errors = Errors}} = Err ->
            case retryable(Errors) of
                true -> throw({?MODULE, {error, fork}});
                false -> throw({?MODULE, Err})
            end;
        {error, _} = Err ->
            throw({?MODULE, Err})
    end.

%% kura reports a violation of the (run_id, seq) index against the index's
%% first column. Nothing else adds that error to run_id.
retryable(Errors) ->
    lists:member({run_id, ?TAKEN}, Errors).

unwrap({ok, Value}) -> Value;
unwrap({error, _} = Err) -> throw({?MODULE, Err}).

%% Every writer for a run first locks the same row - the run's first row - so
%% they queue behind each other, then reads the head in a fresh statement that
%% sees whatever the writer before it committed. Locking the latest row
%% instead would not serialise: a writer that read the head after a commit
%% locks a different row from one still queued on the old head. A run with
%% only rows from before the chain was keyed continues from the last of those,
%% which cannot be authenticated. The lock is a no-op on SQLite, which
%% serialises writers anyway.
head(Repo, Key, RunId) ->
    case kura_repo_worker:all(Repo, locked(first_keyed(RunId))) of
        {ok, []} -> legacy_head(Repo, RunId);
        {ok, _} -> keyed_head(Repo, Key, RunId);
        {error, _} = Err -> Err
    end.

keyed_head(Repo, Key, RunId) ->
    case kura_repo_worker:all(Repo, last_keyed(RunId)) of
        {ok, [#{seq := Seq, row_hash := Mac} = Row]} when is_integer(Seq), is_binary(Mac) ->
            case equal(Mac, row_mac(Key, Row)) of
                true -> {ok, {Mac, Seq + 1}};
                false -> {error, chain_head_tampered}
            end;
        {ok, [_]} ->
            {error, chain_head_tampered};
        {ok, []} ->
            {error, chain_head_missing};
        {error, _} = Err ->
            Err
    end.

legacy_head(Repo, RunId) ->
    case kura_repo_worker:all(Repo, locked(first_row(RunId))) of
        {ok, []} ->
            {ok, {genesis(), 1}};
        {ok, _} ->
            case kura_repo_worker:all(Repo, last_legacy(RunId)) of
                {ok, [Row]} -> {ok, {tail_hash(Row), 1}};
                {ok, []} -> {error, chain_head_missing};
                {error, _} = Err -> Err
            end;
        {error, _} = Err ->
            Err
    end.

-doc """
Key the rows a run wrote before the chain was keyed, trusting them as they are.

Run it once per existing run after deploying the key, before the run writes
again. In one transaction, under the same lock writers take, it gives the
run's rows `seq` 1..N in id order and computes their content hashes, links and
MACs. Returns the number of rows sealed, `{error, already_keyed}` when the run
already has keyed rows, `{error, not_found}` for a run with no rows, and
`{error, {unsealable, Id}}` for a row whose blob is over 1 MiB.

Sealing vouches for whatever the rows hold at the time: an edit made before
it is not detected afterwards.
""".
-spec seal_legacy(state(), gakudan:run_id()) -> {ok, pos_integer()} | {error, term()}.
seal_legacy(#{repo := Repo, key := Ref}, RunId) ->
    case resolve(Ref) of
        {ok, Key} -> transact(Repo, fun() -> seal(Repo, Key, RunId) end);
        {error, _} = Err -> Err
    end.

seal(Repo, Key, RunId) ->
    case unwrap(kura_repo_worker:all(Repo, locked(first_row(RunId)))) of
        [] ->
            throw({?MODULE, {error, not_found}});
        [_] ->
            case unwrap(kura_repo_worker:all(Repo, first_keyed(RunId))) of
                [] -> {done, seal_pages(Repo, Key, RunId, start, genesis(), 1)};
                [_] -> throw({?MODULE, {error, already_keyed}})
            end
    end.

seal_pages(Repo, Key, RunId, Cursor, Prev, Seq) ->
    Rows = unwrap(kura_repo_worker:all(Repo, page(RunId, legacy, Cursor))),
    {Prev1, Seq1} = seal_rows(Repo, Key, Rows, Prev, Seq),
    case length(Rows) < ?PAGE of
        true -> Seq1 - 1;
        false -> seal_pages(Repo, Key, RunId, cursor(legacy, lists:last(Rows)), Prev1, Seq1)
    end.

seal_rows(_Repo, _Key, [], Prev, Seq) ->
    {Prev, Seq};
seal_rows(Repo, Key, [#{data := Data} = Row | Rest], Prev, Seq) when is_binary(Data) ->
    Changes0 = #{seq => Seq, event_hash => content_hash(Data), prev_hash => Prev},
    Mac = row_mac(Key, maps:merge(Row, Changes0)),
    Changes = Changes0#{row_hash => Mac},
    CS = kura_changeset:cast(gakudan_audit_schema, Row, Changes, maps:keys(Changes)),
    _ = unwrap(kura_repo_worker:update(Repo, CS)),
    seal_rows(Repo, Key, Rest, Mac, Seq + 1);
seal_rows(_Repo, _Key, [Row | _], _Prev, _Seq) ->
    throw({?MODULE, {error, {unsealable, maps:get(id, Row, undefined)}}}).

-doc "All audit events for a run, in write order. See `list/3`.".
-spec list(state(), gakudan:run_id()) -> {ok, [gakudan_audit:event()]} | {error, term()}.
list(State, RunId) ->
    list(State, RunId, #{}).

-doc """
All audit events for a run, in write order, decoded only once every row has
verified. Fails with `{tampered, Ids}` as `verify/3` would, and with
`{undecodable, Id}` on an intact blob that is not a map or names an atom this
node does not have. With `#{legacy => allow}` rows without `seq` are decoded
too, unauthenticated. A run with no rows gives `{ok, []}`.
""".
-spec list(state(), gakudan:run_id(), opts()) ->
    {ok, [gakudan_audit:event()]} | {error, term()}.
list(#{repo := Repo, key := Ref}, RunId, Opts) ->
    case scan(Repo, Ref, RunId, Opts, list) of
        {ok, #{count := 0}} ->
            {ok, []};
        {ok, #{tampered := [_ | _] = Ids}} ->
            {error, {tampered, Ids}};
        {ok, #{rows := Rows}} ->
            decode_all(lists:reverse(Rows), []);
        {error, _} = Err ->
            Err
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

-doc "Walk a run's chain with the configured key. See `verify/3`.".
-spec verify(state(), gakudan:run_id()) ->
    {ok, summary()} | {tampered, [binary()]} | {unverifiable, [binary()]} | {error, term()}.
verify(State, RunId) ->
    verify(State, RunId, #{}).

-doc """
Walk a run's chain with the configured key.

- `{ok, #{rows := N, head := RowHash}}` - every row is keyed and intact. `N`
  and the head are what to compare against an external anchor: the chain
  cannot show that rows are missing from its end.
- `{tampered, Ids}` - rows whose content hash, link or MAC no longer match,
  whose blob is over 1 MiB, or that have no `seq`.
- `{unverifiable, Ids}` - only with `#{legacy => allow}`: the rows without
  `seq`, when every keyed row is intact.
- `{error, not_found}` - the run has no rows.
- `{error, {read_failed, Class}}` - the rows could not be read.
""".
-spec verify(state(), gakudan:run_id(), opts()) ->
    {ok, summary()} | {tampered, [binary()]} | {unverifiable, [binary()]} | {error, term()}.
verify(#{repo := Repo, key := Ref}, RunId, Opts) ->
    case scan(Repo, Ref, RunId, Opts, verify) of
        {ok, #{count := 0}} -> {error, not_found};
        {ok, #{tampered := [_ | _] = Ids}} -> {tampered, Ids};
        {ok, #{legacy := [_ | _] = Ids}} -> {unverifiable, Ids};
        {ok, #{count := N, prev := Head}} -> {ok, #{rows => N, head => Head}};
        {error, _} = Err -> Err
    end.

scan(Repo, Ref, RunId, Opts, Mode) ->
    case resolve(Ref) of
        {ok, Key} ->
            Acc = acc(Key, Mode, legacy_policy(Opts)),
            try walk(Repo, RunId, legacy, start, Acc) of
                {ok, Legacy} ->
                    case walk(Repo, RunId, keyed, start, Legacy) of
                        {ok, Done} -> {ok, result(Done)};
                        {error, _} = Err -> Err
                    end;
                {error, _} = Err ->
                    Err
            catch
                Class:_ -> {error, {read_failed, Class}}
            end;
        {error, _} = Err ->
            Err
    end.

acc(Key, Mode, Policy) ->
    #{
        key => Key,
        mode => Mode,
        legacy_policy => Policy,
        prev => genesis(),
        count => 0,
        bad => [],
        legacy_ids => [],
        rows => []
    }.

legacy_policy(#{legacy := allow}) -> allow;
legacy_policy(_) -> deny.

result(#{legacy_policy := deny, legacy_ids := Legacy, bad := Bad} = Acc) ->
    Acc#{tampered => lists:reverse(Bad, lists:reverse(Legacy)), legacy => []};
result(#{legacy_policy := allow, legacy_ids := Legacy, bad := Bad} = Acc) ->
    Acc#{tampered => lists:reverse(Bad), legacy => lists:reverse(Legacy)}.

walk(Repo, RunId, Kind, Cursor, Acc) ->
    case kura_repo_worker:all(Repo, page(RunId, Kind, Cursor)) of
        {ok, Rows} when is_list(Rows) ->
            Acc1 = steps(Kind, Rows, Acc),
            case length(Rows) < ?PAGE of
                true -> {ok, Acc1};
                false -> walk(Repo, RunId, Kind, cursor(Kind, lists:last(Rows)), Acc1)
            end;
        {error, _} = Err ->
            Err
    end.

steps(_Kind, [], Acc) ->
    Acc;
steps(Kind, [Row | Rest], Acc) ->
    steps(Kind, Rest, step(Kind, Row, Acc)).

step(legacy, Row, #{legacy_ids := Ids, count := N} = Acc) ->
    keep(Row, Acc#{legacy_ids := [maps:get(id, Row) | Ids], prev := tail_hash(Row), count := N + 1});
step(keyed, Row, #{key := Key, prev := Prev, bad := Bad, count := N} = Acc) ->
    Acc1 = Acc#{prev := tail_hash(Row), count := N + 1},
    case intact(Key, Row, Prev) of
        true -> keep(Row, Acc1);
        false -> Acc1#{bad := [maps:get(id, Row) | Bad], rows := []}
    end.

%% list/3 keeps rows to decode until the first tampered one; verify keeps none.
keep(Row, #{mode := list, bad := [], rows := Rows} = Acc) -> Acc#{rows := [Row | Rows]};
keep(_Row, Acc) -> Acc.

page(RunId, Kind, Cursor) ->
    Q = after_cursor(by_kind(RunId, Kind), Kind, Cursor),
    kura_query:limit(kura_query:select_expr(order(Q, Kind), columns(data)), ?PAGE).

after_cursor(Q, _Kind, start) ->
    Q;
after_cursor(Q, Kind, Cursor) ->
    kura_query:where(Q, past(Kind, Cursor)).

past(legacy, Id) ->
    {id, '>', Id};
past(keyed, {Seq, Id}) ->
    {'or', [{seq, '>', Seq}, {'and', [{seq, '=', Seq}, {id, '>', Id}]}]}.

cursor(legacy, #{id := Id}) -> Id;
cursor(keyed, #{seq := Seq, id := Id}) -> {Seq, Id}.

order(Q, legacy) -> kura_query:order_by(Q, [{id, asc}]);
order(Q, keyed) -> kura_query:order_by(Q, [{seq, asc}, {id, asc}]).

by_kind(RunId, legacy) -> kura_query:where(by_run(RunId), {seq, is_nil});
by_kind(RunId, keyed) -> kura_query:where(by_run(RunId), {seq, is_not_nil}).

by_run(RunId) ->
    kura_query:where(kura_query:from(gakudan_audit_schema), {run_id, '=', RunId}).

first_keyed(RunId) ->
    head_query(kura_query:order_by(by_kind(RunId, keyed), [{seq, asc}, {id, asc}])).

last_keyed(RunId) ->
    head_query(kura_query:order_by(by_kind(RunId, keyed), [{seq, desc}, {id, desc}])).

first_row(RunId) ->
    head_query(kura_query:order_by(by_run(RunId), [{id, asc}])).

last_legacy(RunId) ->
    head_query(kura_query:order_by(by_kind(RunId, legacy), [{id, desc}])).

head_query(Q) ->
    kura_query:limit(kura_query:select_expr(Q, columns(no_data)), 1).

locked(Q) ->
    kura_query:lock(Q, ~"FOR UPDATE").

%% A blob over 1 MiB comes back null, so a page never holds more than
%% ?PAGE MiB of event data however the table was edited.
columns(no_data) -> [{F, F} || F <- [row_hash | ?MAC_FIELDS]];
columns(data) -> [{data, ?DATA} | columns(no_data)].

-ifdef(TEST).
tampered_rows(Key, Rows) ->
    #{bad := Bad} = steps(keyed, Rows, acc(Key, verify, deny)),
    lists:reverse(Bad).
-endif.

%% Linking each row to its predecessor's *stored* row_hash flags an edited,
%% deleted or inserted row without cascading onto the rows after it.
intact(Key, #{data := Data, event_hash := Hash, prev_hash := P, row_hash := Mac} = Row, Prev) when
    is_binary(Data),
    byte_size(Data) =< ?MAX_EVENT_BYTES,
    is_binary(Hash),
    is_binary(P),
    is_binary(Mac),
    is_integer(map_get(seq, Row))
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
    try os:getenv(Var) of
        false -> {error, {bad_key, unset}};
        Value -> check_key(unicode:characters_to_binary(Value))
    catch
        error:_ -> {error, {bad_key, bad_ref}}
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
field(undefined) -> <<0>>.

field_int(B) -> [<<2, (byte_size(B)):32>>, B].

new_id(Ts) ->
    Bytes = crypto:strong_rand_bytes(8),
    Hex = binary:encode_hex(Bytes, lowercase),
    iolist_to_binary(io_lib:format("aud-~13..0b-~s", [Ts, Hex])).

system_time_datetime(Ms) when is_integer(Ms) ->
    calendar:system_time_to_universal_time(Ms, millisecond).
