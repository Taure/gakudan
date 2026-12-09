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
inflated counts as tampered rather than filling memory. A row whose columns
hold values the writer never produces counts as tampered too. `max_rows` in
`verify/3` and `list/3` bounds how many rows a call reads: 100000 by default,
`infinity` to read every row. `list/2` verifies the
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
default `verify/2` reports every row without `seq` as tampered.

Sealing is a one-off migration. Before deploying the key, take each existing
run's inventory with `inventory/2` (row count, greatest `id` and a SHA-256
over every row's `id` and blob) and store it somewhere the database cannot
change. After deploying the key, check each run with `verify/3` and
`#{legacy => allow}`, and run `seal_legacy/3` with its inventory on the runs
that come back `{unverifiable, Ids}`: it keys the rows only if they still
match the inventory byte for byte. Never seal a run that verify reports as
tampered.

A run that wrote keyed rows before it was sealed cannot be sealed; verify it
with `verify/3` and `#{legacy => allow}`, which reports its old rows as
`{unverifiable, Ids}`. `list/3` with `#{legacy => allow}` decodes those rows
too, unauthenticated: anyone with UPDATE on the table can have written them.

## Concurrency

Writes for a run queue on a `FOR UPDATE` lock of the run's first row, then
read and authenticate the chain head. A unique index on `(run_id, seq)` turns
any writer that still chains off a stale head (two first writes racing, say)
into a conflict, and the write is retried against the new head. An append
refused because the head row fails its MAC returns
`{error, chain_head_tampered}` and emits `[gakudan, audit, chain_broken]`. See
[ADR 0025](docs/adr/0025-keyed-audit-chain.md).
""".

-behaviour(gakudan_audit).

-include_lib("kura/include/kura.hrl").

-export([init/1, record/2]).
-export([list/2, list/3, verify/2, verify/3, inventory/2, seal_legacy/3]).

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

-export_type([state/0, key_ref/0, opts/0, summary/0, inventory/0]).

-type key_ref() :: {env, string() | binary()} | {module(), atom()}.
-type state() :: #{repo := module(), key := key_ref()}.
-type opts() :: #{legacy => deny | allow, max_rows => pos_integer() | infinity}.
-type inventory() :: #{rows := pos_integer(), last_id := binary(), digest := binary()}.
-type summary() :: #{rows := pos_integer(), head := binary()}.

-define(MIN_KEY_BYTES, 32).
-define(MAX_ROWS, 100000).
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
appended(RunId, {error, chain_head_tampered} = Err) ->
    telemetry:execute(
        [gakudan, audit, chain_broken], #{}, #{run_id => RunId, reason => chain_head_tampered}
    ),
    Err;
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
        {ok, []} -> legacy_head(Repo, Key, RunId);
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

%% A run with no keyed rows locks its first row instead. seal_legacy/3 holds
%% that lock while it keys the rows, so once the lock is granted the run may
%% have become keyed: look again before continuing from the legacy tail.
legacy_head(Repo, Key, RunId) ->
    case kura_repo_worker:all(Repo, locked(first_row(RunId))) of
        {ok, []} -> {ok, {genesis(), 1}};
        {ok, _} -> legacy_tail(Repo, Key, RunId);
        {error, _} = Err -> Err
    end.

legacy_tail(Repo, Key, RunId) ->
    case kura_repo_worker:all(Repo, first_keyed(RunId)) of
        {ok, []} ->
            case kura_repo_worker:all(Repo, last_legacy(RunId)) of
                {ok, [Row]} -> {ok, {tail_hash(Row), 1}};
                {ok, []} -> {error, chain_head_missing};
                {error, _} = Err -> Err
            end;
        {ok, _} ->
            keyed_head(Repo, Key, RunId);
        {error, _} = Err ->
            Err
    end.

-doc """
Key the rows a run wrote before the chain was keyed, trusting them as they are.

