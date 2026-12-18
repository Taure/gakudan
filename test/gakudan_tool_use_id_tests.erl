-module(gakudan_tool_use_id_tests).
-include_lib("eunit/include/eunit.hrl").

anthropic_kept_test() ->
    ?assertEqual(~"toolu_1", anthropic(~"toolu_1")).

anthropic_bad_ids_replaced_test() ->
    Long = binary:copy(~"a", 257),
    [
        ?assertMatch(<<"ant_tu_", _/binary>>, anthropic(Id))
     || Id <- [~"", Long, 42, null, [~"x"], ~"a b", <<"x\n">>, missing]
    ].

anthropic_length_bounds_kept_test() ->
    Max = binary:copy(~"a", 256),
    ?assertEqual(Max, anthropic(Max)),
    ?assertEqual(~"a", anthropic(~"a")).

anthropic_stream_test() ->
    Start = #{
        ~"type" => ~"content_block_start",
        ~"index" => 0,
        ~"content_block" => #{~"type" => ~"tool_use", ~"name" => ~"echo"}
    },
    Acc = gakudan_llm_anthropic:apply_anthropic_event(
        Start, gakudan_llm_anthropic:fresh_stream_acc()
    ),
    #{0 := #{id := Id}} = maps:get(blocks, Acc),
    ?assertMatch(<<"ant_tu_", _/binary>>, Id).

openai_kept_test() ->
    ?assertEqual(~"call_1", openai(~"call_1")).

openai_bad_ids_replaced_test() ->
    Long = binary:copy(~"a", 257),
    [
        ?assertMatch(<<"oai_tu_", _/binary>>, openai(Id))
     || Id <- [~"", Long, 42, ~"a b", missing]
    ].

replacements_are_random_test() ->
    ?assertNotEqual(anthropic(42), anthropic(42)),
    ?assertMatch(<<"ant_tu_", Hex:24/binary>> when is_binary(Hex), anthropic(42)).

typical_ids_kept_test() ->
    [
        ?assertEqual(Id, anthropic(Id))
     || Id <- [~"toolu_01A09q90qw90lq917835lq9", ~"call_9", ~"chatcmpl-tool-1", ~"a.b:c"]
    ].

openai_length_bounds_kept_test() ->
    Max = binary:copy(~"a", 256),
    ?assertEqual(Max, openai(Max)),
    ?assertEqual(~"a", openai(~"a")).

anthropic(Id) ->
    Block = with_id(#{~"type" => ~"tool_use", ~"name" => ~"echo", ~"input" => #{}}, Id),
    Body = json:encode(#{~"stop_reason" => ~"tool_use", ~"content" => [Block]}),
    {ok, #{content := [#{id := Out}]}} =
        gakudan_llm_anthropic:parse_response(iolist_to_binary(Body)),
    Out.

openai(Id) ->
    Call = with_id(#{~"function" => #{~"name" => ~"echo", ~"arguments" => ~"{}"}}, Id),
    Message = #{~"content" => null, ~"tool_calls" => [Call]},
    Body = json:encode(#{
        ~"choices" => [#{~"index" => 0, ~"message" => Message, ~"finish_reason" => ~"tool_calls"}]
    }),
    {ok, #{content := [#{id := Out}]}} = gakudan_llm_openai:parse_response(iolist_to_binary(Body)),
    Out.

with_id(Block, missing) -> Block;
with_id(Block, Id) -> Block#{~"id" => Id}.
