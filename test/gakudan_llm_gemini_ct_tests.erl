-module(gakudan_llm_gemini_ct_tests).
-moduledoc "`gakudan_llm_gemini_SUITE` as eunit, for the mutation gate.".
-include_lib("eunit/include/eunit.hrl").

suite_test_() -> ct_eunit:cases(gakudan_llm_gemini_SUITE).