A one-off migration step, run once per existing run after deploying the key
and before the run writes again. `Inventory` is what `inventory/2` returned
for the run before the key was deployed, kept out of band since. In one
transaction, under the same lock writers take, it gives the run's rows `seq`
1..N in id order and computes their content hashes, links and MACs, and
rolls all of it back unless the rows it sealed match the inventory: the same
count, the same greatest `id` and the same digest over every row's `id` and
blob.

Returns the number of rows sealed, or:

- `{error, {inventory_mismatch, #{rows := N, last_id := Id, digest := D}}}` -
  what the run holds now differs from the inventory;
- `{error, {previously_keyed, Id}}` - a row's `row_hash` is a MAC under the
  configured key, so the run was keyed and has had its `seq` cleared;
- `{error, already_keyed}` - the run has keyed rows;
- `{error, not_found}` - the run has no rows;
- `{error, {unsealable, Id}}` - a row's blob is over 1 MiB;
- `{error, {bad_inventory, Inventory}}`.

The keyed-MAC check tries each row at `seq` 1 and at its depth along the
stored `prev_hash` links. It catches a run whose `seq` was cleared and whose
rows were otherwise left alone; a run rewritten end to end, links included,
has no keyed MAC left to find. The inventory's digest catches that: a blob
rewritten after the inventory was taken no longer matches it, even at the
same size.

Sealing vouches for whatever the rows hold at the time: an edit made before
it is not detected afterwards. Never seal a run that `verify/3` with
`#{legacy => allow}` reports as tampered.
""".
-spec seal_legacy(state(), gakudan:run_id(), inventory()) ->
    {ok, pos_integer()} | {error, term()}.
seal_legacy(
    #{repo := Repo, key := Ref}, RunId, #{rows := N, last_id := LastId, digest := Digest}
) when
    is_integer(N), N > 0, is_binary(LastId), is_binary(Digest)
->
    case resolve(Ref) of
        {ok, Key} -> transact(Repo, fun() -> seal(Repo, Key, RunId, {N, LastId, Digest}) end);
        {error, _} = Err -> Err
    end;
seal_legacy(_State, _RunId, Inventory) ->
    {error, {bad_inventory, Inventory}}.

seal(Repo, Key, RunId, Inventory) ->
    case unwrap(kura_repo_worker:all(Repo, locked(first_row(RunId)))) of
        [] ->
            throw({?MODULE, {error, not_found}});
        [_] ->
            case unwrap(kura_repo_worker:all(Repo, first_keyed(RunId))) of
                [] ->
                    Acc = #{
                        repo => Repo,
                        key => Key,
                        links => links(Repo, RunId, start, #{}),
                        depths => #{},
                        prev => genesis(),
                        seq => 1,
                        last => undefined,
                        digest => crypto:hash_init(sha256)
                    },
                    {done, inventoried(seal_pages(RunId, start, Acc), Inventory)};
                [_] ->
                    throw({?MODULE, {error, already_keyed}})
            end
    end.

inventoried(#{seq := Next, last := Id, digest := Ctx}, {N, LastId, Digest}) ->
    Found = digest(Ctx),
    case Next =:= N + 1 andalso Id =:= LastId andalso equal(Found, Digest) of
        true ->
            N;
        false ->
            Mismatch = #{rows => Next - 1, last_id => Id, digest => Found},
            throw({?MODULE, {error, {inventory_mismatch, Mismatch}}})
    end.

-doc """
A run's inventory for `seal_legacy/3`: its row count, greatest `id` and
`digest`, the lowercase hex SHA-256 over every row in `id` order of
`<<IdSize:16, Id/binary, DataSize:32, Data/binary>>`.

Take it before deploying the key, while the run is not writing, and keep it
somewhere the database's writers cannot reach: the digest binds the content
of every row, so a row rewritten between inventory and seal is refused even
when its size is unchanged. Only the rows without `seq` are counted, and only
`repo` is read from `State`, so it runs before a key exists.

