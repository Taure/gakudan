-module(gakudan_audit_kura_db_tests).
-moduledoc """
`gakudan_audit_kura` against a real Postgres, as eunit so the mutation gate
counts it. Needs `docker compose up -d --wait`; with no database it fails
rather than skips.
""".
-include_lib("eunit/include/eunit.hrl").

-export([key/0, forged_key/0]).

-define(REPO, gakudan_test_repo).

key() -> binary:copy(~"k", 32).

forged_key() -> binary:copy(~"f", 32).

db_test_() ->
    {setup, fun setup/0, fun(_) -> ok end, [
        ?_test(record_and_list()),
        ?_test(intact_chain()),
        ?_test(deleted_row()),
        ?_test(same_ms_order()),
        ?_test(concurrent_writers()),
        ?_test(concurrent_first_writes()),
        ?_test(rewrite_without_key()),
        ?_test(no_atom_leak()),
        ?_test(legacy_rows()),
        ?_test(null_seq()),
        ?_test(sealed_legacy()),
        ?_test(seal_refuses_keyed()),
        ?_test(seal_previously_keyed()),
        ?_test(seal_inventory()),
        ?_test(seal_rewrite()),
        ?_test(inventory_errors()),
        ?_test(write_during_seal()),
        ?_test(empty_run()),
        ?_test(oversized_row()),
        ?_test(unexpected_column_value()),
        ?_test(read_failed()),
        ?_test(tampered_head()),
        ?_test(appended_telemetry()),
        ?_test(long_chain())
    ]}.

setup() ->
    {ok, _} = application:ensure_all_started(telemetry),
    ok = gakudan_test_repo:setup().

record_and_list() ->
    {S, RunId} = run(),
    [ok = record(S, T, RunId) || T <- [run_started, guardrail_allow, run_stopped]],
    {ok, Events} = gakudan_audit_kura:list(S, RunId),
    ?assertEqual([run_started, guardrail_allow, run_stopped], [maps:get(type, E) || E <- Events]),
    ?assertEqual([RunId], lists:usort([maps:get(run_id, E) || E <- Events])).

intact_chain() ->
    {S, RunId} = chained_run(),
    {ok, #{rows := 4, head := Head}} = gakudan_audit_kura:verify(S, RunId),
    ?assertMatch(
        #{rows := [#{row_hash := Head}]},
        query(~"SELECT row_hash FROM gakudan_audit WHERE run_id = $1 AND seq = 4", [RunId])
    ).

deleted_row() ->
    {S, RunId} = chained_run(),
    #{rows := [#{id := Third}]} = query(
        ~"SELECT id FROM gakudan_audit WHERE run_id = $1 AND seq = 3", [RunId]
    ),
    #{command := delete} = query(
        ~"DELETE FROM gakudan_audit WHERE run_id = $1 AND seq = 2", [RunId]
    ),
    ?assertEqual({tampered, [Third]}, gakudan_audit_kura:verify(S, RunId)),
    ?assertEqual({error, {tampered, [Third]}}, gakudan_audit_kura:list(S, RunId)).

