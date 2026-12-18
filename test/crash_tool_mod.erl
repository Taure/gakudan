-module(crash_tool_mod).
-moduledoc false.
-behaviour(gakudan_tool).
-export([spec/0, run/1]).

spec() ->
    #{
        name => ~"crash_tool",
        description => ~"Kills its own worker, past the tool error handling.",
        input_schema => #{type => object, properties => #{}}
    }.

run(_Input) -> exit(self(), kill).
