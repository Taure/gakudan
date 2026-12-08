-module(agent_structured_tool_mod).
-moduledoc false.
-behaviour(gakudan_agent).
-export([id/0, system_prompt/0, tools/0, model/0, request_options/0]).

id() -> agent_st.
system_prompt() -> ~"Use the tool, then return a structured review.".
tools() -> [echo_tool_mod].
model() -> ~"stub".

request_options() ->
    #{
        response_format => #{
            type => ~"object",
            properties => #{
                score => #{type => ~"integer"},
                summary => #{type => ~"string"}
            },
            required => [~"score", ~"summary"]
        }
    }.
