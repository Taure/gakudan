-module(lease_stub_checkpointer).
-moduledoc false.

%% Test double for gakudan_lease_server. With `claim => block`, claim_runs/3
%% reports itself and blocks until released, so a test can show renews are
%% not queued behind a slow claim. With `claim => {return, Snapshots}` it
%% reports itself and returns them, and load_snapshot/2 serves them back
%% (with `stored_status` as the status, when a snapshot carries one).
%% renew_leases/4 reports each call, and with `renew => none` holds nothing.
%% `claim`, `renew` and `load` each take `{error, Reason}` to fail that call.

-behaviour(gakudan_checkpointer).

-export([
    init/1,
    save_snapshot/2,
    load_snapshot/2,
    list_active/1,
    delete_run/2,
    save_step/2,
    load_step/3,
    save_tool_result/2,
    load_tool_result/3,
    claim_runs/3,
    renew_leases/4
]).

init(#{report := Pid} = Opts) ->
    {ok, #{
        report => Pid,
        claim => maps:get(claim, Opts, block),
        renew => maps:get(renew, Opts, all),
        load => maps:get(load, Opts, stored)
    }}.

claim_runs(#{report := Pid, claim := {return, Snapshots}}, _OwnerId, _Opts) ->
    Pid ! {claiming, self()},
    {ok, Snapshots};
claim_runs(#{report := Pid, claim := {error, _} = Err}, _OwnerId, _Opts) ->
    Pid ! {claiming, self()},
    Err;
claim_runs(#{report := Pid}, _OwnerId, _Opts) ->
    Pid ! {claiming, self()},
    receive
        release -> {ok, []}
    after 10_000 -> {ok, []}
    end.

renew_leases(#{report := Pid, renew := Renew}, _OwnerId, RunIds, _Ttl) ->
    Pid ! renewed,
    case Renew of
        all -> {ok, RunIds};
        none -> {ok, []};
        {error, _} = Err -> Err
    end.

save_snapshot(_State, _Snapshot) -> ok.

load_snapshot(#{load := {error, _} = Err}, _RunId) ->
    Err;
load_snapshot(#{claim := {return, Snapshots}}, RunId) ->
    case [S || #{run_id := Id} = S <- Snapshots, Id =:= RunId] of
        [#{stored_status := Stored} = Snapshot | _] -> {ok, Snapshot#{status := Stored}};
        [Snapshot | _] -> {ok, Snapshot};
        [] -> {error, not_found}
    end;
load_snapshot(_State, _RunId) ->
    {error, not_found}.

list_active(_State) -> {ok, []}.

delete_run(_State, _RunId) -> ok.

save_step(_State, _Step) -> ok.

load_step(_State, _RunId, _StepId) -> {error, not_found}.

save_tool_result(_State, _Record) -> ok.

load_tool_result(_State, _RunId, _ToolStepId) -> {error, not_found}.
