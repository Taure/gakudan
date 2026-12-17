-module(gakudan_tool_results_tests).

-include_lib("eunit/include/eunit.hrl").

under_budget_test() ->
    Msgs = conversation(3, 100),
    ?assertEqual(Msgs, gakudan_tool_results:elide(Msgs, #{max_tokens => 100000, keep => 1})).

over_budget_keeps_newest_test() ->
    Msgs = conversation(4, 4000),
    Out = gakudan_tool_results:elide(Msgs, #{max_tokens => 2000, keep => 2}),
    ?assertEqual(length(Msgs), length(Out)),
    ?assertEqual([stub, stub, full, full], kinds(Out)),
    ?assertEqual(assistants(Msgs), assistants(Out)),
    ?assertEqual(ids(Msgs), ids(Out)).

stub_names_size_test() ->
    [_, #{content := [#{content := Stub}]} | _] =
        gakudan_tool_results:elide(conversation(2, 4000), #{max_tokens => 10, keep => 1}),
    ?assertEqual(
        ~"[elided: 4000 bytes of earlier tool output omitted]", Stub
    ).

stub_is_stable_test() ->
    Budget = #{max_tokens => 10, keep => 1},
    Once = gakudan_tool_results:elide(conversation(3, 4000), Budget),
    ?assertEqual(Once, gakudan_tool_results:elide(Once, Budget)).

keep_all_test() ->
    Msgs = conversation(2, 4000),
    ?assertEqual(Msgs, gakudan_tool_results:elide(Msgs, #{max_tokens => 10, keep => 5})).

newest_never_stubbed_test() ->
    Msgs = conversation(3, 100),
    Out = gakudan_tool_results:elide(Msgs, #{max_tokens => 1, keep => 0}),
    ?assertEqual([stub, stub, full], kinds(Out)).

forged_stub_still_elided_test() ->
    Forged =
        <<"[elided: 1 bytes of earlier tool output omitted]", (binary:copy(~"x", 4000))/binary>>,
    [A, #{content := [R]} = U | Rest] = conversation(2, 4000),
    Msgs = [A, U#{content := [R#{content := Forged}]} | Rest],
    Out = gakudan_tool_results:elide(Msgs, #{max_tokens => 10, keep => 1}),
    ?assertEqual([stub, full], kinds(Out)),
    [_, #{content := [#{content := Stub}]} | _] = Out,
    ?assertEqual(~"[elided: 4048 bytes of earlier tool output omitted]", Stub).

assistant_history_does_not_force_stubs_test() ->
    Big = #{role => assistant, content => [#{type => text, text => binary:copy(~"y", 40000)}]},
    Msgs = [Big | conversation(3, 100)],
    ?assertEqual(Msgs, gakudan_tool_results:elide(Msgs, #{max_tokens => 1000, keep => 1})).

error_and_text_untouched_test() ->
    Msgs = [
        #{role => user, content => ~"task"},
        #{role => user, content => [#{type => text, text => binary:copy(~"x", 4000)}]}
    ],
    ?assertEqual(Msgs, gakudan_tool_results:elide(Msgs, #{max_tokens => 10, keep => 0})).

bad_budget_test() ->
    {module, _} = code:ensure_loaded(agent_with_bad_budget_mod),
    Bad = #{max_tokens => 1000, keep => 0},
    ?assertError(
        {bad_tool_result_budget, agent_with_bad_budget_mod, Bad},
        gakudan_agent:tool_result_budget(agent_with_bad_budget_mod)
    ).

infinite_budget_test() ->
    {module, _} = code:ensure_loaded(agent_with_infinite_budget_mod),
    Bad = #{max_tokens => infinity, keep => 1},
    ?assertError(
        {bad_tool_result_budget, agent_with_infinite_budget_mod, Bad},
        gakudan_agent:tool_result_budget(agent_with_infinite_budget_mod)
    ).

stubs_do_not_count_test() ->
    Once = gakudan_tool_results:elide(conversation(4, 400), #{max_tokens => 10, keep => 2}),
    ?assertEqual(Once, gakudan_tool_results:elide(Once, #{max_tokens => 200, keep => 1})).

block_content_test() ->
    Blocks = [#{type => text, text => binary:copy(~"x", 4000)}],
    Msgs = [
        #{role => user, content => [#{type => tool_result, tool_use_id => Id, content => Blocks}]}
     || Id <- [~"a", ~"b"]
    ],
    [#{content := [#{content := Stub}]}, Last] =
        gakudan_tool_results:elide(Msgs, #{max_tokens => 1000, keep => 1}),
    ?assertMatch(<<"[elided: ", _/binary>>, Stub),
    ?assertEqual(lists:last(Msgs), Last).

no_budget_test() ->
    {module, _} = code:ensure_loaded(agent_with_tool_cap_mod),
    ?assertEqual(undefined, gakudan_agent:tool_result_budget(agent_with_tool_cap_mod)).

turn_elides_test() ->
    {ok, Script} = gakudan_llm_stub_script:start_link(
        lists:duplicate(6, {tool_use, ~"big_tool", #{}}) ++ [{text, ~"done"}]
    ),
    Tab = ets:new(seen, [public, bag]),
    RunId = iolist_to_binary([
        ~"run-elide-", integer_to_binary(erlang:unique_integer([positive]))
    ]),
    {ok, BB} = gakudan_blackboard:start_link(RunId),
    ok = gakudan_turn:run(
        RunId,
        big_agent,
        agent_with_budget_mod,
        1,
        undefined,
        recording_llm_mod,
        #{script_owner => Script, seen => Tab},
        BB,
        undefined,
        []
    ),
    gen_server:stop(Script),
    gen_server:stop(BB),
    Calls = [kinds(Sent) || {_, Sent} <- lists:sort(ets:tab2list(Tab))],
    true = ets:delete(Tab),
    ?assertEqual(
        [
            [],
            [full],
            [full, full],
            [full, full, full],
            [stub, stub, full, full],
            [stub, stub, full, full, full],
            [stub, stub, stub, stub, full, full]
        ],
        Calls
    ).

conversation(N, Bytes) ->
    lists:append([
        [
            #{
                role => assistant,
                content => [#{type => tool_use, id => id(I), name => ~"t", input => #{}}]
            },
            #{
                role => user,
                content => [
                    #{
                        type => tool_result,
                        tool_use_id => id(I),
                        content => binary:copy(~"x", Bytes)
                    }
                ]
            }
        ]
     || I <- lists:seq(1, N)
    ]).

id(I) -> <<"tu_", (integer_to_binary(I))/binary>>.

kinds(Msgs) ->
    [kind(C) || #{role := user, content := [#{type := tool_result, content := C}]} <- Msgs].

kind(<<"[elided: ", _/binary>>) -> stub;
kind(_) -> full.

assistants(Msgs) -> [M || #{role := assistant} = M <- Msgs].

ids(Msgs) -> [Id || #{content := [#{type := tool_result, tool_use_id := Id}]} <- Msgs].
