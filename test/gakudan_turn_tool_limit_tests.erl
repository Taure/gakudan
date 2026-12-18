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

default_calls_cap_test() ->
    {Count, _} = turn(agent_with_counter_mod, [{multi, uses(20)}]),
    ?assertEqual(16, Count).

agent_calls_cap_test() ->
    {Count, _} = turn(agent_with_tool_cap_mod, [{multi, uses(5)}]),
    ?assertEqual(3, Count).

bad_calls_cap_test() ->
    {module, _} = code:ensure_loaded(agent_with_bad_cap_mod),
    ?assertError(
        {bad_max_tool_calls, agent_with_bad_cap_mod, 0},
        gakudan_agent:max_tool_calls(agent_with_bad_cap_mod)
    ).

refused_calls_test() ->
    ok = counter_tool_mod:reset(),
    Ctx = #{
        run_id => ~"r", agent_id => a, turn => 1, checkpointer => undefined, max_tool_calls => 2
    },
    Blocks = gakudan_turn:run_tools(Ctx, 0, [gakudan_tool:resolve_one(counter_tool_mod)], uses(3)),
    ?assertEqual(2, counter_tool_mod:count()),
    ?assertEqual([~"u1", ~"u2", ~"u3"], [Id || #{tool_use_id := Id} <- Blocks]),
    ?assertMatch(
        [
            #{content := ~"ok"},
            #{content := ~"ok"},
            #{is_error := true, content := ~"not run: more than 2 tool calls in one response"}
        ],
        Blocks
    ).

at_calls_cap_test() ->
    ok = counter_tool_mod:reset(),
    Ctx = #{
        run_id => ~"r", agent_id => a, turn => 1, checkpointer => undefined, max_tool_calls => 2
    },
    Blocks = gakudan_turn:run_tools(Ctx, 0, [gakudan_tool:resolve_one(counter_tool_mod)], uses(2)),
    ?assertEqual(2, counter_tool_mod:count()),
    ?assertEqual([], [B || #{is_error := true} = B <- Blocks]).

uses(N) ->
    [
        #{
            type => tool_use,
            id => iolist_to_binary([~"u", integer_to_binary(I)]),
            name => ~"counter_tool",
            input => #{}
        }
     || I <- lists:seq(1, N)
    ].

turn(Agent, Calls) when is_integer(Calls) ->
    turn(Agent, lists:duplicate(Calls, {tool_use, ~"counter_tool", #{}}));
turn(Agent, Script0) ->
    ok = counter_tool_mod:reset(),
    {ok, Script} = gakudan_llm_stub_script:start_link(
        Script0 ++ [{text, ~"done"}]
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
