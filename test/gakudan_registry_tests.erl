-module(gakudan_registry_tests).
-include_lib("eunit/include/eunit.hrl").

late_reap_test_() ->
    {spawn, ?_test(late_reap())}.

late_reap() ->
    {ok, Registry} = gakudan_registry:start_link(),
    OldSup = idle(),
    OldStatem = spawn(fun() ->
        receive
            {unregister, From} ->
                gakudan_registry:unregister(~"run-r"),
                From ! unregistered
        end
    end),
    ok = gakudan_registry:register(~"run-r", OldSup, OldStatem, OldSup, OldSup),
    NewSup = idle(),
    ok = gakudan_registry:register(~"run-r", NewSup, NewSup, NewSup, NewSup),
    try
        OldStatem ! {unregister, self()},
        receive
            unregistered -> ok
        end,
        kill(OldSup),
        ?assertMatch({ok, #{run_sup := NewSup}}, gakudan_registry:lookup(~"run-r")),
        kill(NewSup),
        ?assertEqual({error, not_found}, gakudan_registry:lookup(~"run-r"))
    after
        unlink(Registry),
        exit(Registry, kill)
    end.

%% Wait until the registry has handled its own DOWN for the pid.
kill(Pid) ->
    exit(Pid, kill),
    reaped(Pid, 50).

reaped(_Pid, 0) ->
    error(not_reaped);
reaped(Pid, N) ->
    case maps:is_key(Pid, sys:get_state(gakudan_registry)) of
        false ->
            ok;
        true ->
            timer:sleep(10),
            reaped(Pid, N - 1)
    end.

idle() ->
    spawn(fun() ->
        receive
            stop -> ok
        end
    end).
