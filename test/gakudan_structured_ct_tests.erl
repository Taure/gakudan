-module(gakudan_structured_ct_tests).
-moduledoc "`gakudan_structured_SUITE` as eunit, for the mutation gate.".
-include_lib("eunit/include/eunit.hrl").

suite_test_() ->
    ct_eunit:cases(gakudan_structured_SUITE, gakudan_structured_SUITE:all()).
