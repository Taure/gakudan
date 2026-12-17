-module(gakudan_tool_results).
-moduledoc """
Elide old tool output inside one turn, so a long tool loop stops paying for it
on every call.

`m:gakudan_context` shapes the transcript once per turn, before the tool loop
starts. Inside the loop every model call resends the turn's messages so far,
including the full output of every earlier tool call, so a turn of N calls
pays for roughly N squared over 2 tool outputs. An agent that declares
`c:gakudan_agent:tool_result_budget/0` caps that: once the tool output still in
full passes `max_tokens` (estimated from its size), the content of every tool
result except those in the last `keep` tool-result messages is replaced by a
one-line stub. The tool call and its result block stay, so tool-call and
tool-result pairing is intact.

Only tool output counts towards the budget, so elision happens in batches: it
stubs everything but the newest results, then waits until new output passes the
budget again. Between batches the start of the conversation does not change,
so a provider's prompt cache keeps working. Batching needs `max_tokens` above
the size of the newest `keep` results; below that, elision stubs one message
per call. Assistant turns, including large `tool_use` inputs, are never elided.
See
[ADR 0030](docs/adr/0030-tool-result-budget.md).

`elide/2` takes the messages a turn builds: maps with a `content` that is a
binary or a proper list of blocks.
""".

-export([elide/2]).

-export_type([budget/0]).

-type budget() :: #{max_tokens := pos_integer(), keep := pos_integer()}.

-define(STUB, "[elided: ").
-define(STUB_END, " bytes of earlier tool output omitted]").
-define(STUB_MAX, 128).

-doc """
Return `Msgs` with old tool output elided when the output still in full is over
budget, or unchanged when it is not. The newest tool-result message is never
elided.
""".
-spec elide([map()], budget()) -> [map()].
elide(Msgs, #{max_tokens := Max, keep := Keep}) ->
    case full_tokens(Msgs) > Max of
        true -> stub_older(Msgs, length([M || M <- Msgs, has_results(M)]) - kept(Keep));
        false -> Msgs
    end.

kept(Keep) when is_integer(Keep), Keep > 1 -> Keep;
kept(_Keep) -> 1.

full_tokens(Msgs) ->
    lists:sum([
        size_tokens(C)
     || #{content := Blocks} = M <- Msgs,
        has_results(M),
        #{type := tool_result, content := C} <- Blocks,
        not is_stub(C)
    ]).

size_tokens(C) -> (bytes(C) + 3) div 4.

bytes(C) when is_binary(C) -> byte_size(C);
bytes(C) -> erlang:external_size(C).

has_results(#{role := user, content := [_ | _] = Blocks}) ->
    lists:any(fun(B) -> is_map(B) andalso maps:get(type, B, undefined) =:= tool_result end, Blocks);
has_results(_) ->
    false.

stub_older(Msgs, Older) when Older =< 0 ->
    Msgs;
stub_older(Msgs, Older) ->
    stub_older(Msgs, Older, []).

stub_older([M | Rest], Left, Acc) when Left > 0 ->
    case has_results(M) of
        true -> stub_older(Rest, Left - 1, [stubbed(M) | Acc]);
        false -> stub_older(Rest, Left, [M | Acc])
    end;
stub_older(Rest, _Left, Acc) ->
    lists:reverse(Acc, Rest).

stubbed(#{content := Blocks} = M) ->
    M#{content := [stub(B) || B <- Blocks]}.

stub(#{type := tool_result, content := C} = B) ->
    case is_stub(C) of
        true -> B;
        false -> B#{content := stub_text(C)}
    end;
stub(B) ->
    B.

stub_text(C) ->
    iolist_to_binary([?STUB, integer_to_binary(bytes(C)), ?STUB_END]).

is_stub(<<?STUB, Rest/binary>> = C) when byte_size(C) =< ?STUB_MAX ->
    case string:to_integer(Rest) of
        {N, <<?STUB_END>>} when is_integer(N), N >= 0 -> digits(Rest);
        _ -> false
    end;
is_stub(_C) ->
    false.

digits(<<D, _/binary>>) when D >= $0, D =< $9 -> true;
digits(_) -> false.
