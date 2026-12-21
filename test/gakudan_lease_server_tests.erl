-module(gakudan_lease_server_tests).
-include_lib("eunit/include/eunit.hrl").

-export([event/4, log/2]).

renew_not_blocked_by_claim_test_() ->
    {spawn, ?_test(renew_not_blocked())}.

claim_resumes_test_() ->
    {spawn, {timeout, 30, ?_test(claim_resumes())}}.

claim_refusals_test_() ->
    {spawn, {timeout, 30, ?_test(claim_refusals())}}.

bad_config_test_() ->
    {spawn, ?_test(bad_config())}.

frozen_config_test_() ->
    {spawn, ?_test(frozen_config())}.

handover_after_reclaim_test_() ->
    {spawn, {timeout, 30, ?_test(handover_after_reclaim())}}.

format_status_test() ->
    Snap = snapshot(~"lease-x", idle),
    State = #{waiting => #{make_ref() => {Snap, undefined}}, ready => [{self(), Snap}]},
    Redacted = #{waiting => [~"lease-x"], ready => [~"lease-x"]},
    Status = gakudan_lease_server:format_status(#{
        message => {handover, self(), Snap},
        state => State,
        log => [
            {in, {handover, self(), Snap}},
            {noreply, State},
            {out, {error, unknown_call}, self(), State},
            {in, renew}
        ]
    }),
    ?assertEqual(
        #{
            message => {handover, self(), ~"lease-x"},
            state => Redacted,
            log => [
                {in, {handover, self(), ~"lease-x"}},
                {noreply, Redacted},
                {out, {error, unknown_call}, self(), Redacted},
                {in, renew}
            ]
        },
        Status
    ).

handover_before_reap_test_() ->
    {spawn, {timeout, 30, ?_test(handover_before_reap())}}.

handover_timeout_test_() ->
    {spawn, {timeout, 30, ?_test(handover_timeout())}}.

handover_dropped_test_() ->
    {spawn, {timeout, 30, ?_test(handover_dropped())}}.

lease_taken_test_() ->
    {spawn, {timeout, 30, ?_test(lease_taken())}}.

