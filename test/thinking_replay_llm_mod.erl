-module(thinking_replay_llm_mod).
-moduledoc false.
-behaviour(gakudan_llm).
-export([complete/2]).

complete(#{messages := Msgs}, #{owner := Owner}) ->
    case [M || #{role := assistant} = M <- Msgs] of
        [] ->
            {ok, #{
                stop_reason => tool_use,
                content => [
                    #{type => thinking, thinking => ~"", signature => ~"sig-1"},
                    #{type => redacted_thinking, data => ~"opaque"},
                    #{
                        type => tool_use,
                        id => ~"tu_1",
                        name => ~"echo_tool",
                        input => #{~"msg" => ~"x"}
                    }
                ]
            }};
        [#{content := Replayed} | _] ->
            Owner ! {replayed, Replayed},
            {ok, #{stop_reason => end_turn, content => [#{type => text, text => ~"done"}]}}
    end.
