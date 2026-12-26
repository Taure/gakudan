-module(gakudan_examples_SUITE).

-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([debate_tour/1, planner_coder_tour/1]).

all() ->
    [debate_tour, planner_coder_tour].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(gakudan),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(gakudan).

debate_tour(_Config) ->
    ?assertEqual(ok, debate:run_stub()).

planner_coder_tour(_Config) ->
    ?assertEqual(ok, planner_coder:run_stub()).
