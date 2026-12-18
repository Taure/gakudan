-module(gakudan_tool_use_id_tests).
-include_lib("eunit/include/eunit.hrl").

anthropic_kept_test() ->
    ?assertEqual(~"toolu_1", anthropic(~"toolu_1")).

anthropic_bad_ids_replaced_test() ->
    Long = binary:copy(~"a", 257),
    [?assertMatch(<<"ant_tu_", _/binary>>, anthropic(Id)) || Id <- [~"", Long, 42, null, [~"x"]]].

anthropic_length_bounds_kept_test() ->
    Max = binary:copy(~"a", 256),
    ?assertEqual(Max, anthropic(Max)),
    ?assertEqual(~"a", anthropic(~"a")).

anthropic_stream_test() ->
    Start = #{
        ~"type" => ~"content_block_start",
        ~"index" => 0,
        ~"content_block" => #{~"type" => ~"tool_use", ~"id" => 42, ~"name" => ~"echo"}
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
    [?assertMatch(<<"oai_tu_", _/binary>>, openai(Id)) || Id <- [~"", Long, 42]].

openai_length_bounds_kept_test() ->
    Max = binary:copy(~"a", 256),
    ?assertEqual(Max, openai(Max)),
    ?assertEqual(~"a", openai(~"a")).

anthropic(Id) ->
    Body = json:encode(#{
        ~"stop_reason" => ~"tool_use",
        ~"content" => [
            #{~"type" => ~"tool_use", ~"id" => Id, ~"name" => ~"echo", ~"input" => #{}}
        ]
    }),
    {ok, #{content := [#{id := Out}]}} =
        gakudan_llm_anthropic:parse_response(iolist_to_binary(Body)),
    Out.

openai(Id) ->
    Call = #{~"id" => Id, ~"function" => #{~"name" => ~"echo", ~"arguments" => ~"{}"}},
    Message = #{~"content" => null, ~"tool_calls" => [Call]},
    Body = json:encode(#{
        ~"choices" => [#{~"index" => 0, ~"message" => Message, ~"finish_reason" => ~"tool_calls"}]
    }),
    {ok, #{content := [#{id := Out}]}} = gakudan_llm_openai:parse_response(iolist_to_binary(Body)),
    Out.