same_ms_order() ->
    {S, RunId} = run(),
    Ts = erlang:system_time(millisecond),
    Turns = lists:seq(1, 10),
    [ok = record(S, (event(guardrail_allow, RunId))#{timestamp => Ts, turn => T}) || T <- Turns],
    ?assertMatch({ok, #{rows := 10}}, gakudan_audit_kura:verify(S, RunId)),
    {ok, Events} = gakudan_audit_kura:list(S, RunId),
    ?assertEqual(Turns, [maps:get(turn, E) || E <- Events]).

concurrent_writers() ->
    {S, RunId} = run(),
    ok = record(S, run_started, RunId),
    Results = parallel(4, fun(W) ->
        [record(S, (event(guardrail_allow, RunId))#{turn => W}) || _ <- [1, 2, 3]]
    end),
    ?assertEqual(lists:duplicate(4, [ok, ok, ok]), Results),
    ?assertMatch({ok, #{rows := 13}}, gakudan_audit_kura:verify(S, RunId)),
    #{rows := Seqs} = query(
        ~"SELECT seq FROM gakudan_audit WHERE run_id = $1 ORDER BY seq", [RunId]
    ),
    ?assertEqual(lists:seq(1, 13), [Seq || #{seq := Seq} <- Seqs]).

concurrent_first_writes() ->
    {S, RunId} = run(),
    Results = parallel(4, fun(W) -> record(S, (event(run_started, RunId))#{turn => W}) end),
    ?assertEqual([ok, ok, ok, ok], Results),
    ?assertMatch({ok, #{rows := 4}}, gakudan_audit_kura:verify(S, RunId)).

rewrite_without_key() ->
    {S, RunId} = chained_run(),
    {ok, Forger} = gakudan_audit_kura:init(#{repo => ?REPO, key => {?MODULE, forged_key}}),
    #{command := delete} = query(~"DELETE FROM gakudan_audit WHERE run_id = $1", [RunId]),
    [ok = record(Forger, T, RunId) || T <- [run_started, guardrail_allow, run_stopped]],
    ?assertMatch({ok, _}, gakudan_audit_kura:verify(Forger, RunId)),
    ?assertMatch({tampered, [_, _, _]}, gakudan_audit_kura:verify(S, RunId)).

no_atom_leak() ->
    {S, RunId} = chained_run(),
    #{command := update} = query(
        ~"UPDATE gakudan_audit SET data = $1 WHERE run_id = $2 AND seq = 2",
        [poison(2_000), RunId]
    ),
    Before = erlang:system_info(atom_count),
    {tampered, [Id]} = gakudan_audit_kura:verify(S, RunId),
    ?assertEqual({error, {tampered, [Id]}}, gakudan_audit_kura:list(S, RunId)),
    ?assertEqual(Before, erlang:system_info(atom_count)).

legacy_rows() ->
    {S, RunId} = run(),
    Legacy = legacy_id(1, ~"a"),
    insert_legacy(RunId, Legacy),
    Allow = #{legacy => allow},
    ?assertEqual({tampered, [Legacy]}, gakudan_audit_kura:verify(S, RunId)),
    ?assertEqual({unverifiable, [Legacy]}, gakudan_audit_kura:verify(S, RunId, Allow)),
    ok = record(S, guardrail_allow, RunId),
    ok = record(S, run_stopped, RunId),
    ?assertEqual({unverifiable, [Legacy]}, gakudan_audit_kura:verify(S, RunId, Allow)),
    ?assertEqual({error, {tampered, [Legacy]}}, gakudan_audit_kura:list(S, RunId)),
    ?assertMatch({ok, [_, _, _]}, gakudan_audit_kura:list(S, RunId, Allow)),
    ?assertMatch(
        #{rows := [#{prev_hash := ~"legacy-tail"}]},
        query(~"SELECT prev_hash FROM gakudan_audit WHERE run_id = $1 AND seq = 1", [RunId])
    ),
    #{command := update} = query(
        ~"UPDATE gakudan_audit SET turn = 7 WHERE run_id = $1 AND seq = 2", [RunId]
    ),
    ?assertMatch({tampered, [_]}, gakudan_audit_kura:verify(S, RunId, Allow)).

null_seq() ->
    {S, RunId} = chained_run(),
    #{command := update} = query(
        ~"UPDATE gakudan_audit SET seq = NULL WHERE run_id = $1", [RunId]
    ),
    ?assertMatch({tampered, [_, _, _, _]}, gakudan_audit_kura:verify(S, RunId)),
    ?assertMatch({error, {tampered, [_, _, _, _]}}, gakudan_audit_kura:list(S, RunId)).

sealed_legacy() ->
    {S, RunId} = run(),
    Ids = [legacy_id(1, ~"b"), legacy_id(1, ~"a"), legacy_id(2, ~"c")],
    [insert_legacy(RunId, Id) || Id <- Ids],
    {ok, Inventory} = gakudan_audit_kura:inventory(S, RunId),
    #{rows := 3, last_id := Last, digest := Digest} = Inventory,
    ?assertEqual(lists:max(Ids), Last),
    ?assertEqual(64, byte_size(Digest)),
    ?assertEqual({ok, 3}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)),
    ?assertMatch({ok, #{rows := 3}}, gakudan_audit_kura:verify(S, RunId)),
    ok = record(S, run_resumed, RunId),
    {ok, #{rows := 4, head := Head}} = gakudan_audit_kura:verify(S, RunId),
    #{rows := Rows} = query(
        ~"SELECT id, seq, prev_hash, row_hash FROM gakudan_audit WHERE run_id = $1 ORDER BY seq",
        [RunId]
    ),
    ?assertEqual(lists:sort(Ids), [Id || #{id := Id} <- lists:sublist(Rows, 3)]),
    ?assertEqual([1, 2, 3, 4], [Seq || #{seq := Seq} <- Rows]),
    [#{prev_hash := Genesis} | _] = Rows,
    ?assertEqual(~"genesis", Genesis),
    ?assertMatch(#{row_hash := Head}, lists:last(Rows)),
    ?assertEqual({error, already_keyed}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)).

seal_refuses_keyed() ->
    {S, RunId} = run(),
    Legacy = legacy_id(1, ~"a"),
    Inventory = #{rows => 1, last_id => Legacy, digest => ~"d"},
    ?assertEqual({error, not_found}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)),
    insert_legacy(RunId, Legacy),
    ok = record(S, run_resumed, RunId),
    ?assertEqual({error, already_keyed}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)).

seal_previously_keyed() ->
    {S, RunId} = chained_run(),
    #{rows := Rows} = query(
        ~"SELECT id FROM gakudan_audit WHERE run_id = $1 ORDER BY seq", [RunId]
    ),
    [First | _] = Ids = [Id || #{id := Id} <- Rows],
    #{command := update} = query(
        ~"UPDATE gakudan_audit SET seq = NULL WHERE run_id = $1", [RunId]
    ),
    {ok, Inventory} = gakudan_audit_kura:inventory(S, RunId),
    {error, {previously_keyed, Keyed}} = gakudan_audit_kura:seal_legacy(S, RunId, Inventory),
    ?assert(lists:member(Keyed, Ids)),
    #{command := update} = query(~"UPDATE gakudan_audit SET turn = 9 WHERE id = $1", [First]),
    {error, {previously_keyed, Other}} = gakudan_audit_kura:seal_legacy(S, RunId, Inventory),
    ?assertNotEqual(First, Other),
    ?assertMatch(
        {unverifiable, [_, _, _, _]}, gakudan_audit_kura:verify(S, RunId, #{legacy => allow})
    ).

seal_inventory() ->
    {S, RunId} = run(),
    [A, B] = Ids = [legacy_id(1, ~"a"), legacy_id(2, ~"b")],
    [insert_legacy(RunId, Id) || Id <- Ids],
    {ok, #{digest := D} = Inventory} = gakudan_audit_kura:inventory(S, RunId),
    ?assertEqual(#{rows => 2, last_id => B, digest => D}, Inventory),
    Found = {error, {inventory_mismatch, Inventory}},
    Seal = fun(Inv) -> gakudan_audit_kura:seal_legacy(S, RunId, Inv) end,
    ?assertEqual(Found, Seal(Inventory#{rows := 3})),
    ?assertEqual(Found, Seal(Inventory#{last_id := A})),
    ?assertEqual(Found, Seal(Inventory#{rows := 1})),
    ?assertEqual(Found, Seal(Inventory#{digest := binary:copy(~"0", 64)})),
    ?assertEqual(Found, Seal(Inventory#{digest := ~""})),
    ?assertMatch({tampered, [_, _]}, gakudan_audit_kura:verify(S, RunId)),
    [
        ?assertEqual({error, {bad_inventory, Bad}}, Seal(Bad))
     || Bad <- [
            #{rows => 2},
            #{rows => 2, last_id => B},
            Inventory#{rows := 0},
            Inventory#{last_id := "x"},
            Inventory#{digest := "x"}
        ]
    ],
    ?assertEqual({ok, 2}, Seal(Inventory)).

seal_rewrite() ->
    {S, RunId} = run(),
    Types = [run_started, guardrail_block, run_stopped],
    Ids = [legacy_id(T, ~"x") || T <- [1, 2, 3]],
    [insert_legacy(RunId, Id, fixed_event(T, RunId)) || {Id, T} <- lists:zip(Ids, Types)],
    {ok, Inventory} = gakudan_audit_kura:inventory(S, RunId),
    ?assertEqual({ok, 3}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)),
    Block = lists:nth(2, Ids),
    #{rows := [#{data := Data}]} = query(~"SELECT data FROM gakudan_audit WHERE id = $1", [Block]),
    Allow = binary:replace(Data, ~"guardrail_block", ~"guardrail_allow"),
    ?assertEqual(byte_size(Data), byte_size(Allow)),
    #{command := update} = query(
        ~"UPDATE gakudan_audit SET seq = NULL, row_hash = NULL WHERE run_id = $1", [RunId]
    ),
    #{command := update} = query(~"UPDATE gakudan_audit SET data = $1 WHERE id = $2", [Allow, Block]),
    {error, {inventory_mismatch, #{} = Found}} = gakudan_audit_kura:seal_legacy(
        S, RunId, Inventory
    ),
    ?assertEqual(maps:remove(digest, Inventory), maps:remove(digest, Found)),
    ?assertNotEqual(maps:get(digest, Inventory), maps:get(digest, Found)),
    ?assertMatch({tampered, [_, _, _]}, gakudan_audit_kura:verify(S, RunId)),
    ?assertMatch(
        #{rows := [#{seq := null}]}, query(~"SELECT seq FROM gakudan_audit WHERE id = $1", [Block])
    ).

inventory_errors() ->
    {S, RunId} = run(),
    ?assertEqual({error, not_found}, gakudan_audit_kura:inventory(#{repo => ?REPO}, RunId)),
    Id = legacy_id(1, ~"big"),
    insert_legacy(RunId, Id, binary:copy(~"x", 2 * 1048576)),
    ?assertEqual({error, {unsealable, Id}}, gakudan_audit_kura:inventory(S, RunId)),
    ?assertEqual(
        {error, {unsealable, Id}},
        gakudan_audit_kura:seal_legacy(S, RunId, #{rows => 1, last_id => Id, digest => ~"d"})
    ).

write_during_seal() ->
    {S, RunId} = run(),
    N = 400,
    #{command := insert} = query(
        ~"""
        INSERT INTO gakudan_audit (id, run_id, type, data, event_hash, prev_hash, row_hash,
        inserted_at)
        SELECT $1 || lpad(g::text, 6, '0'), $2, 'run_started', $3, 'h', 'genesis',
        'legacy-tail', now() FROM generate_series(1, $4) AS g
        """,
        [<<RunId/binary, "-">>, RunId, term_to_binary(event(run_started, RunId)), N]
    ),
    {ok, Inventory} = gakudan_audit_kura:inventory(S, RunId),
    Self = self(),
    _ = spawn_link(fun() ->
        Self ! {sealed, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)}
    end),
    wait_for_lock(200),
    ?assertEqual(ok, record(S, run_resumed, RunId)),
    receive
        {sealed, Sealed} -> ?assertEqual({ok, N}, Sealed)
    after 30_000 -> error(seal_stuck)
    end,
    ?assertMatch({ok, #{rows := 401}}, gakudan_audit_kura:verify(S, RunId)).

empty_run() ->
    {S, RunId} = run(),
    ?assertEqual({error, not_found}, gakudan_audit_kura:verify(S, RunId)),
    ?assertEqual({ok, []}, gakudan_audit_kura:list(S, RunId)).

oversized_row() ->
    {S, RunId} = chained_run(),
    #{command := update} = query(
        ~"UPDATE gakudan_audit SET data = $1 WHERE run_id = $2 AND seq = 2",
        [binary:copy(~"x", 2 * 1048576), RunId]
    ),
    {tampered, [Id]} = gakudan_audit_kura:verify(S, RunId),
    ?assertMatch(
        #{rows := [#{seq := 2}]}, query(~"SELECT seq FROM gakudan_audit WHERE id = $1", [Id])
    ),
    ?assertEqual({error, {tampered, [Id]}}, gakudan_audit_kura:list(S, RunId)).

unexpected_column_value() ->
    {S, RunId} = chained_run(),
    #{command := update} = query(
        ~"UPDATE gakudan_audit SET inserted_at = 'infinity' WHERE run_id = $1 AND seq = 2",
        [RunId]
    ),
    ?assertMatch({tampered, [_]}, gakudan_audit_kura:verify(S, RunId)),
    ?assertMatch({error, {tampered, [_]}}, gakudan_audit_kura:list(S, RunId)).

read_failed() ->
    {S, RunId} = run(),
    Broken = S#{repo => gakudan_no_such_repo},
    ?assertEqual({error, {read_failed, error}}, gakudan_audit_kura:verify(Broken, RunId)),
    ?assertEqual({error, {read_failed, error}}, gakudan_audit_kura:list(Broken, RunId)).

tampered_head() ->
    {S, RunId} = chained_run(),
    #{command := update} = query(
        ~"UPDATE gakudan_audit SET type = 'guardrail_allow' WHERE run_id = $1 AND seq = 4",
        [RunId]
    ),
    Events = capture([gakudan, audit, chain_broken], fun() ->
        ?assertEqual({error, chain_head_tampered}, record(S, run_resumed, RunId))
    end),
    ?assertEqual([{#{}, #{run_id => RunId, reason => chain_head_tampered}}], Events),
    #{command := update} = query(
        ~"UPDATE gakudan_audit SET row_hash = NULL WHERE run_id = $1 AND seq = 4", [RunId]
    ),
    ?assertEqual({error, chain_head_tampered}, record(S, run_resumed, RunId)).

appended_telemetry() ->
    {S, RunId} = run(),
    Events = capture([gakudan, audit, appended], fun() ->
        [ok = record(S, T, RunId) || T <- chain_types()]
    end),
    ?assertEqual([1, 2, 3, 4], [Seq || {#{seq := Seq}, _} <- Events]),
    ?assertEqual([RunId], lists:usort([R || {_, #{run_id := R}} <- Events])),
    {ok, #{head := Head}} = gakudan_audit_kura:verify(S, RunId),
    ?assertMatch({_, #{row_hash := Head}}, lists:last(Events)).

long_chain() ->
    {S, RunId} = run(),
    Turns = lists:seq(1, 70),
    [ok = record(S, (event(guardrail_allow, RunId))#{turn => T}) || T <- Turns],
    ?assertMatch({ok, #{rows := 70}}, gakudan_audit_kura:verify(S, RunId)),
    {ok, Events} = gakudan_audit_kura:list(S, RunId, #{max_rows => 70}),
    ?assertEqual(Turns, [maps:get(turn, E) || E <- Events]),
    ?assertEqual(
        {error, {too_many_rows, 69}}, gakudan_audit_kura:verify(S, RunId, #{max_rows => 69})
    ),
    ?assertEqual(
        {error, {too_many_rows, 10}}, gakudan_audit_kura:list(S, RunId, #{max_rows => 10})
    ),
    #{command := update} = query(
        ~"UPDATE gakudan_audit SET turn = 0 WHERE run_id = $1 AND seq = 66", [RunId]
    ),
    ?assertMatch({tampered, [_]}, gakudan_audit_kura:verify(S, RunId)),
    ?assertMatch({error, {tampered, [_]}}, gakudan_audit_kura:list(S, RunId)).

run() ->
    {ok, S} = gakudan_audit_kura:init(#{repo => ?REPO, key => {?MODULE, key}}),
    {S, <<"run-", (binary:encode_hex(crypto:strong_rand_bytes(8), lowercase))/binary>>}.

chained_run() ->
    {S, RunId} = run(),
    [ok = record(S, T, RunId) || T <- chain_types()],
    {S, RunId}.

chain_types() ->
    [run_started, guardrail_allow, guardrail_block, run_stopped].

record(S, Type, RunId) ->
    record(S, event(Type, RunId)).

record(S, Event) ->
    gakudan_audit_kura:record(S, Event).

event(Type, RunId) ->
    #{
        type => Type,
        run_id => RunId,
        timestamp => erlang:system_time(millisecond),
        actor => #{id => ~"actor-1", tenant => ~"tenant-1"},
        agent_id => agent_a,
        turn => 1
    }.

query(SQL, Params) ->
    kura_db:query(?REPO, SQL, Params).

legacy_id(Ms, Tag) ->
    Rand = binary:encode_hex(crypto:strong_rand_bytes(4), lowercase),
    iolist_to_binary(io_lib:format("aud-~13..0b-~s-~s", [Ms, Rand, Tag])).

insert_legacy(RunId, Id) ->
    insert_legacy(RunId, Id, term_to_binary(event(run_started, RunId))).

insert_legacy(RunId, Id, Data) ->
    #{command := insert} = query(
        ~"""
        INSERT INTO gakudan_audit (id, run_id, type, data, event_hash, prev_hash, row_hash,
        inserted_at) VALUES ($1, $2, 'run_started', $3, 'h', 'genesis', 'legacy-tail', now())
        """,
        [Id, RunId, Data]
    ),
    ok.

fixed_event(Type, RunId) ->
    term_to_binary((event(Type, RunId))#{timestamp => 1}, [deterministic]).

parallel(N, Fun) ->
    Self = self(),
    Pids = [spawn_link(fun() -> Self ! {done, self(), Fun(W)} end) || W <- lists:seq(1, N)],
    [
        receive
            {done, P, R} -> R
        after 30_000 -> error({stuck, P})
        end
     || P <- Pids
    ].

capture(Event, Fun) ->
    Ref = make_ref(),
    Self = self(),
    ok = telemetry:attach(
        Ref,
        Event,
        fun(_E, Measurements, Meta, _) -> Self ! {Ref, Measurements, Meta} end,
        undefined
    ),
    try
        _ = Fun(),
        drain(Ref, [])
    after
        telemetry:detach(Ref)
    end.

drain(Ref, Acc) ->
    receive
        {Ref, Measurements, Meta} -> drain(Ref, [{Measurements, Meta} | Acc])
    after 0 -> lists:reverse(Acc)
    end.

wait_for_lock(0) ->
    error(sealer_never_locked);
wait_for_lock(N) ->
    receive
        {sealed, _} = Done -> self() ! Done
    after 0 ->
        case query(~"SELECT count(*) AS n FROM pg_locks WHERE mode = 'RowExclusiveLock'", []) of
            #{rows := [#{n := 0}]} ->
                timer:sleep(2),
                wait_for_lock(N - 1);
            #{rows := [_]} ->
                ok
        end
    end.

poison(N) ->
    Atoms = [
        begin
            Name = iolist_to_binary(
                io_lib:format("gakudan_eunit_poison_~b_~b", [I, rand:uniform(1 bsl 40)])
            ),
            <<118, (byte_size(Name)):16, Name/binary>>
        end
     || I <- lists:seq(1, N)
    ],
    iolist_to_binary([<<131, 108, N:32>>, Atoms, <<106>>]).
