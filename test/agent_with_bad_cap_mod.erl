-module(agent_with_bad_cap_mod).
-moduledoc false.

-behaviour(gakudan_agent).

-export([id/0, system_prompt/0, tools/0, model/0, max_tool_iterations/0, max_tool_calls/0]).

id() -> bad_cap_agent.
system_prompt() -> ~"".
tools() -> [].
model() -> ~"stub".
max_tool_iterations() -> 0.
max_tool_calls() -> 0.
