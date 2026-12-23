-module(agent_coercing_mod).
-moduledoc false.
-behaviour(gakudan_agent).
-export([id/0, system_prompt/0, tools/0, model/0, request_options/0]).

id() -> agent_c.
system_prompt() -> ~"Return a structured review.".
tools() -> [].
model() -> ~"stub".

request_options() ->
    #{
        response_format => #{type => ~"object"},
        validator => {review_record_validator, #{}}
    }.
