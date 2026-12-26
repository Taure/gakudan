-module(gakudan_run_statem_ct_tests).
-moduledoc "Run-statem paths from the CT suites as eunit, for the mutation gate.".
-include_lib("eunit/include/eunit.hrl").

persistence_test_() ->
    ct_eunit:cases(gakudan_persistence_SUITE, [
        supervised_restart_restores_run, auto_continues_running_fanout_on_resume
    ]).

cancel_test_() ->
    ct_eunit:cases(gakudan_cancel_SUITE, [cancel_during_fanout_goes_idle]).

budget_test_() ->
    ct_eunit:cases(gakudan_budget_SUITE, [max_llm_calls_stops_run]).

dead_run_test_() ->
    ct_eunit:cases(gakudan_dead_run_SUITE, [
        await_on_rejected_credentials,
        await_on_stop,
        await_on_failed_snapshot,
        stop_saves_snapshot
    ]).
