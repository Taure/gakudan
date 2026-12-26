-module(gakudan_run).
-moduledoc """
Run-level operations. Looks up the run by id via `gakudan_registry`
and delegates to the run's gen_statem.
""".

-export([send/2, status/1, stop/1, await/2, blackboard/1, interrupt/2, resume/2, cancel/1]).
-export([subscribe_stream/1, unsubscribe_stream/2]).

-spec send(gakudan:run_id(), binary()) -> ok | {error, not_found}.
send(RunId, Message) ->
    with_run(RunId, fun(#{run_statem := Pid}) -> gakudan_run_statem:send(Pid, Message) end).

-spec status(gakudan:run_id()) -> {ok, atom()} | {error, not_found}.
status(RunId) ->
    with_run(RunId, fun(#{run_statem := Pid}) -> gakudan_run_statem:status(Pid) end).

-spec stop(gakudan:run_id()) -> ok | {error, not_found}.
stop(RunId) ->
    with_run(RunId, fun(#{run_sup := Sup}) -> gakudan_runs_sup:stop_run(Sup) end).

-spec await(gakudan:run_id(), timeout()) ->
    {ok, [gakudan_blackboard:entry()]} | {error, timeout | not_found | {stopped, term()}}.
await(RunId, Timeout) ->
    with_run(RunId, fun(#{run_statem := Pid}) -> gakudan_run_statem:await(Pid, Timeout) end).

-spec blackboard(gakudan:run_id()) -> {ok, pid()} | {error, not_found}.
blackboard(RunId) ->
    with_run(RunId, fun(#{blackboard := Pid}) -> {ok, Pid} end).

-spec interrupt(gakudan:run_id(), term()) -> ok | {error, not_found | not_interruptible}.
interrupt(RunId, Reason) ->
    with_run(RunId, fun(#{run_statem := Pid}) -> gakudan_run_statem:interrupt(Pid, Reason) end).

-spec resume(gakudan:run_id(), term()) -> ok | {error, not_found | not_interrupted}.
resume(RunId, Payload) ->
    with_run(RunId, fun(#{run_statem := Pid}) -> gakudan_run_statem:resume(Pid, Payload) end).

-spec cancel(gakudan:run_id()) -> ok | {error, not_found}.
cancel(RunId) ->
    with_run(RunId, fun(#{run_statem := Pid}) -> gakudan_run_statem:cancel(Pid) end).

-spec subscribe_stream(gakudan:run_id()) -> {ok, reference()} | {error, not_found}.
subscribe_stream(RunId) ->
    with_run(RunId, fun(#{stream := Pid}) -> gakudan_stream:subscribe(Pid) end).

-spec unsubscribe_stream(gakudan:run_id(), reference()) -> ok | {error, not_found}.
unsubscribe_stream(RunId, Ref) ->
    with_run(RunId, fun(#{stream := Pid}) -> gakudan_stream:unsubscribe(Pid, Ref) end).

%% The registry drops a run only once it sees the run's supervisor go down, so
%% a lookup can hand back a process that is already dead or dies mid-call.
with_run(RunId, Fun) ->
    case gakudan_registry:lookup(RunId) of
        {ok, Entry} -> call_run(Entry, Fun);
        {error, not_found} = E -> E
    end.

call_run(Entry, Fun) ->
    try
        Fun(Entry)
    catch
        exit:{Reason, {Mod, call, _}} = Exit:Stack when Mod =:= gen_statem; Mod =:= gen_server ->
            case gone(Reason) of
                true -> {error, not_found};
                false -> erlang:raise(exit, Exit, Stack)
            end
    end.

gone(noproc) -> true;
gone(normal) -> true;
gone(shutdown) -> true;
gone({shutdown, _}) -> true;
gone(killed) -> true;
gone(noconnection) -> true;
gone(_) -> false.
