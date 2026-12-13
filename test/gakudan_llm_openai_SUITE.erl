-module(gakudan_llm_openai_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    text_only_request/1,
    system_prompt_is_first_message/1,
    max_tokens_precedence/1,
    max_completion_tokens_param/1,
    tools_become_functions/1,
    tool_choice_mapping/1,
    request_options/1,
    response_format_is_json_schema/1,
    tool_use_becomes_tool_calls/1,
    tool_results_become_tool_messages/1,
    tool_results_precede_text/1,
    text_reply/1,
    tool_call_reply/1,
    tool_calls_win_over_stop/1,
    malformed_arguments_kept/1,
    missing_tool_call_id_synthesised/1,
    finish_reasons/1,
    unknown_finish_reason/1,
    usage_forwarded/1,
    no_usage/1,
    empty_choices/1,
    invalid_json/1,
    api_url_default/1,
    api_url_trims_slash/1,
    no_api_key/1,
    extra_headers_appended/1,
    extra_header_cannot_replace_auth/1,
    extra_header_rejects_line_break/1,
    http_round_trip/1,
    http_error_status/1,
    invalid_header_sends_nothing/1,
    agent_tool_loop/1
]).

all() ->
    [
        text_only_request,
        system_prompt_is_first_message,
        max_tokens_precedence,
        max_completion_tokens_param,
        tools_become_functions,
        tool_choice_mapping,
        request_options,
        response_format_is_json_schema,
        tool_use_becomes_tool_calls,
        tool_results_become_tool_messages,
        tool_results_precede_text,
        text_reply,
        tool_call_reply,
        tool_calls_win_over_stop,
        malformed_arguments_kept,
        missing_tool_call_id_synthesised,
        finish_reasons,
        unknown_finish_reason,
        usage_forwarded,
        no_usage,
        empty_choices,
        invalid_json,
        api_url_default,
        api_url_trims_slash,
        no_api_key,
        extra_headers_appended,
        extra_header_cannot_replace_auth,
        extra_header_rejects_line_break,
        http_round_trip,
        http_error_status,
        invalid_header_sends_nothing,
        agent_tool_loop
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(gakudan),
    Config.

end_per_suite(_Config) ->
    ok.

%%% Request body

text_only_request(_Config) ->
    Body = gakudan_llm_openai:build_body(req(#{}), #{}),
    ?assertEqual(~"m1", maps:get(model, Body)),
    ?assertEqual([#{role => ~"user", content => ~"hi"}], maps:get(messages, Body)),
    ?assertEqual(4096, maps:get(max_tokens, Body)),
    ?assertNot(maps:is_key(tools, Body)),
    ?assertNot(maps:is_key(tool_choice, Body)).

system_prompt_is_first_message(_Config) ->
    Body = gakudan_llm_openai:build_body(req(#{system => ~"Be terse."}), #{}),
    ?assertEqual(
        [#{role => ~"system", content => ~"Be terse."}, #{role => ~"user", content => ~"hi"}],
        maps:get(messages, Body)
    ).

max_tokens_precedence(_Config) ->
    ?assertEqual(
        200, maps:get(max_tokens, gakudan_llm_openai:build_body(req(#{}), #{max_tokens => 200}))
    ),
    ?assertEqual(
        50,
        maps:get(
            max_tokens,
            gakudan_llm_openai:build_body(req(#{max_tokens => 50}), #{max_tokens => 200})
        )
    ).

max_completion_tokens_param(_Config) ->
    Body = gakudan_llm_openai:build_body(
        req(#{max_tokens => 64}), #{max_tokens_param => max_completion_tokens}
    ),
    ?assertEqual(64, maps:get(max_completion_tokens, Body)),
    ?assertNot(maps:is_key(max_tokens, Body)).

tools_become_functions(_Config) ->
    Schema = #{type => ~"object", properties => #{q => #{type => ~"string"}}},
    Body = gakudan_llm_openai:build_body(
        req(#{tools => [#{name => ~"search", description => ~"Search.", input_schema => Schema}]}),
        #{}
    ),
    ?assertEqual(
        [
            #{
                type => ~"function",
                function => #{name => ~"search", description => ~"Search.", parameters => Schema}
            }
        ],
        maps:get(tools, Body)
    ).

tool_choice_mapping(_Config) ->
    Choice = fun(C) ->
        maps:get(tool_choice, gakudan_llm_openai:build_body(req(#{tool_choice => C}), #{}))
    end,
    ?assertEqual(~"auto", Choice(auto)),
    ?assertEqual(~"required", Choice(any)),
    ?assertEqual(~"none", Choice(none)),
    ?assertEqual(
        #{type => ~"function", function => #{name => ~"search"}}, Choice({tool, ~"search"})
    ).

request_options(_Config) ->
    Body = gakudan_llm_openai:build_body(
        req(#{temperature => 0.2, stop_sequences => [~"END"]}), #{}
    ),
    ?assertEqual(0.2, maps:get(temperature, Body)),
    ?assertEqual([~"END"], maps:get(stop, Body)).

response_format_is_json_schema(_Config) ->
    Schema = #{type => ~"object", properties => #{n => #{type => ~"integer"}}},
    Body = gakudan_llm_openai:build_body(req(#{response_format => Schema}), #{}),
    ?assertEqual(
        #{
            type => ~"json_schema",
            json_schema => #{name => ~"structured_output", schema => Schema}
        },
        maps:get(response_format, Body)
    ).

tool_use_becomes_tool_calls(_Config) ->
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

tool_results_become_tool_messages(_Config) ->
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
                #{type => tool_result, tool_use_id => ~"c2", is_error => true, content => ~"two"}
            ]
        }
    ]),
    [Assistant, R1, R2] = Msgs,
    ?assertEqual(null, maps:get(content, Assistant)),
    ?assertEqual(#{role => ~"tool", tool_call_id => ~"c1", content => ~"one"}, R1),
    ?assertEqual(#{role => ~"tool", tool_call_id => ~"c2", content => ~"two"}, R2),
    ?assertMatch(<<_/binary>>, iolist_to_binary(json:encode(Msgs))).

tool_results_precede_text(_Config) ->
    Msgs = gakudan_llm_openai:translate_messages([
        #{
            role => user,
            content => [
                #{type => text, text => ~"also this"},
                #{type => tool_result, tool_use_id => ~"c1", content => ~"done"}
            ]
        }
    ]),
    ?assertEqual(
        [
            #{role => ~"tool", tool_call_id => ~"c1", content => ~"done"},
            #{role => ~"user", content => ~"also this"}
        ],
        Msgs
    ).

%%% Response parsing

text_reply(_Config) ->
    {ok, Resp} = parse(choice(#{content => ~"hello"}, ~"stop")),
    ?assertEqual(end_turn, maps:get(stop_reason, Resp)),
    ?assertEqual([#{type => text, text => ~"hello"}], maps:get(content, Resp)).

tool_call_reply(_Config) ->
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

tool_calls_win_over_stop(_Config) ->
    Message = #{
        content => ~"calling",
        tool_calls => [#{id => ~"c", function => #{name => ~"t", arguments => ~"{}"}}]
    },
    {ok, Resp} = parse(choice(Message, ~"stop")),
    ?assertEqual(tool_use, maps:get(stop_reason, Resp)),
    ?assertMatch([#{type := text}, #{type := tool_use, input := #{}}], maps:get(content, Resp)).

malformed_arguments_kept(_Config) ->
    Message = #{tool_calls => [#{id => ~"c", function => #{name => ~"t", arguments => ~"{oops"}}]},
    {ok, #{content := [Block]}} = parse(choice(Message, ~"tool_calls")),
    ?assertEqual(#{~"arguments" => ~"{oops"}, maps:get(input, Block)).

missing_tool_call_id_synthesised(_Config) ->
    Message = #{tool_calls => [#{function => #{name => ~"t", arguments => ~"{}"}}]},
    {ok, #{content := [Block]}} = parse(choice(Message, ~"tool_calls")),
    ?assertMatch(<<"oai_tu_", _/binary>>, maps:get(id, Block)).

finish_reasons(_Config) ->
    Stop = fun(R) ->
        {ok, #{stop_reason := S}} = parse(choice(#{content => ~"x"}, R)),
        S
    end,
    ?assertEqual(end_turn, Stop(~"stop")),
    ?assertEqual(max_tokens, Stop(~"length")),
    ?assertEqual(refusal, Stop(~"content_filter")),
    ?assertEqual(end_turn, Stop(null)).

unknown_finish_reason(_Config) ->
    Novel = ~"brand_new_reason_7f3a",
    ?assertError(badarg, binary_to_existing_atom(Novel)),
    {ok, #{stop_reason := S}} = parse(choice(#{content => ~"x"}, Novel)),
    ?assertEqual(unknown, S),
    ?assertError(badarg, binary_to_existing_atom(Novel)).

usage_forwarded(_Config) ->
    Body = (choice(#{content => ~"x"}, ~"stop"))#{
        usage => #{
            prompt_tokens => 12,
            completion_tokens => 3,
            prompt_tokens_details => #{cached_tokens => 8}
        }
    },
    {ok, Resp} = parse(Body),
    ?assertEqual(
        #{input_tokens => 12, output_tokens => 3, cache_read_input_tokens => 8},
        maps:get(usage, Resp)
    ).

no_usage(_Config) ->
    {ok, Resp} = parse((choice(#{content => ~"x"}, ~"stop"))#{usage => null}),
    ?assertNot(maps:is_key(usage, Resp)).

empty_choices(_Config) ->
    ?assertEqual({ok, #{stop_reason => end_turn, content => []}}, parse(#{choices => []})).

invalid_json(_Config) ->
    ?assertMatch({error, {invalid_response, _}}, gakudan_llm_openai:parse_response(~"<html>")),
    ?assertMatch({error, {invalid_response, _}}, gakudan_llm_openai:parse_response(~"[1]")).

%%% Endpoint, key and headers

api_url_default(_Config) ->
    ?assertEqual("https://api.openai.com/v1/chat/completions", gakudan_llm_openai:api_url(#{})).

api_url_trims_slash(_Config) ->
    ?assertEqual(
        "https://gw.example/openai/v1/chat/completions",
        gakudan_llm_openai:api_url(#{base_url => ~"https://gw.example/openai/v1/"})
    ).

no_api_key(_Config) ->
    os:unsetenv("OPENAI_API_KEY"),
    ?assertEqual({error, no_api_key}, gakudan_llm_openai:complete(req(#{}), #{})),
    ?assertEqual({error, no_api_key}, gakudan_llm_openai:complete(req(#{}), #{api_key => <<>>})).

extra_headers_appended(_Config) ->
    ?assertEqual(
        {ok, [{"authorization", "Bearer k"}, {"x-run-id", "run-1"}]},
        gakudan_llm_openai:headers(~"k", #{extra_headers => [{~"x-run-id", ~"run-1"}]})
    ).

extra_header_cannot_replace_auth(_Config) ->
    ?assertEqual(
        {error, {invalid_header, ~"Authorization"}},
        gakudan_llm_openai:headers(~"k", #{extra_headers => [{~"Authorization", ~"Bearer x"}]})
    ),
    ?assertEqual(
        {error, {invalid_header, "content-type"}},
        gakudan_llm_openai:headers(~"k", #{extra_headers => [{"content-type", "text/plain"}]})
    ).

extra_header_rejects_line_break(_Config) ->
    ?assertEqual(
        {error, {invalid_header, ~"x-run-id"}},
        gakudan_llm_openai:headers(
            ~"k", #{extra_headers => [{~"x-run-id", ~"a\r\nx-evil: 1"}]}
        )
    ).

%%% Over HTTP

http_round_trip(_Config) ->
    {ok, Server} = mcp_stub_server:start(fun(_Body) ->
        choice(#{content => ~"from stub"}, ~"stop")
    end),
    try
        Opts = #{
            api_key => ~"virtual-key",
            base_url => base_url(Server),
            extra_headers => [{~"x-sekisho-run-id", ~"run-abc"}]
        },
        {ok, Resp} = gakudan_llm_openai:complete(req(#{system => ~"sys"}), Opts),
        ?assertEqual([#{type => text, text => ~"from stub"}], maps:get(content, Resp)),
        [Call] = mcp_stub_server:calls(Server),
        ?assertEqual(~"/v1/chat/completions", maps:get(path, Call)),
        Headers = maps:get(headers, Call),
        ?assertEqual(
            {"authorization", ~"Bearer virtual-key"}, lists:keyfind("authorization", 1, Headers)
        ),
        ?assertEqual(
            {"x-sekisho-run-id", ~"run-abc"}, lists:keyfind("x-sekisho-run-id", 1, Headers)
        ),
        ?assertMatch(
            #{~"model" := ~"m1", ~"messages" := [#{~"role" := ~"system"}, _]}, maps:get(body, Call)
        )
    after
        mcp_stub_server:stop(Server)
    end.

http_error_status(_Config) ->
    {ok, Server} = mcp_stub_server:start(fun(_Body) ->
        {401, ~"{\"error\":\"bad key\"}"}
    end),
    try
        Result = gakudan_llm_openai:complete(
            req(#{}), #{api_key => ~"wrong", base_url => base_url(Server)}
        ),
        ?assertEqual({error, {http_error, 401, ~"{\"error\":\"bad key\"}"}}, Result),
        ?assertEqual(credential, gakudan_llm:error_class(element(2, Result)))
    after
        mcp_stub_server:stop(Server)
    end.

invalid_header_sends_nothing(_Config) ->
    {ok, Server} = mcp_stub_server:start(fun(_Body) -> choice(#{content => ~"x"}, ~"stop") end),
    try
        Opts = #{
            api_key => ~"k",
            base_url => base_url(Server),
            extra_headers => [{~"authorization", ~"Bearer other"}]
        },
        ?assertEqual(
            {error, {invalid_header, ~"authorization"}}, gakudan_llm_openai:complete(req(#{}), Opts)
        ),
        ?assertEqual([], mcp_stub_server:calls(Server))
    after
        mcp_stub_server:stop(Server)
    end.

agent_tool_loop(_Config) ->
    {ok, Server} = mcp_stub_server:start(fun(Body) ->
        Msgs = maps:get(~"messages", Body),
        case [M || #{~"role" := ~"tool"} = M <- Msgs] of
            [] ->
                Call = #{
                    id => ~"call_1",
                    type => ~"function",
                    function => #{name => ~"echo_tool", arguments => ~"{\"msg\":\"ping\"}"}
                },
                choice(#{content => null, tool_calls => [Call]}, ~"tool_calls");
            [#{~"content" := Echoed}] ->
                choice(#{content => <<"echoed ", Echoed/binary>>}, ~"stop")
        end
    end),
    RunId = ~"run-openai-e2e",
    try
        {ok, _Sup, RunId} = gakudan:start_run(#{
            run_id => RunId,
            agents => [agent_with_tool_mod],
            router => {gakudan_router_round_robin, #{}},
            llm =>
                {gakudan_llm_openai, #{
                    api_key => ~"k",
                    base_url => base_url(Server),
                    extra_headers => [{~"x-sekisho-run-id", RunId}]
                }},
            max_turns => 1
        }),
        ok = gakudan:send(RunId, ~"go"),
        {ok, Entries} = gakudan:await(RunId, 5000),
        ?assertMatch([#{content := ~"echoed ping"} | _], [E || #{role := {agent, _}} = E <- Entries]),
        [First, Second] = mcp_stub_server:calls(Server),
        [
            ?assertEqual(
                {"x-sekisho-run-id", RunId},
                lists:keyfind("x-sekisho-run-id", 1, maps:get(headers, C))
            )
         || C <- [First, Second]
        ],
        #{~"messages" := SecondMsgs} = maps:get(body, Second),
        ?assertMatch(
            [
                #{~"role" := ~"system"},
                #{~"role" := ~"user"},
                #{~"role" := ~"assistant", ~"tool_calls" := [#{~"id" := ~"call_1"}]},
                #{~"role" := ~"tool", ~"tool_call_id" := ~"call_1", ~"content" := ~"ping"}
            ],
            SecondMsgs
        )
    after
        _ = gakudan:stop(RunId),
        mcp_stub_server:stop(Server)
    end.

%%% Helpers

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

parse(Map) ->
    gakudan_llm_openai:parse_response(iolist_to_binary(json:encode(Map))).

base_url(Server) ->
    iolist_to_binary(["http://127.0.0.1:", integer_to_list(mcp_stub_server:port(Server)), "/v1"]).
