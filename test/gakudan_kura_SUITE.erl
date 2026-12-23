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

-export([audit_key/0, forged_key/0, ckpt_key/0, other_key/0]).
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
    ckpt_default_max_bytes/1,
    ckpt_status_mismatch_refused/1,
    ckpt_rolled_back_refused/1,
    ckpt_fanout_steps_not_rollback/1,
    ckpt_load_errors_propagate/1,
    ckpt_seal_scoped_to_runs/1,
    resumer_refuses_rolled_back_run/1,
    lease_claim_not_starved_by_refused_rows/1,
    lease_resume_refuses_terminal/1,
    audit_record_and_list/1,
    audit_verify_intact_chain/1,
    audit_tamper_breaks_chain/1,
    audit_same_ms_events_verify_clean/1,
    audit_concurrent_writers_verify_clean/1,
    audit_rewrite_without_key_detected/1,
    audit_malicious_data_no_atom_leak/1,
    audit_legacy_rows_unverifiable/1,
    audit_null_seq_rewrite_detected/1,
    audit_sealed_legacy_run_verifies/1,
    audit_seal_refuses_keyed_run/1,
    audit_concurrent_first_writes/1,
    audit_empty_run_not_found/1,
    audit_oversized_row_is_tampered/1,
    audit_tampered_head_refuses_append/1,
    audit_append_emits_telemetry/1,
    audit_long_chain_pages/1,
    audit_unexpected_column_value_is_tampered/1,
    audit_read_failed/1,
    audit_max_rows/1,
    audit_default_max_rows/1,
    audit_seal_refuses_rewrite/1,
    audit_seal_refuses_previously_keyed/1,
    audit_seal_checks_inventory/1,
    audit_write_during_seal/1,

    resumer_respawns_active_run/1,
    lease_claim_and_contention/1,
    lease_expiry_reclaim/1,
    lease_fenced_write/1,
    lease_renew_holds/1,
    lease_release_frees/1,
    lease_owned_insert/1,
    lease_reclaim_after_loss/1,
    lease_late_renew_keeps_run/1,
    lease_handover_after_slow_stop/1,
    ckpt_wrong_key_skips/1,
    claim_not_starved_by_large_junk/1,
    claim_read_budget/1,
    claim_time_bound/1,
    claim_oversized_refused_unread/1,
    claim_refusal_self_heals/1,
    ckpt_rollback_turn_column_edit/1,
    ckpt_seal_inventory_mismatch/1,
    statem_restart_tampered_stops/1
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
        ckpt_default_max_bytes,
        ckpt_status_mismatch_refused,
        ckpt_rolled_back_refused,
        ckpt_fanout_steps_not_rollback,
        ckpt_load_errors_propagate,
        ckpt_seal_scoped_to_runs,
        resumer_refuses_rolled_back_run,
        lease_claim_not_starved_by_refused_rows,
        lease_resume_refuses_terminal,
        audit_record_and_list,
        audit_verify_intact_chain,
        audit_tamper_breaks_chain,
        audit_same_ms_events_verify_clean,
        audit_concurrent_writers_verify_clean,
        audit_rewrite_without_key_detected,
        audit_malicious_data_no_atom_leak,
        audit_legacy_rows_unverifiable,
        audit_null_seq_rewrite_detected,
        audit_sealed_legacy_run_verifies,
        audit_seal_refuses_keyed_run,
        audit_concurrent_first_writes,
        audit_empty_run_not_found,
        audit_oversized_row_is_tampered,
        audit_tampered_head_refuses_append,
        audit_append_emits_telemetry,
        audit_long_chain_pages,
        audit_unexpected_column_value_is_tampered,
        audit_read_failed,
        audit_max_rows,
        audit_default_max_rows,
        audit_seal_refuses_rewrite,
        audit_seal_refuses_previously_keyed,
        audit_seal_checks_inventory,
        audit_write_during_seal,

        resumer_respawns_active_run,
        lease_claim_and_contention,
        lease_expiry_reclaim,
        lease_fenced_write,
        lease_renew_holds,
        lease_release_frees,
        lease_owned_insert,
        lease_reclaim_after_loss,
        lease_late_renew_keeps_run,
        lease_handover_after_slow_stop,
        ckpt_wrong_key_skips,
        claim_not_starved_by_large_junk,
        claim_read_budget,
        claim_time_bound,
        claim_oversized_refused_unread,
        claim_refusal_self_heals,
        ckpt_rollback_turn_column_edit,
        ckpt_seal_inventory_mismatch,
        statem_restart_tampered_stops
    ].

%%----------------------------------------------------------------------
%% Suite setup: real Postgres or skip
%%----------------------------------------------------------------------

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(kura),
    {ok, _} = application:ensure_all_started(kura_postgres),
    ok = gakudan_test_repo:start(),
    case gakudan_test_repo:wait_for_db(15) of
        true ->
            gakudan_test_repo:reset_schema(),
            Config;
        false ->
            {skip, postgres_unreachable}
    end.

end_per_suite(_Config) ->
    _ = application:stop(gakudan),
    ok.

init_per_testcase(_Case, Config) ->
    gakudan_test_repo:truncate_all(),
    Config.

