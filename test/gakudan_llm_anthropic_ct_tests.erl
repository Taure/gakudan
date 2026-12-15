-module(gakudan_llm_anthropic_ct_tests).
-moduledoc "`gakudan_llm_anthropic_SUITE` as eunit, for the mutation gate.".
-include_lib("eunit/include/eunit.hrl").

suite_test_() -> ct_eunit:cases(gakudan_llm_anthropic_SUITE).
