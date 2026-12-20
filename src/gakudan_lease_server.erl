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
one ends.

Coordination is entirely through the shared checkpointer store; nodes never
talk to each other. See ADR 0023.
""".

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([start_link/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    case check_config() of
        ok ->
            process_flag(trap_exit, true),
            OwnerId = gakudan_lease:owner_id(),
            self() ! claim,
            self() ! renew,
            {ok, #{owner => OwnerId, claimer => undefined}};
        {error, Reason} ->
            {stop, Reason}
    end.

check_config() ->
    try
        _ = gakudan_lease:claim_interval_ms(),
        _ = gakudan_lease:claim_batch(),
        case gakudan_lease:renew_interval_ms() < gakudan_lease:ttl_ms() of
            true -> ok;
            false -> {error, {bad_lease_config, renew_interval_not_below_ttl}}
        end
    catch
        error:{bad_lease_config, _, _} = Reason -> {error, Reason}
    end.

handle_call(_Msg, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(claim, #{claimer := undefined} = State) ->
    Claimer = spawn_link(fun() -> do_claim(State) end),
    {noreply, State#{claimer := Claimer}};
handle_info(claim, State) ->
    {noreply, State};
handle_info({'EXIT', Claimer, Reason}, #{claimer := Claimer} = State) ->
    case Reason of
        normal -> ok;
        _ -> ?LOG_WARNING(#{event => gakudan_lease_claim_crashed, reason => Reason})
    end,
    _ = erlang:send_after(gakudan_lease:claim_interval_ms(), self(), claim),
    {noreply, State#{claimer := undefined}};
handle_info(renew, State) ->
    do_renew(State),
    _ = erlang:send_after(gakudan_lease:renew_interval_ms(), self(), renew),
    {noreply, State};
handle_info(_Msg, State) ->
    {noreply, State}.

do_claim(#{owner := OwnerId}) ->
    with_handle(fun(Handle) ->
        Opts = #{lease_ttl_ms => gakudan_lease:ttl_ms(), limit => gakudan_lease:claim_batch()},
        case gakudan_checkpointer:claim_runs(Handle, OwnerId, Opts) of
            {ok, []} ->
                ok;
            {ok, Snapshots} ->
                Resumed = [ok || S <- Snapshots, guarded(S, Handle, OwnerId) =:= ok],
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
        end
    end).

%% One claimed snapshot that raises must not take the lease server down with
%% the rest of the batch.
guarded(Snapshot, Handle, OwnerId) ->
    try
        resume_claimed(Snapshot, Handle, OwnerId)
    catch
        Class:Reason ->
            ?LOG_WARNING(#{
                event => gakudan_lease_resume_failed,
                run_id => maps:get(run_id, Snapshot, undefined),
                reason => {Class, Reason}
            }),
            error
    end.

resume_claimed(Snapshot, Handle, OwnerId) ->
    maybe
        ok ?= gakudan_checkpointer:resumable(Snapshot),
        ok ?= stop_stale(Snapshot, Handle, OwnerId),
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

failed(#{run_id := RunId}, {error, Reason}) ->
    ?LOG_WARNING(#{event => gakudan_lease_resume_failed, run_id => RunId, reason => Reason}),
    telemetry:execute(
        [gakudan, resume, failed],
        #{system_time => erlang:system_time()},
        #{run_id => RunId, reason => Reason}
    ),
    error.

%% A claimed run can still be live here when this node's renew was late. If
%% this node also owned the row before the claim, no other node took it in
%% between (an owned write refuses a non-owner), so the live copy is current.
%% Otherwise another owner may have moved the run on: stop the stale copy
%% through the lease-lost path, which never writes, and resume from the
%% claimed snapshot. See ADR 0023.
stop_stale(#{run_id := RunId} = Snapshot, Handle, OwnerId) ->
    case {gakudan_registry:lookup(RunId), maps:get(prior_owner, Snapshot, undefined)} of
        {{error, not_found}, _} ->
            ok;
        {{ok, _}, OwnerId} ->
            already_running;
        {{ok, #{run_sup := Sup, run_statem := Statem}}, _} ->
            stop_copy(Sup, Statem, Snapshot, Handle, OwnerId)
    end.

%% A copy slow to stop is usually blocked in a database call. Hand the claimed
%% snapshot to a process that resumes it once the copy is gone, so the batch
%% moves on and the snapshot is not dropped. The copy stays registered until
%% then, so this node keeps renewing the lease and no other node takes it.
stop_copy(Sup, Statem, #{run_id := RunId} = Snapshot, Handle, OwnerId) ->
    ?LOG_WARNING(#{event => gakudan_lease_stale_run, run_id => RunId}),
    Ref = monitor(process, Sup),
    Statem ! gakudan_lease_lost,
    receive
        {'DOWN', Ref, process, Sup, _} -> still_active(Handle, RunId)
    after 5000 ->
        demonitor(Ref, [flush]),
        _ = proc_lib:spawn(fun() -> handover(Sup, Snapshot, Handle, OwnerId) end),
        handover
    end.

handover(Sup, #{run_id := RunId} = Snapshot, Handle, OwnerId) ->
    Ref = monitor(process, Sup),
    receive
        {'DOWN', Ref, process, Sup, _} ->
            case still_active(Handle, RunId) of
                ok -> resume(Snapshot, Handle, OwnerId);
                {error, _} = Err -> failed(Snapshot, Err)
            end
    after gakudan_lease:ttl_ms() ->
        demonitor(Ref, [flush]),
        failed(Snapshot, {error, stale_run_alive})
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
            ok;
        {Mod, Opts} ->
            case gakudan_checkpointer:init(Mod, Opts) of
                {ok, Handle} ->
                    Fun(Handle);
                {error, Reason} ->
                    ?LOG_ERROR(#{event => gakudan_lease_init_failed, reason => Reason})
            end
    end.