end_per_testcase(_Case, _Config) ->
    _ = application:stop(gakudan),
    application:unset_env(gakudan, lease),
    persistent_term:erase({gakudan_lease, owner_id}),
    persistent_term:erase({gakudan_lease, settings}),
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
        output => #{ok => true},
        inserted_at => erlang:system_time(millisecond)
    },
    ok = gakudan_checkpointer:save_tool_result(H, Rec),
    {ok, Loaded} = gakudan_checkpointer:load_tool_result(H, RunId, ~"tool-1"),
    ?assertEqual(~"tool-1", maps:get(tool_step_id, Loaded)),
    ?assertEqual(~"echo", maps:get(tool_name, Loaded)),
    ?assertEqual(#{ok => true}, maps:get(output, Loaded)).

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
    ok = set_column(~"gakudan_runs", ~"data", snapshot_poison(20_000), ~"run_id", RunId),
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
    ok = gakudan_checkpointer:save_snapshot(H, (snapshot(RunId, running))#{turn => 1}),
    ok = gakudan_checkpointer:save_step(H, step(RunId, ~"s-1")),
    ok = gakudan_checkpointer:save_tool_result(H, tool_result(RunId, ~"t-1")),
    [
        #{command := update} = kura_db:query(?REPO, <<"UPDATE ", T/binary, " SET mac = NULL">>, [])
     || T <- [~"gakudan_runs", ~"gakudan_steps", ~"gakudan_tool_results"]
    ],
    #{command := update} = kura_db:query(?REPO, ~"UPDATE gakudan_runs SET key_id = NULL", []),
    ?assertEqual({error, snapshot_unauthenticated}, gakudan_checkpointer:load_snapshot(H, RunId)),
    ?assertEqual({error, step_unauthenticated}, gakudan_checkpointer:load_step(H, RunId, ~"s-1")),
    {ok, Inventory} = gakudan_checkpointer_kura:inventory(#{repo => ?REPO}, [RunId, ~"run-none"]),
    ?assertEqual([RunId], maps:keys(Inventory)),
    ?assertEqual(
        {ok, #{
            sealed => [{snapshot, RunId}, {step, ~"s-1"}, {tool_result, ~"t-1"}],
            skipped => [],
            refused => []
        }},
        gakudan_checkpointer_kura:seal_legacy(State, Inventory)
    ),
    ?assertMatch({ok, #{run_id := RunId}}, gakudan_checkpointer:load_snapshot(H, RunId)),
    ?assertMatch({ok, _}, gakudan_checkpointer:load_step(H, RunId, ~"s-1")),
    ?assertMatch({ok, _}, gakudan_checkpointer:load_tool_result(H, RunId, ~"t-1")),
    #{rows := [#{key_id := KeyId}]} = kura_db:query(?REPO, ~"SELECT key_id FROM gakudan_runs", []),
    ?assertEqual(gakudan_key:key_id(ckpt_key()), KeyId),
    ?assertEqual(
        {ok, #{sealed => [], skipped => [], refused => []}},
        gakudan_checkpointer_kura:seal_legacy(State, Inventory)
    ).

resumer_skips_tampered_run(_Config) ->
    H = checkpointer(),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"run-good", running)),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"run-bad", running)),
    ok = set_column(~"gakudan_runs", ~"data", snapshot_poison(100), ~"run_id", ~"run-bad"),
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
    #{rows := [#{owner_id := Owner, mac := Mac, lease_expires_at := Until}]} = kura_db:query(
        ?REPO,
        ~"SELECT owner_id, mac, lease_expires_at FROM gakudan_runs WHERE run_id = 'L-bad'",
        []
    ),
    ?assertEqual(~"!refused", Owner),
    ?assertEqual(binary:copy(~"0", 64), Mac),
    {{Year, _, _}, _} = Until,
    ?assert(Year < 9999),
    ?assertMatch(
        {ok, #{status := idle}},
        gakudan_checkpointer:load_snapshot(H, ~"L-good")
    ),
    ?assertEqual(
        {ok, []},
        gakudan_checkpointer:claim_runs(H, ~"node-b", #{lease_ttl_ms => 60000, limit => 10})
    ).

lease_claim_not_starved_by_refused_rows(_Config) ->
    H = checkpointer(),
    Bad = [~"P-bad1", ~"P-bad2"],
    [ok = gakudan_checkpointer:save_snapshot(H, snapshot(Id, idle)) || Id <- Bad],
    [ok = set_column(~"gakudan_runs", ~"mac", binary:copy(~"0", 64), ~"run_id", Id) || Id <- Bad],
    #{command := update} = kura_db:query(
        ?REPO,
        ~"UPDATE gakudan_runs SET updated_at = now() - interval '1 hour' WHERE run_id LIKE 'P-bad%'",
        []
    ),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"P-good", idle)),
    {ok, Claimed} = gakudan_checkpointer:claim_runs(H, ~"node-a", #{
        lease_ttl_ms => 60000, limit => 2
    }),
    ?assertEqual([~"P-good"], [maps:get(run_id, S) || S <- Claimed]).

lease_resume_refuses_terminal(_Config) ->
    ?assertEqual(ok, gakudan_checkpointer:resumable(snapshot(~"T", idle))),
    ?assertEqual(
        {error, snapshot_terminal}, gakudan_checkpointer:resumable(snapshot(~"T", completed))
    ),
    ?assertEqual(
        {error, snapshot_terminal},
        gakudan_checkpointer:resumable(snapshot(~"T", {error, resume_failed}))
    ).

ckpt_default_max_bytes(_Config) ->
    ?assertMatch(
        {ok, #{max_bytes := 8388608}}, gakudan_checkpointer_kura:init(ckpt_opts())
    ).

ckpt_status_mismatch_refused(_Config) ->
    H = checkpointer(),
    RunId = ~"run-status",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, completed)),
    ok = set_column(~"gakudan_runs", ~"status", ~"running", ~"run_id", RunId),
    ?assertEqual(
        {error, snapshot_status_mismatch}, gakudan_checkpointer:load_snapshot(H, RunId)
    ).

