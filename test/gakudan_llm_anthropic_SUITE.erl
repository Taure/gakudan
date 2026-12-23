-module(gakudan_llm_anthropic_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0]).
-export([http_error_body_is_bounded/1, usage_keeps_only_integers/1, non_object_response/1]).
-export([log/2]).
-export([
    empty_system_passes_through/1,
    non_empty_system_gets_cache_control/1,
    empty_tools_pass_through/1,
    single_tool_gets_cache_control/1,
    only_last_tool_gets_cache_control/1,
    build_body_caches_system_and_tools/1,
    build_body_with_no_tools_omits_tools_key/1,
    build_body_threads_generation_options/1,
    build_body_request_max_tokens_overrides_opts/1,
    build_body_tool_choice_variants/1,
    build_body_response_format_adds_structured_tool/1,
    parse_response_surfaces_cache_creation_tokens/1,
    parse_response_surfaces_cache_read_tokens/1,
    parse_response_omits_cache_fields_when_absent/1,
    parse_response_handles_missing_usage/1,
    no_api_key_returns_error/1,
    api_url_defaults_to_anthropic/1,
    api_url_honours_base_url/1,
    sse_parser_splits_complete_events/1,
    sse_parser_holds_partial_event_in_acc/1,
    sse_parser_ignores_event_without_data/1,
    apply_event_accumulates_text_delta/1,
    apply_event_accumulates_tool_use_partial_json/1,
    apply_event_records_stop_reason_and_usage/1,
    e2e_text_only_stream/1,
    e2e_stream_split_across_chunks/1,
    e2e_tool_use_stream/1,
    family_follows_model_id/1,
    claude5_body_uses_output_config/1,
    claude5_body_drops_temperature/1,
    claude5_refuses_forced_tool_choice/1,
    thinking_blocks_parse_and_replay/1,
    stream_accumulates_thinking/1,
    stream_keeps_unknown_blocks/1,
    forced_tool_choice_per_model/1,
    sampling_per_model/1,
    temperature_warning_once/1,
    unknown_block_warning_once/1,
    timeout_per_family/1,
    refusal_stop_details_parsed/1,
    stop_details_are_bounded/1,
    stream_refuses_forced_tool_choice/1
]).

all() ->
    [
        http_error_body_is_bounded,
        non_object_response,
        usage_keeps_only_integers,
        empty_system_passes_through,
        non_empty_system_gets_cache_control,
        empty_tools_pass_through,
        single_tool_gets_cache_control,
        only_last_tool_gets_cache_control,
        build_body_caches_system_and_tools,
        build_body_with_no_tools_omits_tools_key,
        build_body_threads_generation_options,
        build_body_request_max_tokens_overrides_opts,
        build_body_tool_choice_variants,
        build_body_response_format_adds_structured_tool,
        parse_response_surfaces_cache_creation_tokens,
        parse_response_surfaces_cache_read_tokens,
        parse_response_omits_cache_fields_when_absent,
        parse_response_handles_missing_usage,
        no_api_key_returns_error,
        api_url_defaults_to_anthropic,
        api_url_honours_base_url,
        sse_parser_splits_complete_events,
        sse_parser_holds_partial_event_in_acc,
        sse_parser_ignores_event_without_data,
        apply_event_accumulates_text_delta,
        apply_event_accumulates_tool_use_partial_json,
        apply_event_records_stop_reason_and_usage,
        e2e_text_only_stream,
        e2e_stream_split_across_chunks,
        e2e_tool_use_stream,
        family_follows_model_id,
        claude5_body_uses_output_config,
        claude5_body_drops_temperature,
        claude5_refuses_forced_tool_choice,
        thinking_blocks_parse_and_replay,
        stream_accumulates_thinking,
        stream_keeps_unknown_blocks,
        forced_tool_choice_per_model,
        sampling_per_model,
        temperature_warning_once,
        unknown_block_warning_once,
        timeout_per_family,
        refusal_stop_details_parsed,
        stop_details_are_bounded,
        stream_refuses_forced_tool_choice
    ].

empty_system_passes_through(_Config) ->
    ?assertEqual(<<>>, gakudan_llm_anthropic:system_with_cache(<<>>)).

