-module(gakudan_lease_server).
-moduledoc """
Periodic run-lease manager for horizontal scale-out (ADR 0023).

Started under `gakudan_sup` only when `gakudan_lease:enabled()`. On a timer it
(a) claims active runs that are unowned or whose lease has expired and resumes
each locally, and (b) renews the leases on runs live on this node, signalling
any it has lost so the run fences itself.

Claims run in a linked worker process, one at a time, so a slow claim (large
blobs, a busy database) never delays a renew: the renew timer is handled
here while the claim works. The next claim is scheduled when the previous
one ends. The same worker resumes runs handed over from a stale local copy
that was slow to stop, so only one process ever resumes runs.

Coordination is entirely through the shared checkpointer store; nodes never
talk to each other. See ADR 0023.
""".

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([start_link/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Handed-over snapshots carry run state: keep them out of crash reports
%% (sensitive covers the mailbox, format_status/1 the state and last message).
init([]) ->
    process_flag(trap_exit, true),
    process_flag(sensitive, true),
    self() ! claim,
    self() ! renew,
    {ok, #{
        owner => gakudan_lease:owner_id(),
        claimer => undefined,
        claiming => false,
        claim_due => false,
        waiting => #{},
        ready => []
    }}.

handle_call(_Msg, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(claim, State) ->
    work(State#{claim_due := true});
handle_info({handover, Sup, Snapshot}, #{waiting := Waiting} = State) ->
    Ref = monitor(process, Sup),
    Timer = erlang:send_after(gakudan_lease:ttl_ms(), self(), {handover_timeout, Ref, Sup}),
    {noreply, State#{waiting := Waiting#{Ref => {Snapshot, Timer}}}};
handle_info({'DOWN', Ref, process, Sup, _}, #{waiting := Waiting, ready := Ready} = State) ->
    case maps:take(Ref, Waiting) of
        {{Snapshot, Timer}, Rest} ->
            _ = erlang:cancel_timer(Timer),
            work(State#{waiting := Rest, ready := [{Sup, Snapshot} | Ready]});
        error ->
            {noreply, State}
    end;
handle_info({handover_timeout, Ref, Sup}, #{waiting := Waiting} = State) ->
    case maps:take(Ref, Waiting) of
        {{Snapshot, _}, Rest} ->
            demonitor(Ref, [flush]),
            signal_stale(Sup, maps:get(run_id, Snapshot, undefined)),
            failed(Snapshot, {error, stale_run_alive}),
            {noreply, State#{waiting := Rest}};
        error ->
            {noreply, State}
    end;
handle_info({'EXIT', Claimer, Reason}, #{claimer := Claimer, claiming := Claiming} = State) ->
    case Reason of
        normal -> ok;
        _ -> ?LOG_WARNING(#{event => gakudan_lease_claim_crashed, reason => Reason})
    end,
    _ =
        case Claiming of
            true -> erlang:send_after(gakudan_lease:claim_interval_ms(), self(), claim);
            false -> ok
        end,
    work(State#{claimer := undefined, claiming := false});
handle_info(renew, State) ->
    do_renew(State),
    _ = erlang:send_after(gakudan_lease:renew_interval_ms(), self(), renew),
    {noreply, State};
handle_info(_Msg, State) ->
    {noreply, State}.

%% The queued handovers are lost with the server; recovery falls back to the
%% stored row once their leases lapse. Say which runs that is.
terminate(_Reason, #{waiting := Waiting, ready := Ready}) when
    map_size(Waiting) > 0; Ready =/= []
->
    ?LOG_WARNING(#{event => gakudan_lease_handover_dropped, run_ids => queued(Waiting, Ready)});
terminate(_Reason, _State) ->
    ok.

format_status(Status) ->
    maps:map(fun redact/2, Status).

redact(state, #{waiting := Waiting, ready := Ready} = State) ->
    State#{
        waiting := [run_id(S) || {S, _} <- maps:values(Waiting)],
        ready := [run_id(S) || {_, S} <- Ready]
    };
redact(message, {handover, Sup, Snapshot}) ->
    {handover, Sup, run_id(Snapshot)};
redact(log, Log) when is_list(Log) ->
    [redact_event(Event) || Event <- Log];
redact(_Key, Value) ->
    Value.

%% Events in the sys debug log, kept when `sys:log/2` is on.
redact_event({in, Msg}) -> {in, redact(message, Msg)};
redact_event({noreply, State}) -> {noreply, redact(state, State)};
redact_event({out, Reply, To, State}) -> {out, Reply, To, redact(state, State)};
redact_event(Event) -> Event.

queued(Waiting, Ready) ->
    [run_id(S) || {S, _} <- maps:values(Waiting)] ++ [run_id(S) || {_, S} <- Ready].

run_id(#{run_id := RunId}) -> RunId;
run_id(_) -> undefined.

%% One worker at a time resumes runs, so a handed-over run and a claimed one
%% are never started side by side. It takes the handovers that are ready,
%% then claims when a claim is due.
work(#{claimer := undefined, claim_due := Due, ready := Ready, owner := Owner} = State) when
    Due; Ready =/= []
->
    Server = self(),
    Claimer = spawn_link(fun() -> run_worker(Server, Owner, lists:reverse(Ready), Due) end),
    {noreply, State#{claimer := Claimer, claiming := Due, claim_due := false, ready := []}};
work(State) ->
    {noreply, State}.

run_worker(Server, OwnerId, Ready, Due) ->
    Worked = with_handle(fun(Handle) ->
        lists:foreach(
            fun({Dead, S}) -> guarded(S, fun() -> take_over(Dead, S, Handle, OwnerId) end) end,
            Ready
        ),
        case Due of
            true -> do_claim(Server, Handle, OwnerId);
            false -> ok
        end
    end),
    case {Worked, Ready} of
        {no_checkpointer, [_ | _]} ->
            ?LOG_WARNING(#{
                event => gakudan_lease_handover_dropped,
                run_ids => [run_id(S) || {_, S} <- Ready]
            });
        _ ->
            ok
    end.

%% The stale copy is gone. A run registered by another supervisor since then
%% was resumed by a later claim and is current. The dead copy's own entry can
%% still be there, as the registry handles its DOWN on its own schedule.
take_over(Dead, #{run_id := RunId} = Snapshot, Handle, OwnerId) ->
    case gakudan_registry:lookup(RunId) of
        {ok, #{run_sup := Sup}} when Sup =/= Dead ->
            ?LOG_INFO(#{event => gakudan_lease_handover_skipped, run_id => RunId}),
            already_running;
        _ ->
            case still_active(Handle, RunId) of
                ok -> resume(Snapshot, Handle, OwnerId);
                {error, _} = Err -> failed(Snapshot, Err)
            end
    end.

do_claim(Server, Handle, OwnerId) ->
    Opts = #{lease_ttl_ms => gakudan_lease:ttl_ms(), limit => gakudan_lease:claim_batch()},
    case gakudan_checkpointer:claim_runs(Handle, OwnerId, Opts) of
        {ok, []} ->
            ok;
        {ok, Snapshots} ->
            Resumed = [
                ok
             || S <- Snapshots,
                guarded(S, fun() -> resume_claimed(Server, S, Handle, OwnerId) end) =:= ok
            ],
            case Resumed of
                [] ->
                    ok;
                _ ->
                    telemetry:execute(
                        [gakudan, lease, claimed],
                        #{count => length(Resumed)},
                        #{owner_id => OwnerId}
                    )
            end;
        {error, not_supported} ->
            ok;
        {error, Reason} ->
            ?LOG_WARNING(#{event => gakudan_lease_claim_failed, reason => Reason})
    end.

%% One snapshot that raises must not take the rest of the batch down with it.
%% The stack is not logged: its arguments can hold the snapshot.
guarded(Snapshot, Fun) ->
    try
        Fun()
    catch
        Class:Reason ->
            ?LOG_WARNING(#{
                event => gakudan_lease_resume_failed,
                run_id => maps:get(run_id, Snapshot, undefined),
                reason => {Class, Reason}
            }),
            error
    end.

resume_claimed(Server, Snapshot, Handle, OwnerId) ->
    maybe
        ok ?= gakudan_checkpointer:resumable(Snapshot),
        ok ?= stop_stale(Server, Snapshot, Handle, OwnerId),
        resume(Snapshot, Handle, OwnerId)
    else
        already_running -> already_running;
        handover -> handover;
        {error, _} = Err -> failed(Snapshot, Err)
    end.

resume(#{run_id := RunId, config := Config} = Snapshot, Handle, OwnerId) ->
    maybe
        ok ?= hold(Handle, OwnerId, RunId),
        {ok, _Sup, _RunId} ?= gakudan_runs_sup:resume_run(Config, Snapshot),
        telemetry:execute(
            [gakudan, resume, succeeded],
            #{system_time => erlang:system_time()},
            #{
                run_id => RunId,
                turn => maps:get(turn, Snapshot, undefined),
                last_step => maps:get(last_step, Snapshot, undefined)
            }
        )
    else
        {error, _} = Err -> failed(Snapshot, Err)
    end.

%% A snapshot without a run id must not crash the server: the stack would
%% carry it into the crash report.
failed(Snapshot, {error, Reason}) ->
    RunId = maps:get(run_id, Snapshot, undefined),
    ?LOG_WARNING(#{event => gakudan_lease_resume_failed, run_id => RunId, reason => Reason}),
    telemetry:execute(
        [gakudan, resume, failed],
        #{system_time => erlang:system_time()},
        #{run_id => RunId, reason => Reason}
    ),
    error.

%% A claimed run still live here is current only if this node owned the row
%% before the claim. See ADR 0023.
stop_stale(Server, #{run_id := RunId} = Snapshot, Handle, OwnerId) ->
    case {gakudan_registry:lookup(RunId), maps:get(prior_owner, Snapshot, undefined)} of
        {{error, not_found}, _} ->
            ok;
        {{ok, _}, OwnerId} ->
            already_running;
        {{ok, #{run_sup := Sup, run_statem := Statem}}, _} ->
            stop_copy(Server, Sup, Statem, Snapshot, Handle)
    end.

%% A copy slow to stop is handed to the lease server so the batch moves on.
%% See ADR 0023.
stop_copy(Server, Sup, Statem, #{run_id := RunId} = Snapshot, Handle) ->
    ?LOG_WARNING(#{event => gakudan_lease_stale_run, run_id => RunId}),
    Ref = monitor(process, Sup),
    Statem ! gakudan_lease_lost,
    receive
        {'DOWN', Ref, process, Sup, _} -> still_active(Handle, RunId)
    after gakudan_lease:stop_wait_ms() ->
        demonitor(Ref, [flush]),
        signal_stale(Sup, RunId),
        Server ! {handover, Sup, Snapshot},
        handover
    end.

%% A statem restarted under one_for_all since it was signalled lost the signal
%% with its old pid. This node owns the row now, so no renew would fence it:
%% signal the copy's current statem again.
signal_stale(Sup, RunId) ->
    case gakudan_registry:lookup(RunId) of
        {ok, #{run_sup := Sup, run_statem := Statem}} -> Statem ! gakudan_lease_lost;
        _ -> ok
    end.

%% A copy that was already stopping ignores the lease-lost signal and saves
%% its final status. Do not bring back a run that just finished.
still_active(Handle, RunId) ->
    case gakudan_checkpointer:load_snapshot(Handle, RunId) of
        {ok, #{status := Status}} when
            Status =:= idle; Status =:= running; Status =:= awaiting_human
        ->
            ok;
        {ok, _} ->
            {error, stale_run_finished};
        {error, _} = Err ->
            Err
    end.

%% Nothing renews a claimed run until it is registered. Confirm the lease
%% just before resuming, so a run whose lease lapsed while the batch was
%% being worked through is not started next to its new owner.
hold(Handle, OwnerId, RunId) ->
    case gakudan_checkpointer:renew_leases(Handle, OwnerId, [RunId], gakudan_lease:ttl_ms()) of
        {ok, [RunId]} -> ok;
        {ok, _} -> {error, lease_taken};
        {error, _} = Err -> Err
    end.

do_renew(#{owner := OwnerId}) ->
    case [RunId || {RunId, _} <- gakudan_registry:all()] of
        [] ->
            ok;
        LocalIds ->
            with_handle(fun(Handle) ->
                case
                    gakudan_checkpointer:renew_leases(
                        Handle, OwnerId, LocalIds, gakudan_lease:ttl_ms()
                    )
                of
                    {ok, Held} ->
                        telemetry:execute(
                            [gakudan, lease, renewed],
                            #{count => length(Held)},
                            #{owner_id => OwnerId}
                        ),
                        lists:foreach(fun fence/1, LocalIds -- Held);
                    {error, not_supported} ->
                        ok;
                    {error, Reason} ->
                        telemetry:execute(
                            [gakudan, lease, renew, failed],
                            #{count => 1},
                            #{owner_id => OwnerId, reason => Reason}
                        ),
                        ?LOG_WARNING(#{event => gakudan_lease_renew_failed, reason => Reason})
                end
            end)
    end.

%% Tell the run to fence itself; the statem stops the whole run and emits the
%% lost telemetry. Signalling beats stopping it from here, so all teardown
%% goes through one path in the statem. Best-effort: a lost signal (stale pid
%% mid-restart) is recovered when the next renew cycle re-detects the lease.
fence(RunId) ->
    case gakudan_registry:lookup(RunId) of
        {ok, #{run_statem := Pid}} -> Pid ! gakudan_lease_lost;
        {error, not_found} -> ok
    end.

%% Leasing coordinates through the global `default_checkpointer`. A run that
%% overrides it with a per-run `checkpointer` is not claimed or renewed here,
%% so leasing assumes runs use the global checkpointer. See ADR 0023.
with_handle(Fun) ->
    case application:get_env(gakudan, default_checkpointer, undefined) of
        undefined ->
            no_checkpointer;
        {Mod, Opts} ->
            case init_checkpointer(Mod, Opts) of
                {ok, Handle} ->
                    Fun(Handle);
                {error, Reason} ->
                    ?LOG_ERROR(#{event => gakudan_lease_init_failed, reason => Reason}),
                    no_checkpointer
            end
    end.

%% A backend whose init raises takes the same path as one that returns an
%% error. Only the class is kept: the reason can hold the options.
init_checkpointer(Mod, Opts) ->
    try
        gakudan_checkpointer:init(Mod, Opts)
    catch
        Class:_ -> {error, {init_crashed, Class}}
    end.