Returns `{error, not_found}` for a run with no such rows and
`{error, {unsealable, Id}}` for a blob over 1 MiB.
""".
-spec inventory(#{repo := module(), _ => _}, gakudan:run_id()) ->
    {ok, inventory()} | {error, term()}.
inventory(#{repo := Repo}, RunId) ->
    transact(Repo, fun() ->
        Acc = inventory_pages(Repo, RunId, start, #{
            rows => 0, last => undefined, digest => crypto:hash_init(sha256)
        }),
        case Acc of
            #{rows := 0} ->
                throw({?MODULE, {error, not_found}});
            #{rows := N, last := Id, digest := Ctx} ->
                {done, #{rows => N, last_id => Id, digest => digest(Ctx)}}
        end
    end).

inventory_pages(Repo, RunId, Cursor, Acc) ->
    Rows = unwrap(kura_repo_worker:all(Repo, page(RunId, legacy, Cursor))),
    Acc1 = inventory_rows(Rows, Acc),
    case length(Rows) < ?PAGE of
        true -> Acc1;
        false -> inventory_pages(Repo, RunId, cursor(legacy, lists:last(Rows)), Acc1)
    end.

inventory_rows([], Acc) ->
    Acc;
inventory_rows([#{id := Id, data := Data} | Rest], #{rows := N, digest := Ctx} = Acc) when
    is_binary(Data)
->
    inventory_rows(Rest, Acc#{rows := N + 1, last := Id, digest := framed(Ctx, Id, Data)});
inventory_rows([Row | _], _Acc) ->
    throw({?MODULE, {error, {unsealable, maps:get(id, Row, undefined)}}}).

framed(Ctx, Id, Data) ->
    crypto:hash_update(Ctx, <<(byte_size(Id)):16, Id/binary, (byte_size(Data)):32, Data/binary>>).

digest(Ctx) ->
    binary:encode_hex(crypto:hash_final(Ctx), lowercase).

links(Repo, RunId, Cursor, Acc) ->
    Rows = unwrap(kura_repo_worker:all(Repo, page(RunId, legacy, Cursor, no_data))),
    Links = maps:merge(
        Acc,
        #{
            H => P
         || #{row_hash := H, prev_hash := P} <- Rows, is_binary(H), is_binary(P)
        }
    ),
    case length(Rows) < ?PAGE of
        true -> Links;
        false -> links(Repo, RunId, cursor(legacy, lists:last(Rows)), Links)
    end.

seal_pages(RunId, Cursor, #{repo := Repo} = Acc) ->
    Rows = unwrap(kura_repo_worker:all(Repo, page(RunId, legacy, Cursor))),
    Acc1 = seal_rows(Rows, Acc),
    case length(Rows) < ?PAGE of
        true -> Acc1;
        false -> seal_pages(RunId, cursor(legacy, lists:last(Rows)), Acc1)
    end.

seal_rows([], Acc) ->
    Acc;
seal_rows([#{id := Id, data := Data} = Row | Rest], Acc) when is_binary(Data) ->
    #{repo := Repo, key := Key, links := Links, depths := Depths, prev := Prev, seq := Seq} = Acc,
    #{digest := Ctx} = Acc,
    {Depth, Depths1} = depth(maps:get(row_hash, Row, undefined), Links, Depths),
    case previously_keyed(Key, Row, lists:usort([1, Depth])) of
        true -> throw({?MODULE, {error, {previously_keyed, Id}}});
        false -> ok
    end,
    Changes0 = #{seq => Seq, event_hash => content_hash(Data), prev_hash => Prev},
    Mac = row_mac(Key, maps:merge(Row, Changes0)),
    Changes = Changes0#{row_hash => Mac},
    CS = kura_changeset:cast(gakudan_audit_schema, Row, Changes, maps:keys(Changes)),
    _ = unwrap(kura_repo_worker:update(Repo, CS)),
    seal_rows(Rest, Acc#{
        depths := Depths1,
        prev := Mac,
        seq := Seq + 1,
        last := Id,
        digest := framed(Ctx, Id, Data)
    });
seal_rows([Row | _], _Acc) ->
    throw({?MODULE, {error, {unsealable, maps:get(id, Row, undefined)}}}).

previously_keyed(Key, #{row_hash := Mac} = Row, Seqs) when is_binary(Mac) ->
    lists:any(fun(Seq) -> equal(Mac, row_mac(Key, Row#{seq => Seq})) end, Seqs);
previously_keyed(_Key, _Row, _Seqs) ->
    false.

%% How many rows a row_hash sits behind along the stored prev_hash links, with
%% a step budget so a linked cycle cannot loop.
depth(Hash, Links, Depths) ->
    depth(Hash, Links, Depths, map_size(Links)).

depth(_Hash, _Links, Depths, 0) ->
    {0, Depths};
depth(Hash, Links, Depths, Budget) ->
    case {Depths, Links} of
        {#{Hash := D}, _} ->
            {D, Depths};
        {_, #{Hash := Prev}} ->
            {D, Depths1} = depth(Prev, Links, Depths, Budget - 1),
            {D + 1, Depths1#{Hash => D + 1}};
        _ ->
            {0, Depths}
    end.

-doc "All audit events for a run, in write order. See `list/3`.".
-spec list(state(), gakudan:run_id()) -> {ok, [gakudan_audit:event()]} | {error, term()}.
list(State, RunId) ->
    list(State, RunId, #{}).

-doc """
All audit events for a run, in write order, decoded only once every row has
verified. Fails with `{tampered, Ids}` as `verify/3` would, and with
`{undecodable, Id}` on an intact blob that is not a map or names an atom this
node does not have. With `#{legacy => allow}` rows without `seq` are decoded
too, unauthenticated. A run of more than `max_rows` rows (100000 unless
`#{max_rows => N}` says otherwise; `infinity` lifts the bound) fails with
`{too_many_rows, N}` before anything is decoded. A run with no rows gives
`{ok, []}`.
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
- `{error, {too_many_rows, N}}` - the run has more than `max_rows` rows:
  100000 unless `#{max_rows => N}` says otherwise, `infinity` for no bound.
