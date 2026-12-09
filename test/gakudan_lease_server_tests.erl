-module(gakudan_lease_server_tests).
-include_lib("eunit/include/eunit.hrl").

renew_not_blocked_by_claim_test_() ->
    {spawn, ?_test(renew_not_blocked())}.

renew_not_blocked() ->
    process_flag(trap_exit, true),
    application:set_env(gakudan, lease, #{
        enabled => true, renew_interval_ms => 20, claim_interval_ms => 20, owner_id => ~"node-t"
    }),
    application:set_env(
        gakudan, default_checkpointer, {slow_claim_checkpointer, #{report => self()}}
    ),
    {ok, Registry} = gakudan_registry:start_link(),
    Run = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    ok = gakudan_registry:register(~"run-t", Run, Run, Run, Run),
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
        unlink(Server),
        exit(Server, shutdown),
        Run ! stop,
        unlink(Registry),
        exit(Registry, shutdown),
        application:unset_env(gakudan, lease),
        application:unset_env(gakudan, default_checkpointer)
    end.

flush_renews() ->
    receive
        renewed -> flush_renews()
    after 0 -> ok
    end.
