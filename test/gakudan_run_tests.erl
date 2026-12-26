-module(gakudan_run_tests).
-moduledoc "Calls to a run that is already dead, from the CT suite, as eunit for the mutation gate.".
-include_lib("eunit/include/eunit.hrl").

dead_run_test_() ->
    ct_eunit:cases(gakudan_dead_run_SUITE, [
        calls_to_dead_run, crash_in_call_raises, run_dies_mid_call
    ]).
