-module(gakudan_checkpointer).
-moduledoc """
Persistence behaviour for runs and per-step LLM records.

See ADR 0003 for the contract this locks in, and ADR 0004 for the
resume / interrupt / idempotency semantics that hang off it.

An implementation owns a `t:state/0` (a kura repo name, a file path,
whatever it needs). The library never inspects it.

Two collections live in this contract:

- **Snapshots** are the resumable view of a run at a moment in time.
  Overwritten in place every meaningful state transition.
- **Step records** are append-only per LLM call. They power idempotent
  resume and double as a cost / audit ledger.
- **Tool-result records** are append-only per executed tool call. On
  resume, a cached result is replayed instead of re-running the tool, so
  side effects are exactly-once at the library boundary (ADR 0009).

A step record's response must load back as it was saved. The tool cache key
covers each tool call's input, so a store that changes it on the way back
(atom keys as strings, a float rewritten) misses the cache and the tool runs
again.
""".

-define(SECRET_LLM_OPTS, [api_key, access_token, token_fun]).

-export([
    init/2,
    save_snapshot/2,
    load_snapshot/2,
    list_active/1,
    delete_run/2,
    save_step/2,
    load_step/3,
    save_tool_result/2,
    load_tool_result/3,
    claim_runs/3,
    renew_leases/4,
    release_run/3,
    resumable/1,
    redact_config/1,
    redact_opts/1,
    redact_nested/1
]).

-export_type([
    state/0, run_snapshot/0, step_record/0, tool_result_record/0, run_status/0, owner_id/0
]).

-type state() :: term().

-type owner_id() :: binary().

-type run_status() ::
    pending
    | running
    | idle
    | awaiting_human
    | completed
    | {error, term()}.

-type run_snapshot() :: #{
    run_id := gakudan:run_id(),
    status := run_status(),
    config := gakudan:run_config(),
    last_step := non_neg_integer(),
    blackboard := [gakudan_blackboard:entry()],
    kv := #{atom() => term()},
    router_state := term(),
    statem_state := atom(),
    turn := non_neg_integer(),
    fanout => undefined | #{base := non_neg_integer(), agents := [atom()]},
    forked_from => #{run_id := gakudan:run_id(), step_id := binary()},
    owner => owner_id(),
    prior_owner => owner_id() | undefined,
    lease_ttl_ms => pos_integer(),
    updated_at := integer()
}.

-type step_record() :: #{
    run_id := gakudan:run_id(),
    step_id := binary(),
    agent_id := atom(),
    turn := non_neg_integer(),
    request := term(),
    response := term(),
    usage := gakudan_llm:usage(),
    inserted_at := integer()
}.

-type tool_result_record() :: #{
    run_id := gakudan:run_id(),
    tool_step_id := binary(),
    agent_id := atom(),
    turn := non_neg_integer(),
    tool_name := binary(),
    output := term(),
    inserted_at := integer()
}.

-type claim_opts() :: #{lease_ttl_ms := pos_integer(), limit := pos_integer()}.

-export_type([claim_opts/0]).

-callback init(Opts :: map()) -> {ok, state()} | {error, term()}.
-callback save_snapshot(state(), run_snapshot()) -> ok | {error, lease_lost | term()}.
-callback load_snapshot(state(), gakudan:run_id()) ->
    {ok, run_snapshot()} | {error, not_found | term()}.
-callback list_active(state()) -> {ok, [gakudan:run_id()]} | {error, term()}.
-callback delete_run(state(), gakudan:run_id()) -> ok | {error, term()}.
-callback save_step(state(), step_record()) -> ok | {error, term()}.
-callback load_step(state(), gakudan:run_id(), StepId :: binary()) ->
    {ok, step_record()} | {error, not_found | term()}.
-callback save_tool_result(state(), tool_result_record()) -> ok | {error, term()}.
-callback load_tool_result(state(), gakudan:run_id(), ToolStepId :: binary()) ->
    {ok, tool_result_record()} | {error, not_found | term()}.

%% Optional, for horizontal scale-out (ADR 0023). A backend that does not
%% implement these supports single-node operation only; the lease wrappers
%% below return `{error, not_supported}`.
%% A backend with claim_runs/3 must also implement renew_leases/4: the lease
%% server renews each claimed run before resuming it.
%% claim_runs/3 sets `prior_owner` on each snapshot to the row's owner before
%% the claim. Without it, a run still live on the claiming node is treated as
%% stale and restarted from the claimed snapshot.
-callback claim_runs(state(), owner_id(), claim_opts()) ->
    {ok, [run_snapshot()]} | {error, term()}.
-callback renew_leases(state(), owner_id(), [gakudan:run_id()], LeaseTtlMs :: pos_integer()) ->
    {ok, Held :: [gakudan:run_id()]} | {error, term()}.
-callback release_run(state(), owner_id(), gakudan:run_id()) -> ok | {error, term()}.

-optional_callbacks([claim_runs/3, renew_leases/4, release_run/3]).

