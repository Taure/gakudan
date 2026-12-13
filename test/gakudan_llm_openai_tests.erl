-module(gakudan_llm_openai_tests).
-include_lib("eunit/include/eunit.hrl").

%%% Request body

text_only_request_test() ->
    Body = gakudan_llm_openai:build_body(req(#{}), #{}),
    ?assertEqual(~"m1", maps:get(model, Body)),
    ?assertEqual([#{role => ~"user", content => ~"hi"}], maps:get(messages, Body)),
    ?assertEqual(4096, maps:get(max_tokens, Body)),
    ?assertNot(maps:is_key(tools, Body)),
    ?assertNot(maps:is_key(tool_choice, Body)),
    ?assertNot(maps:is_key(temperature, Body)),
    ?assertNot(maps:is_key(stop, Body)),
    ?assertNot(maps:is_key(response_format, Body)).

system_prompt_first_test() ->
    Body = gakudan_llm_openai:build_body(req(#{system => ~"Be terse."}), #{}),
    ?assertEqual(
        [#{role => ~"system", content => ~"Be terse."}, #{role => ~"user", content => ~"hi"}],
        maps:get(messages, Body)
    ).

max_tokens_precedence_test() ->
    Cap = fun(Req, Opts) -> maps:get(max_tokens, gakudan_llm_openai:build_body(Req, Opts)) end,
    ?assertEqual(200, Cap(req(#{}), #{max_tokens => 200})),
    ?assertEqual(50, Cap(req(#{max_tokens => 50}), #{max_tokens => 200})).

max_completion_tokens_test() ->
    Body = gakudan_llm_openai:build_body(
        req(#{max_tokens => 64}), #{max_tokens_param => max_completion_tokens}
    ),
    ?assertEqual(64, maps:get(max_completion_tokens, Body)),
    ?assertNot(maps:is_key(max_tokens, Body)).

tools_test() ->
    Schema = #{type => ~"object", properties => #{q => #{type => ~"string"}}},
    Tool = #{name => ~"search", description => ~"Search.", input_schema => Schema},
    Body = gakudan_llm_openai:build_body(req(#{tools => [Tool]}), #{}),
    ?assertEqual(
        [
            #{
                type => ~"function",
                function => #{name => ~"search", description => ~"Search.", parameters => Schema}
            }
        ],
        maps:get(tools, Body)
    ).

tool_choice_test() ->
    Choice = fun(C) ->
        maps:get(tool_choice, gakudan_llm_openai:build_body(req(#{tool_choice => C}), #{}))
    end,
    ?assertEqual(~"auto", Choice(auto)),
    ?assertEqual(~"required", Choice(any)),
    ?assertEqual(~"none", Choice(none)),
    ?assertEqual(
        #{type => ~"function", function => #{name => ~"search"}}, Choice({tool, ~"search"})
    ).

request_options_test() ->
    Body = gakudan_llm_openai:build_body(
        req(#{temperature => 0.2, stop_sequences => [~"END"]}), #{}
    ),
    ?assertEqual(0.2, maps:get(temperature, Body)),
    ?assertEqual([~"END"], maps:get(stop, Body)).

response_format_test() ->
    Schema = #{type => ~"object", properties => #{n => #{type => ~"integer"}}},
    Body = gakudan_llm_openai:build_body(req(#{response_format => Schema}), #{}),
    ?assertEqual(
        #{type => ~"json_schema", json_schema => #{name => ~"structured_output", schema => Schema}},
        maps:get(response_format, Body)
    ).

%%% Message translation

binary_content_roles_test() ->
    ?assertEqual(
        [
            #{role => ~"user", content => ~"q"},
            #{role => ~"assistant", content => ~"prior"},
            #{role => ~"system", content => ~"note"}
        ],
        gakudan_llm_openai:translate_messages([
            #{role => user, content => ~"q"},
            #{role => assistant, content => ~"prior"},
            #{role => system, content => ~"note"}
        ])
    ).

assistant_text_blocks_test() ->
    ?assertEqual(
        [#{role => ~"assistant", content => ~"ab"}],
        gakudan_llm_openai:translate_messages([
            #{
                role => assistant,
                content => [#{type => text, text => ~"a"}, #{type => text, text => ~"b"}]
            }
        ])
    ).

tool_use_becomes_tool_calls_test() ->
    [Msg] = gakudan_llm_openai:translate_messages([
        #{
            role => assistant,
            content => [
                #{type => text, text => ~"Looking."},
                #{type => tool_use, id => ~"call_1", name => ~"search", input => #{~"q" => ~"x"}}
            ]
        }
    ]),
    ?assertEqual(~"assistant", maps:get(role, Msg)),
    ?assertEqual(~"Looking.", maps:get(content, Msg)),
    [Call] = maps:get(tool_calls, Msg),
    ?assertEqual(~"call_1", maps:get(id, Call)),
    ?assertEqual(~"function", maps:get(type, Call)),
    #{name := Name, arguments := Args} = maps:get(function, Call),
    ?assertEqual(~"search", Name),
    ?assertEqual(#{~"q" => ~"x"}, json:decode(Args)).

tool_results_become_tool_messages_test() ->
    Msgs = gakudan_llm_openai:translate_messages([
        #{
            role => assistant,
            content => [
                #{type => tool_use, id => ~"c1", name => ~"a", input => #{}},
                #{type => tool_use, id => ~"c2", name => ~"b", input => #{}}
            ]
        },
        #{
            role => user,
            content => [
                #{type => tool_result, tool_use_id => ~"c1", content => ~"one"},
                #{
                    type => tool_result,
                    tool_use_id => ~"c2",
                    is_error => true,
                    content => [~"tw", ~"o"]
                }
            ]
        }
    ]),
    [Assistant, R1, R2] = Msgs,
    ?assertEqual(null, maps:get(content, Assistant)),
    ?assertEqual(#{role => ~"tool", tool_call_id => ~"c1", content => ~"one"}, R1),
    ?assertEqual(#{role => ~"tool", tool_call_id => ~"c2", content => ~"two"}, R2),
    ?assert(is_binary(iolist_to_binary(json:encode(Msgs)))).

tool_result_term_content_test() ->
    [Msg] = gakudan_llm_openai:translate_messages([
        #{role => user, content => [#{type => tool_result, tool_use_id => ~"c", content => {a, 1}}]}
    ]),
    ?assertEqual(~"{a,1}", maps:get(content, Msg)).

tool_results_precede_text_test() ->
    ?assertEqual(
        [
            #{role => ~"tool", tool_call_id => ~"c1", content => ~"done"},
            #{role => ~"user", content => ~"also this"}
        ],
        gakudan_llm_openai:translate_messages([
            #{
                role => user,
                content => [
                    #{type => text, text => ~"also this"},
                    #{type => tool_result, tool_use_id => ~"c1", content => ~"done"}
                ]
            }
        ])
    ).

%%% Response parsing

text_reply_test() ->
    {ok, Resp} = parse(choice(#{content => ~"hello"}, ~"stop")),
    ?assertEqual(#{stop_reason => end_turn, content => [#{type => text, text => ~"hello"}]}, Resp).

empty_text_reply_test() ->
    ?assertEqual(
        {ok, #{stop_reason => end_turn, content => []}}, parse(choice(#{content => <<>>}, ~"stop"))
    ).

content_parts_joined_test() ->
    Parts = [
        #{type => ~"text", text => ~"Hel"},
        #{type => ~"thinking", thinking => ~"hidden"},
        #{type => ~"text", text => ~"lo"}
    ],
    {ok, #{content := Content}} = parse(choice(#{content => Parts}, ~"stop")),
    ?assertEqual([#{type => text, text => ~"Hello"}], Content).

tool_call_reply_test() ->
    Message = #{
        content => null,
        tool_calls => [
            #{
                id => ~"call_9",
                type => ~"function",
                function => #{name => ~"search", arguments => ~"{\"q\":\"news\"}"}
            }
        ]
    },
    {ok, Resp} = parse(choice(Message, ~"tool_calls")),
    ?assertEqual(tool_use, maps:get(stop_reason, Resp)),
    ?assertEqual(
        [#{type => tool_use, id => ~"call_9", name => ~"search", input => #{~"q" => ~"news"}}],
        maps:get(content, Resp)
    ).

tool_calls_win_over_stop_test() ->
    Message = #{
        content => ~"calling",
        tool_calls => [#{id => ~"c", function => #{name => ~"t", arguments => ~"{}"}}]
    },
    {ok, Resp} = parse(choice(Message, ~"stop")),
    ?assertEqual(tool_use, maps:get(stop_reason, Resp)),
    ?assertMatch([#{type := text}, #{type := tool_use, input := #{}}], maps:get(content, Resp)).

tool_calls_finish_without_calls_test() ->
    Check = fun(Finish) ->
        {ok, #{stop_reason := S, content := C}} = parse(choice(#{content => ~"hm"}, Finish)),
        ?assertNotEqual(tool_use, S),
        ?assertEqual([#{type => text, text => ~"hm"}], C)
    end,
    Check(~"tool_calls"),
    Check(~"function_call"),
    {ok, #{stop_reason := S}} = parse(
        choice(#{content => ~"hm", tool_calls => null}, ~"tool_calls")
    ),
    ?assertNotEqual(tool_use, S).

refusal_test() ->
    {ok, Resp} = parse(choice(#{content => null, refusal => ~"no"}, ~"stop")),
    ?assertEqual(#{stop_reason => refusal, content => [#{type => text, text => ~"no"}]}, Resp),
    {ok, Empty} = parse(choice(#{content => ~"ok", refusal => <<>>}, ~"stop")),
    ?assertEqual(end_turn, maps:get(stop_reason, Empty)).

arguments_test() ->
    Input = fun(Args) ->
        Call = #{id => ~"c", function => #{name => ~"t", arguments => Args}},
        {ok, #{content := [Block]}} = parse(choice(#{tool_calls => [Call]}, ~"tool_calls")),
        maps:get(input, Block)
    end,
    ?assertEqual(#{~"q" => 1}, Input(#{~"q" => 1})),
    ?assertEqual(#{}, Input(<<>>)),
    ?assertEqual(#{}, Input(7)),
    ?assertEqual(#{~"arguments" => ~"{oops"}, Input(~"{oops")),
    ?assertEqual(#{~"arguments" => ~"[1]"}, Input(~"[1]")).

missing_arguments_test() ->
    Call = #{id => ~"c", function => #{name => ~"t"}},
    {ok, #{content := [Block]}} = parse(choice(#{tool_calls => [Call]}, ~"tool_calls")),
    ?assertEqual(#{}, maps:get(input, Block)).

tool_call_id_synthesised_test() ->
    Id = fun(Call) ->
        {ok, #{content := [B]}} = parse(choice(#{tool_calls => [Call]}, ~"tool_calls")),
        maps:get(id, B)
    end,
    F = #{name => ~"t", arguments => ~"{}"},
    ?assertMatch(<<"oai_tu_", _/binary>>, Id(#{function => F})),
    ?assertMatch(<<"oai_tu_", _/binary>>, Id(#{id => <<>>, function => F})),
    ?assertMatch(<<"oai_tu_", _/binary>>, Id(#{id => 3, function => F})).

finish_reasons_test() ->
    Stop = fun(R) ->
        {ok, #{stop_reason := S}} = parse(choice(#{content => ~"x"}, R)),
        S
    end,
    ?assertEqual(end_turn, Stop(~"stop")),
    ?assertEqual(max_tokens, Stop(~"length")),
    ?assertEqual(refusal, Stop(~"content_filter")),
    ?assertEqual(end_turn, Stop(null)),
    ?assertEqual(end_turn, parse_stop(#{choices => [#{message => #{content => ~"x"}}]})).

unknown_finish_reason_test() ->
    Novel = ~"brand_new_reason_7f3a",
    ?assertError(badarg, binary_to_existing_atom(Novel)),
    {ok, #{stop_reason := S}} = parse(choice(#{content => ~"x"}, Novel)),
    ?assertEqual(unknown, S),
    ?assertError(badarg, binary_to_existing_atom(Novel)).

usage_test() ->
    Usage = fun(U) ->
        {ok, #{usage := Out}} = parse((choice(#{content => ~"x"}, ~"stop"))#{usage => U}),
        Out
    end,
    ?assertEqual(
        #{input_tokens => 4, output_tokens => 3, cache_read_input_tokens => 8},
        Usage(#{
            prompt_tokens => 12,
            completion_tokens => 3,
            prompt_tokens_details => #{cached_tokens => 8}
        })
    ),
    ?assertEqual(
        #{input_tokens => 12, output_tokens => 3},
        Usage(#{
            prompt_tokens => 12,
            completion_tokens => 3,
            prompt_tokens_details => #{cached_tokens => 0}
        })
    ),
    ?assertEqual(
        #{input_tokens => 12, output_tokens => 3},
        Usage(#{
            prompt_tokens => 12,
            completion_tokens => 3,
            prompt_tokens_details => #{cached_tokens => 13}
        })
    ),
    ?assertEqual(
        #{input_tokens => 12, output_tokens => 3},
        Usage(#{prompt_tokens => 12, completion_tokens => 3, prompt_tokens_details => null})
    ),
    ?assertEqual(
        #{input_tokens => 0, output_tokens => 0},
        Usage(#{prompt_tokens => -1, completion_tokens => ~"3"})
    ),
    ?assertEqual(#{input_tokens => 0, output_tokens => 0}, Usage(#{})).

one_cached_token_test() ->
    {ok, #{usage := U}} = parse((choice(#{content => ~"x"}, ~"stop"))#{
        usage => #{
            prompt_tokens => 5,
            completion_tokens => 1,
            prompt_tokens_details => #{cached_tokens => 1}
        }
    }),
    ?assertEqual(#{input_tokens => 4, output_tokens => 1, cache_read_input_tokens => 1}, U).

no_usage_test() ->
    {ok, Resp} = parse((choice(#{content => ~"x"}, ~"stop"))#{usage => null}),
    ?assertNot(maps:is_key(usage, Resp)),
    {ok, Absent} = parse(choice(#{content => ~"x"}, ~"stop")),
    ?assertNot(maps:is_key(usage, Absent)).

empty_choices_test() ->
    ?assertEqual({ok, #{stop_reason => end_turn, content => []}}, parse(#{choices => []})),
    ?assertEqual({ok, #{stop_reason => end_turn, content => []}}, parse(#{})).

invalid_response_test() ->
    Invalid = [
        ~"<html>",
        ~"[1]",
        json_bin(#{choices => [#{message => null, finish_reason => ~"stop"}]}),
        json_bin(#{choices => [null]}),
        json_bin(#{choices => 1}),
        json_bin(choice(#{content => 5}, ~"stop")),
        json_bin(choice(#{tool_calls => [#{id => ~"c", function => null}]}, ~"tool_calls")),
        json_bin(
            choice(#{tool_calls => [#{id => ~"c", function => #{name => null}}]}, ~"tool_calls")
        ),
        json_bin(
            choice(#{tool_calls => [#{id => ~"c", function => #{name => <<>>}}]}, ~"tool_calls")
        ),
        json_bin(choice(#{tool_calls => [null]}, ~"tool_calls")),
        json_bin(choice(#{tool_calls => 1}, ~"tool_calls")),
        json_bin((choice(#{content => ~"x"}, ~"stop"))#{usage => 7})
    ],
    [
        ?assertMatch({error, {invalid_response, _}}, gakudan_llm_openai:parse_response(B))
     || B <- Invalid
    ].

invalid_response_body_bounded_test() ->
    Big = binary:copy(~"x", 5000),
    {error, {invalid_response, Excerpt}} = gakudan_llm_openai:parse_response(Big),
    ?assertMatch(<<_:1024/binary>>, Excerpt).

excerpt_never_splits_utf8_test() ->
    [
        begin
            Body = <<(binary:copy(~"a", Pad))/binary, "ééé tail"/utf8>>,
            {error, {invalid_response, <<Ex/binary>>}} = gakudan_llm_openai:parse_response(
                <<"{", Body/binary>>
            ),
            ?assert(byte_size(Ex) =< 1024),
            ?assert(is_binary(unicode:characters_to_binary(Ex))),
            ?assert(is_binary(iolist_to_binary(json:encode(Ex))))
        end
     || Pad <- [1017, 1018, 1019, 1020, 1021, 1022]
    ],
    Ascii = binary:copy(~"x", 5000),
    {error, {invalid_response, <<A/binary>>}} = gakudan_llm_openai:parse_response(Ascii),
    ?assertEqual(1024, byte_size(A)),
    {error, {invalid_response, Short}} = gakudan_llm_openai:parse_response(~"é!"),
    ?assertEqual(~"é!", Short).

%%% Endpoint, key and headers

api_url_test() ->
    ?assertEqual("https://api.openai.com/v1/chat/completions", gakudan_llm_openai:api_url(#{})),
    ?assertEqual(
        "https://gw.example/openai/v1/chat/completions",
        gakudan_llm_openai:api_url(#{base_url => ~"https://gw.example/openai/v1//"})
    ),
    ?assertEqual(
        "http://h/v1/chat/completions", gakudan_llm_openai:api_url(#{base_url => "http://h/v1"})
    ),
    ?assertEqual("/chat/completions", gakudan_llm_openai:api_url(#{base_url => <<>>})).

api_key_test() ->
    Saved = os:getenv("OPENAI_API_KEY"),
    try
        os:unsetenv("OPENAI_API_KEY"),
        ?assertEqual({error, no_api_key}, gakudan_llm_openai:complete(req(#{}), #{})),
        ?assertEqual(
            {error, no_api_key}, gakudan_llm_openai:complete(req(#{}), #{api_key => <<>>})
        ),
        os:putenv("OPENAI_API_KEY", ""),
        ?assertEqual({error, no_api_key}, gakudan_llm_openai:complete(req(#{}), #{})),
        os:putenv("OPENAI_API_KEY", "from-env"),
        Bad = #{extra_headers => [{~"host", ~"x"}]},
        ?assertEqual({error, {invalid_header, ~"host"}}, gakudan_llm_openai:complete(req(#{}), Bad))
    after
        case Saved of
            false -> os:unsetenv("OPENAI_API_KEY");
            Value -> os:putenv("OPENAI_API_KEY", Value)
        end
    end.

headers_test() ->
    ?assertEqual(
        {ok, [{"authorization", "Bearer k"}]}, gakudan_llm_openai:headers(~"k", #{})
    ),
    ?assertEqual(
        {ok, [{"authorization", "Bearer k"}, {"x-run-id", "run-1"}, {"X-Trace", "a\tb"}]},
        gakudan_llm_openai:headers(
            ~"k", #{extra_headers => [{~"x-run-id", ~"run-1"}, {"X-Trace", "a\tb"}]}
        )
    ).

reserved_headers_refused_test() ->
    Names = [
        ~"Authorization",
        "proxy-authorization",
        ~"content-type",
        ~"Content-Length",
        ~"transfer-encoding",
        ~"HOST",
        ~"connection",
        ~"te",
        ~"trailer",
        ~"upgrade",
        ~"keep-alive",
        ~"expect"
    ],
    [
        ?assertEqual(
            {error, {invalid_header, N}},
            gakudan_llm_openai:headers(~"k", #{extra_headers => [{N, ~"v"}]})
        )
     || N <- Names
    ].

bad_header_names_refused_test() ->
    Names = [
        <<>>,
        "",
        ~"authorization:x",
        ~"authorization ",
        ~"x run",
        ~"x\r\ny",
        ~"x(y)",
        [$x, 300],
        [$x, [$y]]
    ],
    [
        ?assertEqual(
            {error, {invalid_header, N}},
            gakudan_llm_openai:headers(~"k", #{extra_headers => [{N, ~"v"}]})
        )
     || N <- Names
    ].

bad_header_values_refused_test() ->
    Values = [
        ~"a\r\nx-evil: 1",
        ~"a\nb",
        <<"a", 0, "b">>,
        <<"caf", 16#C3, 16#A9>>,
        [$a, 16#7F],
        [$a, [$b]]
    ],
    [
        ?assertEqual(
            {error, {invalid_header, ~"x-run-id"}},
            gakudan_llm_openai:headers(~"k", #{extra_headers => [{~"x-run-id", V}]})
        )
     || V <- Values
    ].

bad_header_shapes_refused_test() ->
    Entries = [{'x-a', ~"1"}, {~"x-a", 1}, {~"x-a", ~"1", extra}, ~"x-a"],
    [
        ?assertEqual(
            {error, {invalid_header, E}}, gakudan_llm_openai:headers(~"k", #{extra_headers => [E]})
        )
     || E <- Entries
    ],
    ?assertEqual(
        {error, {invalid_header, #{~"x-a" => ~"1"}}},
        gakudan_llm_openai:headers(~"k", #{extra_headers => #{~"x-a" => ~"1"}})
    ).

header_value_boundaries_test() ->
    ?assertEqual(
        {ok, [{"authorization", "Bearer k"}, {"x-a", " ~"}]},
        gakudan_llm_openai:headers(~"k", #{extra_headers => [{~"x-a", ~" ~"}]})
    ),
    ?assertEqual(
        {error, {invalid_header, ~"x-a"}},
        gakudan_llm_openai:headers(~"k", #{extra_headers => [{~"x-a", [16#1F]}]})
    ).

first_bad_header_reported_test() ->
    Extra = [{~"x-ok", ~"1"}, {~"host", ~"x"}, {~"te", ~"y"}],
    ?assertEqual(
        {error, {invalid_header, ~"host"}},
        gakudan_llm_openai:headers(~"k", #{extra_headers => Extra})
    ).

%%% Over HTTP

complete_round_trip_test() ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, S} = mcp_stub_server:start(fun(_) -> choice(#{content => ~"pong"}, ~"stop") end),
    {ok, Resp} = gakudan_llm_openai:complete(req(#{}), http_opts(S)),
    ?assertEqual([#{type => text, text => ~"pong"}], maps:get(content, Resp)),
    ?assertEqual(end_turn, maps:get(stop_reason, Resp)),
    mcp_stub_server:stop(S).

complete_error_status_test() ->
    {ok, _} = application:ensure_all_started(inets),
    Big = binary:copy(~"e", 5000),
    {ok, S} = mcp_stub_server:start(fun(_) -> {503, Big} end),
    ?assertEqual(
        {error, {http_error, 503, binary:part(Big, 0, 1024)}},
        gakudan_llm_openai:complete(req(#{}), http_opts(S))
    ),
    mcp_stub_server:stop(S).

%%% Helpers

http_opts(S) ->
    #{api_key => ~"k", base_url => list_to_binary(mcp_stub_server:url(S))}.

req(Extra) ->
    maps:merge(
        #{
            model => ~"m1",
            system => <<>>,
            tools => [],
            messages => [#{role => user, content => ~"hi"}]
        },
        Extra
    ).

choice(Message, Finish) ->
    #{choices => [#{index => 0, message => Message, finish_reason => Finish}]}.

json_bin(Map) ->
    iolist_to_binary(json:encode(Map)).

parse(Map) ->
    gakudan_llm_openai:parse_response(json_bin(Map)).

parse_stop(Map) ->
    {ok, #{stop_reason := S}} = parse(Map),
    S.
