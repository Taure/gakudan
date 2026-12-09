-module(gakudan_run_statem_tests).

-include_lib("eunit/include/eunit.hrl").

binomial(0) ->
    leaf;
binomial(N) ->
    T = binomial(N - 1),
    {T, T}.

binomial_failure_is_fast_test() ->
    Reason = binomial(20),
    {Micros, Text} = timer:tc(fun() -> gakudan_run_statem:failure_text(~"turn failed", Reason) end),
    ?assert(Micros < 50_000),
    ?assert(byte_size(Text) =< 4096),
    ?assertMatch(<<"turn failed: {{{", _/binary>>, Text).

short_failure_is_whole_test() ->
    ?assertEqual(
        ~"turn failed: {error,boom}",
        gakudan_run_statem:failure_text(~"turn failed", {error, boom})
    ).

long_binary_is_cut_test() ->
    Text = gakudan_run_statem:failure_text(~"turn failed", binary:copy(~"x", 10_000)),
    ?assertEqual(4096, byte_size(Text)).
