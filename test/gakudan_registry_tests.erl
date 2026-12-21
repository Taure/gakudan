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

%% The registry gets its own DOWN. Our sync call usually lands after it; the
%% assertions that follow depend on that.
kill(Pid) ->
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end,
    _ = gakudan_registry:stash_count(),
    ok.

idle() ->
    spawn(fun() ->
        receive
            stop -> ok
        end
    end).
