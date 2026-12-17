-module(gakudan_tool_results).
-moduledoc """
Elide old tool output inside one turn, so a long tool loop stops paying for it
on every call.

`m:gakudan_context` shapes the transcript once per turn, before the tool loop
starts. Inside the loop every model call resends the turn's messages so far,
including the full output of every earlier tool call, so a turn of N calls
pays for roughly N squared over 2 tool outputs. An agent that declares
`gakudan_agent:tool_result_budget/0` caps that: once the turn's messages pass
`max_tokens` (estimated as in `m:gakudan_context_trim`), the content of every
tool result except those in the last `keep` tool-result messages is replaced
by a one-line stub. The tool call and its result block stay, so the model
still sees what it called and can call it again.

Elision happens in batches, only when the budget is passed, so the start of
the conversation changes rarely and a provider's prompt cache keeps working
between batches. See [ADR 0030](docs/adr/0030-tool-result-budget.md).
""".

-export([elide/2]).

-export_type([budget/0]).

-type budget() :: #{max_tokens := pos_integer(), keep := non_neg_integer()}.

-define(STUB, "[elided: ").

-doc """
Return `Msgs` with old tool output elided when they are over budget, or
unchanged when they are not.
""".
-spec elide([map()], budget()) -> [map()].
elide(Msgs, #{max_tokens := Max, keep := Keep}) ->
    case tokens(Msgs) > Max of
        true -> stub_older(Msgs, results_index(Msgs) - Keep);
        false -> Msgs
    end.

tokens(Msgs) ->
    lists:sum([gakudan_context_trim:estimate_tokens(maps:get(content, M, ~"")) || M <- Msgs]).

results_index(Msgs) ->
    length([M || M <- Msgs, results(M)]).

results(#{role := user, content := [_ | _] = Blocks}) ->
    lists:any(fun(B) -> is_map(B) andalso maps:get(type, B, undefined) =:= tool_result end, Blocks);
results(_) ->
    false.

stub_older(Msgs, Older) when Older =< 0 ->
    Msgs;
stub_older(Msgs, Older) ->
    stub_older(Msgs, Older, []).

stub_older([], _Left, Acc) ->
    lists:reverse(Acc);
stub_older([M | Rest], Left, Acc) when Left > 0 ->
    case results(M) of
        true -> stub_older(Rest, Left - 1, [stubbed(M) | Acc]);
        false -> stub_older(Rest, Left, [M | Acc])
    end;
stub_older(Rest, _Left, Acc) ->
    lists:reverse(Acc, Rest).

stubbed(#{content := Blocks} = M) ->
    M#{content := [stub(B) || B <- Blocks]}.

stub(#{type := tool_result, content := <<?STUB, _/binary>>} = B) ->
    B;
stub(#{type := tool_result, content := Content} = B) ->
    Size = byte_size(iolist_to_binary(text(Content))),
    B#{
        content := iolist_to_binary([
            ?STUB,
            integer_to_binary(Size),
            " bytes of earlier tool output; call the tool again if you need it]"
        ])
    };
stub(B) ->
    B.

text(Content) when is_binary(Content) -> Content;
text(Content) -> io_lib:format("~p", [Content]).
