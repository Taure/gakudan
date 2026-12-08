-module(gakudan_kura_SUITE).
-moduledoc """
Durability suite: drives the kura-backed checkpointer, the hash-chained audit
sink, and the runs resumer against a real Postgres (the unit suites use ETS
stubs, leaving these production paths uncovered).

Needs a database: `docker compose up -d` (Postgres on localhost:5555,
db `gakudan_test`). When no database is reachable the whole suite skips, so
it is safe to run without Docker. Connection is overridable via
`GAKUDAN_TEST_DB_{HOST,PORT,USER,PASSWORD,DB}`.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([ckpt_key/0]).
-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2]).
-export([
    ckpt_snapshot_round_trip/1,
    ckpt_snapshot_update/1,
    ckpt_list_active/1,
    ckpt_delete_run/1,
    ckpt_step_round_trip/1,
    ckpt_tool_result_round_trip/1,
    ckpt_requires_key/1,
    ckpt_tampered_snapshot_refused/1,
    ckpt_atom_bomb_not_decoded/1,
    ckpt_moved_blob_refused/1,
    ckpt_oversized_blob_refused/1,
    ckpt_step_and_tool_result_tampered/1,
    ckpt_legacy_refused_until_sealed/1,
    resumer_skips_tampered_run/1,
    lease_claim_skips_tampered_run/1,
    audit_record_and_list/1,
    audit_verify_intact_chain/1,
    audit_tamper_breaks_chain/1,
    resumer_respawns_active_run/1,
    lease_claim_and_contention/1,
    lease_expiry_reclaim/1,
    lease_fenced_write/1,
    lease_renew_holds/1,
    lease_release_frees/1,
    lease_owned_insert/1
]).

-define(REPO, gakudan_test_repo).

all() ->
    [
        ckpt_snapshot_round_trip,
        ckpt_snapshot_update,
        ckpt_list_active,
        ckpt_delete_run,
        ckpt_step_round_trip,
        ckpt_tool_result_round_trip,
        ckpt_requires_key,
        ckpt_tampered_snapshot_refused,
        ckpt_atom_bomb_not_decoded,
        ckpt_moved_blob_refused,
        ckpt_oversized_blob_refused,
        ckpt_step_and_tool_result_tampered,
        ckpt_legacy_refused_until_sealed,
        resumer_skips_tampered_run,
        lease_claim_skips_tampered_run,
        audit_record_and_list,
        audit_verify_intact_chain,
        audit_tamper_breaks_chain,
        resumer_respawns_active_run,
        lease_claim_and_contention,
        lease_expiry_reclaim,
        lease_fenced_write,
        lease_renew_holds,
        lease_release_frees,
        lease_owned_insert
    ].

%%----------------------------------------------------------------------
%% Suite setup: real Postgres or skip
%%----------------------------------------------------------------------

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(kura),
    {ok, _} = application:ensure_all_started(kura_postgres),
    ok = gakudan_test_repo:start(),
    case wait_for_db(15) of
        true ->
            reset_schema(),
            Config;
        false ->
            {skip, postgres_unreachable}
    end.

end_per_suite(_Config) ->
    _ = application:stop(gakudan),
    ok.

init_per_testcase(_Case, Config) ->
    truncate_all(),
    Config.

end_per_testcase(_Case, _Config) ->
    _ = application:stop(gakudan),
    ok.

%%----------------------------------------------------------------------
%% Checkpointer (gakudan_checkpointer_kura)
%%----------------------------------------------------------------------

ckpt_snapshot_round_trip(_Config) ->
    H = checkpointer(),
    RunId = ~"run-rt",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, idle)),
    {ok, Loaded} = gakudan_checkpointer:load_snapshot(H, RunId),
    ?assertEqual(RunId, maps:get(run_id, Loaded)),
    ?assertEqual(idle, maps:get(status, Loaded)),
    ?assertEqual([agent_a_mod], maps:get(agents, maps:get(config, Loaded))),
    ?assertEqual({error, not_found}, gakudan_checkpointer:load_snapshot(H, ~"nope")).

ckpt_snapshot_update(_Config) ->
    H = checkpointer(),
    RunId = ~"run-upd",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, running)),
    ok = gakudan_checkpointer:save_snapshot(H, (snapshot(RunId, idle))#{turn => 7}),
    {ok, Loaded} = gakudan_checkpointer:load_snapshot(H, RunId),
    ?assertEqual(idle, maps:get(status, Loaded)),
    ?assertEqual(7, maps:get(turn, Loaded)).

ckpt_list_active(_Config) ->
    H = checkpointer(),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"a-running", running)),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"a-idle", idle)),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"a-awaiting", awaiting_human)),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"a-done", completed)),
    {ok, Active} = gakudan_checkpointer:list_active(H),
    ?assertEqual(
        [~"a-awaiting", ~"a-idle", ~"a-running"],
        lists:sort(Active)
    ).

ckpt_delete_run(_Config) ->
    H = checkpointer(),
    RunId = ~"run-del",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, running)),
    {ok, _} = gakudan_checkpointer:load_snapshot(H, RunId),
    ok = gakudan_checkpointer:delete_run(H, RunId),
    ?assertEqual({error, not_found}, gakudan_checkpointer:load_snapshot(H, RunId)).

ckpt_step_round_trip(_Config) ->
    H = checkpointer(),
    RunId = ~"run-step",
    Step = #{
        run_id => RunId,
        step_id => ~"step-1",
        agent_id => agent_a,
        turn => 2,
        request => #{model => ~"m"},
        response => #{stop_reason => end_turn, usage => #{input_tokens => 3, output_tokens => 4}},
        usage => #{input_tokens => 3, output_tokens => 4},
        inserted_at => erlang:system_time(millisecond)
    },
    ok = gakudan_checkpointer:save_step(H, Step),
    {ok, Loaded} = gakudan_checkpointer:load_step(H, RunId, ~"step-1"),
    ?assertEqual(~"step-1", maps:get(step_id, Loaded)),
    ?assertEqual(agent_a, maps:get(agent_id, Loaded)),
    ?assertEqual(2, maps:get(turn, Loaded)).

ckpt_tool_result_round_trip(_Config) ->
    H = checkpointer(),
    RunId = ~"run-tool",
    Rec = #{
        run_id => RunId,
        tool_step_id => ~"tool-1",
        agent_id => agent_a,
        turn => 1,
        tool_name => ~"echo",
        result => #{ok => true},
        inserted_at => erlang:system_time(millisecond)
    },
    ok = gakudan_checkpointer:save_tool_result(H, Rec),
    {ok, Loaded} = gakudan_checkpointer:load_tool_result(H, RunId, ~"tool-1"),
    ?assertEqual(~"tool-1", maps:get(tool_step_id, Loaded)),
    ?assertEqual(~"echo", maps:get(tool_name, Loaded)).

ckpt_requires_key(_Config) ->
    ?assertEqual(
        {error, {bad_config, missing_key}},
        gakudan_checkpointer_kura:init(#{repo => ?REPO})
    ),
    ?assertEqual(
        {error, {bad_config, {bad_key, literal}}},
        gakudan_checkpointer_kura:init(#{repo => ?REPO, key => ckpt_key()})
    ),
    ?assertEqual(
        {error, {bad_config, {bad_key, unset}}},
        gakudan_checkpointer_kura:init(#{repo => ?REPO, key => {env, "GAKUDAN_CKPT_KEY_UNSET"}})
    ).

ckpt_tampered_snapshot_refused(_Config) ->
    H = checkpointer(),
    RunId = ~"run-tamper",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, running)),
    #{config := Config} = Snap = snapshot(RunId, running),
    Forged = Snap#{config => Config#{guardrails => []}},
    ok = set_column(~"gakudan_runs", ~"data", term_to_binary(Forged), ~"run_id", RunId),
    ?assertEqual({error, snapshot_tampered}, gakudan_checkpointer:load_snapshot(H, RunId)).

ckpt_atom_bomb_not_decoded(_Config) ->
    H = checkpointer(),
    RunId = ~"run-bomb",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, running)),
    ok = set_column(~"gakudan_runs", ~"data", poison(20_000), ~"run_id", RunId),
    {error, snapshot_tampered} = gakudan_checkpointer:load_snapshot(H, RunId),
    Before = erlang:system_info(atom_count),
    ?assertEqual({error, snapshot_tampered}, gakudan_checkpointer:load_snapshot(H, RunId)),
    ?assertEqual(Before, erlang:system_info(atom_count)).

ckpt_moved_blob_refused(_Config) ->
    H = checkpointer(),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"run-a", running)),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"run-b", idle)),
    #{command := update} = kura_db:query(
        ?REPO,
        ~"""
        UPDATE gakudan_runs SET data = a.data, mac = a.mac
        FROM gakudan_runs a WHERE a.run_id = 'run-a' AND gakudan_runs.run_id = 'run-b'
        """,
        []
    ),
    ?assertMatch({ok, _}, gakudan_checkpointer:load_snapshot(H, ~"run-a")),
    ?assertEqual({error, snapshot_tampered}, gakudan_checkpointer:load_snapshot(H, ~"run-b")).

ckpt_oversized_blob_refused(_Config) ->
    H = checkpointer(#{max_bytes => 4096}),
    RunId = ~"run-big",
    Big = (snapshot(RunId, running))#{kv => #{pad => binary:copy(~"x", 8192)}},
    ?assertMatch({error, {snapshot_too_large, _}}, gakudan_checkpointer:save_snapshot(H, Big)),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, running)),
    ok = set_column(~"gakudan_runs", ~"data", binary:copy(~"x", 8192), ~"run_id", RunId),
    ?assertEqual({error, snapshot_tampered}, gakudan_checkpointer:load_snapshot(H, RunId)).

ckpt_step_and_tool_result_tampered(_Config) ->
    H = checkpointer(),
    RunId = ~"run-records",
    ok = gakudan_checkpointer:save_step(H, step(RunId, ~"s-1")),
    ok = gakudan_checkpointer:save_tool_result(H, tool_result(RunId, ~"t-1")),
    ?assertMatch({ok, _}, gakudan_checkpointer:load_step(H, RunId, ~"s-1")),
    ?assertMatch({ok, _}, gakudan_checkpointer:load_tool_result(H, RunId, ~"t-1")),
    ?assertEqual({error, step_tampered}, gakudan_checkpointer:load_step(H, ~"other", ~"s-1")),
    Forged = term_to_binary((tool_result(RunId, ~"t-1"))#{output => ~"forged"}),
    ok = set_column(~"gakudan_tool_results", ~"data", Forged, ~"tool_step_id", ~"t-1"),
    ?assertEqual(
        {error, tool_result_tampered}, gakudan_checkpointer:load_tool_result(H, RunId, ~"t-1")
    ),
    ok = set_column(
        ~"gakudan_steps", ~"data", term_to_binary(step(RunId, ~"s-2")), ~"step_id", ~"s-1"
    ),
    ?assertEqual({error, step_tampered}, gakudan_checkpointer:load_step(H, RunId, ~"s-1")).

ckpt_legacy_refused_until_sealed(_Config) ->
    H = checkpointer(),
    {gakudan_checkpointer_kura, State} = H,
    RunId = ~"run-legacy",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, running)),
    ok = gakudan_checkpointer:save_step(H, step(RunId, ~"s-1")),
    ok = gakudan_checkpointer:save_tool_result(H, tool_result(RunId, ~"t-1")),
    [
        #{command := update} = kura_db:query(?REPO, <<"UPDATE ", T/binary, " SET mac = NULL">>, [])
     || T <- [~"gakudan_runs", ~"gakudan_steps", ~"gakudan_tool_results"]
    ],
    ?assertEqual({error, snapshot_unauthenticated}, gakudan_checkpointer:load_snapshot(H, RunId)),
    ?assertEqual({error, step_unauthenticated}, gakudan_checkpointer:load_step(H, RunId, ~"s-1")),
    ?assertEqual(
        {ok, #{snapshot => 1, step => 1, tool_result => 1, skipped => []}},
        gakudan_checkpointer_kura:seal_legacy(State)
    ),
    ?assertMatch({ok, #{run_id := RunId}}, gakudan_checkpointer:load_snapshot(H, RunId)),
    ?assertMatch({ok, _}, gakudan_checkpointer:load_step(H, RunId, ~"s-1")),
    ?assertMatch({ok, _}, gakudan_checkpointer:load_tool_result(H, RunId, ~"t-1")),
    ?assertEqual(
        {ok, #{snapshot => 0, step => 0, tool_result => 0, skipped => []}},
        gakudan_checkpointer_kura:seal_legacy(State)
    ).

resumer_skips_tampered_run(_Config) ->
    H = checkpointer(),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"run-good", running)),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"run-bad", running)),
    ok = set_column(~"gakudan_runs", ~"data", poison(100), ~"run_id", ~"run-bad"),
    application:set_env(gakudan, default_checkpointer, {gakudan_checkpointer_kura, ckpt_opts()}),
    Self = self(),
    Ref = make_ref(),
    telemetry:attach_many(
        {?MODULE, Ref},
        [[gakudan, resume, succeeded], [gakudan, resume, failed]],
        fun(Event, _M, Meta, _C) -> Self ! {resume, lists:last(Event), Meta} end,
        undefined
    ),
    try
        {ok, _} = application:ensure_all_started(gakudan),
        Seen = [
            receive
                {resume, Outcome, #{run_id := Id} = Meta} ->
                    {Id, Outcome, maps:get(reason, Meta, none)}
            after 5000 -> ct:fail(resumer_silent)
            end
         || _ <- [1, 2]
        ],
        ?assertEqual(
            [{~"run-bad", failed, snapshot_tampered}, {~"run-good", succeeded, none}],
            lists:sort(Seen)
        ),
        ?assert(is_pid(whereis(gakudan_runs_resumer))),
        ?assertMatch({error, not_found}, gakudan_registry:lookup(~"run-bad"))
    after
        telemetry:detach({?MODULE, Ref})
    end.

lease_claim_skips_tampered_run(_Config) ->
    H = checkpointer(),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"L-good", idle)),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"L-bad", idle)),
    ok = set_column(~"gakudan_runs", ~"mac", binary:copy(~"0", 64), ~"run_id", ~"L-bad"),
    {ok, Claimed} = gakudan_checkpointer:claim_runs(H, ~"node-a", #{
        lease_ttl_ms => 60000, limit => 10
    }),
    ?assertEqual([~"L-good"], [maps:get(run_id, S) || S <- Claimed]),
    #{rows := [#{owner_id := Owner}]} = kura_db:query(
        ?REPO, ~"SELECT owner_id FROM gakudan_runs WHERE run_id = 'L-bad'", []
    ),
    ?assertEqual(null, Owner).

%%----------------------------------------------------------------------
%% Audit (gakudan_audit_kura) - hash-chained, tamper-evident
%%----------------------------------------------------------------------

audit_record_and_list(_Config) ->
    {ok, S} = gakudan_audit_kura:init(#{repo => ?REPO}),
    RunId = ~"run-audit-list",
    ok = gakudan_audit_kura:record(S, audit_event(run_started, RunId)),
    ok = gakudan_audit_kura:record(S, audit_event(guardrail_allow, RunId)),
    ok = gakudan_audit_kura:record(S, audit_event(run_stopped, RunId)),
    {ok, Events} = gakudan_audit_kura:list(S, RunId),
    ?assertEqual(3, length(Events)),
    Types = lists:sort([maps:get(type, E) || E <- Events]),
    ?assertEqual([guardrail_allow, run_started, run_stopped], Types),
    ?assert(lists:all(fun(E) -> maps:get(run_id, E) =:= RunId end, Events)).

audit_verify_intact_chain(_Config) ->
    {ok, S} = gakudan_audit_kura:init(#{repo => ?REPO}),
    RunId = ~"run-audit-ok",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    ?assertEqual(ok, gakudan_audit_kura:verify(S, RunId)).

audit_tamper_breaks_chain(_Config) ->
    {ok, S} = gakudan_audit_kura:init(#{repo => ?REPO}),
    RunId = ~"run-audit-tamper",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    ?assertEqual(ok, gakudan_audit_kura:verify(S, RunId)),
    %% Delete a middle row out from under the chain: the next row's prev-link
    %% no longer matches, so the chain must report tampering.
    #{command := delete} = kura_db:query(
        ?REPO,
        ~"DELETE FROM gakudan_audit WHERE run_id = $1 AND type = $2",
        [RunId, ~"guardrail_allow"]
    ),
    ?assertMatch({tampered, [_ | _]}, gakudan_audit_kura:verify(S, RunId)).

%%----------------------------------------------------------------------
%% Resumer (gakudan_runs_resumer) reading active runs from kura
%%----------------------------------------------------------------------

resumer_respawns_active_run(_Config) ->
    RunId = ~"run-resume",
    %% Seed a running snapshot into Postgres, then boot gakudan: the resumer
    %% must read it back from kura (list_active -> load_snapshot) and respawn
    %% the run's supervision tree.
    H = checkpointer(),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, running)),
    application:set_env(
        gakudan, default_checkpointer, {gakudan_checkpointer_kura, ckpt_opts()}
    ),
    Self = self(),
    Ref = make_ref(),
    telemetry:attach_many(
        {?MODULE, Ref},
        [[gakudan, resume, succeeded], [gakudan, resume, failed]],
        fun(Event, _M, Meta, _C) -> Self ! {resume, lists:last(Event), Meta} end,
        undefined
    ),
    try
        {ok, _} = application:ensure_all_started(gakudan),
        receive
            {resume, succeeded, #{run_id := RunId}} ->
                ?assertMatch({ok, _}, gakudan_registry:lookup(RunId));
            {resume, failed, #{run_id := RunId, reason := Reason}} ->
                ct:fail({resume_failed, Reason})
        after 5000 ->
            ct:fail("resumer did not act on the active run from kura")
        end
    after
        telemetry:detach({?MODULE, Ref})
    end.

%%----------------------------------------------------------------------
%% Run leasing (ADR 0023). Lease expiry is second-resolution (utc_datetime),
%% so expiry tests claim with a 1ms TTL and sleep past a second boundary.
%%----------------------------------------------------------------------

lease_claim_and_contention(_Config) ->
    H = checkpointer(),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"L1", idle)),
    {ok, Claimed} = gakudan_checkpointer:claim_runs(H, ~"node-a", #{
        lease_ttl_ms => 60000, limit => 10
    }),
    ?assertEqual([~"L1"], [maps:get(run_id, S) || S <- Claimed]),
    %% A freshly-leased run cannot be stolen by another owner.
    ?assertEqual(
        {ok, []},
        gakudan_checkpointer:claim_runs(H, ~"node-b", #{lease_ttl_ms => 60000, limit => 10})
    ).

lease_expiry_reclaim(_Config) ->
    H = checkpointer(),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"L2", running)),
    {ok, [_]} = gakudan_checkpointer:claim_runs(H, ~"node-a", #{lease_ttl_ms => 1, limit => 10}),
    timer:sleep(2200),
    {ok, Reclaimed} = gakudan_checkpointer:claim_runs(H, ~"node-b", #{
        lease_ttl_ms => 60000, limit => 10
    }),
    ?assertEqual([~"L2"], [maps:get(run_id, S) || S <- Reclaimed]).

lease_fenced_write(_Config) ->
    H = checkpointer(),
    RunId = ~"L3",
    ok = gakudan_checkpointer:save_snapshot(H, owned_snapshot(RunId, running, ~"node-a", 1)),
    timer:sleep(2200),
    {ok, [_]} = gakudan_checkpointer:claim_runs(H, ~"node-b", #{lease_ttl_ms => 60000, limit => 10}),
    %% The old owner's write is refused; the new owner's succeeds.
    ?assertEqual(
        {error, lease_lost},
        gakudan_checkpointer:save_snapshot(H, owned_snapshot(RunId, idle, ~"node-a", 60000))
    ),
    ?assertEqual(
        ok,
        gakudan_checkpointer:save_snapshot(H, owned_snapshot(RunId, idle, ~"node-b", 60000))
    ).

lease_renew_holds(_Config) ->
    H = checkpointer(),
    RunId = ~"L4",
    ok = gakudan_checkpointer:save_snapshot(H, owned_snapshot(RunId, running, ~"node-a", 1)),
    timer:sleep(1100),
    %% A renews before B can steal.
    ?assertEqual({ok, [RunId]}, gakudan_checkpointer:renew_leases(H, ~"node-a", [RunId], 60000)),
    ?assertEqual(
        {ok, []},
        gakudan_checkpointer:claim_runs(H, ~"node-b", #{lease_ttl_ms => 60000, limit => 10})
    ),
    %% Renewing a run owned by someone else holds nothing.
    ?assertEqual({ok, []}, gakudan_checkpointer:renew_leases(H, ~"node-b", [RunId], 60000)).

lease_release_frees(_Config) ->
    H = checkpointer(),
    RunId = ~"L5",
    ok = gakudan_checkpointer:save_snapshot(H, owned_snapshot(RunId, running, ~"node-a", 60000)),
    ?assertEqual(
        {ok, []},
        gakudan_checkpointer:claim_runs(H, ~"node-b", #{lease_ttl_ms => 60000, limit => 10})
    ),
    ok = gakudan_checkpointer:release_run(H, ~"node-a", RunId),
    {ok, Claimed} = gakudan_checkpointer:claim_runs(H, ~"node-b", #{
        lease_ttl_ms => 60000, limit => 10
    }),
    ?assertEqual([RunId], [maps:get(run_id, S) || S <- Claimed]).

lease_owned_insert(_Config) ->
    H = checkpointer(),
    RunId = ~"L6",
    %% A run started under leasing: its first save is an owner-tagged insert
    %% (no prior row), which must land with the owner set.
    ok = gakudan_checkpointer:save_snapshot(H, owned_snapshot(RunId, running, ~"node-a", 60000)),
    {ok, Loaded} = gakudan_checkpointer:load_snapshot(H, RunId),
    ?assertEqual(running, maps:get(status, Loaded)),
    ?assertEqual(
        {ok, []},
        gakudan_checkpointer:claim_runs(H, ~"node-b", #{lease_ttl_ms => 60000, limit => 10})
    ).

%%----------------------------------------------------------------------
%% Helpers
%%----------------------------------------------------------------------

checkpointer() ->
    checkpointer(#{}).

checkpointer(Extra) ->
    {ok, H} = gakudan_checkpointer:init(gakudan_checkpointer_kura, maps:merge(ckpt_opts(), Extra)),
    H.

ckpt_opts() ->
    #{repo => ?REPO, key => {?MODULE, ckpt_key}}.

ckpt_key() -> binary:copy(~"c", 32).

step(RunId, StepId) ->
    #{
        run_id => RunId,
        step_id => StepId,
        agent_id => agent_a,
        turn => 1,
        request => #{messages => []},
        response => #{content => []},
        usage => #{input_tokens => 1, output_tokens => 1},
        inserted_at => erlang:system_time(millisecond)
    }.

tool_result(RunId, ToolStepId) ->
    #{
        run_id => RunId,
        tool_step_id => ToolStepId,
        agent_id => agent_a,
        turn => 1,
        tool_name => ~"echo",
        output => ~"ok",
        inserted_at => erlang:system_time(millisecond)
    }.

set_column(Table, Column, Value, Where, Id) ->
    SQL = iolist_to_binary([
        ~"UPDATE ", Table, ~" SET ", Column, ~" = $1 WHERE ", Where, ~" = $2"
    ]),
    #{command := update} = kura_db:query(?REPO, SQL, [Value, Id]),
    ok.

poison(N) ->
    Atoms = [
        begin
            Name = iolist_to_binary(
                io_lib:format("gakudan_ckpt_poison_~b_~b", [I, rand:uniform(1 bsl 40)])
            ),
            <<118, (byte_size(Name)):16, Name/binary>>
        end
     || I <- lists:seq(1, N)
    ],
    iolist_to_binary([<<131, 116, 1:32, 100, 0, 1, $k, 108, N:32>>, Atoms, <<106>>]).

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
        last_step => 0,
        blackboard => [],
        kv => #{},
        router_state => undefined,
        statem_state => Status,
        turn => 0,
        updated_at => erlang:system_time(millisecond)
    }.

owned_snapshot(RunId, Status, Owner, TtlMs) ->
    (snapshot(RunId, Status))#{owner => Owner, lease_ttl_ms => TtlMs}.

audit_event(Type, RunId) ->
    #{
        type => Type,
        run_id => RunId,
        timestamp => erlang:system_time(millisecond),
        actor => #{id => ~"actor-1", tenant => ~"tenant-1"},
        agent_id => agent_a,
        turn => 1
    }.

chain_types() ->
    [run_started, guardrail_allow, guardrail_block, run_stopped].

%%----------------------------------------------------------------------
%% Schema management (apply gakudan's migrations to the test DB)
%%----------------------------------------------------------------------

%% Wait for the database to accept queries (it may still be starting in CI),
%% so a slow container never turns into a false skip.
wait_for_db(0) ->
    db_reachable();
wait_for_db(N) ->
    case db_reachable() of
        true ->
            true;
        false ->
            timer:sleep(1000),
            wait_for_db(N - 1)
    end.

db_reachable() ->
    try kura_db:query(?REPO, ~"SELECT 1", []) of
        #{} -> true;
        _ -> false
    catch
        _:_ -> false
    end.

reset_schema() ->
    _ = kura_db:query(
        ?REPO,
        ~"DROP TABLE IF EXISTS gakudan_audit, gakudan_steps, gakudan_tool_results, gakudan_runs, schema_migrations CASCADE",
        []
    ),
    apply_migrations().

truncate_all() ->
    _ = kura_db:query(
        ?REPO,
        ~"TRUNCATE gakudan_audit, gakudan_steps, gakudan_tool_results, gakudan_runs",
        []
    ),
    ok.

apply_migrations() ->
    lists:foreach(
        fun({_Version, Module}) ->
            lists:foreach(
                fun(Op) ->
                    SQL = kura_migrator:compile_operation(?REPO, Op),
                    #{} = kura_db:query(?REPO, SQL, [])
                end,
                Module:up()
            )
        end,
        migration_modules()
    ).

migration_modules() ->
    _ = application:load(gakudan),
    {ok, Modules} = application:get_key(gakudan, modules),
    lists:sort(lists:filtermap(fun migration_version/1, Modules)).

migration_version(Module) ->
    case re:run(atom_to_list(Module), "^m([0-9]{14})_", [{capture, [1], list}]) of
        {match, [Version]} -> {true, {list_to_integer(Version), Module}};
        nomatch -> false
    end.