ckpt_rolled_back_refused(_Config) ->
    H = checkpointer(),
    RunId = ~"run-rollback",
    Old = snapshot(RunId, running),
    ok = gakudan_checkpointer:save_snapshot(H, Old),
    #{rows := [#{data := OldData, mac := OldMac}]} = kura_db:query(
        ?REPO, ~"SELECT data, mac FROM gakudan_runs WHERE run_id = $1", [RunId]
    ),
    ok = gakudan_checkpointer:save_step(H, (step(RunId, ~"s-1"))#{turn => 1}),
    ok = gakudan_checkpointer:save_snapshot(H, Old#{turn => 1, last_step => 1}),
    ?assertMatch({ok, #{turn := 1}}, gakudan_checkpointer:load_snapshot(H, RunId)),
    ok = set_column(~"gakudan_runs", ~"data", OldData, ~"run_id", RunId),
    ok = set_column(~"gakudan_runs", ~"mac", OldMac, ~"run_id", RunId),
    ?assertEqual({error, snapshot_rolled_back}, gakudan_checkpointer:load_snapshot(H, RunId)),
    {ok, []} = gakudan_checkpointer:claim_runs(H, ~"node-a", #{lease_ttl_ms => 60000, limit => 10}),
    #{rows := [#{owner_id := Owner}]} = kura_db:query(
        ?REPO, ~"SELECT owner_id FROM gakudan_runs WHERE run_id = $1", [RunId]
    ),
    ?assertEqual(~"!refused", Owner).

ckpt_fanout_steps_not_rollback(_Config) ->
    H = checkpointer(),
    RunId = ~"run-fanout",
    Snap = (snapshot(RunId, running))#{turn => 2, fanout => #{base => 2, agents => [a, b]}},
    ok = gakudan_checkpointer:save_snapshot(H, Snap),
    ok = gakudan_checkpointer:save_step(H, (step(RunId, ~"s-3"))#{turn => 3}),
    ok = gakudan_checkpointer:save_step(H, (step(RunId, ~"s-4"))#{turn => 4}),
    ok = gakudan_checkpointer:save_step(H, (step(RunId, ~"s-9"))#{turn => 9}),
    ok = set_column(~"gakudan_steps", ~"mac", binary:copy(~"0", 64), ~"step_id", ~"s-9"),
    ?assertMatch({ok, #{turn := 2}}, gakudan_checkpointer:load_snapshot(H, RunId)),
    ok = gakudan_checkpointer:save_step(H, (step(RunId, ~"s-5"))#{turn => 5}),
    ?assertEqual({error, snapshot_rolled_back}, gakudan_checkpointer:load_snapshot(H, RunId)).

ckpt_load_errors_propagate(_Config) ->
    H = checkpointer(),
    RunId = ~"run-load-error",
    ok = gakudan_checkpointer:save_step(H, step(RunId, ~"s-1")),
    ok = gakudan_checkpointer:save_tool_result(H, tool_result(RunId, ~"t-1")),
    ?assertEqual({error, not_found}, gakudan_checkpointer:load_step(H, RunId, ~"s-none")),
    ?assertEqual({error, not_found}, gakudan_checkpointer:load_tool_result(H, RunId, ~"t-none")),
    Rename = fun(From, To) ->
        #{command := _} = kura_db:query(
            ?REPO, iolist_to_binary([~"ALTER TABLE ", From, ~" RENAME TO ", To]), []
        )
    end,
    Rename(~"gakudan_steps", ~"gakudan_steps_away"),
    Rename(~"gakudan_tool_results", ~"gakudan_tool_results_away"),
    try
        ?assertMatch({error, _}, gakudan_checkpointer:load_step(H, RunId, ~"s-1")),
        ?assertNotEqual({error, not_found}, gakudan_checkpointer:load_step(H, RunId, ~"s-1")),
        ?assertMatch({error, _}, gakudan_checkpointer:load_tool_result(H, RunId, ~"t-1")),
        ?assertNotEqual(
            {error, not_found}, gakudan_checkpointer:load_tool_result(H, RunId, ~"t-1")
        )
    after
        Rename(~"gakudan_steps_away", ~"gakudan_steps"),
        Rename(~"gakudan_tool_results_away", ~"gakudan_tool_results")
    end.

ckpt_seal_scoped_to_runs(_Config) ->
    H = checkpointer(),
    {gakudan_checkpointer_kura, State} = H,
    [ok = gakudan_checkpointer:save_snapshot(H, snapshot(Id, idle)) || Id <- [~"S-1", ~"S-2"]],
    ok = gakudan_checkpointer:save_step(H, step(~"S-2", ~"s-1")),
    [
        #{command := update} = kura_db:query(?REPO, <<"UPDATE ", T/binary, " SET mac = NULL">>, [])
     || T <- [~"gakudan_runs", ~"gakudan_steps"]
    ],
    {ok, Inventory} = gakudan_checkpointer_kura:inventory(#{repo => ?REPO}, [~"S-1"]),
    ?assertEqual(
        {ok, #{sealed => [{snapshot, ~"S-1"}], skipped => [], refused => []}},
        gakudan_checkpointer_kura:seal_legacy(State, Inventory)
    ),
    ?assertMatch({ok, _}, gakudan_checkpointer:load_snapshot(H, ~"S-1")),
    ?assertEqual(
        {error, snapshot_unauthenticated}, gakudan_checkpointer:load_snapshot(H, ~"S-2")
    ),
    [
        ?assertEqual(
            {error, {bad_inventory, Bad}},
            gakudan_checkpointer_kura:seal_legacy(State, gakudan_test_typing:ill_typed(Bad))
        )
     || Bad <- [#{}, [~"S-2"], #{~"S-2" => 1}, #{"S-2" => ~"d"}]
    ].

ckpt_seal_inventory_mismatch(_Config) ->
    H = checkpointer(),
    {gakudan_checkpointer_kura, State} = H,
    RunId = ~"run-seal-edit",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, idle)),
    ok = gakudan_checkpointer:save_step(H, step(RunId, ~"s-1")),
    [
        #{command := update} = kura_db:query(?REPO, <<"UPDATE ", T/binary, " SET mac = NULL">>, [])
     || T <- [~"gakudan_runs", ~"gakudan_steps"]
    ],
    {ok, Inventory} = gakudan_checkpointer_kura:inventory(#{repo => ?REPO}, [RunId]),
    #{rows := [#{data := Data}]} = kura_db:query(
        ?REPO, ~"SELECT data FROM gakudan_steps WHERE step_id = 's-1'", []
    ),
    ok = set_column(~"gakudan_steps", ~"data", <<Data/binary, 0>>, ~"step_id", ~"s-1"),
    ?assertEqual(
        {ok, #{sealed => [], skipped => [], refused => [{RunId, inventory_mismatch}]}},
        gakudan_checkpointer_kura:seal_legacy(State, Inventory)
    ),
    #{rows := Macs} = kura_db:query(
        ?REPO,
        ~"SELECT mac FROM gakudan_runs UNION ALL SELECT mac FROM gakudan_steps",
        []
    ),
    ?assertEqual([null, null], [M || #{mac := M} <- Macs]),
    ?assertEqual(
        {error, snapshot_unauthenticated}, gakudan_checkpointer:load_snapshot(H, RunId)
    ),
    ok = set_column(~"gakudan_steps", ~"data", Data, ~"step_id", ~"s-1"),
    ?assertMatch(
        {ok, #{sealed := [_, _], refused := []}},
        gakudan_checkpointer_kura:seal_legacy(State, Inventory)
    ),
    ?assertEqual(
        {ok, #{sealed => [], skipped => [], refused => [{~"run-none", not_found}]}},
        gakudan_checkpointer_kura:seal_legacy(State, #{~"run-none" => ~"d"})
    ).

resumer_refuses_rolled_back_run(_Config) ->
    H = checkpointer(),
    RunId = ~"run-resume-rollback",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, running)),
    ok = gakudan_checkpointer:save_step(H, (step(RunId, ~"s-1"))#{turn => 3}),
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
        receive
            {resume, Outcome, #{run_id := RunId} = Meta} ->
                ?assertEqual({failed, snapshot_rolled_back}, {Outcome, maps:get(reason, Meta)})
        after 5000 -> ct:fail(resumer_silent)
        end,
        ?assertMatch({error, not_found}, gakudan_registry:lookup(RunId))
    after
        telemetry:detach({?MODULE, Ref})
    end.

%%----------------------------------------------------------------------
%% Audit (gakudan_audit_kura) - hash-chained, tamper-evident
%%----------------------------------------------------------------------

audit_record_and_list(_Config) ->
    S = audit_sink(),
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
    S = audit_sink(),
    RunId = ~"run-audit-ok",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    {ok, #{rows := 4, head := Head}} = gakudan_audit_kura:verify(S, RunId),
    #{rows := [#{row_hash := Head}]} = kura_db:query(
        ?REPO, ~"SELECT row_hash FROM gakudan_audit WHERE run_id = $1 AND seq = 4", [RunId]
    ).

audit_tamper_breaks_chain(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-tamper",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    ?assertMatch({ok, _}, gakudan_audit_kura:verify(S, RunId)),
    %% Delete a middle row out from under the chain: the next row's prev-link
    %% no longer matches, so the chain must report tampering.
    #{command := delete} = kura_db:query(
        ?REPO,
        ~"DELETE FROM gakudan_audit WHERE run_id = $1 AND type = $2",
        [RunId, ~"guardrail_allow"]
    ),
    ?assertMatch({tampered, [_ | _]}, gakudan_audit_kura:verify(S, RunId)).

audit_same_ms_events_verify_clean(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-same-ms",
    Ts = erlang:system_time(millisecond),
    Turns = lists:seq(1, 20),
    [
        ok = gakudan_audit_kura:record(S, (audit_event(guardrail_allow, RunId))#{
            timestamp => Ts, turn => T
        })
     || T <- Turns
    ],
    ?assertMatch({ok, #{rows := 20}}, gakudan_audit_kura:verify(S, RunId)),
    {ok, Events} = gakudan_audit_kura:list(S, RunId),
    ?assertEqual(Turns, [maps:get(turn, E) || E <- Events]).

audit_concurrent_writers_verify_clean(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-fanout",
    ok = gakudan_audit_kura:record(S, audit_event(run_started, RunId)),
    Parent = self(),
    Pids = [
        spawn_link(fun() ->
            Results = [
                gakudan_audit_kura:record(S, (audit_event(guardrail_allow, RunId))#{turn => W})
             || _ <- lists:seq(1, 5)
            ],
            Parent ! {done, self(), Results}
        end)
     || W <- lists:seq(1, 8)
    ],
    Results = lists:append([
        receive
            {done, Pid, R} -> R
        after 30_000 -> ct:fail({writer_stuck, Pid})
        end
     || Pid <- Pids
    ]),
    ?assertEqual(lists:duplicate(40, ok), Results),
    ?assertMatch({ok, #{rows := 41}}, gakudan_audit_kura:verify(S, RunId)),
    #{rows := Seqs} = kura_db:query(
        ?REPO, ~"SELECT seq FROM gakudan_audit WHERE run_id = $1 ORDER BY seq", [RunId]
    ),
    ?assertEqual(lists:seq(1, 41), [seq(R) || R <- Seqs]).

audit_rewrite_without_key_detected(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-rewrite",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    %% Replace the history with one where the block was an allow, every hash
    %% recomputed forward, as an attacker with write access but a guessed key
    %% would.
    {ok, Forger} = gakudan_audit_kura:init(#{repo => ?REPO, key => {?MODULE, forged_key}}),
    #{command := delete} = kura_db:query(
        ?REPO, ~"DELETE FROM gakudan_audit WHERE run_id = $1", [RunId]
    ),
    Forged = [run_started, guardrail_allow, guardrail_allow, run_stopped],
    [ok = gakudan_audit_kura:record(Forger, audit_event(T, RunId)) || T <- Forged],
    ?assertMatch({ok, _}, gakudan_audit_kura:verify(Forger, RunId)),
    ?assertMatch({tampered, [_, _, _, _]}, gakudan_audit_kura:verify(S, RunId)).

audit_malicious_data_no_atom_leak(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-poison",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    #{command := update} = kura_db:query(
        ?REPO,
        ~"UPDATE gakudan_audit SET data = $1 WHERE run_id = $2 AND type = 'guardrail_allow'",
        [audit_poison(20_000), RunId]
    ),
    Before = erlang:system_info(atom_count),
    {tampered, [Id]} = gakudan_audit_kura:verify(S, RunId),
    ?assertEqual({error, {tampered, [Id]}}, gakudan_audit_kura:list(S, RunId)),
    ?assertEqual(Before, erlang:system_info(atom_count)).

audit_legacy_rows_unverifiable(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-legacy",
    insert_legacy(RunId, ~"aud-0000000000001-legacy"),
    Allow = #{legacy => allow},
    ?assertEqual({tampered, [~"aud-0000000000001-legacy"]}, gakudan_audit_kura:verify(S, RunId)),
    ?assertEqual(
        {unverifiable, [~"aud-0000000000001-legacy"]}, gakudan_audit_kura:verify(S, RunId, Allow)
    ),
    ok = gakudan_audit_kura:record(S, audit_event(guardrail_allow, RunId)),
    ok = gakudan_audit_kura:record(S, audit_event(run_stopped, RunId)),
    ?assertEqual(
        {unverifiable, [~"aud-0000000000001-legacy"]}, gakudan_audit_kura:verify(S, RunId, Allow)
    ),
    ?assertMatch(
        {error, {tampered, [~"aud-0000000000001-legacy"]}}, gakudan_audit_kura:list(S, RunId)
    ),
    ?assertMatch({ok, [_, _, _]}, gakudan_audit_kura:list(S, RunId, Allow)),
    #{rows := [#{prev_hash := Prev}]} = kura_db:query(
        ?REPO, ~"SELECT prev_hash FROM gakudan_audit WHERE run_id = $1 AND seq = 1", [RunId]
    ),
    ?assertEqual(~"legacy-tail", Prev).

audit_null_seq_rewrite_detected(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-null-seq",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    %% Without the key, the forger passes the rows off as pre-upgrade legacy.
    #{command := update} = kura_db:query(
        ?REPO, ~"UPDATE gakudan_audit SET seq = NULL WHERE run_id = $1", [RunId]
    ),
    ?assertMatch({tampered, [_, _, _, _]}, gakudan_audit_kura:verify(S, RunId)),
    ?assertMatch({error, {tampered, [_, _, _, _]}}, gakudan_audit_kura:list(S, RunId)).

audit_sealed_legacy_run_verifies(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-seal",
    Ids = [~"aud-0000000000001-b", ~"aud-0000000000001-a", ~"aud-0000000000002-c"],
    [insert_legacy(RunId, Id) || Id <- Ids],
    ?assertMatch({tampered, [_, _, _]}, gakudan_audit_kura:verify(S, RunId)),
    {ok, Inventory} = gakudan_audit_kura:inventory(S, RunId),
    ?assertMatch(#{rows := 3, last_id := ~"aud-0000000000002-c"}, Inventory),
    ?assertEqual({ok, 3}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)),
    ?assertMatch({ok, #{rows := 3}}, gakudan_audit_kura:verify(S, RunId)),
    ok = gakudan_audit_kura:record(S, audit_event(run_resumed, RunId)),
    ?assertMatch({ok, #{rows := 4}}, gakudan_audit_kura:verify(S, RunId)),
    #{rows := Seqs} = kura_db:query(
        ?REPO, ~"SELECT id, seq FROM gakudan_audit WHERE run_id = $1 ORDER BY seq", [RunId]
    ),
    ?assertEqual(lists:sort(Ids), [Id || #{id := Id} <- lists:sublist(Seqs, 3)]),
    ?assertEqual({error, already_keyed}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)).

audit_seal_refuses_keyed_run(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-seal-keyed",
    Inventory = #{rows => 1, last_id => ~"aud-0000000000001-legacy", digest => ~"d"},
    ?assertEqual({error, not_found}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)),
    insert_legacy(RunId, ~"aud-0000000000001-legacy"),
    ok = gakudan_audit_kura:record(S, audit_event(run_resumed, RunId)),
    ?assertEqual({error, already_keyed}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)).

audit_concurrent_first_writes(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-first-race",
    Parent = self(),
    Go = make_ref(),
    Pids = [
        spawn_link(fun() ->
            receive
                Go -> ok
            end,
            Parent !
                {done, self(),
                    gakudan_audit_kura:record(S, (audit_event(run_started, RunId))#{turn => W})}
        end)
     || W <- lists:seq(1, 8)
    ],
    [P ! Go || P <- Pids],
    Results = [
        receive
            {done, P, R} -> R
        after 30_000 -> ct:fail({stuck, P})
        end
     || P <- Pids
    ],
    ?assertEqual(lists:duplicate(8, ok), Results),
    ?assertMatch({ok, #{rows := 8}}, gakudan_audit_kura:verify(S, RunId)).

audit_empty_run_not_found(_Config) ->
    S = audit_sink(),
    ?assertEqual({error, not_found}, gakudan_audit_kura:verify(S, ~"run-audit-none")),
    ?assertEqual({ok, []}, gakudan_audit_kura:list(S, ~"run-audit-none")).

audit_oversized_row_is_tampered(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-oversized",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    #{command := update} = kura_db:query(
        ?REPO,
        ~"UPDATE gakudan_audit SET data = $1 WHERE run_id = $2 AND seq = 2",
        [binary:copy(~"x", 2 * 1048576), RunId]
    ),
    {tampered, [Id]} = gakudan_audit_kura:verify(S, RunId),
    #{rows := [#{seq := 2}]} = kura_db:query(
        ?REPO, ~"SELECT seq FROM gakudan_audit WHERE id = $1", [Id]
    ),
    ?assertEqual({error, {tampered, [Id]}}, gakudan_audit_kura:list(S, RunId)).

audit_tampered_head_refuses_append(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-head",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    #{command := update} = kura_db:query(
        ?REPO,
        ~"UPDATE gakudan_audit SET type = 'guardrail_allow' WHERE run_id = $1 AND seq = 4",
        [RunId]
    ),
    Ref = make_ref(),
    Parent = self(),
    ok = telemetry:attach(
        {?MODULE, Ref},
        [gakudan, audit, chain_broken],
        fun(_Event, _Measurements, Meta, _) -> Parent ! {Ref, Meta} end,
        undefined
    ),
    try
        ?assertEqual(
            {error, chain_head_tampered},
            gakudan_audit_kura:record(S, audit_event(run_resumed, RunId))
        ),
        receive
            {Ref, Meta} ->
                ?assertEqual(#{run_id => RunId, reason => chain_head_tampered}, Meta)
        after 5_000 -> ct:fail(no_chain_broken_event)
        end
    after
        telemetry:detach({?MODULE, Ref})
    end.

audit_append_emits_telemetry(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-telemetry",
    Ref = make_ref(),
    Parent = self(),
    HandlerId = {?MODULE, Ref},
    ok = telemetry:attach(
        HandlerId,
        [gakudan, audit, appended],
        fun(_Event, Measurements, Meta, _) -> Parent ! {Ref, Measurements, Meta} end,
        undefined
    ),
    try
        [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
        Seen = [
            receive
                {Ref, #{seq := Seq}, #{run_id := RunId, row_hash := H}} -> {Seq, H}
            after 5_000 -> ct:fail(no_telemetry)
            end
         || _ <- chain_types()
        ],
        ?assertEqual([1, 2, 3, 4], [Seq || {Seq, _} <- Seen]),
        {ok, #{head := Head}} = gakudan_audit_kura:verify(S, RunId),
        ?assertMatch({4, Head}, lists:last(Seen))
    after
        telemetry:detach(HandlerId)
    end.

audit_long_chain_pages(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-long",
    Turns = lists:seq(1, 150),
    [
        ok = gakudan_audit_kura:record(S, (audit_event(guardrail_allow, RunId))#{turn => T})
     || T <- Turns
    ],
    ?assertMatch({ok, #{rows := 150}}, gakudan_audit_kura:verify(S, RunId)),
    {ok, Events} = gakudan_audit_kura:list(S, RunId),
    ?assertEqual(Turns, [maps:get(turn, E) || E <- Events]),
    #{command := update} = kura_db:query(
        ?REPO, ~"UPDATE gakudan_audit SET turn = 0 WHERE run_id = $1 AND seq = 130", [RunId]
    ),
    ?assertMatch({tampered, [_]}, gakudan_audit_kura:verify(S, RunId)).

audit_unexpected_column_value_is_tampered(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-infinity",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    #{command := update} = kura_db:query(
        ?REPO,
        ~"UPDATE gakudan_audit SET inserted_at = 'infinity' WHERE run_id = $1 AND type = $2",
        [RunId, ~"guardrail_allow"]
    ),
    ?assertMatch({tampered, [_]}, gakudan_audit_kura:verify(S, RunId)),
    ?assertMatch({error, {tampered, [_]}}, gakudan_audit_kura:list(S, RunId)).

audit_read_failed(_Config) ->
    S = (audit_sink())#{repo => gakudan_no_such_repo},
    ?assertMatch({error, {read_failed, error}}, gakudan_audit_kura:verify(S, ~"run-audit-x")),
    ?assertMatch({error, {read_failed, error}}, gakudan_audit_kura:list(S, ~"run-audit-x")).

audit_max_rows(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-max-rows",
    [
        ok = gakudan_audit_kura:record(S, (audit_event(guardrail_allow, RunId))#{turn => T})
     || T <- lists:seq(1, 70)
    ],
    ?assertMatch({ok, #{rows := 70}}, gakudan_audit_kura:verify(S, RunId, #{max_rows => 70})),
    ?assertEqual(
        {error, {too_many_rows, 69}}, gakudan_audit_kura:verify(S, RunId, #{max_rows => 69})
    ),
    ?assertEqual(
        {error, {too_many_rows, 10}}, gakudan_audit_kura:list(S, RunId, #{max_rows => 10})
    ),
    ?assertMatch({ok, [_ | _]}, gakudan_audit_kura:list(S, RunId, #{max_rows => 70})).

audit_seal_refuses_previously_keyed(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-downgraded",
    [ok = gakudan_audit_kura:record(S, audit_event(T, RunId)) || T <- chain_types()],
    #{rows := Rows} = kura_db:query(
        ?REPO, ~"SELECT id FROM gakudan_audit WHERE run_id = $1 ORDER BY seq", [RunId]
    ),
    [First | _] = Ids = [Id || #{id := Id} <- Rows],
    #{command := update} = kura_db:query(
        ?REPO, ~"UPDATE gakudan_audit SET seq = NULL WHERE run_id = $1", [RunId]
    ),
    {ok, Inventory} = gakudan_audit_kura:inventory(S, RunId),
    {error, {previously_keyed, Keyed}} = gakudan_audit_kura:seal_legacy(S, RunId, Inventory),
    ?assert(lists:member(Keyed, Ids)),
    %% With the first row edited too, the second still carries its keyed MAC.
    #{command := update} = kura_db:query(
        ?REPO, ~"UPDATE gakudan_audit SET turn = 9 WHERE id = $1", [First]
    ),
    {error, {previously_keyed, Other}} = gakudan_audit_kura:seal_legacy(S, RunId, Inventory),
    ?assertNotEqual(First, Other),
    ?assertMatch(
        {unverifiable, [_, _, _, _]}, gakudan_audit_kura:verify(S, RunId, #{legacy => allow})
    ).

audit_seal_checks_inventory(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-inventory",
    Ids = [~"aud-0000000000001-a", ~"aud-0000000000002-b"],
    [insert_legacy(RunId, Id) || Id <- Ids],
    {ok, Inventory} = gakudan_audit_kura:inventory(S, RunId),
    Found = {error, {inventory_mismatch, Inventory}},
    ?assertEqual(Found, gakudan_audit_kura:seal_legacy(S, RunId, Inventory#{rows := 3})),
    ?assertEqual(
        Found, gakudan_audit_kura:seal_legacy(S, RunId, Inventory#{last_id := hd(Ids)})
    ),
    ?assertEqual(Found, gakudan_audit_kura:seal_legacy(S, RunId, Inventory#{digest := ~"0"})),
    ?assertMatch({tampered, [_, _]}, gakudan_audit_kura:verify(S, RunId)),
    ?assertMatch(
        {error, {bad_inventory, _}},
        gakudan_audit_kura:seal_legacy(
            S, RunId, gakudan_test_typing:ill_typed(maps:remove(digest, Inventory))
        )
    ),
    ?assertEqual({ok, 2}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)).

%% A run sealed, then downgraded (seq and row_hash cleared) with its
%% guardrail_block rewritten to a same-size guardrail_allow: the count and
%% last id still match, the digest does not.
audit_seal_refuses_rewrite(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-rewrite",
    Types = [run_started, guardrail_block, run_stopped],
    Ids = [iolist_to_binary(io_lib:format("aud-~13..0b-rw", [N])) || N <- [1, 2, 3]],
    [
        #{command := insert} = kura_db:query(
            ?REPO,
            ~"""
            INSERT INTO gakudan_audit (id, run_id, type, data, event_hash, prev_hash, row_hash,
            inserted_at) VALUES ($1, $2, $3, $4, 'h', 'genesis', 'legacy-tail', now())
            """,
            [Id, RunId, atom_to_binary(T), term_to_binary(audit_event(T, RunId))]
        )
     || {Id, T} <- lists:zip(Ids, Types)
    ],
    {ok, Inventory} = gakudan_audit_kura:inventory(S, RunId),
    ?assertEqual({ok, 3}, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)),
    Block = lists:nth(2, Ids),
    #{rows := [#{data := Data}]} = kura_db:query(
        ?REPO, ~"SELECT data FROM gakudan_audit WHERE id = $1", [Block]
    ),
    Allow = binary:replace(Data, ~"guardrail_block", ~"guardrail_allow"),
    #{command := update} = kura_db:query(
        ?REPO, ~"UPDATE gakudan_audit SET seq = NULL, row_hash = NULL WHERE run_id = $1", [RunId]
    ),
    #{command := update} = kura_db:query(
        ?REPO,
        ~"UPDATE gakudan_audit SET type = 'guardrail_allow', data = $1 WHERE id = $2",
        [Allow, Block]
    ),
    {error, {inventory_mismatch, #{} = Found}} = gakudan_audit_kura:seal_legacy(
        S, RunId, Inventory
    ),
    ?assertEqual(maps:with([rows, last_id], Inventory), maps:with([rows, last_id], Found)),
    ?assertMatch({tampered, [_, _, _]}, gakudan_audit_kura:verify(S, RunId)).

audit_default_max_rows(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-default-max-rows",
    #{command := insert} = kura_db:query(
        ?REPO,
        ~"""
        INSERT INTO gakudan_audit (id, run_id, type, data, event_hash, prev_hash, row_hash,
        inserted_at)
        SELECT 'aud-' || lpad(g::text, 13, '0') || '-max', $1, 'run_started', '\\x00', 'h',
        'genesis', 'legacy-tail', now() FROM generate_series(1, 100001) AS g
        """,
        [RunId]
    ),
    ?assertEqual({error, {too_many_rows, 100000}}, gakudan_audit_kura:verify(S, RunId)).

audit_write_during_seal(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-seal-race",
    N = 3000,
    #{command := insert} = kura_db:query(
        ?REPO,
        ~"""
        INSERT INTO gakudan_audit (id, run_id, type, data, event_hash, prev_hash, row_hash,
        inserted_at)
        SELECT 'aud-' || lpad(g::text, 13, '0') || '-legacy', $1, 'run_started', $2, 'h',
        'genesis', 'legacy-tail', now() FROM generate_series(1, $3) AS g
        """,
        [RunId, term_to_binary(audit_event(run_started, RunId)), N]
    ),
    {ok, Inventory} = gakudan_audit_kura:inventory(S, RunId),
    ?assertMatch(
        #{rows := N, last_id := <<"aud-0000000003000-legacy">>}, Inventory
    ),
    Parent = self(),
    Sealer = spawn_link(fun() ->
        Parent ! {sealed, gakudan_audit_kura:seal_legacy(S, RunId, Inventory)}
    end),
    ok = wait_for_lock(RunId, 100),
    ?assertEqual(ok, gakudan_audit_kura:record(S, audit_event(run_resumed, RunId))),
    receive
        {sealed, Sealed} -> ?assertEqual({ok, N}, Sealed)
    after 60_000 -> ct:fail({seal_stuck, Sealer})
    end,
    ?assertMatch({ok, #{rows := 3001}}, gakudan_audit_kura:verify(S, RunId)).

%% Waits until a session other than ours holds a row lock in gakudan_audit,
%% so the write below is known to queue behind the sealer.
wait_for_lock(_RunId, 0) ->
    ct:fail(sealer_never_locked);
wait_for_lock(RunId, N) ->
    #{rows := [#{n := Locks}]} = kura_db:query(
        ?REPO,
        ~"""
        SELECT count(*) AS n FROM pg_locks l JOIN pg_class c ON c.oid = l.relation
        WHERE c.relname = 'gakudan_audit' AND l.mode = 'RowExclusiveLock'
        """,
        []
    ),
    case Locks of
        0 ->
            timer:sleep(5),
            wait_for_lock(RunId, N - 1);
        _ ->
            ok
    end.

insert_legacy(RunId, Id) ->
    #{command := insert} = kura_db:query(
        ?REPO,
        ~"""
        INSERT INTO gakudan_audit (id, run_id, type, data, event_hash, prev_hash, row_hash,
        inserted_at) VALUES ($1, $2, 'run_started', $3, 'h', 'genesis', 'legacy-tail', now())
        """,
        [Id, RunId, term_to_binary(audit_event(run_started, RunId))]
    ),
    ok.

audit_key() -> binary:copy(~"k", 32).

forged_key() -> binary:copy(~"f", 32).

audit_sink() ->
    {ok, S} = gakudan_audit_kura:init(#{repo => ?REPO, key => {?MODULE, audit_key}}),
    S.

seq(#{seq := Seq}) -> Seq.

audit_poison(N) ->
    Atoms = [
        begin
            Name = iolist_to_binary(
                io_lib:format("gakudan_ct_poison_~b_~b", [I, rand:uniform(1 bsl 40)])
            ),
            <<118, (byte_size(Name)):16, Name/binary>>
        end
     || I <- lists:seq(1, N)
    ],
    iolist_to_binary([<<131, 108, N:32>>, Atoms, <<106>>]).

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
            {resume, succeeded, #{run_id := RunId} = Meta} ->
                ?assertMatch(#{turn := 0, last_step := 0}, Meta),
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

%% Node A loses its lease while its run stays alive in memory (its renew
%% failed, so nothing fenced it). Node B claims the run, moves it on, then
%% dies. A's claim sweep takes the run back under the same owner_id. The live
%% copy on A predates B's progress, so it must not overwrite B's snapshot.
lease_reclaim_after_loss(_Config) ->
    RunId = lease_run(),
    H = checkpointer(),
    ok = expire(RunId),
    {ok, [Claimed]} = gakudan_checkpointer:claim_runs(H, ~"node-b", #{
        lease_ttl_ms => 60000, limit => 10
    }),
    ok = gakudan_checkpointer:save_snapshot(H, Claimed#{
        turn => 7,
        owner => ~"node-b",
        lease_ttl_ms => 60000,
        updated_at => erlang:system_time(millisecond)
    }),
    ok = expire(RunId),
    {ok, #{run_statem := Stale}} = gakudan_registry:lookup(RunId),
    gakudan_lease_server ! claim,
    ok = await_new_statem(RunId, Stale, 50),
    ok = gakudan:stop(RunId),
    {ok, Final} = gakudan_checkpointer:load_snapshot(H, RunId),
    ?assertEqual(completed, maps:get(status, Final)),
    ?assertEqual(7, maps:get(turn, Final)).

%% As above, but the stale copy is too slow to stop within the claim's wait,
%% and a write it was blocked on lands after the claim. The claimed snapshot
%% must still win once the copy is gone.
lease_handover_after_slow_stop(_Config) ->
    RunId = lease_run(),
    H = checkpointer(),
    ok = expire(RunId),
    {ok, [Claimed]} = gakudan_checkpointer:claim_runs(H, ~"node-b", #{
        lease_ttl_ms => 60000, limit => 10
    }),
    ok = gakudan_checkpointer:save_snapshot(H, Claimed#{
        turn => 7,
        owner => ~"node-b",
        lease_ttl_ms => 60000,
        updated_at => erlang:system_time(millisecond)
    }),
    ok = expire(RunId),
    {ok, #{run_statem := Stale}} = gakudan_registry:lookup(RunId),
    ok = sys:suspend(Stale),
    gakudan_lease_server ! claim,
    ok = await_lease(RunId, 50),
    ok = await_handover(RunId, 50),
    ok = gakudan_checkpointer:save_snapshot(H, Claimed#{
        turn => 0,
        owner => gakudan_lease:owner_id(),
        lease_ttl_ms => 600_000,
        updated_at => erlang:system_time(millisecond)
    }),
    ok = sys:resume(Stale),
    ok = await_new_statem(RunId, Stale, 50),
    ok = gakudan:stop(RunId),
    {ok, Final} = gakudan_checkpointer:load_snapshot(H, RunId),
    ?assertEqual(completed, maps:get(status, Final)),
    ?assertEqual(7, maps:get(turn, Final)).

%% A's renew was only late: the lease lapsed but no other node took the run.
%% The live copy is current and must keep running.
lease_late_renew_keeps_run(_Config) ->
    RunId = lease_run(),
    {ok, #{run_statem := Live}} = gakudan_registry:lookup(RunId),
    ok = expire(RunId),
    gakudan_lease_server ! claim,
    ok = await_lease(RunId, 50),
    ?assertMatch({ok, #{run_statem := Live}}, gakudan_registry:lookup(RunId)),
    ?assert(is_process_alive(Live)).

lease_run() ->
    persistent_term:erase({gakudan_lease, owner_id}),
    application:set_env(gakudan, default_checkpointer, {gakudan_checkpointer_kura, ckpt_opts()}),
    application:set_env(gakudan, lease, #{
        enabled => true,
        owner_id => ~"node-a",
        ttl_ms => 600_000,
        renew_interval_ms => 300_000,
        claim_interval_ms => 600_000,
        stop_wait_ms => 200
    }),
    {ok, _} = application:ensure_all_started(gakudan),
    {ok, _Sup, RunId} = gakudan:start_run(#{
        agents => [agent_a_mod],
        router => {gakudan_router_round_robin, #{}},
        llm => {gakudan_llm_stub, #{}}
    }),
    {ok, idle} = gakudan:status(RunId),
    RunId.

expire(RunId) ->
    #{command := update} = kura_db:query(
        ?REPO,
        ~"UPDATE gakudan_runs SET lease_expires_at = '2000-01-01 00:00:00' WHERE run_id = $1",
        [RunId]
    ),
    ok.

await_new_statem(_RunId, _Stale, 0) ->
    ct:fail(never_resumed);
await_new_statem(RunId, Stale, N) ->
    case gakudan_registry:lookup(RunId) of
        {ok, #{run_statem := Pid}} when Pid =/= Stale -> ok;
        _ -> retry(fun() -> await_new_statem(RunId, Stale, N - 1) end)
    end.

await_lease(_RunId, 0) ->
    ct:fail(never_reclaimed);
await_lease(RunId, N) ->
    case
        kura_db:query(
            ?REPO,
            ~"SELECT owner_id FROM gakudan_runs WHERE run_id = $1 AND lease_expires_at > '2001-01-01'",
            [RunId]
        )
    of
        #{rows := [#{owner_id := <<"node-a-", _/binary>>}]} -> ok;
        _ -> retry(fun() -> await_lease(RunId, N - 1) end)
    end.

%% The claim gave up waiting for the stale copy and handed it to the server.
await_handover(_RunId, 0) ->
    ct:fail(never_handed_over);
await_handover(RunId, N) ->
    #{waiting := #{} = Waiting} = sys:get_state(gakudan_lease_server),
    case [Id || {#{run_id := Id}, _} <- maps:values(Waiting), Id =:= RunId] of
        [_] -> ok;
        [] -> retry(fun() -> await_handover(RunId, N - 1) end)
    end.

retry(Next) ->
    timer:sleep(100),
    Next().

%%----------------------------------------------------------------------
%% Claims under refusal (ADR 0027)
%%----------------------------------------------------------------------

ckpt_wrong_key_skips(_Config) ->
    Good = checkpointer(),
    ok = gakudan_checkpointer:save_snapshot(Good, snapshot(~"W-1", idle)),
    Wrong = checkpointer(#{key => {?MODULE, other_key}}),
    Refused = capture_refusals(fun() ->
        ?assertEqual(
            {ok, []},
            gakudan_checkpointer:claim_runs(Wrong, ~"node-w", #{lease_ttl_ms => 60000, limit => 10})
        )
    end),
    ?assertEqual([], Refused),
    #{rows := [#{owner_id := Owner, key_id := KeyId}]} = kura_db:query(
        ?REPO, ~"SELECT owner_id, key_id FROM gakudan_runs WHERE run_id = 'W-1'", []
    ),
    ?assertEqual(null, Owner),
    ?assertEqual(gakudan_key:key_id(ckpt_key()), KeyId),
    {ok, [#{run_id := ~"W-1"}]} = gakudan_checkpointer:claim_runs(Good, ~"node-g", #{
        lease_ttl_ms => 60000, limit => 10
    }).

%% 60 junk rows over max_bytes, older than the good run: refused unread, so
%% one claim gets past all of them to the good run within its time bound.
claim_not_starved_by_large_junk(_Config) ->
    H = checkpointer(#{claim_max_ms => 3000}),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"J-good", idle)),
    junk(60, 8388609, ~"1 hour"),
    {Us, {ok, Claimed}} = timer:tc(fun() ->
        gakudan_checkpointer:claim_runs(H, ~"node-a", #{lease_ttl_ms => 60000, limit => 1})
    end),
    ?assertEqual([~"J-good"], [Id || #{run_id := Id} <- Claimed]),
    ?assert(Us < 3_000_000),
    ?assertEqual(60, refused_count()).

%% Junk that has to be read (under max_bytes, failing its MAC): each claim
%% reads at most claim_max_bytes of it, leases what it read to !refused, and
%% the good run is reached in a bounded number of calls.
claim_read_budget(_Config) ->
    H = checkpointer(#{max_bytes => 65536, claim_max_bytes => 4 * 65536}),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"B-good", idle)),
    junk(60, 65535, ~"1 hour"),
    Claims = claim_until(H, ~"B-good", 20, []),
    ?assertEqual(16, length(Claims)),
    ?assertEqual(60, refused_count()).

claim_time_bound(_Config) ->
    H = checkpointer(#{claim_max_ms => 1}),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"D-good", idle)),
    junk(20, 1024, ~"1 hour"),
    timer:sleep(5),
    {ok, []} = gakudan_checkpointer:claim_runs(H, ~"node-a", #{lease_ttl_ms => 60000, limit => 1}),
    ?assert(refused_count() < 20).

claim_oversized_refused_unread(_Config) ->
    H = checkpointer(),
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(~"O-good", idle)),
    junk(3, 8388609, ~"1 hour"),
    Refused = capture_refusals(fun() ->
        {ok, [#{run_id := ~"O-good"}]} = gakudan_checkpointer:claim_runs(H, ~"node-a", #{
            lease_ttl_ms => 60000, limit => 1
        })
    end),
    ?assertEqual([snapshot_too_large], lists:usort([R || #{reason := R} <- Refused])),
    ?assertEqual(3, length(Refused)).

claim_refusal_self_heals(_Config) ->
    H = checkpointer(),
    RunId = ~"H-1",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, idle)),
    #{rows := [#{mac := Mac}]} = kura_db:query(
        ?REPO, ~"SELECT mac FROM gakudan_runs WHERE run_id = $1", [RunId]
    ),
    ok = set_column(~"gakudan_runs", ~"mac", binary:copy(~"0", 64), ~"run_id", RunId),
    Refused = capture_refusals(fun() ->
        {ok, []} = gakudan_checkpointer:claim_runs(H, ~"node-a", #{lease_ttl_ms => 1, limit => 10})
    end),
    ?assertMatch([#{run_id := RunId, reason := snapshot_tampered}], Refused),
    ok = set_column(~"gakudan_runs", ~"mac", Mac, ~"run_id", RunId),
    timer:sleep(2200),
    {ok, [#{run_id := RunId}]} = gakudan_checkpointer:claim_runs(H, ~"node-b", #{
        lease_ttl_ms => 60000, limit => 10
    }).

ckpt_rollback_turn_column_edit(_Config) ->
    H = checkpointer(),
    RunId = ~"run-turn-edit",
    ok = gakudan_checkpointer:save_snapshot(H, snapshot(RunId, running)),
    ok = gakudan_checkpointer:save_step(H, (step(RunId, ~"s-1"))#{turn => 3}),
    ?assertEqual({error, snapshot_rolled_back}, gakudan_checkpointer:load_snapshot(H, RunId)),
    #{command := update} = kura_db:query(
        ?REPO, ~"UPDATE gakudan_steps SET turn = 0 WHERE run_id = $1", [RunId]
    ),
    ?assertEqual({error, snapshot_rolled_back}, gakudan_checkpointer:load_snapshot(H, RunId)).

statem_restart_tampered_stops(_Config) ->
    application:set_env(gakudan, default_checkpointer, {gakudan_checkpointer_kura, ckpt_opts()}),
    {ok, _} = application:ensure_all_started(gakudan),
    {ok, Sup, RunId} = gakudan:start_run(#{
        agents => [agent_a_mod],
        router => {gakudan_router_round_robin, #{}},
        llm => {gakudan_llm_stub, #{}},
        max_turns => 1
    }),
    {ok, idle} = gakudan:status(RunId),
    #{rows := [#{data := Data}]} = kura_db:query(
        ?REPO, ~"SELECT data FROM gakudan_runs WHERE run_id = $1", [RunId]
    ),
    Forged = binary:copy(~"0", 64),
    ok = set_column(~"gakudan_runs", ~"mac", Forged, ~"run_id", RunId),
    SupRef = erlang:monitor(process, Sup),
    {run_statem, Statem, _, _} = lists:keyfind(run_statem, 1, supervisor:which_children(Sup)),
    true = is_pid(Statem),
    exit(Statem, kill),
    receive
        {'DOWN', SupRef, process, _, _} -> ok
    after 5000 -> ct:fail(run_not_stopped)
    end,
    ?assertEqual({error, not_found}, gakudan_registry:lookup(RunId)),
    ?assertMatch(
        #{rows := [#{data := Data, mac := Forged}]},
        kura_db:query(?REPO, ~"SELECT data, mac FROM gakudan_runs WHERE run_id = $1", [RunId])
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

other_key() -> binary:copy(~"o", 32).

junk(N, Size, Age) ->
    #{command := insert} = kura_db:query(
        ?REPO,
        <<
            "INSERT INTO gakudan_runs (run_id, status, last_step, data, mac, key_id, updated_at, "
            "inserted_at) SELECT 'junk-' || g, 'idle', 0, convert_to(repeat('x', $1), 'UTF8'), "
            "repeat('0', 64), $2, now() - interval '",
            Age/binary,
            "', now() FROM generate_series(1, $3) AS g"
        >>,
        [Size, gakudan_key:key_id(ckpt_key()), N]
    ),
    ok.

refused_count() ->
    #{rows := [#{n := N}]} = kura_db:query(
        ?REPO, ~"SELECT count(*) AS n FROM gakudan_runs WHERE owner_id = '!refused'", []
    ),
    N.

claim_until(_H, _RunId, 0, _Acc) ->
    ct:fail(good_run_never_claimed);
claim_until(H, RunId, N, Acc) ->
    T0 = erlang:monotonic_time(millisecond),
    {ok, Claimed} = gakudan_checkpointer:claim_runs(H, ~"node-a", #{
        lease_ttl_ms => 60000, limit => 1
    }),
    Acc1 = [erlang:monotonic_time(millisecond) - T0 | Acc],
    case [Id || #{run_id := Id} <- Claimed] of
        [RunId] -> lists:reverse(Acc1);
        [] -> claim_until(H, RunId, N - 1, Acc1)
    end.

capture_refusals(Fun) ->
    Self = self(),
    Ref = make_ref(),
    ok = telemetry:attach(
        Ref, [gakudan, claim, refused], fun(_E, _M, Meta, _) -> Self ! {Ref, Meta} end, undefined
    ),
    try
        _ = Fun(),
        drain_refusals(Ref, [])
    after
        telemetry:detach(Ref)
    end.

drain_refusals(Ref, Acc) ->
    receive
        {Ref, Meta} -> drain_refusals(Ref, [Meta | Acc])
    after 0 -> lists:reverse(Acc)
    end.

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

snapshot_poison(N) ->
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
