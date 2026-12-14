-module(gakudan_turn_tool_limit_tests).

-include_lib("eunit/include/eunit.hrl").

default_cap_test() ->
    {Count, Notes} = turn(agent_with_counter_mod, 30),
    ?assertEqual(10, Count),
    ?assertEqual([~"turn stopped at its tool iteration limit (10)"], Notes).

agent_cap_test() ->
    {Count, Notes} = turn(agent_with_tool_cap_mod, 30),
    ?assertEqual(25, Count),
    ?assertEqual([~"turn stopped at its tool iteration limit (25)"], Notes).

under_cap_test() ->
    {Count, Notes} = turn(agent_with_tool_cap_mod, 12),
    ?assertEqual(12, Count),
    ?assertEqual([], Notes).

bad_cap_test() ->
    {module, _} = code:ensure_loaded(agent_with_bad_cap_mod),
    ?assertError(
        {bad_max_tool_iterations, agent_with_bad_cap_mod, 0},
        gakudan_agent:max_tool_iterations(agent_with_bad_cap_mod)
    ).

turn(Agent, Calls) ->
    ok = counter_tool_mod:reset(),
    {ok, Script} = gakudan_llm_stub_script:start_link(
        lists:duplicate(Calls, {tool_use, ~"counter_tool", #{}}) ++ [{text, ~"done"}]
    ),
    RunId = iolist_to_binary([
        ~"run-tool-limit-", integer_to_binary(erlang:unique_integer([positive]))
    ]),
    {ok, BB} = gakudan_blackboard:start_link(RunId),
    ok = gakudan_turn:run(
        RunId,
        counter_agent,
        Agent,
        1,
        undefined,
        gakudan_llm_stub,
        #{script_owner => Script},
        BB,
        undefined,
        []
    ),
    Notes = [T || #{role := system, content := T} <- gakudan_blackboard:entries(BB)],
    gen_server:stop(Script),
    {counter_tool_mod:count(), Notes}.
