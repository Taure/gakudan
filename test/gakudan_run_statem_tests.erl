-module(gakudan_run_statem_tests).

-include_lib("eunit/include/eunit.hrl").

binomial(0) ->
    leaf;
binomial(N) ->
    T = binomial(N - 1),
    {T, T}.

binomial_failure_is_fast_test() ->
    Reason = binomial(20),
    {Micros, Text} = timer:tc(fun() -> gakudan_run_statem:failure_text(~"turn failed", Reason) end),
    ?assert(Micros < 50_000),
    ?assert(byte_size(Text) =< 4096),
    ?assertMatch(<<"turn failed: {{{", _/binary>>, Text).

short_failure_is_whole_test() ->
    ?assertEqual(
        ~"turn failed: {error,boom}",
        gakudan_run_statem:failure_text(~"turn failed", {error, boom})
    ).

long_binary_is_cut_test() ->
    Text = gakudan_run_statem:failure_text(~"turn failed", binary:copy(~"x", 10_000)),
    ?assertEqual(4096, byte_size(Text)).

failed_turn_is_noted_on_the_blackboard_test_() ->
    {setup, fun() -> application:ensure_all_started(gakudan) end, fun(_) -> ok end, fun() ->
        {ok, _Sup, RunId} = gakudan:start_run(#{
            agents => [agent_a_mod],
            router => {gakudan_router_round_robin, #{}},
            llm => {scripted_llm_mod, #{result => {error, boom}}},
            max_turns => 1
        }),
        ok = gakudan:send(RunId, ~"go"),
        {ok, _} = gakudan:await(RunId, 5000),
        {ok, BB} = gakudan_run:blackboard(RunId),
        System = [C || #{role := system, content := C} <- gakudan_blackboard:entries(BB)],
        ok = gakudan:stop(RunId),
        ?assertMatch([<<"turn failed: ", _/binary>>], System)
    end}.

audit_lifecycle_test_() ->
    {setup, fun() -> application:ensure_all_started(gakudan) end, fun(_) -> ok end, fun() ->
        Sink = gakudan_audit_ets:new(),
        ok = gakudan_audit_ets:reset(Sink),
        {ok, _Sup, RunId} = gakudan:start_run(#{
            agents => [agent_a_mod],
            router => {gakudan_router_round_robin, #{}},
            llm => {scripted_llm_mod, #{result => {error, boom}}},
            max_turns => 1,
            audit => {gakudan_audit_ets, Sink}
        }),
        ok = gakudan:stop(RunId),
        ?assertEqual([run_started, run_stopped], audit_types(Sink, RunId, 50))
    end}.

message_while_running_is_logged_test_() ->
    {setup, fun() -> application:ensure_all_started(gakudan) end, fun(_) -> ok end, fun() ->
        {ok, Script} = gakudan_llm_stub_script:start_link([block]),
        {ok, _Sup, RunId} = gakudan:start_run(#{
            agents => [agent_a_mod],
            router => {gakudan_router_round_robin, #{}},
            llm => {gakudan_llm_stub, #{script_owner => Script}},
            max_turns => 1
        }),
        ok = gakudan:send(RunId, ~"go"),
        ok = wait_status(RunId, running, 100),
        ok = gakudan:send(RunId, ~"more"),
        {ok, running} = gakudan:status(RunId),
        {ok, BB} = gakudan_run:blackboard(RunId),
        User = [C || #{role := user, content := C} <- gakudan_blackboard:entries(BB)],
        ok = gakudan:stop(RunId),
        gen_server:stop(Script),
        ?assertEqual([~"go", ~"more"], User)
    end}.

interrupt_await_resume_test_() ->
    {setup, fun() -> application:ensure_all_started(gakudan) end, fun(_) -> ok end, fun() ->
        {ok, Script} = gakudan_llm_stub_script:start_link([{text, ~"one"}, {text, ~"two"}]),
        {ok, _Sup, RunId} = gakudan:start_run(#{
            agents => [agent_a_mod],
            router => {gakudan_router_round_robin, #{}},
            llm => {gakudan_llm_stub, #{script_owner => Script}},
            max_turns => 2
        }),
        ok = gakudan:interrupt(RunId, ~"hold"),
        {ok, Held} = gakudan:await(RunId, 1000),
        ok = gakudan:resume(RunId, ~"carry on"),
        {ok, Done} = gakudan:await(RunId, 5000),
        ok = gakudan:stop(RunId),
        gen_server:stop(Script),
        ?assertEqual([{system, ~"interrupted: hold"}], roles(Held)),
        ?assertMatch(
            [{system, ~"interrupted: hold"}, {user, ~"carry on"}, {{agent, agent_a}, _} | _],
            roles(Done)
        )
    end}.

roles(Entries) ->
    [{Role, Content} || #{role := Role, content := Content} <- Entries].

wait_status(_RunId, _Target, 0) ->
    error(status_timeout);
wait_status(RunId, Target, N) ->
    case gakudan:status(RunId) of
        {ok, Target} ->
            ok;
        _ ->
            timer:sleep(20),
            wait_status(RunId, Target, N - 1)
    end.

audit_types(Sink, RunId, N) ->
    Types = [maps:get(type, E) || E <- gakudan_audit_ets:events(Sink, RunId)],
    case lists:member(run_stopped, Types) orelse N =:= 0 of
        true ->
            Types;
        false ->
            timer:sleep(20),
            audit_types(Sink, RunId, N - 1)
    end.
