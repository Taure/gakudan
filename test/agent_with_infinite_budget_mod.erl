-module(agent_with_infinite_budget_mod).
-moduledoc false.

-behaviour(gakudan_agent).

-export([id/0, system_prompt/0, tools/0, model/0, tool_result_budget/0]).

id() -> infinite_budget_agent.
system_prompt() -> ~"".
tools() -> [].
model() -> ~"stub".
tool_result_budget() -> #{max_tokens => infinity, keep => 1}.
