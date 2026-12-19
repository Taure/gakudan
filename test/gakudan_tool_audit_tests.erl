-module(gakudan_tool_audit_tests).
-include_lib("eunit/include/eunit.hrl").

-export([capture/2]).

-define(RUN, ~"run-tool-audit").

recorded_test() ->
    Ctx = ctx(#{}),
    [#{content := ~"ok"}] = run(Ctx, counter_tool_mod, [use(~"t1", ~"counter_tool")]),
    [Started, Finished] = events(),
    ?assertMatch(
        #{type := tool_started, agent_id := counter_agent, turn := 1, actor := #{id := ~"u_1"}},
        Started
    ),
    ?assertEqual(
        #{tool => ~"counter_tool", tool_use_id => ~"t1", iteration => 0}, maps:get(detail, Started)
    ),
    ?assertMatch(
        #{
            type := tool_finished,
            detail := #{tool_use_id := ~"t1", outcome := ok, duration_ms := Ms}
        } when
            is_integer(Ms) andalso Ms >= 0,
        Finished
    ).

error_test() ->
    [#{is_error := true}] = run(ctx(#{}), echo_tool_mod, [use(~"t1", ~"echo_tool")]),
    ?assertMatch(
        [#{type := tool_started}, #{type := tool_finished, detail := #{outcome := error}}], events()
    ).

fail_closed_test() ->
    Ctx = ctx(#{on_error => fail_closed, fail_types => [tool_started]}),
    ?assertError(
        {audit_write_failed, gakudan_audit_ets, tool_started, induced_failure},
        run(Ctx, counter_tool_mod, [use(~"t1", ~"counter_tool")])
    ),
    ?assertEqual(0, counter_tool_mod:count()),
    ?assertEqual([], events()).

best_effort_test() ->
    Ctx = ctx(#{on_error => fail_closed, fail_types => [tool_finished]}),
    [Block] = run(Ctx, counter_tool_mod, [use(~"t1", ~"counter_tool")]),
    ?assertNot(maps:is_key(is_error, Block)),
    ?assertEqual(1, counter_tool_mod:count()),
    ?assertMatch([#{type := tool_started}], events()).

parallel_test() ->
    Uses = [use(Id, ~"counter_tool") || Id <- [~"a", ~"b"]],
    [_, _] = run(ctx(#{}), counter_tool_mod, Uses),
    ?assertEqual(2, counter_tool_mod:count()),
    Pairs = lists:sort([{maps:get(tool_use_id, D), T} || #{type := T, detail := D} <- events()]),
    ?assertEqual(
        [{~"a", tool_finished}, {~"a", tool_started}, {~"b", tool_finished}, {~"b", tool_started}],
        Pairs
    ).

replay_test() ->
    Backend = gakudan_checkpointer_ets:new(),
    ok = gakudan_checkpointer_ets:reset(Backend),
    {ok, Checkpointer} = gakudan_checkpointer:init(gakudan_checkpointer_ets, Backend),
    Ctx = (ctx(#{}))#{checkpointer => Checkpointer},
    Use = use(~"t1", ~"counter_tool"),
    [_] = run(Ctx, counter_tool_mod, [Use]),
    [_] = run(Ctx, counter_tool_mod, [Use]),
    ?assertEqual(1, counter_tool_mod:count()),
    ?assertEqual([tool_started, tool_finished, tool_replayed], [maps:get(type, E) || E <- events()]),
    [{_, #{inserted_at := At}}] = ets:tab2list(maps:get(tools, Backend)),
    ?assert(is_integer(At)).

reused_id_runs_again_test() ->
    Backend = gakudan_checkpointer_ets:new(),
    ok = gakudan_checkpointer_ets:reset(Backend),
    {ok, Checkpointer} = gakudan_checkpointer:init(gakudan_checkpointer_ets, Backend),
    Ctx = (ctx(#{}))#{checkpointer => Checkpointer},
    Use = use(~"t1", ~"counter_tool"),
    [_] = run(Ctx, counter_tool_mod, [Use]),
    [_] = run(Ctx, counter_tool_mod, [Use#{input => #{~"other" => 1}}]),
    ?assertEqual(2, counter_tool_mod:count()),
    ?assertEqual(
        [tool_started, tool_finished, tool_started, tool_finished],
        [maps:get(type, E) || E <- events()]
    ).

step_key_test_() ->
    Key = fun(Id, Name, Input) ->
        gakudan_turn:tool_step_id(~"r", 1, a, 0, Id, Name, Input)
    end,
    Base = Key(~"t1", ~"search", #{~"q" => ~"x"}),
    [
        ?_assertEqual(Base, Key(~"t1", ~"search", #{~"q" => ~"x"})),
        ?_assertNotEqual(Base, Key(~"t1", ~"fetch", #{~"q" => ~"x"})),
        ?_assertNotEqual(Base, Key(~"t1", ~"search", #{~"q" => ~"y"})),
        ?_assertNotEqual(Base, Key(~"t2", ~"search", #{~"q" => ~"x"})),
        ?_assertNotEqual(Key(~"ab", ~"c", #{}), Key(~"a", ~"bc", #{})),
        ?_assertEqual(64, byte_size(Base))
    ].

step_key_golden_test() ->
    Input = #{
        ~"q" => ~"x", ~"flag" => true, ~"none" => null, ~"f" => 1.5, ~"xs" => [1, #{~"k" => ~"v"}]
    },
    ?assertEqual(
        ~"e5cbb6e17fb7e3cbd0491690621beb3287ba538e50f0779c4f5217584ab0e4c1",
        gakudan_turn:tool_step_id(~"r", 1, a, 0, ~"t1", ~"search", Input)
    ).

key_order_ignored_test() ->
    A = maps:from_list([{~"a", 1}, {~"b", #{~"c" => 2, ~"d" => 3}}]),
    B = maps:from_list([{~"b", #{~"d" => 3, ~"c" => 2}}, {~"a", 1}]),
    ?assertEqual(
        gakudan_turn:tool_step_id(~"r", 1, a, 0, ~"t1", ~"s", A),
        gakudan_turn:tool_step_id(~"r", 1, a, 0, ~"t1", ~"s", B)
    ).

replay_json_input_test() ->
    Backend = gakudan_checkpointer_ets:new(),
    ok = gakudan_checkpointer_ets:reset(Backend),
    {ok, Checkpointer} = gakudan_checkpointer:init(gakudan_checkpointer_ets, Backend),
    Ctx = (ctx(#{}))#{checkpointer => Checkpointer},
    Input = #{~"flag" => true, ~"n" => null, ~"f" => 1.5, ~"xs" => [1, #{~"k" => ~"v"}]},
    Use = (use(~"t1", ~"counter_tool"))#{input => Input},
    [_] = run(Ctx, counter_tool_mod, [Use]),
    Decoded = binary_to_term(term_to_binary(Use), [safe]),
    [_] = run(Ctx, counter_tool_mod, [Decoded]),
    ?assertEqual(1, counter_tool_mod:count()).

parallel_fail_closed_test() ->
    Ctx = ctx(#{on_error => fail_closed, fail_types => [tool_started]}),
    Uses = [use(Id, ~"counter_tool") || Id <- [~"a", ~"b"]],
    ?assertError(
        {audit_write_failed, gakudan_audit_ets, tool_started, induced_failure},
        run(Ctx, counter_tool_mod, Uses)
    ),
    ?assertEqual(0, counter_tool_mod:count()).

crash_reason_not_sent_to_model_test() ->
    Uses = [use(Id, ~"crash_tool") || Id <- [~"a", ~"b"]],
    Blocks = run(ctx(#{}), crash_tool_mod, Uses),
    ?assertEqual([~"tool worker crashed", ~"tool worker crashed"], [C || #{content := C} <- Blocks]).

raising_sink_test() ->
    Backend = gakudan_checkpointer_ets:new(),
    ok = gakudan_checkpointer_ets:reset(Backend),
    {ok, Checkpointer} = gakudan_checkpointer:init(gakudan_checkpointer_ets, Backend),
    Ctx = (ctx(#{on_error => fail_closed, raise_types => [tool_finished]}))#{
        checkpointer => Checkpointer
    },
    Use = use(~"t1", ~"counter_tool"),
    [#{content := ~"ok"}] = run(Ctx, counter_tool_mod, [Use]),
    [_] = run(Ctx, counter_tool_mod, [Use]),
    ?assertEqual(1, counter_tool_mod:count()).

best_effort_raising_sink_test() ->
    Handle = gakudan_audit:init(
        {gakudan_audit_ets, (gakudan_audit_ets:new())#{raise_types => [run_stopped]}}
    ),
    Event = gakudan_audit:event(run_stopped, #{run_id => ?RUN}, #{}),
    ok = logger:add_primary_filter(?MODULE, {fun ?MODULE:capture/2, self()}),
    try
        ?assertEqual(ok, gakudan_audit:record_best_effort(Handle, Event))
    after
        logger:remove_primary_filter(?MODULE)
    end,
    receive
        {log, Report} ->
            ?assertMatch(#{event_type := run_stopped, run_id := ?RUN, class := exit}, Report)
    after 1000 -> error(no_log)
    end.

best_effort_without_sink_test() ->
    Event = gakudan_audit:event(run_stopped, #{run_id => ?RUN}, #{}),
    ?assertEqual(ok, gakudan_audit:record_best_effort(undefined, Event)).

guardrail_block_test_() ->
    {setup, fun() -> application:ensure_all_started(gakudan) end, fun(_) -> ok end, fun() ->
        Sink = gakudan_audit_ets:new(),
        ok = gakudan_audit_ets:reset(Sink),
        {ok, Script} = gakudan_llm_stub_script:start_link([{text, ~"leak SECRET data"}]),
        {ok, _Sup, RunId} = gakudan:start_run(#{
            agents => [agent_a_mod],
            router => {gakudan_router_round_robin, #{}},
            llm => {gakudan_llm_stub, #{script_owner => Script}},
            max_turns => 1,
            guardrails => [{test_guardrail_mod, #{block => ~"SECRET"}}],
            audit => {gakudan_audit_ets, Sink}
        }),
        ok = gakudan:send(RunId, ~"go"),
        {ok, _} = gakudan:await(RunId, 5000),
        Blocks = [
            D
         || #{type := guardrail_block, detail := D} <- gakudan_audit_ets:events(Sink, RunId)
        ],
        ok = gakudan:stop(RunId),
        gen_server:stop(Script),
        ?assertEqual(
            [#{guardrail => test_guardrail_mod, stage => output, reason => blocked_content}], Blocks
        )
    end}.

capture(#{msg := {report, #{msg := "audit sink raised on a best-effort event"} = Report}}, Pid) ->
    Pid ! {log, Report},
    stop;
capture(_Event, _Pid) ->
    ignore.

ctx(Opts) ->
    Sink = gakudan_audit_ets:new(),
    ok = gakudan_audit_ets:reset(Sink),
    ok = counter_tool_mod:reset(),
    #{
        run_id => ?RUN,
        agent_id => counter_agent,
        turn => 1,
        actor => #{id => ~"u_1"},
        checkpointer => undefined,
        max_tool_calls => 16,
        audit => gakudan_audit:init({gakudan_audit_ets, maps:merge(Sink, Opts)})
    }.

run(Ctx, Mod, Uses) ->
    gakudan_turn:run_tools(Ctx, 0, [gakudan_tool:resolve_one(Mod)], Uses).

use(Id, Name) ->
    #{type => tool_use, id => Id, name => Name, input => #{}}.

events() ->
    gakudan_audit_ets:events(gakudan_audit_ets:new(), ?RUN).