-doc "Initialise a checkpointer impl. Returns its opaque state handle.".
-spec init(module(), map()) -> {ok, {module(), state()}} | {error, term()}.
init(Mod, Opts) ->
    case Mod:init(Opts) of
        {ok, State} -> {ok, {Mod, State}};
        {error, _} = Err -> Err
    end.

-doc "Persist a snapshot. Telemetry-wrapped.".
-spec save_snapshot({module(), state()}, run_snapshot()) -> ok | {error, term()}.
save_snapshot({Mod, State}, Snapshot0) ->
    Snapshot = redact_snapshot(Snapshot0),
    #{run_id := RunId} = Snapshot,
    Bytes = erlang:external_size(Snapshot),
    StartMeta = #{run_id => RunId, kind => snapshot},
    span(
        [gakudan, checkpoint, save],
        StartMeta,
        fun() ->
            Result = Mod:save_snapshot(State, Snapshot),
            {Result, #{bytes => Bytes}, stop_meta(StartMeta, Result)}
        end
    ).

-doc """
Strip credential-bearing LLM options from a run config.

Applied to every snapshot on its way to storage, so no writer can persist a
key by forgetting to. Recurses through any nested `{Module, Opts}` spec, at any depth and under any
key - `m:gakudan_llm_fallback`'s `backends`, `m:gakudan_llm_retry`'s `backend`,
and whatever a consumer's own composed backend calls its children - because
that is where credentials actually sit in the compositions
[ADR 0018](docs/adr/0018-resilient-llm-backends.md) recommends.

The backends re-resolve these from the environment when absent, so a resumed
run still authenticates. See [ADR 0003](docs/adr/0003-checkpointer-behaviour.md).
""".
-spec redact_config(map()) -> map().
redact_config(Config) when is_map(Config) ->
    redact_opts(Config);
redact_config(Config) ->
    Config.

redact_snapshot(#{config := Config} = Snapshot) ->
    Snapshot#{config => redact_config(Config)};
redact_snapshot(Snapshot) ->
    Snapshot.

redact_spec({Mod, Opts}) when is_map(Opts) ->
    {Mod, redact_opts(Opts)}.

-doc "Strip credential-bearing keys from one LLM opts map, recursively.".
-spec redact_opts(map()) -> map().
redact_opts(Opts) ->
    maps:map(fun(_K, V) -> redact_nested(V) end, maps:without(?SECRET_LLM_OPTS, Opts)).

-doc "Strip credential-bearing keys from any term, at any depth.".
-spec redact_nested(term()) -> term().
redact_nested({Mod, Inner}) when is_atom(Mod), is_map(Inner) ->
    redact_spec({Mod, Inner});
redact_nested(M) when is_map(M) ->
    %% strip AT this level too, not only in nested values
    maps:map(fun(_K, V) -> redact_nested(V) end, maps:without(?SECRET_LLM_OPTS, M));
redact_nested(T) when is_tuple(T) ->
    list_to_tuple([redact_nested(E) || E <- tuple_to_list(T)]);
redact_nested(L) when is_list(L) ->
    %% An improper tail must not raise out of a snapshot write mid-run; a
    %% pathological shape is better left alone than crashing the statem.
    try
        [redact_nested(E) || E <- L]
    catch
        error:_ -> L
    end;
redact_nested(V) ->
    V.

-doc "Load a snapshot by run_id. Telemetry-wrapped.".
-spec load_snapshot({module(), state()}, gakudan:run_id()) ->
    {ok, run_snapshot()} | {error, not_found | term()}.
load_snapshot({Mod, State}, RunId) ->
    StartMeta = #{run_id => RunId, kind => snapshot},
    span(
        [gakudan, checkpoint, load],
        StartMeta,
        fun() ->
            Result = Mod:load_snapshot(State, RunId),
            {Result, #{}, load_stop_meta(StartMeta, Result)}
        end
    ).

-doc "List run_ids whose status is one of running, idle, awaiting_human.".
-spec list_active({module(), state()}) -> {ok, [gakudan:run_id()]} | {error, term()}.
list_active({Mod, State}) ->
    Mod:list_active(State).

-doc "Delete all snapshot + step records for a run.".
-spec delete_run({module(), state()}, gakudan:run_id()) -> ok | {error, term()}.
delete_run({Mod, State}, RunId) ->
    Mod:delete_run(State, RunId).

-doc "Persist an LLM step record. Telemetry-wrapped.".
-spec save_step({module(), state()}, step_record()) -> ok | {error, term()}.
save_step({Mod, State}, Step) ->
    #{run_id := RunId} = Step,
    Bytes = erlang:external_size(Step),
    StartMeta = #{run_id => RunId, kind => step},
    span(
        [gakudan, checkpoint, save],
        StartMeta,
        fun() ->
            Result = Mod:save_step(State, Step),
            {Result, #{bytes => Bytes}, stop_meta(StartMeta, Result)}
        end
    ).

-doc """
Whether a loaded snapshot may be resumed. A `completed` or `{error, _}`
snapshot is refused with `{error, snapshot_terminal}`: putting back an
older verified snapshot of a finished run must not restart it (ADR 0027).
""".
-spec resumable(run_snapshot()) -> ok | {error, snapshot_terminal}.
resumable(#{status := completed}) -> {error, snapshot_terminal};
resumable(#{status := {error, _}}) -> {error, snapshot_terminal};
resumable(#{status := _}) -> ok.

-doc "Look up a step record by (run_id, step_id). Telemetry-wrapped.".
-spec load_step({module(), state()}, gakudan:run_id(), binary()) ->
    {ok, step_record()} | {error, not_found | term()}.
load_step({Mod, State}, RunId, StepId) ->
    StartMeta = #{run_id => RunId, kind => step},
    span(
        [gakudan, checkpoint, load],
        StartMeta,
        fun() ->
            Result = Mod:load_step(State, RunId, StepId),
            {Result, #{}, load_stop_meta(StartMeta, Result)}
        end
    ).

-doc "Persist a tool-result record for exactly-once replay. Telemetry-wrapped.".
-spec save_tool_result({module(), state()}, tool_result_record()) -> ok | {error, term()}.
save_tool_result({Mod, State}, Record) ->
    #{run_id := RunId} = Record,
    Bytes = erlang:external_size(Record),
    StartMeta = #{run_id => RunId, kind => tool_result},
    span(
        [gakudan, checkpoint, save],
        StartMeta,
        fun() ->
            Result = Mod:save_tool_result(State, Record),
            {Result, #{bytes => Bytes}, stop_meta(StartMeta, Result)}
        end
    ).

-doc "Look up a tool-result record by (run_id, tool_step_id). Telemetry-wrapped.".
-spec load_tool_result({module(), state()}, gakudan:run_id(), binary()) ->
    {ok, tool_result_record()} | {error, not_found | term()}.
load_tool_result({Mod, State}, RunId, ToolStepId) ->
    StartMeta = #{run_id => RunId, kind => tool_result},
    span(
        [gakudan, checkpoint, load],
        StartMeta,
        fun() ->
            Result = Mod:load_tool_result(State, RunId, ToolStepId),
            {Result, #{}, load_stop_meta(StartMeta, Result)}
        end
    ).

-doc """
Atomically claim active runs that are unowned or whose lease has expired,
marking them owned by `OwnerId`, and return their snapshots. The basis for
horizontal scale-out (ADR 0023). Returns `{error, not_supported}` if the
backend does not implement leasing.
""".
-spec claim_runs({module(), state()}, owner_id(), claim_opts()) ->
    {ok, [run_snapshot()]} | {error, not_supported | term()}.
claim_runs({Mod, State}, OwnerId, Opts) ->
    case erlang:function_exported(Mod, claim_runs, 3) of
        true -> Mod:claim_runs(State, OwnerId, Opts);
        false -> {error, not_supported}
    end.

-doc """
Extend the lease on the runs `OwnerId` still owns, returning the subset it
actually still holds. Runs absent from the returned list have been lost to
another owner and must be fenced. Returns `{error, not_supported}` if the
backend does not implement leasing.
""".
-spec renew_leases({module(), state()}, owner_id(), [gakudan:run_id()], pos_integer()) ->
    {ok, [gakudan:run_id()]} | {error, not_supported | term()}.
renew_leases({Mod, State}, OwnerId, RunIds, LeaseTtlMs) ->
    case erlang:function_exported(Mod, renew_leases, 4) of
        true -> Mod:renew_leases(State, OwnerId, RunIds, LeaseTtlMs);
        false -> {error, not_supported}
    end.

-doc """
Release ownership of a run so another node can claim it immediately, used on
graceful shutdown. Returns `{error, not_supported}` if the backend does not
implement leasing.
""".
-spec release_run({module(), state()}, owner_id(), gakudan:run_id()) ->
    ok | {error, not_supported | term()}.
release_run({Mod, State}, OwnerId, RunId) ->
    case erlang:function_exported(Mod, release_run, 3) of
        true -> Mod:release_run(State, OwnerId, RunId);
        false -> {error, not_supported}
    end.

stop_meta(StartMeta, ok) -> StartMeta#{outcome => ok};
stop_meta(StartMeta, {error, Reason}) -> StartMeta#{outcome => error, reason => Reason}.

load_stop_meta(StartMeta, {ok, _}) -> StartMeta#{outcome => ok};
load_stop_meta(StartMeta, {error, not_found}) -> StartMeta#{outcome => not_found};
load_stop_meta(StartMeta, {error, Reason}) -> StartMeta#{outcome => error, reason => Reason}.

%% telemetry:span/3 returns term(); the result is whatever the wrapped callback returned.
-spec span(telemetry:event_prefix(), telemetry:event_metadata(), telemetry:span_function()) ->
    dynamic().
span(Prefix, StartMeta, Fun) ->
    telemetry:span(Prefix, StartMeta, Fun).
