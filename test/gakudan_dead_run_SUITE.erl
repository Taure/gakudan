-module(gakudan_dead_run_SUITE).

-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    await_on_rejected_credentials/1,
    await_on_stop/1,
    calls_to_dead_run/1,
    crash_in_call_raises/1,
    await_on_failed_snapshot/1,
    run_dies_mid_call/1,
    stop_saves_snapshot/1
]).

all() ->
    [
        await_on_rejected_credentials,
        await_on_stop,
        calls_to_dead_run,
        crash_in_call_raises,
        await_on_failed_snapshot,
        run_dies_mid_call,
        stop_saves_snapshot
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(gakudan),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(gakudan).

await_on_rejected_credentials(_Config) ->
    {ok, _Sup, RunId} = gakudan:start_run(#{
        agents => [agent_a_mod],
        router => {gakudan_router_round_robin, #{}},
        llm => {rejected_credential_llm_mod, #{}},
        max_turns => 4
    }),
    ok = gakudan:send(RunId, ~"go"),
    ?assertEqual({error, {stopped, no_credentials}}, gakudan:await(RunId, 5_000)).

await_on_stop(_Config) ->
    {ok, Script} = gakudan_llm_stub_script:start_link([block]),
    {ok, _Sup, RunId} = gakudan:start_run(#{
        agents => [agent_a_mod],
        router => {gakudan_router_round_robin, #{}},
        llm => {gakudan_llm_stub, #{script_owner => Script}},
        max_turns => 1
    }),
    ok = gakudan:send(RunId, ~"go"),
    ok = wait_for(RunId, running, 40),
    Self = self(),
    Awaiter = spawn_link(fun() -> Self ! {awaited, gakudan:await(RunId, 5_000)} end),
    ok = blocked(Awaiter, 40),
    ok = gakudan:stop(RunId),
    receive
        {awaited, Result} -> ?assertMatch({error, {stopped, _}}, Result)
    after 2_000 -> ct:fail(awaiter_never_answered)
    end.

%% Hold the registry so it cannot see the run's supervisor go down: the
%% lookup then hands back the dead run's pids, as it can for a moment in
%% production.
calls_to_dead_run(_Config) ->
    {ok, Sup, RunId} = gakudan:start_run(#{
        agents => [agent_a_mod],
        router => {gakudan_router_round_robin, #{}},
        llm => {gakudan_llm_stub, #{}},
        max_turns => 1
    }),
    {ok, #{run_statem := Statem}} = gakudan_registry:lookup(RunId),
    ok = sys:suspend(gakudan_registry),
    try
        Ref = monitor(process, Statem),
        exit(Sup, kill),
        receive
            {'DOWN', Ref, process, Statem, _} -> ok
        after 1_000 -> ct:fail(statem_survived)
        end,
        ?assertEqual({error, not_found}, gakudan:status(RunId)),
        ?assertEqual({error, not_found}, gakudan:await(RunId, 1_000)),
        ?assertEqual({error, not_found}, gakudan:cancel(RunId)),
        ?assertEqual({error, not_found}, gakudan:subscribe_stream(RunId))
    after
        sys:resume(gakudan_registry)
    end.

%% A run that crashes inside a call is restarted, not gone: the caller sees
%% the crash, not `not_found`.
crash_in_call_raises(_Config) ->
    Sink = (gakudan_audit_ets:new())#{on_error => fail_closed, fail_types => [run_interrupted]},
    {ok, Script} = gakudan_llm_stub_script:start_link([{text, ~"hello"}]),
    {ok, _Sup, RunId} = gakudan:start_run(#{
        agents => [agent_a_mod],
        router => {gakudan_router_round_robin, #{}},
        llm => {gakudan_llm_stub, #{script_owner => Script}},
        max_turns => 1,
        audit => {gakudan_audit_ets, Sink}
    }),
    ?assertExit(
        {{{audit_write_failed, gakudan_audit_ets, run_interrupted, _}, _}, {gen_statem, call, _}},
        gakudan:interrupt(RunId, why)
    ),
    gen_server:stop(Script).

%% Killing the blackboard makes the teardown snapshot fail; the awaiter must
%% still get an answer.
await_on_failed_snapshot(_Config) ->
    {ok, Script} = gakudan_llm_stub_script:start_link([block]),
    {ok, _Sup, RunId} = gakudan:start_run(#{
        agents => [agent_a_mod],
        router => {gakudan_router_round_robin, #{}},
        llm => {gakudan_llm_stub, #{script_owner => Script}},
        checkpointer => {gakudan_checkpointer_ets, gakudan_checkpointer_ets:new()},
        max_turns => 1
    }),
    ok = gakudan:send(RunId, ~"go"),
    ok = wait_for(RunId, running, 40),
    {ok, #{blackboard := BB}} = gakudan_registry:lookup(RunId),
    Self = self(),
    Awaiter = spawn_link(fun() -> Self ! {awaited, gakudan:await(RunId, 5_000)} end),
    ok = blocked(Awaiter, 40),
    exit(BB, kill),
    receive
        {awaited, Result} -> ?assertMatch({error, {stopped, _}}, Result)
    after 2_000 -> ct:fail(awaiter_never_answered)
    end,
    _ = gakudan:stop(RunId),
    gen_server:stop(Script).

%% A process of the run that dies while a call waits on it, with any reason
%% a supervisor or a clean stop gives, reads as a run that is gone.
run_dies_mid_call(_Config) ->
    lists:foreach(
        fun(Reason) ->
            ?assertEqual({Reason, {error, not_found}}, {Reason, dies_mid_call(Reason)})
        end,
        [normal, shutdown, {shutdown, gone}, killed]
    ).

dies_mid_call(Reason) ->
    {ok, _Sup, RunId} = gakudan:start_run(#{
        agents => [agent_a_mod],
        router => {gakudan_router_round_robin, #{}},
        llm => {gakudan_llm_stub, #{}},
        max_turns => 1
    }),
    {ok, #{stream := Stream}} = gakudan_registry:lookup(RunId),
    ok = sys:suspend(Stream),
    Self = self(),
    Caller = spawn_link(fun() -> Self ! {called, gakudan:subscribe_stream(RunId)} end),
    ok = blocked(Caller, 40),
    case Reason of
        killed -> exit(Stream, kill);
        _ -> ok = sys:terminate(Stream, Reason)
    end,
    receive
        {called, Result} ->
            _ = gakudan:stop(RunId),
            Result
    after 2_000 -> ct:fail({caller_never_answered, Reason})
    end.

stop_saves_snapshot(_Config) ->
    Backend = gakudan_checkpointer_ets:new(),
    {ok, Sup, RunId} = gakudan:start_run(#{
        agents => [agent_a_mod],
        router => {gakudan_router_round_robin, #{}},
        llm => {gakudan_llm_stub, #{}},
        checkpointer => {gakudan_checkpointer_ets, Backend},
        max_turns => 1
    }),
    ok = gakudan:send(RunId, ~"go"),
    {ok, _} = gakudan:await(RunId, 5_000),
    Ref = monitor(process, Sup),
    ok = gakudan:stop(RunId),
    receive
        {'DOWN', Ref, process, Sup, _} -> ok
    after 2_000 -> ct:fail(run_survived)
    end,
    ?assertMatch(
        {ok, #{status := completed}}, gakudan_checkpointer_ets:load_snapshot(Backend, RunId)
    ).

blocked(_Pid, 0) ->
    {error, not_blocked};
blocked(Pid, Tries) ->
    case process_info(Pid, current_function) of
        {current_function, {gen, do_call, 4}} ->
            ok;
        _ ->
            timer:sleep(10),
            blocked(Pid, Tries - 1)
    end.

wait_for(_RunId, _State, 0) ->
    {error, not_reached};
wait_for(RunId, State, Tries) ->
    case gakudan:status(RunId) of
        {ok, State} ->
            ok;
        _ ->
            timer:sleep(50),
            wait_for(RunId, State, Tries - 1)
    end.
