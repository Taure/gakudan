-module(agent_with_bad_budget_mod).
-moduledoc false.

-behaviour(gakudan_agent).

-export([id/0, system_prompt/0, tools/0, model/0, tool_result_budget/0]).

id() -> bad_budget_agent.
system_prompt() -> ~"".
tools() -> [].
model() -> ~"stub".
tool_result_budget() -> #{max_tokens => 1000, keep => 0}.