non_empty_system_gets_cache_control(_Config) ->
    [Block] = gakudan_llm_anthropic:system_with_cache(~"You are terse."),
    ?assertEqual(text, maps:get(type, Block)),
    ?assertEqual(~"You are terse.", maps:get(text, Block)),
    ?assertEqual(#{type => ephemeral}, maps:get(cache_control, Block)).

empty_tools_pass_through(_Config) ->
    ?assertEqual([], gakudan_llm_anthropic:tools_with_cache([])).

single_tool_gets_cache_control(_Config) ->
    Tool = #{name => ~"echo", description => ~"Echo.", input_schema => #{}},
    [Cached] = gakudan_llm_anthropic:tools_with_cache([Tool]),
    ?assertEqual(#{type => ephemeral}, maps:get(cache_control, Cached)),
    ?assertEqual(~"echo", maps:get(name, Cached)).

only_last_tool_gets_cache_control(_Config) ->
    Tools = [
        #{name => ~"a", description => ~"A", input_schema => #{}},
        #{name => ~"b", description => ~"B", input_schema => #{}},
        #{name => ~"c", description => ~"C", input_schema => #{}}
    ],
    [A, B, C] = gakudan_llm_anthropic:tools_with_cache(Tools),
    ?assertNot(maps:is_key(cache_control, A)),
    ?assertNot(maps:is_key(cache_control, B)),
    ?assertEqual(#{type => ephemeral}, maps:get(cache_control, C)).

build_body_caches_system_and_tools(_Config) ->
    Body = gakudan_llm_anthropic:build_body(
        #{
            model => ~"claude-sonnet-4-6",
            system => ~"You are an agent.",
            tools => [
                #{name => ~"echo", description => ~"Echo.", input_schema => #{}}
            ],
            messages => [#{role => user, content => ~"hi"}]
        },
        #{}
    ),
    [SystemBlock] = maps:get(system, Body),
    ?assertEqual(#{type => ephemeral}, maps:get(cache_control, SystemBlock)),
    [ToolBlock] = maps:get(tools, Body),
    ?assertEqual(#{type => ephemeral}, maps:get(cache_control, ToolBlock)),
    ?assertEqual(~"claude-sonnet-4-6", maps:get(model, Body)).

build_body_with_no_tools_omits_tools_key(_Config) ->
    Body = gakudan_llm_anthropic:build_body(
        #{
            model => ~"claude-sonnet-4-6",
            system => ~"You are an agent.",
            tools => [],
            messages => [#{role => user, content => ~"hi"}]
        },
        #{}
    ),
    ?assertNot(maps:is_key(tools, Body)).

build_body_threads_generation_options(_Config) ->
    Body = gakudan_llm_anthropic:build_body(
        #{
            model => ~"claude-sonnet-4-6",
            system => ~"sys",
            tools => [],
            messages => [#{role => user, content => ~"hi"}],
            temperature => 0.2,
            stop_sequences => [~"STOP"],
            max_tokens => 256
        },
        #{}
    ),
    ?assertEqual(0.2, maps:get(temperature, Body)),
    ?assertEqual([~"STOP"], maps:get(stop_sequences, Body)),
    ?assertEqual(256, maps:get(max_tokens, Body)).

build_body_request_max_tokens_overrides_opts(_Config) ->
    Body = gakudan_llm_anthropic:build_body(
        #{
            model => ~"claude-sonnet-4-6",
            system => ~"sys",
            tools => [],
            messages => [#{role => user, content => ~"hi"}],
            max_tokens => 99
        },
        #{max_tokens => 4096}
    ),
    ?assertEqual(99, maps:get(max_tokens, Body)).

build_body_tool_choice_variants(_Config) ->
    Mk = fun(Choice) ->
        Body = gakudan_llm_anthropic:build_body(
            #{
                model => ~"m",
                system => ~"sys",
                tools => [#{name => ~"echo", description => ~"E", input_schema => #{}}],
                messages => [#{role => user, content => ~"hi"}],
                tool_choice => Choice
            },
            #{}
        ),
        maps:get(tool_choice, Body)
    end,
    ?assertEqual(#{type => ~"auto"}, Mk(auto)),
    ?assertEqual(#{type => ~"any"}, Mk(any)),
    ?assertEqual(#{type => ~"none"}, Mk(none)),
    ?assertEqual(#{type => ~"tool", name => ~"echo"}, Mk({tool, ~"echo"})).

build_body_response_format_adds_structured_tool(_Config) ->
    Schema = #{
        type => ~"object",
        properties => #{score => #{type => ~"integer"}},
        required => [~"score"]
    },
    Body = gakudan_llm_anthropic:build_body(
        #{
            model => ~"m",
            system => ~"sys",
            tools => [],
            messages => [#{role => user, content => ~"hi"}],
            response_format => Schema
        },
        #{}
    ),
    Name = gakudan_llm_anthropic:structured_output_tool_name(),
    ?assertEqual(#{type => ~"tool", name => Name}, maps:get(tool_choice, Body)),
    [Tool] = maps:get(tools, Body),
    ?assertEqual(Name, maps:get(name, Tool)),
    ?assertEqual(Schema, maps:get(input_schema, Tool)).

parse_response_surfaces_cache_creation_tokens(_Config) ->
    Body = iolist_to_binary(
        json:encode(#{
            content => [#{type => ~"text", text => ~"hi"}],
            stop_reason => ~"end_turn",
            usage => #{
                input_tokens => 10,
                output_tokens => 5,
                cache_creation_input_tokens => 42
            }
        })
    ),
    {ok, Resp} = gakudan_llm_anthropic:parse_response(Body),
    Usage = maps:get(usage, Resp),
    ?assertEqual(42, maps:get(cache_creation_input_tokens, Usage)),
    ?assertNot(maps:is_key(cache_read_input_tokens, Usage)).

parse_response_surfaces_cache_read_tokens(_Config) ->
    Body = iolist_to_binary(
        json:encode(#{
            content => [#{type => ~"text", text => ~"hi"}],
            stop_reason => ~"end_turn",
            usage => #{
                input_tokens => 10,
                output_tokens => 5,
                cache_read_input_tokens => 99
            }
        })
    ),
    {ok, Resp} = gakudan_llm_anthropic:parse_response(Body),
    Usage = maps:get(usage, Resp),
    ?assertEqual(99, maps:get(cache_read_input_tokens, Usage)),
    ?assertNot(maps:is_key(cache_creation_input_tokens, Usage)).

parse_response_omits_cache_fields_when_absent(_Config) ->
    Body = iolist_to_binary(
        json:encode(#{
            content => [#{type => ~"text", text => ~"hi"}],
            stop_reason => ~"end_turn",
            usage => #{input_tokens => 10, output_tokens => 5}
        })
    ),
    {ok, Resp} = gakudan_llm_anthropic:parse_response(Body),
    Usage = maps:get(usage, Resp),
    ?assertEqual(10, maps:get(input_tokens, Usage)),
    ?assertEqual(5, maps:get(output_tokens, Usage)),
    ?assertNot(maps:is_key(cache_creation_input_tokens, Usage)),
    ?assertNot(maps:is_key(cache_read_input_tokens, Usage)).

parse_response_handles_missing_usage(_Config) ->
    Body = iolist_to_binary(
        json:encode(#{
            content => [#{type => ~"text", text => ~"hi"}],
            stop_reason => ~"end_turn"
        })
    ),
    {ok, Resp} = gakudan_llm_anthropic:parse_response(Body),
    ?assertNot(maps:is_key(usage, Resp)).

no_api_key_returns_error(_Config) ->
    os:unsetenv("ANTHROPIC_API_KEY"),
    Req = #{
        model => ~"claude-sonnet-4-6",
        system => ~"sys",
        tools => [],
        messages => [#{role => user, content => ~"hi"}]
    },
    ?assertEqual({error, no_api_key}, gakudan_llm_anthropic:complete(Req, #{})).

api_url_defaults_to_anthropic(_Config) ->
    ?assertEqual("https://api.anthropic.com/v1/messages", gakudan_llm_anthropic:api_url(#{})).

api_url_honours_base_url(_Config) ->
    %% A gateway/proxy origin (+ optional prefix); the backend appends /v1/messages.
    ?assertEqual(
        "http://sekisho.internal/anthropic/v1/messages",
        gakudan_llm_anthropic:api_url(#{base_url => ~"http://sekisho.internal/anthropic"})
    ),
    %% A plain string base_url works too.
    ?assertEqual(
        "http://localhost:9000/v1/messages",
        gakudan_llm_anthropic:api_url(#{base_url => "http://localhost:9000"})
    ).

sse_parser_splits_complete_events(_Config) ->
    Chunk = iolist_to_binary([
        ~"event: message_start\n",
        ~"data: {\"type\":\"message_start\"}\n\n",
        ~"event: ping\n",
        ~"data: {\"type\":\"ping\"}\n\n"
    ]),
    {Events, Rest} = gakudan_llm_anthropic:parse_sse(Chunk, <<>>),
    ?assertEqual(<<>>, Rest),
    ?assertEqual(2, length(Events)),
    [E1, E2] = Events,
    ?assertEqual(~"message_start", maps:get(~"type", E1)),
    ?assertEqual(~"ping", maps:get(~"type", E2)).

sse_parser_holds_partial_event_in_acc(_Config) ->
    Chunk1 = iolist_to_binary([
        ~"event: content_block_delta\n",
        ~"data: {\"type\":\"content_block_delta\",\"index\":0,",
        ~"\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}"
    ]),
    {Events1, Acc1} = gakudan_llm_anthropic:parse_sse(Chunk1, <<>>),
    ?assertEqual([], Events1),
    {Events2, Acc2} = gakudan_llm_anthropic:parse_sse(~"\n\n", Acc1),
    ?assertEqual(<<>>, Acc2),
    ?assertEqual(1, length(Events2)),
    [E] = Events2,
    ?assertEqual(~"content_block_delta", maps:get(~"type", E)).

sse_parser_ignores_event_without_data(_Config) ->
    %% A comment-only event keeps the connection alive but carries no JSON.
    Chunk = ~": keepalive\n\n",
    {Events, Rest} = gakudan_llm_anthropic:parse_sse(Chunk, <<>>),
    ?assertEqual(<<>>, Rest),
    ?assertEqual([], Events).

apply_event_accumulates_text_delta(_Config) ->
    Acc0 = #{
        blocks => #{},
        stop_reason => undefined,
        usage => #{input_tokens => 0, output_tokens => 0}
    },
    Start = #{
        ~"type" => ~"content_block_start",
        ~"index" => 0,
        ~"content_block" => #{~"type" => ~"text"}
    },
    Delta1 = #{
        ~"type" => ~"content_block_delta",
        ~"index" => 0,
        ~"delta" => #{~"type" => ~"text_delta", ~"text" => ~"hel"}
    },
    Delta2 = #{
        ~"type" => ~"content_block_delta",
        ~"index" => 0,
        ~"delta" => #{~"type" => ~"text_delta", ~"text" => ~"lo"}
    },
    Acc1 = gakudan_llm_anthropic:apply_anthropic_event(Start, Acc0),
    Acc2 = gakudan_llm_anthropic:apply_anthropic_event(Delta1, Acc1),
    Acc3 = gakudan_llm_anthropic:apply_anthropic_event(Delta2, Acc2),
    Block = maps:get(0, maps:get(blocks, Acc3)),
    ?assertEqual(text, maps:get(type, Block)),
    ?assertEqual(~"hello", maps:get(text, Block)).

apply_event_accumulates_tool_use_partial_json(_Config) ->
    Acc0 = #{
        blocks => #{},
        stop_reason => undefined,
        usage => #{input_tokens => 0, output_tokens => 0}
    },
    Start = #{
        ~"type" => ~"content_block_start",
        ~"index" => 1,
        ~"content_block" => #{
            ~"type" => ~"tool_use",
            ~"id" => ~"toolu_abc",
            ~"name" => ~"echo"
        }
    },
    Delta1 = #{
        ~"type" => ~"content_block_delta",
        ~"index" => 1,
        ~"delta" => #{~"type" => ~"input_json_delta", ~"partial_json" => ~"{\"x\":"}
    },
    Delta2 = #{
        ~"type" => ~"content_block_delta",
        ~"index" => 1,
        ~"delta" => #{~"type" => ~"input_json_delta", ~"partial_json" => ~"1}"}
    },
    Acc1 = gakudan_llm_anthropic:apply_anthropic_event(Start, Acc0),
    Acc2 = gakudan_llm_anthropic:apply_anthropic_event(Delta1, Acc1),
    Acc3 = gakudan_llm_anthropic:apply_anthropic_event(Delta2, Acc2),
    Block = maps:get(1, maps:get(blocks, Acc3)),
    ?assertEqual(tool_use, maps:get(type, Block)),
    ?assertEqual(~"toolu_abc", maps:get(id, Block)),
    ?assertEqual(~"echo", maps:get(name, Block)),
    ?assertEqual(~"{\"x\":1}", maps:get(partial_json, Block)).

apply_event_records_stop_reason_and_usage(_Config) ->
    Acc0 = #{
        blocks => #{},
        stop_reason => undefined,
        usage => #{input_tokens => 5, output_tokens => 0}
    },
    Event = #{
        ~"type" => ~"message_delta",
        ~"delta" => #{~"stop_reason" => ~"end_turn"},
        ~"usage" => #{~"output_tokens" => 12}
    },
    Acc = gakudan_llm_anthropic:apply_anthropic_event(Event, Acc0),
    ?assertEqual(end_turn, maps:get(stop_reason, Acc)),
    Usage = maps:get(usage, Acc),
    ?assertEqual(5, maps:get(input_tokens, Usage)),
    ?assertEqual(12, maps:get(output_tokens, Usage)).

%% End-to-end pipeline: canned SSE bytes -> subscriber events + finalised response.

e2e_text_only_stream(_Config) ->
    Ref = make_ref(),
    SSE = canned_text_stream(),
    {Pending, Acc} = drive_stream(Ref, [SSE]),
    ?assertEqual(<<>>, Pending),
    Resp = gakudan_llm_anthropic:finalise(Acc),
    %% subscriber receives start/text_delta sequence/message_delta in order
    Events = collect_stream_events(Ref, 200),
    Texts = [T || {text_delta, T} <- Events],
    ?assertEqual([~"Hello, ", ~"world", ~"!"], Texts),
    ?assert(
        lists:any(
            fun
                ({message_delta, _}) -> true;
                (_) -> false
            end,
            Events
        )
    ),
    %% finalised response
    ?assertEqual(end_turn, maps:get(stop_reason, Resp)),
    [#{type := text, text := Full}] = maps:get(content, Resp),
    ?assertEqual(~"Hello, world!", Full),
    Usage = maps:get(usage, Resp),
    ?assertEqual(8, maps:get(input_tokens, Usage)),
    ?assertEqual(5, maps:get(output_tokens, Usage)).

e2e_stream_split_across_chunks(_Config) ->
    %% Feed the same bytes but split inside an SSE event boundary.
    Ref = make_ref(),
    Full = canned_text_stream(),
    Mid = byte_size(Full) div 2,
    <<Chunk1:Mid/binary, Chunk2/binary>> = Full,
    {Pending, Acc} = drive_stream(Ref, [Chunk1, Chunk2]),
    ?assertEqual(<<>>, Pending),
    Resp = gakudan_llm_anthropic:finalise(Acc),
    Events = collect_stream_events(Ref, 200),
    Texts = [T || {text_delta, T} <- Events],
    ?assertEqual([~"Hello, ", ~"world", ~"!"], Texts),
    [#{type := text, text := Joined}] = maps:get(content, Resp),
    ?assertEqual(~"Hello, world!", Joined).

e2e_tool_use_stream(_Config) ->
    Ref = make_ref(),
    SSE = canned_tool_use_stream(),
    {_Pending, Acc} = drive_stream(Ref, [SSE]),
    Resp = gakudan_llm_anthropic:finalise(Acc),
    Events = collect_stream_events(Ref, 200),
    %% subscriber sees tool_use_start then input_json deltas
    ?assert(
        lists:any(
            fun
                ({tool_use_start, #{id := ~"toolu_abc", name := ~"echo"}}) -> true;
                (_) -> false
            end,
            Events
        )
    ),
    JsonDeltas = [J || {tool_use_input_delta, #{partial_json := J}} <- Events],
    ?assertEqual([~"{\"x\":", ~"1}"], JsonDeltas),
    %% finalised response: tool_use stop_reason, input decoded from partial JSON
    ?assertEqual(tool_use, maps:get(stop_reason, Resp)),
    [Block] = maps:get(content, Resp),
    ?assertEqual(tool_use, maps:get(type, Block)),
    ?assertEqual(~"toolu_abc", maps:get(id, Block)),
    ?assertEqual(~"echo", maps:get(name, Block)),
    ?assertEqual(#{~"x" => 1}, maps:get(input, Block)).

%% drives feed_stream_chunk/4 across a list of chunks, returning final {pending, stream_acc}.
%% Sends subscriber messages to a child collector keyed off Ref.
drive_stream(Ref, Chunks) ->
    Self = self(),
    Sub = spawn_link(fun() ->
        Self ! {collector_ready, Ref},
        collector_loop(Self, Ref, [])
    end),
    receive
        {collector_ready, Ref} -> ok
    after 1000 ->
        error(collector_timeout)
    end,
    Acc0 = gakudan_llm_anthropic:fresh_stream_acc(),
    {_, Pending, Acc} = lists:foldl(
        fun(Chunk, {Subscriber, P, A}) ->
            {NewP, NewA} = gakudan_llm_anthropic:feed_stream_chunk(Chunk, P, A, {Subscriber, Ref}),
            {Subscriber, NewP, NewA}
        end,
        {Sub, <<>>, Acc0},
        Chunks
    ),
    Sub ! {drain, Ref, self()},
    receive
        {drained, Ref, Events} ->
            put({drained, Ref}, Events),
            {Pending, Acc}
    after 1000 ->
        error(drain_timeout)
    end.

collector_loop(Parent, Ref, Acc) ->
    receive
        {gakudan_llm_stream, Ref, Event} ->
            collector_loop(Parent, Ref, [Event | Acc]);
        {drain, Ref, From} ->
            From ! {drained, Ref, lists:reverse(Acc)}
    end.

collect_stream_events(Ref, _Timeout) ->
    case erase({drained, Ref}) of
        undefined -> [];
        Events -> Events
    end.

canned_text_stream() ->
    Events = [
        {~"message_start", #{
            ~"type" => ~"message_start",
            ~"message" => #{~"usage" => #{~"input_tokens" => 8, ~"output_tokens" => 0}}
        }},
        {~"content_block_start", #{
            ~"type" => ~"content_block_start",
            ~"index" => 0,
            ~"content_block" => #{~"type" => ~"text", ~"text" => ~""}
        }},
        {~"content_block_delta", #{
            ~"type" => ~"content_block_delta",
            ~"index" => 0,
            ~"delta" => #{~"type" => ~"text_delta", ~"text" => ~"Hello, "}
        }},
        {~"content_block_delta", #{
            ~"type" => ~"content_block_delta",
            ~"index" => 0,
            ~"delta" => #{~"type" => ~"text_delta", ~"text" => ~"world"}
        }},
        {~"content_block_delta", #{
            ~"type" => ~"content_block_delta",
            ~"index" => 0,
            ~"delta" => #{~"type" => ~"text_delta", ~"text" => ~"!"}
        }},
        {~"content_block_stop", #{~"type" => ~"content_block_stop", ~"index" => 0}},
        {~"message_delta", #{
            ~"type" => ~"message_delta",
            ~"delta" => #{~"stop_reason" => ~"end_turn"},
            ~"usage" => #{~"output_tokens" => 5}
        }},
        {~"message_stop", #{~"type" => ~"message_stop"}}
    ],
    encode_sse(Events).

canned_tool_use_stream() ->
    Events = [
        {~"message_start", #{
            ~"type" => ~"message_start",
            ~"message" => #{~"usage" => #{~"input_tokens" => 12, ~"output_tokens" => 0}}
        }},
        {~"content_block_start", #{
            ~"type" => ~"content_block_start",
            ~"index" => 0,
            ~"content_block" => #{
                ~"type" => ~"tool_use",
                ~"id" => ~"toolu_abc",
                ~"name" => ~"echo"
            }
        }},
        {~"content_block_delta", #{
            ~"type" => ~"content_block_delta",
            ~"index" => 0,
            ~"delta" => #{~"type" => ~"input_json_delta", ~"partial_json" => ~"{\"x\":"}
        }},
        {~"content_block_delta", #{
            ~"type" => ~"content_block_delta",
            ~"index" => 0,
            ~"delta" => #{~"type" => ~"input_json_delta", ~"partial_json" => ~"1}"}
        }},
        {~"content_block_stop", #{~"type" => ~"content_block_stop", ~"index" => 0}},
        {~"message_delta", #{
            ~"type" => ~"message_delta",
            ~"delta" => #{~"stop_reason" => ~"tool_use"},
            ~"usage" => #{~"output_tokens" => 7}
        }},
        {~"message_stop", #{~"type" => ~"message_stop"}}
    ],
    encode_sse(Events).

encode_sse(Events) ->
    iolist_to_binary(
        [
            [<<"event: ">>, Name, <<"\ndata: ">>, json:encode(Json), <<"\n\n">>]
         || {Name, Json} <- Events
        ]
    ).

family_follows_model_id(_Config) ->
    Claude5 = [
        ~"claude-sonnet-5-5",
        ~"claude-opus-5",
        ~"claude-fable-5-2",
        ~"claude-haiku-5-5",
        ~"us.anthropic.claude-opus-5-5",
        ~"claude-sonnet-5-5@20261101"
    ],
    Legacy = [
        ~"claude-sonnet-4-6",
        ~"claude-opus-4-8",
        ~"claude-sonnet-4-5@20250929",
        ~"claude-3-5-sonnet-20241022",
        ~"claude-haiku-4-5-20251001",
        ~"stub",
        ~"gpt-5"
    ],
    [?assertEqual(claude5, gakudan_llm_anthropic:family(M, #{}), M) || M <- Claude5],
    [?assertEqual(legacy, gakudan_llm_anthropic:family(M, #{}), M) || M <- Legacy],
    ?assertEqual(claude5, gakudan_llm_anthropic:family(~"house-model", #{family => claude5})),
    ?assertEqual(legacy, gakudan_llm_anthropic:family(~"claude-sonnet-5-5", #{family => legacy})).

claude5_body_uses_output_config(_Config) ->
    Schema = #{type => ~"object", properties => #{n => #{type => ~"integer"}}},
    Tool = #{name => ~"echo", description => ~"Echo.", input_schema => #{}},
    Req = (claude5_req())#{tools => [Tool], response_format => Schema},
    {ok, Body} = gakudan_llm_anthropic:request_body(Req, #{}),
    ?assertEqual(
        #{format => #{type => ~"json_schema", schema => Schema}}, maps:get(output_config, Body)
    ),
    ?assertEqual([~"echo"], [maps:get(name, T) || T <- maps:get(tools, Body)]),
    ?assertNot(maps:is_key(tool_choice, Body)),
    Legacy = gakudan_llm_anthropic:build_body(Req#{model => ~"claude-sonnet-4-6"}, #{}),
    ?assertNot(maps:is_key(output_config, Legacy)),
    ?assertMatch(#{type := ~"tool"}, maps:get(tool_choice, Legacy)).

claude5_body_drops_temperature(_Config) ->
    Req = (claude5_req())#{temperature => 0.2, stop_sequences => [~"END"]},
    {ok, Body} = gakudan_llm_anthropic:request_body(Req, #{}),
    ?assertNot(maps:is_key(temperature, Body)),
    ?assertEqual([~"END"], maps:get(stop_sequences, Body)),
    ?assertEqual(16000, maps:get(max_tokens, Body)),
    ?assertEqual(
        2048, maps:get(max_tokens, gakudan_llm_anthropic:build_body(Req, #{max_tokens => 2048}))
    ),
    Legacy = gakudan_llm_anthropic:build_body(Req#{model => ~"claude-sonnet-4-6"}, #{}),
    ?assertEqual(0.2, maps:get(temperature, Legacy)),
    ?assertEqual(4096, maps:get(max_tokens, Legacy)).

claude5_refuses_forced_tool_choice(_Config) ->
    Req = claude5_req(),
    [
        ?assertEqual(
            {error, {unsupported, {tool_choice, C}}},
            gakudan_llm_anthropic:request_body(Req#{tool_choice => C}, #{})
        )
     || C <- [any, {tool, ~"echo"}]
    ],
    [
        ?assertMatch(
            {ok, #{tool_choice := #{type := _}}},
            gakudan_llm_anthropic:request_body(Req#{tool_choice => C}, #{})
        )
     || C <- [auto, none]
    ],
    ?assertMatch(
        {ok, #{tool_choice := #{type := ~"any"}}},
        gakudan_llm_anthropic:request_body(
            Req#{tool_choice => any, model => ~"claude-opus-4-8"}, #{}
        )
    ),
    ?assertEqual(
        {error, {unsupported, {tool_choice, any}}},
        gakudan_llm_anthropic:complete(Req#{tool_choice => any}, #{
            api_key => ~"k", base_url => ~"http://127.0.0.1:1"
        })
    ).

thinking_blocks_parse_and_replay(_Config) ->
    Wire = [
        #{~"type" => ~"thinking", ~"thinking" => ~"", ~"signature" => ~"sig=="},
        #{~"type" => ~"redacted_thinking", ~"data" => ~"opaque"},
        #{~"type" => ~"text", ~"text" => ~"hi"}
    ],
    Raw = iolist_to_binary(
        json:encode(#{~"content" => Wire, ~"stop_reason" => ~"end_turn"})
    ),
    {ok, #{content := Content}} = gakudan_llm_anthropic:parse_response(Raw),
    ?assertEqual(
        [
            #{type => thinking, thinking => ~"", signature => ~"sig=="},
            #{type => redacted_thinking, data => ~"opaque"},
            #{type => text, text => ~"hi"}
        ],
        Content
    ),
    Req = (claude5_req())#{
        messages => [
            #{role => user, content => ~"q"},
            #{role => assistant, content => Content},
            #{role => user, content => ~"again"}
        ]
    },
    {ok, Body} = gakudan_llm_anthropic:request_body(Req, #{}),
    #{~"messages" := [_, #{~"content" := Replayed}, _]} =
        json:decode(iolist_to_binary(json:encode(Body))),
    ?assertEqual(Wire, Replayed).

stream_accumulates_thinking(_Config) ->
    Events = [
        #{
            ~"type" => ~"content_block_start",
            ~"index" => 0,
            ~"content_block" => #{~"type" => ~"thinking", ~"thinking" => ~""}
        },
        delta(0, #{~"type" => ~"thinking_delta", ~"thinking" => ~"Let me "}),
        delta(0, #{~"type" => ~"thinking_delta", ~"thinking" => ~"think."}),
        delta(0, #{~"type" => ~"signature_delta", ~"signature" => ~"EqQB"}),
        #{~"type" => ~"content_block_stop", ~"index" => 0},
        #{
            ~"type" => ~"content_block_start",
            ~"index" => 1,
            ~"content_block" => #{~"type" => ~"redacted_thinking", ~"data" => ~"opaque"}
        },
        #{
            ~"type" => ~"content_block_start",
            ~"index" => 2,
            ~"content_block" => #{~"type" => ~"text", ~"text" => ~""}
        },
        delta(2, #{~"type" => ~"text_delta", ~"text" => ~"Done."})
    ],
    Acc = apply_all(Events),
    #{content := Content} = gakudan_llm_anthropic:finalise(Acc),
    ?assertEqual(
        [
            #{type => thinking, thinking => ~"Let me think.", signature => ~"EqQB"},
            #{type => redacted_thinking, data => ~"opaque"},
            #{type => text, text => ~"Done."}
        ],
        Content
    ).

stream_keeps_unknown_blocks(_Config) ->
    Block = #{~"type" => ~"fallback", ~"model" => ~"claude-opus-5-5"},
    Events = [
        #{~"type" => ~"content_block_start", ~"index" => 0, ~"content_block" => Block},
        delta(0, #{~"type" => ~"text_delta", ~"text" => ~"ignored"})
    ],
    #{content := Content} = gakudan_llm_anthropic:finalise(apply_all(Events)),
    ?assertEqual([Block], Content).

forced_tool_choice_per_model(_Config) ->
    Refused = [
        ~"claude-opus-5-5",
        ~"claude-sonnet-5-5",
        ~"claude-fable-5-1",
        ~"claude-fable-5-2",
        ~"claude-mythos-5-1",
        ~"claude-mythos-5-2",
        ~"us.anthropic.claude-opus-5-5",
        ~"claude-sonnet-5-5@20261101"
    ],
    Accepted = [
        ~"claude-haiku-5-5",
        ~"claude-opus-5-4",
        ~"claude-sonnet-5-4",
        ~"claude-opus-5",
        ~"claude-sonnet-5",
        ~"claude-fable-5",
        ~"claude-opus-4-8",
        ~"claude-opus-4-7",
        ~"claude-sonnet-4-6",
        ~"claude-3-5-sonnet-20241022",
        ~"stub"
    ],
    Req = (claude5_req())#{tool_choice => any},
    [
        ?assertEqual(
            {error, {unsupported, {tool_choice, any}}},
            gakudan_llm_anthropic:request_body(Req#{model => M}, #{}),
            M
        )
     || M <- Refused
    ],
    [
        ?assertMatch(
            {ok, #{tool_choice := #{type := ~"any"}}},
            gakudan_llm_anthropic:request_body(Req#{model => M}, #{}),
            M
        )
     || M <- Accepted
    ],
    ?assertEqual(
        {error, {unsupported, {tool_choice, any}}},
        gakudan_llm_anthropic:request_body(Req#{model => ~"house"}, #{family => claude5})
    ).

sampling_per_model(_Config) ->
    Dropped = [
        ~"claude-haiku-5-5",
        ~"claude-sonnet-5-5",
        ~"claude-sonnet-5",
        ~"claude-opus-5-5",
        ~"claude-opus-5",
        ~"claude-fable-5-2",
        ~"claude-mythos-5-1",
        ~"claude-opus-4-8",
        ~"claude-opus-4-7"
    ],
    Kept = [
        ~"claude-opus-4-6",
        ~"claude-sonnet-4-6",
        ~"claude-haiku-4-5",
        ~"claude-3-5-sonnet-20241022",
        ~"stub"
    ],
    Req = (claude5_req())#{temperature => 0.3},
    Temperature = fun(M) ->
        {ok, Body} = gakudan_llm_anthropic:request_body(Req#{model => M}, #{}),
        maps:get(temperature, Body, dropped)
    end,
    [?assertEqual(dropped, Temperature(M), M) || M <- Dropped],
    [?assertEqual(0.3, Temperature(M), M) || M <- Kept],
    {ok, Legacy48} = gakudan_llm_anthropic:request_body(Req#{model => ~"claude-opus-4-8"}, #{}),
    ?assertEqual(4096, maps:get(max_tokens, Legacy48)).

temperature_warning_once(_Config) ->
    Req = (claude5_req())#{temperature => 0.3},
    Logs = in_fresh_process(fun() ->
        [{ok, _} = gakudan_llm_anthropic:request_body(Req, #{}) || _ <- [1, 2, 3]]
    end),
    ?assertEqual(1, count_events(gakudan_llm_temperature_dropped, Logs)).

unknown_block_warning_once(_Config) ->
    Raw = iolist_to_binary(
        json:encode(#{
            ~"content" => [
                #{~"type" => ~"novel"}, #{~"type" => ~"novel"}, #{~"type" => ~"other"}
            ],
            ~"stop_reason" => ~"end_turn"
        })
    ),
    Logs = in_fresh_process(fun() ->
        [{ok, _} = gakudan_llm_anthropic:parse_response(Raw) || _ <- [1, 2]]
    end),
    ?assertEqual(2, count_events(gakudan_llm_unknown_block, Logs)).

timeout_per_family(_Config) ->
    ?assertEqual(600000, gakudan_llm_anthropic:request_timeout(~"claude-sonnet-5-5", #{})),
    ?assertEqual(60000, gakudan_llm_anthropic:request_timeout(~"claude-sonnet-4-6", #{})),
    ?assertEqual(
        5000, gakudan_llm_anthropic:request_timeout(~"claude-sonnet-5-5", #{timeout => 5000})
    ),
    ?assertEqual(1, gakudan_llm_anthropic:request_timeout(~"claude-sonnet-4-6", #{timeout => 1})),
    [
        ?assertEqual(
            60000, gakudan_llm_anthropic:request_timeout(~"claude-sonnet-4-6", #{timeout => T}), T
        )
     || T <- [0, -1, ~"5000"]
    ].

refusal_stop_details_parsed(_Config) ->
    Raw = iolist_to_binary(
        json:encode(#{
            ~"content" => [],
            ~"stop_reason" => ~"refusal",
            ~"stop_details" => #{
                ~"type" => ~"refusal", ~"category" => ~"cyber", ~"explanation" => null
            }
        })
    ),
    ?assertEqual(
        {ok, #{
            stop_reason => refusal,
            content => [],
            stop_details => #{category => ~"cyber", explanation => null}
        }},
        gakudan_llm_anthropic:parse_response(Raw)
    ),
    Events = [
        #{
            ~"type" => ~"message_delta",
            ~"delta" => #{
                ~"stop_reason" => ~"refusal", ~"stop_details" => #{~"category" => ~"bio"}
            }
        }
    ],
    ?assertMatch(
        #{stop_reason := refusal, stop_details := #{category := ~"bio"}},
        gakudan_llm_anthropic:finalise(apply_all(Events))
    ).

stop_details_are_bounded(_Config) ->
    Raw = iolist_to_binary(
        json:encode(#{
            ~"content" => [],
            ~"stop_reason" => ~"refusal",
            ~"stop_details" => #{
                ~"category" => binary:copy(~"c", 100), ~"explanation" => binary:copy(~"e", 2000)
            }
        })
    ),
    {ok, #{stop_details := #{category := C, explanation := E}}} =
        gakudan_llm_anthropic:parse_response(Raw),
    ?assertEqual({64, 1024}, {byte_size(C), byte_size(E)}).

stream_refuses_forced_tool_choice(_Config) ->
    Req = (claude5_req())#{tool_choice => any},
    Opts = #{api_key => ~"k", stream_request_id => make_ref()},
    ?assertEqual(
        {error, {unsupported, {tool_choice, any}}},
        gakudan_llm_anthropic:stream_call(Req, Opts, self())
    ),
    receive
        {gakudan_llm_stream, _, _} = Msg -> ct:fail({sent, Msg})
    after 0 -> ok
    end.

log(Event, #{config := #{pid := Pid}}) ->
    Pid ! {captured_log, Event}.

in_fresh_process(Fun) ->
    Self = self(),
    Id = list_to_atom("capture_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = logger:add_handler(Id, ?MODULE, #{level => all, config => #{pid => Self}}),
    try
        {Pid, Mon} = spawn_monitor(Fun),
        receive
            {'DOWN', Mon, process, Pid, normal} -> ok
        after 5000 -> ct:fail(worker_stuck)
        end,
        drain([])
    after
        logger:remove_handler(Id)
    end.

drain(Acc) ->
    receive
        {captured_log, Event} -> drain([Event | Acc])
    after 100 -> lists:reverse(Acc)
    end.

count_events(Name, Logs) ->
    length([E || #{msg := {report, #{event := N}}} = E <- Logs, N =:= Name]).

claude5_req() ->
    #{
        model => ~"claude-sonnet-5-5",
        system => ~"",
        tools => [],
        messages => [#{role => user, content => ~"hi"}]
    }.

delta(Idx, Delta) ->
    #{~"type" => ~"content_block_delta", ~"index" => Idx, ~"delta" => Delta}.

apply_all(Events) ->
    apply_all(Events, gakudan_llm_anthropic:fresh_stream_acc()).

apply_all([], Acc) -> Acc;
apply_all([E | Rest], Acc) -> apply_all(Rest, gakudan_llm_anthropic:apply_anthropic_event(E, Acc)).

http_error_body_is_bounded(_Config) ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    Big = binary:copy(~"e", 3_000_000),
    {ok, Server} = mcp_stub_server:start(fun(_) -> {500, Big} end),
    Url = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [mcp_stub_server:port(Server)])),
    Req = #{
        model => ~"claude-sonnet-4-6",
        system => ~"sys",
        tools => [],
        messages => [#{role => user, content => ~"hi"}]
    },
    Opts = #{api_key => ~"k", base_url => Url},
    try
        {error, {http_error, 500, Body}} = gakudan_llm_anthropic:complete(Req, Opts),
        ?assertEqual(binary:copy(~"e", 1024), Body),
        StreamOpts = Opts#{stream_request_id => make_ref()},
        {error, {http_error, 500, SBody}} = gakudan_llm_anthropic:stream_call(
            Req, StreamOpts, self()
        ),
        ?assertMatch(<<_:1024/binary>>, SBody)
    after
        mcp_stub_server:stop(Server)
    end,
    ?assertEqual({http_error, 502, ~"short"}, gakudan_http:http_error(502, ~"short")).

non_object_response(_Config) ->
    Cases = [
        {~"[1,2]", array},
        {~"\"secret body\"", string},
        {~"42", number},
        {~"true", boolean},
        {~"null", null}
    ],
    [
        ?assertEqual(
            {error, {unexpected_response, Type}}, gakudan_llm_anthropic:parse_response(Body)
        )
     || {Body, Type} <- Cases
    ],
    {ok, _} = application:ensure_all_started([inets, ssl]),
    {ok, Server} = mcp_stub_server:start(fun(_) -> {200, ~"[\"echoed\"]"} end),
    Url = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [mcp_stub_server:port(Server)])),
    try
        ?assertEqual(
            {error, {unexpected_response, array}},
            gakudan_llm_anthropic:complete(claude5_req(), #{api_key => ~"k", base_url => Url})
        )
    after
        mcp_stub_server:stop(Server)
    end.

usage_keeps_only_integers(_Config) ->
    Body = iolist_to_binary(
        json:encode(#{
            ~"stop_reason" => ~"end_turn",
            ~"content" => [],
            ~"usage" => #{
                ~"input_tokens" => ~"lots",
                ~"output_tokens" => 7,
                ~"cache_creation_input_tokens" => [1, 2, 3],
                ~"cache_read_input_tokens" => 4,
                ~"extra" => #{~"nested" => 1}
            }
        })
    ),
    {ok, #{usage := Usage}} = gakudan_llm_anthropic:parse_response(Body),
    ?assertEqual(#{input_tokens => 0, output_tokens => 7, cache_read_input_tokens => 4}, Usage),
    {ok, #{usage := Odd}} = gakudan_llm_anthropic:parse_response(
        ~"{\"content\":[],\"usage\":[1,2]}"
    ),
    ?assertEqual(#{input_tokens => 0, output_tokens => 0}, Odd).
