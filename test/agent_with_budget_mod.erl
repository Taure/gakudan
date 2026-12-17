-module(agent_with_budget_mod).
-moduledoc false.

-behaviour(gakudan_agent).

-export([id/0, system_prompt/0, tools/0, model/0, tool_result_budget/0]).

id() -> big_agent.
system_prompt() -> ~"Use the big tool.".
tools() -> [big_tool_mod].
model() -> ~"stub".
tool_result_budget() -> #{max_tokens => 3000, keep => 2}.
