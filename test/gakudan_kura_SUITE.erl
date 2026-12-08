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

-export([audit_key/0, forged_key/0]).
-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2]).
-export([
    ckpt_snapshot_round_trip/1,
    ckpt_snapshot_update/1,
    ckpt_list_active/1,
    ckpt_delete_run/1,
    ckpt_step_round_trip/1,
    ckpt_tool_result_round_trip/1,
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
        [poison(20_000), RunId]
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
    ?assertEqual({ok, 3}, gakudan_audit_kura:seal_legacy(S, RunId)),
    ?assertMatch({ok, #{rows := 3}}, gakudan_audit_kura:verify(S, RunId)),
    ok = gakudan_audit_kura:record(S, audit_event(run_resumed, RunId)),
    ?assertMatch({ok, #{rows := 4}}, gakudan_audit_kura:verify(S, RunId)),
    #{rows := Seqs} = kura_db:query(
        ?REPO, ~"SELECT id, seq FROM gakudan_audit WHERE run_id = $1 ORDER BY seq", [RunId]
    ),
    ?assertEqual(lists:sort(Ids), [Id || #{id := Id} <- lists:sublist(Seqs, 3)]),
    ?assertEqual({error, already_keyed}, gakudan_audit_kura:seal_legacy(S, RunId)).

audit_seal_refuses_keyed_run(_Config) ->
    S = audit_sink(),
    RunId = ~"run-audit-seal-keyed",
    ?assertEqual({error, not_found}, gakudan_audit_kura:seal_legacy(S, RunId)),
    insert_legacy(RunId, ~"aud-0000000000001-legacy"),
    ok = gakudan_audit_kura:record(S, audit_event(run_resumed, RunId)),
    ?assertEqual({error, already_keyed}, gakudan_audit_kura:seal_legacy(S, RunId)).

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
    ?assertEqual(
        {error, chain_head_tampered},
        gakudan_audit_kura:record(S, audit_event(run_resumed, RunId))
    ).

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

poison(N) ->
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
        gakudan, default_checkpointer, {gakudan_checkpointer_kura, #{repo => ?REPO}}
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
    {ok, H} = gakudan_checkpointer:init(gakudan_checkpointer_kura, #{repo => ?REPO}),
    H.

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
