-module(gakudan_mcp_client_ct_tests).
-moduledoc "`gakudan_mcp_client_SUITE` as eunit, for the mutation gate.".
-include_lib("eunit/include/eunit.hrl").

suite_test_() -> ct_eunit:cases(gakudan_mcp_client_SUITE).
