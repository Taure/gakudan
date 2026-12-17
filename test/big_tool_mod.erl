-module(big_tool_mod).
-moduledoc false.

-behaviour(gakudan_tool).

-export([spec/0, run/1]).

spec() ->
    #{
        name => ~"big_tool",
        description => ~"returns 4000 bytes",
        input_schema => #{type => object, properties => #{}}
    }.

run(_Input) ->
    {ok, binary:copy(~"x", 4000)}.