- `{error, {read_failed, Class}}` - reading the rows raised.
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
            Acc = acc(Key, Mode, Opts),
            try
                maybe
                    {ok, Legacy} ?= walk(Repo, RunId, legacy, start, Acc),
                    {ok, Done} ?= walk(Repo, RunId, keyed, start, Legacy),
                    {ok, result(Done)}
                end
            catch
                Class:_ -> {error, {read_failed, Class}}
            end;
        {error, _} = Err ->
            Err
    end.

acc(Key, Mode, Opts) ->
    #{
        key => Key,
        mode => Mode,
        legacy_policy => legacy_policy(Opts),
        max_rows => maps:get(max_rows, Opts, ?MAX_ROWS),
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
            case steps(Kind, Rows, Acc) of
                #{count := N, max_rows := Max} when is_integer(Max), N > Max ->
                    {error, {too_many_rows, Max}};
                Acc1 when length(Rows) < ?PAGE ->
                    {ok, Acc1};
                Acc1 ->
                    walk(Repo, RunId, Kind, cursor(Kind, lists:last(Rows)), Acc1)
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
    page(RunId, Kind, Cursor, data).

page(RunId, Kind, Cursor, Columns) ->
    Q = after_cursor(by_kind(RunId, Kind), Kind, Cursor),
    kura_query:limit(kura_query:select_expr(order(Q, Kind), columns(Columns)), ?PAGE).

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
    #{bad := Bad} = steps(keyed, Rows, acc(Key, verify, #{})),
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
field(undefined) -> <<0>>;
field(Other) -> field_term(term_to_binary(Other, [deterministic])).

field_int(B) -> [<<2, (byte_size(B)):32>>, B].

field_term(B) -> [<<3, (byte_size(B)):32>>, B].

new_id(Ts) ->
    Bytes = crypto:strong_rand_bytes(8),
    Hex = binary:encode_hex(Bytes, lowercase),
    iolist_to_binary(io_lib:format("aud-~13..0b-~s", [Ts, Hex])).

system_time_datetime(Ms) when is_integer(Ms) ->
    calendar:system_time_to_universal_time(Ms, millisecond).