renew_not_blocked() ->
    clean(),
    process_flag(trap_exit, true),
    application:set_env(gakudan, lease, #{
        enabled => true, renew_interval_ms => 20, claim_interval_ms => 20, owner_id => ~"node-t"
    }),
    application:set_env(
        gakudan, default_checkpointer, {lease_stub_checkpointer, #{report => self()}}
    ),
    {ok, Registry} = gakudan_registry:start_link(),
    Run = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    ok = gakudan_registry:register(~"run-t", Run, Run, Run, Run),
    ok = gakudan_lease:freeze(),
    {ok, Server} = gakudan_lease_server:start_link(),
    try
        Claimer =
            receive
                {claiming, Pid} -> Pid
            after 2000 -> error(no_claim)
            end,
        flush_renews(),
        [
            receive
                renewed -> ok
            after 1000 -> error(renew_blocked)
            end
         || _ <- [1, 2, 3]
        ],
        ?assert(is_process_alive(Claimer)),
        Claimer ! release,
        receive
            {claiming, Next} -> ?assertNotEqual(Claimer, Next)
        after 2000 -> error(no_next_claim)
        end
    after
        reap(Server),
        Run ! stop,
        reap(Registry),
        clean()
    end.

bad_config() ->
    clean(),
    process_flag(trap_exit, true),
    Refused = fun(Lease) ->
        application:set_env(gakudan, lease, Lease),
        gakudan_lease:freeze()
    end,
    try
        ?assertEqual(
            {error, {bad_lease_config, renew_interval_not_below_ttl}},
            Refused(#{enabled => true, ttl_ms => 1000, renew_interval_ms => 1000})
        ),
        ?assertEqual(
            {error, {bad_lease_config, claim_batch, 0}},
            Refused(#{enabled => true, claim_batch => 0})
        ),
        ?assertEqual(
            {error, {bad_lease_config, ttl_ms, ~"30000"}},
            Refused(#{enabled => true, ttl_ms => ~"30000"})
        ),
        ?assertEqual({error, {bad_lease_config, lease, on}}, Refused(on)),
        ?assertEqual(
            {error, {bad_lease_config, stop_wait_not_below_ttl}},
            Refused(#{
                enabled => true, ttl_ms => 1000, renew_interval_ms => 100, stop_wait_ms => 1000
            })
        ),
        ?assertEqual(
            {error, {bad_lease_config, renew_interval_ms, 1 bsl 32}},
            Refused(#{enabled => true, renew_interval_ms => 1 bsl 32})
        ),
        ?assertEqual(ok, Refused(#{enabled => false, ttl_ms => ~"30000"})),
        application:set_env(gakudan, lease, #{enabled => true, claim_batch => 0}),
        ?assertMatch({error, _}, application:ensure_all_started(gakudan)),
        ?assertEqual(undefined, whereis(gakudan_sup))
    after
        clean()
    end.

%% A bad value set while the server runs must not crash it or the runs.
frozen_config() ->
    clean(),
    process_flag(trap_exit, true),
    application:set_env(gakudan, lease, #{
        enabled => true, ttl_ms => 5000, renew_interval_ms => 20, owner_id => ~"node-t"
    }),
    application:set_env(
        gakudan, default_checkpointer, {lease_stub_checkpointer, #{report => self()}}
    ),
    {ok, Registry} = gakudan_registry:start_link(),
    Run = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    ok = gakudan_registry:register(~"run-t", Run, Run, Run, Run),
    ok = gakudan_lease:freeze(),
    {ok, Server} = gakudan_lease_server:start_link(),
    try
        application:set_env(gakudan, lease, #{
            enabled => false, ttl_ms => ~"5000", renew_interval_ms => 0
        }),
        flush_renews(),
        [
            receive
                renewed -> ok
            after 1000 -> error(renew_stopped)
            end
         || _ <- [1, 2, 3]
        ],
        ?assert(is_process_alive(Server)),
        ?assert(gakudan_lease:enabled()),
        ?assertEqual(5000, gakudan_lease:ttl_ms()),
        ?assertEqual(20, gakudan_lease:renew_interval_ms()),
        ?assertEqual(2500, gakudan_lease:stop_wait_ms()),
        application:set_env(gakudan, lease, on),
        reap(Server),
        {ok, Restarted} = gakudan_lease_server:start_link(),
        ?assert(gakudan_lease:enabled()),
        reap(Restarted)
    after
        reap(Server),
        Run ! stop,
        reap(Registry),
        clean()
    end.

%% The run was resumed again while its stale copy was stopping. The handover
%% must leave that copy alone rather than start a second one next to it.
handover_after_reclaim() ->
    Stuck = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    Current = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    Events = claim(
        [(snapshot(~"lease-stuck", idle))#{prior_owner => ~"node-o"}],
        fun() -> ok = gakudan_registry:register(~"lease-stuck", Stuck, Stuck, Stuck, Stuck) end,
        fun() ->
            ?assertMatch(#{waiting := [~"lease-stuck"]}, status()),
            ok = gakudan_registry:register(~"lease-stuck", Current, Current, Current, Current),
            Stuck ! stop,
            await_idle(50),
            ?assertMatch({ok, #{run_sup := Current}}, gakudan_registry:lookup(~"lease-stuck"))
        end
    ),
    ?assert(is_process_alive(Current)),
    Current ! stop,
    ?assertEqual([], [E || {succeeded, _, _, _} = E <- Events]),
    ?assertEqual([], [E || {failed, _, _, _} = E <- Events]).

%% The lease server can see the stale copy exit before the registry does,
%% and find the dead copy still registered. That is not a newer copy.
handover_before_reap() ->
    Stuck = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    Events = claim(
        [(snapshot(~"lease-stuck", idle))#{prior_owner => ~"node-o"}],
        fun() -> ok = gakudan_registry:register(~"lease-stuck", Stuck, Stuck, Stuck, Stuck) end,
        fun() ->
            ok = sys:suspend(gakudan_registry),
            Stuck ! stop,
            %% The resume registers the run, so the worker got past the dead
            %% copy's entry while the registry still held it.
            await_register(~"lease-stuck", 100),
            ok = sys:resume(gakudan_registry)
        end
    ),
    ?assertMatch(
        [{succeeded, _, _, #{run_id := ~"lease-stuck"}}],
        [E || {succeeded, _, _, _} = E <- Events]
    ).

%% A copy that outlives the handover's wait is left alone, and the claimed
%% snapshot is not resumed next to it.
handover_timeout() ->
    Stuck = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    Events = claim(
        [(snapshot(~"lease-stuck", idle))#{prior_owner => ~"node-o"}],
        fun() ->
            application:set_env(gakudan, lease, #{
                enabled => true,
                ttl_ms => 300,
                renew_interval_ms => 100,
                claim_interval_ms => 60_000,
                stop_wait_ms => 50,
                owner_id => ~"node-t"
            }),
            ok = gakudan_lease:freeze(),
            ok = gakudan_registry:register(~"lease-stuck", Stuck, Stuck, Stuck, Stuck)
        end,
        fun() ->
            receive
                {failed, _, _, #{run_id := ~"lease-stuck"}} = E -> self() ! E
            after 2000 -> error(no_timeout)
            end,
            ?assertMatch(#{waiting := [], ready := []}, status()),
            ?assert(is_process_alive(Stuck))
        end
    ),
    Stuck ! stop,
    ?assertMatch([#{reason := stale_run_alive}], [M || {failed, _, _, M} <- Events]),
    ?assertEqual([], [E || {succeeded, _, _, _} = E <- Events]).

%% A queued handover that cannot be resumed is dropped, and its run id logged:
%% once when the checkpointer cannot start, once when the server stops.
handover_dropped() ->
    Stuck = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    Waiting = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    Events = claim(
        [
            (snapshot(~"lease-stuck", idle))#{prior_owner => ~"node-o"},
            (snapshot(~"lease-waiting", idle))#{prior_owner => ~"node-o"}
        ],
        fun() ->
            ok = gakudan_registry:register(~"lease-stuck", Stuck, Stuck, Stuck, Stuck),
            ok = gakudan_registry:register(~"lease-waiting", Waiting, Waiting, Waiting, Waiting)
        end,
        fun() ->
            %% A checkpointer whose init raises.
            application:set_env(gakudan, default_checkpointer, {lease_stub_checkpointer, #{}}),
            Stuck ! stop,
            receive
                {log, #{msg := {report, #{event := gakudan_lease_handover_dropped}}}} = E ->
                    self() ! E
            after 2000 -> error(not_dropped)
            end,
            ok = gen_server:stop(gakudan_lease_server)
        end
    ),
    Waiting ! stop,
    Dropped = [
        Ids
     || {log, #{msg := {report, #{event := gakudan_lease_handover_dropped, run_ids := Ids}}}} <-
            Events
    ],
    ?assertEqual([[~"lease-stuck"], [~"lease-waiting"]], Dropped),
    ?assertEqual([], [E || {succeeded, _, _, _} = E <- Events]).

%% The lease was taken while the batch was worked through: do not resume.
lease_taken() ->
    Snapshots = [snapshot(~"lease-taken", idle)],
    Events = claim(
        Snapshots,
        fun() ->
            application:set_env(
                gakudan,
                default_checkpointer,
                {lease_stub_checkpointer, #{
                    report => self(), claim => {return, Snapshots}, renew => none
                }}
            )
        end,
        fun() -> ok end
    ),
    ?assertEqual([], [E || {succeeded, _, _, _} = E <- Events]),
    ?assertMatch(
        [#{run_id := ~"lease-taken", reason := lease_taken}],
        [M || {failed, _, _, M} <- Events]
    ).

claim_resumes() ->
    Events = claim([snapshot(~"lease-ok", idle)]),
    [{succeeded, _, #{system_time := T}, Meta}] = [E || {succeeded, _, _, _} = E <- Events],
    ?assert(is_integer(T)),
    ?assertEqual(#{run_id => ~"lease-ok", turn => 3, last_step => 2}, Meta),
    ?assertMatch([{claimed, _, #{count := 1}, #{owner_id := ~"node-t"}}], [
        E
     || {claimed, _, _, _} = E <- Events
    ]).

claim_refusals() ->
    Stale = spawn_link(fun() ->
        receive
            gakudan_lease_lost -> ok
        end
    end),
    Stuck = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    Ended = spawn_link(fun() ->
        receive
            gakudan_lease_lost -> ok
        end
    end),
    Mine = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    Snapshots = [
        snapshot(~"lease-done", completed),
        (snapshot(~"lease-stale", idle))#{prior_owner => ~"node-o"},
        (snapshot(~"lease-stuck", idle))#{prior_owner => ~"node-o"},
        (snapshot(~"lease-ended", idle))#{prior_owner => ~"node-o", stored_status => completed},
        (snapshot(~"lease-mine", idle))#{prior_owner => ~"node-t"},
        maps:remove(config, snapshot(~"lease-bad", idle)),
        snapshot(~"lease-good", idle)
    ],
    Events = claim(
        Snapshots,
        fun() ->
            ok = gakudan_registry:register(~"lease-stale", Stale, Stale, Stale, Stale),
            ok = gakudan_registry:register(~"lease-stuck", Stuck, Stuck, Stuck, Stuck),
            ok = gakudan_registry:register(~"lease-ended", Ended, Ended, Ended, Ended),
            ok = gakudan_registry:register(~"lease-mine", Mine, Mine, Mine, Mine)
        end,
        fun() ->
            %% The stuck copy outlived the claim's wait; once it stops, the
            %% handover resumes it from the claimed snapshot.
            ?assertMatch(#{waiting := [~"lease-stuck"], ready := []}, status()),
            Stuck ! stop,
            receive
                {succeeded, _, _, #{run_id := ~"lease-stuck"}} = E -> self() ! E
            after 5000 -> error(no_handover)
            end
        end
    ),
    ?assertNot(is_process_alive(Stale)),
    ?assert(is_process_alive(Mine)),
    Mine ! stop,
    Failed = [Meta || {failed, _, #{system_time := T}, Meta} <- Events, is_integer(T)],
    ?assertEqual(
        [
            #{run_id => ~"lease-done", reason => snapshot_terminal},
            #{run_id => ~"lease-ended", reason => stale_run_finished}
        ],
        Failed
    ),
    ?assertEqual(
        [~"lease-stale", ~"lease-good", ~"lease-stuck"],
        [Id || {succeeded, _, _, #{run_id := Id}} <- Events]
    ),
    ?assertMatch([{claimed, _, #{count := 2}, _}], [E || {claimed, _, _, _} = E <- Events]),
    Logs = [M || {log, #{msg := {report, M}}} <- Events],
    ?assert(
        lists:any(
            fun
                (
                    #{
                        event := gakudan_lease_resume_failed,
                        run_id := ~"lease-bad",
                        reason := {error, _}
                    }
                ) ->
                    true;
                (_) ->
                    false
            end,
            Logs
        )
    ).

claim(Snapshots) ->
    claim(Snapshots, fun() -> ok end, fun() -> ok end).

%% `Then` runs once the claim has finished, before the app is stopped.
claim(Snapshots, Setup, Then) ->
    clean(),
    process_flag(trap_exit, true),
    {ok, _} = application:ensure_all_started(gakudan),
    application:set_env(gakudan, lease, #{
        enabled => true,
        ttl_ms => 120_000,
        renew_interval_ms => 60_000,
        claim_interval_ms => 60_000,
        stop_wait_ms => 1000,
        owner_id => ~"node-t"
    }),
    application:set_env(
        gakudan,
        default_checkpointer,
        {lease_stub_checkpointer, #{report => self(), claim => {return, Snapshots}}}
    ),
    ok = gakudan_lease:freeze(),
    Id = {?MODULE, self()},
    Self = self(),
    ok = telemetry:attach_many(
        Id,
        [[gakudan, resume, succeeded], [gakudan, resume, failed], [gakudan, lease, claimed]],
        fun ?MODULE:event/4,
        Self
    ),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{report => Self}}),
    Setup(),
    {ok, Server} = gakudan_lease_server:start_link(),
    try
        Claimer =
            receive
                {claiming, Pid} -> Pid
            after 2000 -> error(no_claim)
            end,
        Ref = monitor(process, Claimer),
        receive
            {'DOWN', Ref, process, Claimer, _} -> ok
        after 10_000 -> error(claim_hung)
        end,
        Then(),
        drain([])
    after
        reap(Server),
        clean()
    end.

%% The server state as a crash report shows it.
status() ->
    {status, _, _, [_, _, _, _, Misc]} = sys:get_status(gakudan_lease_server),
    [State] = [S || {data, Data} <- Misc, {"State", S} <- Data],
    State.

await_idle(0) ->
    error(handover_pending);
await_idle(N) ->
    case sys:get_state(gakudan_lease_server) of
        #{waiting := Waiting, ready := [], claimer := undefined} when map_size(Waiting) =:= 0 ->
            ok;
        _ ->
            timer:sleep(20),
            await_idle(N - 1)
    end.

await_register(_RunId, 0) ->
    error(no_register);
await_register(RunId, N) ->
    {messages, Queued} = process_info(whereis(gakudan_registry), messages),
    case [M || {'$gen_call', _, {register, Id, _, _, _, _}} = M <- Queued, Id =:= RunId] of
        [_ | _] ->
            ok;
        [] ->
            timer:sleep(20),
            await_register(RunId, N - 1)
    end.

snapshot(RunId, Status) ->
    #{
        run_id => RunId,
        status => Status,
        config => #{
            run_id => RunId,
            agents => [agent_a_mod],
            router => {gakudan_router_round_robin, #{}},
            llm => {gakudan_llm_stub, #{}}
        },
        last_step => 2,
        blackboard => [],
        kv => #{},
        router_state => undefined,
        statem_state => idle,
        turn => 3,
        updated_at => erlang:system_time(millisecond)
    }.

event([gakudan, _, Kind], Measurements, Meta, Pid) ->
    Pid ! {Kind, self(), Measurements, Meta}.

log(Event, #{config := #{report := Pid}}) ->
    Pid ! {log, Event}.

drain(Acc) ->
    receive
        {Kind, _, _, _} = E when Kind =:= succeeded; Kind =:= failed; Kind =:= claimed ->
            drain([E | Acc]);
        {log, _} = E ->
            drain([E | Acc])
    after 200 -> lists:reverse(Acc)
    end.

%% A test that was cut short (a mutant that hangs) must not leave the next
%% one a registered name, a handler or a running app.
clean() ->
    _ = logger:remove_handler(?MODULE),
    [telemetry:detach(Id) || #{id := {?MODULE, _} = Id} <- telemetry:list_handlers([gakudan])],
    _ = application:stop(gakudan),
    [reap(whereis(Name)) || Name <- [gakudan_lease_server, gakudan_registry]],
    application:unset_env(gakudan, lease),
    application:unset_env(gakudan, default_checkpointer),
    persistent_term:erase({gakudan_lease, settings}).

reap(undefined) ->
    ok;
reap(Pid) ->
    unlink(Pid),
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end.

flush_renews() ->
    receive
        renewed -> flush_renews()
    after 0 -> ok
    end.
