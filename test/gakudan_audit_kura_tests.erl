-module(gakudan_audit_kura_tests).
-include_lib("eunit/include/eunit.hrl").

-export([key/0, short_key/0, crash_key/0]).

-define(VAR, "GAKUDAN_AUDIT_KURA_TESTS_KEY").

key() -> binary:copy(~"k", 32).
short_key() -> ~"short".
crash_key() -> error(vault_down).

record_contains_a_driver_raise_test() ->
    %% kura_driver_minato raises out of transaction/2 on a rolled-back COMMIT.
    %% That used to escape record/2's `ok | {error, _}` spec and crash the run
    %% statem instead of reaching the audit on_error policy. Any repo-layer
    %% raise must come back as a value; an unconfigured repo raises here.
    Result = gakudan_audit_kura:record(state(), event()),
    ?assertMatch({error, {transaction_failed, error, _}}, Result).

init_requires_key_test() ->
    ?assertEqual(
        {error, {bad_config, missing_key}},
        gakudan_audit_kura:init(#{repo => some_repo})
    ).

init_refuses_literal_key_test() ->
    ?assertEqual(
        {error, {bad_config, {bad_key, literal}}},
        gakudan_audit_kura:init(#{repo => some_repo, key => key()})
    ).

init_refuses_short_key_test() ->
    ?assertEqual(
        {error, {bad_config, {bad_key, too_short}}},
        gakudan_audit_kura:init(#{repo => some_repo, key => {?MODULE, short_key}})
    ).

init_contains_key_callback_crash_test() ->
    ?assertEqual(
        {error, {bad_config, {bad_key, {unavailable, error}}}},
        gakudan_audit_kura:init(#{repo => some_repo, key => {?MODULE, crash_key}})
    ).

init_env_key_test() ->
    os:unsetenv(?VAR),
    ?assertEqual(
        {error, {bad_config, {bad_key, unset}}},
        gakudan_audit_kura:init(#{repo => some_repo, key => {env, ?VAR}})
    ),
    os:putenv(?VAR, binary_to_list(key())),
    try
        ?assertMatch(
            {ok, #{key := {env, ?VAR}}},
            gakudan_audit_kura:init(#{repo => some_repo, key => {env, ?VAR}})
        )
    after
        os:unsetenv(?VAR)
    end.

state_holds_no_key_material_test() ->
    {ok, S} = gakudan_audit_kura:init(#{repo => some_repo, key => {?MODULE, key}}),
    ?assertEqual(nomatch, binary:match(term_to_binary(S), key())).

intact_chain_passes_test() ->
    Rows = chain([event(), event(#{type => run_stopped})]),
    ?assertEqual([], gakudan_audit_kura:tampered_rows(key(), Rows)).

same_timestamp_chain_passes_test() ->
    Rows = chain([event(#{type => T}) || T <- [run_started, guardrail_allow, guardrail_block]]),
    Shuffled = [R || {_, R} <- lists:sort([{rand:uniform(), R} || R <- Rows])],
    ?assertEqual([], gakudan_audit_kura:tampered_rows(key(), chain_order(Shuffled))).

edited_row_is_flagged_test() ->
    [R1, R2] = chain([event(), event(#{type => run_stopped})]),
    Tampered = R2#{data => data(event(#{type => run_interrupted}))},
    ?assertEqual([id(R2)], gakudan_audit_kura:tampered_rows(key(), [R1, Tampered])).

lifted_column_edit_is_flagged_test() ->
    [R1, R2] = chain([event(), event(#{type => run_stopped})]),
    ?assertEqual(
        [id(R2)],
        gakudan_audit_kura:tampered_rows(key(), [R1, R2#{actor_id => ~"someone-else"}])
    ).

deleted_row_is_flagged_test() ->
    [R1, _R2, R3] = chain([event(), event(#{type => run_resumed}), event(#{type => run_stopped})]),
    ?assertEqual([id(R3)], gakudan_audit_kura:tampered_rows(key(), [R1, R3])).

swapped_rows_are_flagged_test() ->
    [R1, R2, R3] = chain([event(), event(#{type => run_resumed}), event(#{type => run_stopped})]),
    Swapped = [R1, R3#{seq => 2}, R2#{seq => 3}],
    ?assertNotEqual([], gakudan_audit_kura:tampered_rows(key(), Swapped)).

rewrite_without_key_is_flagged_test() ->
    %% The attacker rewrites a block into an allow and recomputes every hash
    %% forward, but has to guess the key.
    Forged = [event(), event(#{type => guardrail_allow}), event(#{type => run_stopped})],
    Rewritten = chain(Forged, binary:copy(~"x", 32)),
    ?assertEqual(
        [id(R) || R <- Rewritten],
        gakudan_audit_kura:tampered_rows(key(), Rewritten)
    ).

legacy_rows_precede_keyed_rows_test() ->
    Legacy = #{id => ~"aud-0000000000001-aa", row_hash => ~"legacy-tail", data => ~"x"},
    [K1, K2] = chain([event(), event(#{type => run_stopped})], key(), ~"legacy-tail"),
    Ordered = chain_order([K2, Legacy, K1]),
    ?assertEqual([Legacy, K1, K2], Ordered),
    ?assertEqual([], gakudan_audit_kura:tampered_rows(key(), Ordered)).

verify_never_decodes_test() ->
    Before = erlang:system_info(atom_count),
    Poison = poison(5000),
    [R1, R2] = chain([event(), event(#{type => run_stopped})]),
    Bad = gakudan_audit_kura:tampered_rows(key(), [R1, R2#{data => Poison}]),
    ?assertEqual([id(R2)], Bad),
    ?assertEqual(Before, erlang:system_info(atom_count)).

decode_refuses_unknown_atoms_test() ->
    Before = erlang:system_info(atom_count),
    ?assertEqual(
        {error, {undecodable, ~"r"}},
        gakudan_audit_kura:decode(#{id => ~"r", data => poison(5000)})
    ),
    ?assertEqual(Before, erlang:system_info(atom_count)).

decode_refuses_compressed_test() ->
    Data = term_to_binary(event(#{detail => #{pad => binary:copy(~"a", 4096)}}), [compressed]),
    ?assertMatch(<<131, 80, _/binary>>, Data),
    ?assertMatch({error, {undecodable, _}}, gakudan_audit_kura:decode(#{id => ~"r", data => Data})).

decode_refuses_oversized_test() ->
    Data = term_to_binary(#{pad => binary:copy(~"a", 1048577)}),
    ?assertMatch({error, {undecodable, _}}, gakudan_audit_kura:decode(#{id => ~"r", data => Data})).

decode_refuses_non_map_test() ->
    Data = term_to_binary([not_a_map]),
    ?assertMatch({error, {undecodable, _}}, gakudan_audit_kura:decode(#{id => ~"r", data => Data})).

decode_round_trips_test() ->
    ?assertEqual({ok, event()}, gakudan_audit_kura:decode(#{id => ~"r", data => data(event())})).

state() ->
    #{repo => no_such_repo_module, key => {?MODULE, key}}.

event() ->
    event(#{}).

event(Overrides) ->
    Base = #{
        type => run_started,
        run_id => ~"run-1",
        timestamp => 1,
        detail => #{mode => fresh}
    },
    maps:merge(Base, Overrides).

data(Event) ->
    term_to_binary(Event, [deterministic]).

%% ETF for a list of atoms this node has never seen, without creating them:
%% ATOM_UTF8_EXT (118) entries built by hand.
poison(N) ->
    Atoms = [
        begin
            Name = iolist_to_binary(
                io_lib:format("gakudan_poison_~b_~b", [I, rand:uniform(1 bsl 40)])
            ),
            <<118, (byte_size(Name)):16, Name/binary>>
        end
     || I <- lists:seq(1, N)
    ],
    iolist_to_binary([<<131, 108, N:32>>, Atoms, <<106>>]).

chain_order(Rows) ->
    gakudan_audit_kura:chain_order(Rows).

%% Build a valid chain of rows from a list of events, as the sink would.
chain(Events) ->
    chain(Events, key()).

chain(Events, Key) ->
    chain(Events, Key, gakudan_audit_kura:genesis()).

chain(Events, Key, Prev) ->
    chain(Events, Key, Prev, 1, []).

chain([], _Key, _Prev, _N, Acc) ->
    lists:reverse(Acc);
chain([Event | Rest], Key, Prev, N, Acc) ->
    Data = data(Event),
    Row0 = #{
        id => iolist_to_binary(io_lib:format("aud-~3..0b", [N])),
        run_id => maps:get(run_id, Event),
        seq => N,
        type => atom_to_binary(maps:get(type, Event)),
        data => Data,
        event_hash => gakudan_audit_kura:content_hash(Data),
        prev_hash => Prev,
        inserted_at => {{2026, 12, 8}, {12, 0, 0}}
    },
    Row = Row0#{row_hash => gakudan_audit_kura:row_mac(Key, Row0)},
    chain(Rest, Key, maps:get(row_hash, Row), N + 1, [Row | Acc]).

id(#{id := Id}) -> Id.
