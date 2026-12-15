-module(gakudan_mcp_client_ct_tests).
-moduledoc """
`gakudan_mcp_client_SUITE`'s cases run as eunit, so the mutation gate, which
runs eunit only, counts them. Each case runs in its own process, as in Common
Test.
""".
-include_lib("eunit/include/eunit.hrl").

-define(SUITE, gakudan_mcp_client_SUITE).

suite_test_() ->
    [{atom_to_list(Case), {spawn, {timeout, 60, fun() -> run(Case) end}}} || Case <- ?SUITE:all()].

run(Case) ->
    Config = ?SUITE:init_per_testcase(Case, []),
    try
        ?SUITE:Case(Config)
    after
        ?SUITE:end_per_testcase(Case, Config)
    end.
