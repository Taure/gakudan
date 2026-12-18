-module(gakudan_tool_audit_tests).
-include_lib("eunit/include/eunit.hrl").

replayed_tool_is_recorded_not_rerun_test() ->
    Sink = gakudan_audit_ets:new(),
    ok = gakudan_audit_ets:reset(Sink),
    ok = counter_tool_mod:reset(),
    {ok, Checkpointer} = gakudan_checkpointer:init(
        gakudan_checkpointer_ets, gakudan_checkpointer_ets:new()
    ),
    Ctx = #{
        run_id => ~"run-replay",
        agent_id => counter_agent,
        turn => 1,
        checkpointer => Checkpointer,
        audit => gakudan_audit:init({gakudan_audit_ets, Sink})
    },
    Resolved = [gakudan_tool:resolve_one(counter_tool_mod)],
    Use = #{type => tool_use, id => ~"t1", name => ~"counter_tool", input => #{}},
    [_] = gakudan_turn:run_tools(Ctx, 0, Resolved, [Use]),
    [_] = gakudan_turn:run_tools(Ctx, 0, Resolved, [Use]),
    ?assertEqual(1, counter_tool_mod:count()),
    Types = [maps:get(type, E) || E <- gakudan_audit_ets:events(Sink, ~"run-replay")],
    ?assertEqual([tool_started, tool_finished, tool_replayed], Types).
