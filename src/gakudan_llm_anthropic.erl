-module(gakudan_llm_anthropic).
-moduledoc """
Anthropic Messages API adapter.

Reads the API key from `Opts` (`api_key => ~"sk-ant-..."`) or, if absent, from
the `ANTHROPIC_API_KEY` env var. The model comes from the agent's `model/0`
callback, e.g. `~"claude-sonnet-5-5"`.

Set `base_url => ~"https://..."` in `Opts` to route through an
Anthropic-compatible gateway or proxy (e.g. an LLM control plane); the backend
appends `/v1/messages`, so point it at the origin + any prefix. Defaults to
`https://api.anthropic.com`. The `x-api-key` header carries whatever key you
pass, so a gateway can authenticate with its own virtual key.

## Prompt caching

The system prompt and tool definitions are automatically marked with
`cache_control: {type: ephemeral}` so Anthropic caches them across calls
within the same 5-minute window. For an agent that runs several turns
back-to-back, this drops the cost of the system + tools portion to ~10%
of the uncached rate on every call after the first.

Anthropic silently ignores the cache hint below model-specific minimum
token thresholds (1024 for Sonnet, 2048 for Haiku), so the hint is
harmless for short prompts.

Cache hits and creations are surfaced in the response `usage` map as
`cache_read_input_tokens` and `cache_creation_input_tokens` (in addition
to the standard `input_tokens` and `output_tokens`). Only integer counts
are kept; any other value in the upstream `usage` object is dropped.

The body of a non-2xx response is cut to 1024 bytes in
`{error, {http_error, Code, Body}}`.

## Claude 5 models

The request body depends on the model family (`family/2`), see
[ADR 0028](docs/adr/0028-claude-5-models.md). For Claude 5 models:

- `response_format` is sent as `output_config.format` (JSON outputs) and the
  object comes back as a JSON `text` block. Older models keep the forced
  `structured_output` tool.
- `max_tokens` defaults to 16000, since thinking is on and counts against it,
  and the request timeout defaults to 10 minutes.

Two capabilities are checked per model id rather than per family:

- `tool_choice` `any` or `{tool, Name}` is refused with
  `{error, {unsupported, {tool_choice, Choice}}}` before any request is sent
  on the models that reject forced tool use: Claude Opus 5.5, Sonnet 5.5,
  Fable 5.1 / 5.2 and Mythos 5.1 / 5.2 (and later 5.x releases of those
  lines). Haiku 5.5, Opus 5, Sonnet 5 and Fable 5 accept it.
- `temperature` is dropped on the models that reject sampling parameters
  (every Claude 5 model, and Opus 4.7 / 4.8), with one warning per calling
  process.
- `thinking` and `redacted_thinking` blocks are returned as content blocks
  and must be sent back unchanged in the assistant turn, which
  `gakudan_turn` does.

Set `family => claude5 | legacy` in `Opts` when the model id does not say
(a gateway alias, for instance).
""".

-behaviour(gakudan_llm).

-export([complete/2, stream_call/3]).
-export([build_body/2, request_body/2, family/2, request_timeout/2]).
-export([forced_tool_choice/2, sampling/2]).
-export([parse_response/1, system_with_cache/1, tools_with_cache/1]).
-export([structured_output_tool_name/0]).
-export([api_url/1, http_error/2, json_type/1]).
-export([parse_sse/2, apply_anthropic_event/2]).
-export([fresh_stream_acc/0, feed_stream_chunk/4, finalise/1]).
-export_type([sse_acc/0, stream_acc/0, family/0]).

-include_lib("kernel/include/logger.hrl").

-type family() :: claude5 | legacy.

-define(MAX_ERROR_BODY, 1024).
-define(DEFAULT_BASE_URL, "https://api.anthropic.com").
-define(MESSAGES_PATH, "/v1/messages").
-define(VERSION, "2023-06-01").
-define(DEFAULT_MAX_TOKENS, 4096).
-define(CLAUDE5_MAX_TOKENS, 16000).
-define(DEFAULT_TIMEOUT, 60_000).
-define(CLAUDE5_TIMEOUT, 600_000).
-define(MAX_WARNED_BLOCK_TYPES, 16).
-define(STRUCTURED_OUTPUT_TOOL, ~"structured_output").

complete(Req, Opts) ->
    case api_key(Opts) of
        undefined -> {error, no_api_key};
        Key -> do_complete(Key, Req, Opts)
    end.

do_complete(ApiKey, Req, Opts) ->
    case request_body(Req, Opts) of
        {ok, Body} -> post(ApiKey, Body, Opts);
        {error, _} = Err -> Err
    end.

post(ApiKey, Body, Opts) ->
    ok = ensure_inets(),
    Headers = [
        {"x-api-key", binary_to_list(ApiKey)},
        {"anthropic-version", ?VERSION}
    ],
    Request = {api_url(Opts), Headers, "application/json", iolist_to_binary(json:encode(Body))},
    Timeout = request_timeout(maps:get(model, Body), Opts),
    case httpc:request(post, Request, [{timeout, Timeout}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _RespHdrs, RespBody}} ->
            parse_response(RespBody);
        {ok, {{_, Code, _}, _, RespBody}} ->
            {error, http_error(Code, RespBody)};
        {error, Reason} ->
            {error, Reason}
    end.

-doc """
The request body to send, or an error for a request the model cannot serve:
`{unsupported, {tool_choice, Choice}}` for forced tool use on a model that
rejects it (`forced_tool_choice/2`). Drops `temperature` on a model that
rejects sampling parameters (`sampling/2`), logging a warning once per
calling process. Used by this module and by `gakudan_llm_vertex`.
""".
-spec request_body(gakudan_llm:request(), map()) -> {ok, map()} | {error, term()}.
request_body(#{model := Model} = Req, Opts) ->
    Choice = maps:get(tool_choice, Req, undefined),
    Forced = Choice =:= any orelse is_tuple(Choice),
    case {Forced andalso not forced_tool_choice(Model, Opts), sampling(Model, Opts)} of
        {true, _} ->
            {error, {unsupported, {tool_choice, Choice}}};
        {false, false} when is_map_key(temperature, Req) ->
            warn_once(temperature_dropped, #{
                event => gakudan_llm_temperature_dropped,
                model => Model,
                temperature => maps:get(temperature, Req)
            }),
            {ok, build_body(maps:remove(temperature, Req), Opts)};
        {false, _} ->
            {ok, build_body(Req, Opts)}
    end.

-doc """
The request shape a model id calls for: `claude5` for Claude models of major
version 5 and later, `legacy` otherwise, including ids that are not Claude
model ids. `family => claude5 | legacy` in `Opts` overrides the guess.
""".
-spec family(binary(), map()) -> family().
family(_Model, #{family := Family}) when Family =:= claude5; Family =:= legacy ->
    Family;
family(Model, _Opts) ->
    case version(Model) of
        {_Line, Major, _Minor} when Major >= 5 -> claude5;
        _ -> legacy
    end.

-doc """
Whether the model accepts forced tool use (`tool_choice` `any` or
`{tool, Name}`). False for Claude Opus 5.5, Sonnet 5.5, Fable 5.1 and later
and Mythos 5.1 and later in the 5 series. An id that names no Claude model
version follows `family`: `claude5` is treated as rejecting it.
""".
-spec forced_tool_choice(binary(), map()) -> boolean().
forced_tool_choice(Model, Opts) ->
    case version(Model) of
        {Line, 5, Minor} when Line =:= fable; Line =:= mythos -> Minor < 1;
        {Line, 5, Minor} when Line =:= opus; Line =:= sonnet -> Minor < 5;
        {_Line, Major, _Minor} when Major > 0 -> true;
        unknown -> family(Model, Opts) =:= legacy
    end.

-doc """
Whether the model accepts sampling parameters (`temperature`). False for
every Claude model of major version 5 and later and for Opus 4.7 and 4.8.
An id that names no Claude model version follows `family`.
""".
-spec sampling(binary(), map()) -> boolean().
sampling(Model, Opts) ->
    case version(Model) of
        {_Line, Major, _Minor} when Major >= 5 -> false;
        {opus, 4, Minor} -> Minor < 7;
        {_Line, Major, _Minor} when Major > 0 -> true;
        unknown -> family(Model, Opts) =:= legacy
    end.

-doc """
The HTTP timeout in milliseconds: `timeout` from `Opts`, else 10 minutes
for the `claude5` family, whose thinking turns run long, and 60 seconds for
the rest.
""".
-spec request_timeout(binary(), map()) -> pos_integer().
request_timeout(Model, Opts) ->
    case {maps:get(timeout, Opts, undefined), family(Model, Opts)} of
        {T, _} when is_integer(T), T > 0 -> T;
        {_, claude5} -> ?CLAUDE5_TIMEOUT;
        {_, legacy} -> ?DEFAULT_TIMEOUT
    end.

%% `claude-<line>-<major>[-<minor>]` and the older `claude-<major>-<minor>-<line>`,
%% with any platform prefix and date or `@` snapshot suffix.
version(Model) when is_binary(Model) ->
    case binary:split(Model, ~"claude-") of
        [_, Rest] -> version(binary:split(Rest, [~"-", ~"@", ~"."], [global]), undefined, []);
        _ -> unknown
    end;
version(_Model) ->
    unknown.

version([], Line, [Minor, Major | _]) when Line =/= undefined -> {Line, Major, Minor};
version([], Line, [Major]) when Line =/= undefined -> {Line, Major, 0};
version([], _Line, _Numbers) ->
    unknown;
version([Part | Rest], Line, Numbers) ->
    case {line(Part), string:to_integer(Part)} of
        {undefined, {N, <<>>}} when is_integer(N), N < 100, length(Numbers) < 2 ->
            version(Rest, Line, [N | Numbers]);
        {undefined, _} ->
            version(Rest, Line, Numbers);
        {L, _} when Line =:= undefined ->
            version(Rest, L, Numbers);
        {_, _} ->
            version(Rest, Line, Numbers)
    end.

line(~"opus") -> opus;
line(~"sonnet") -> sonnet;
line(~"haiku") -> haiku;
line(~"fable") -> fable;
line(~"mythos") -> mythos;
line(_) -> undefined.

warn_once(Key, Report) ->
    case get({?MODULE, Key}) of
        undefined ->
            put({?MODULE, Key}, warned),
            ?LOG_WARNING(Report);
        warned ->
            ok
    end.

-doc """
Build the JSON-encodable Anthropic request body from a gakudan request.

Optional `t:gakudan_llm:request/0` fields (`max_tokens`, `temperature`,
`stop_sequences`, `tool_choice`, `response_format`) are mapped to their
native Anthropic equivalents for the model family (`family/2`). A
`max_tokens` in the request takes precedence over one in `Opts`; absent
both, the backend default applies. Refuses nothing: `request_body/2` is
the checked body.
""".
build_body(#{model := Model, system := Sys, tools := Tools, messages := Msgs} = Req, Opts) ->
    Family = family(Model, Opts),
    Base = #{
        model => Model,
        system => system_with_cache(Sys),
        messages => normalise_messages(Msgs),
        max_tokens => max_tokens(Req, Opts, Family)
    },
    Base1 =
        case Tools of
            [] -> Base;
            _ -> Base#{tools => tools_with_cache(Tools)}
        end,
    apply_request_options(Base1, Req, Family).

max_tokens(Req, Opts, Family) ->
    case maps:get(max_tokens, Req, undefined) of
        undefined -> maps:get(max_tokens, Opts, default_max_tokens(Family));
        N -> N
    end.

default_max_tokens(claude5) -> ?CLAUDE5_MAX_TOKENS;
default_max_tokens(legacy) -> ?DEFAULT_MAX_TOKENS.

apply_request_options(Body, Req, legacy) ->
    Body1 = maybe_field(Body, temperature, temperature, Req),
    Body2 = maybe_field(Body1, stop_sequences, stop_sequences, Req),
    Body3 = maybe_tool_choice(Body2, Req),
    maybe_response_format(Body3, Req);
apply_request_options(Body, Req, claude5) ->
    Body1 = maybe_field(Body, stop_sequences, stop_sequences, Req),
    Body2 = maybe_tool_choice(Body1, Req),
    case maps:get(response_format, Req, undefined) of
        undefined ->
            Body2;
        Schema ->
            Body2#{output_config => #{format => #{type => ~"json_schema", schema => Schema}}}
    end.

maybe_field(Body, OutKey, ReqKey, Req) ->
    case maps:get(ReqKey, Req, undefined) of
        undefined -> Body;
        V -> Body#{OutKey => V}
    end.

maybe_tool_choice(Body, Req) ->
    case maps:get(tool_choice, Req, undefined) of
        undefined -> Body;
        Choice -> Body#{tool_choice => tool_choice(Choice)}
    end.

-doc """
The synthetic tool name used to coerce structured output when a request
carries a `response_format` schema. The parsed object surfaces as the
input of a `tool_use` block with this name.
""".
-spec structured_output_tool_name() -> binary().
structured_output_tool_name() ->
    ?STRUCTURED_OUTPUT_TOOL.

tool_choice(auto) -> #{type => ~"auto"};
tool_choice(any) -> #{type => ~"any"};
tool_choice(none) -> #{type => ~"none"};
tool_choice({tool, Name}) -> #{type => ~"tool", name => Name}.

%% Before Claude 5 the forced synthetic tool is the structured-output path that
%% works on every model; its input_schema is the requested schema.
maybe_response_format(Body, Req) ->
    case maps:get(response_format, Req, undefined) of
        undefined ->
            Body;
        Schema ->
            Tool = #{
                name => ?STRUCTURED_OUTPUT_TOOL,
                description => ~"Return the final answer as a structured object.",
                input_schema => Schema
            },
            ExistingTools = maps:get(tools, Body, []),
            Body#{
                tools => ExistingTools ++ [Tool],
                tool_choice => #{type => ~"tool", name => ?STRUCTURED_OUTPUT_TOOL}
            }
    end.

-doc """
Wrap a non-empty system prompt in a single text block tagged with
`cache_control: {type: ephemeral}`. An empty binary passes through
unchanged.
""".
system_with_cache(<<>>) ->
    <<>>;
system_with_cache(Sys) when is_binary(Sys) ->
    [#{type => text, text => Sys, cache_control => #{type => ephemeral}}].

-doc """
Mark the final tool spec with `cache_control: {type: ephemeral}` so the
whole `tools` array becomes a single cache breakpoint. Empty list
passes through unchanged.
""".
tools_with_cache([]) -> [];
tools_with_cache([Last]) -> [Last#{cache_control => #{type => ephemeral}}];
tools_with_cache([H | T]) -> [H | tools_with_cache(T)].

normalise_messages(Msgs) ->
    [normalise_message(M) || M <- Msgs].

normalise_message(#{role := R, content := C}) when is_binary(C) ->
    #{role => R, content => C};
normalise_message(#{role := R, content := C}) when is_list(C) ->
    #{role => R, content => C}.

-doc """
Decode an Anthropic JSON response into a gakudan response. A body that is
valid JSON but not an object is `{error, {unexpected_response, Type}}`,
`Type` being its JSON type (`array`, `string`, `number`, `boolean` or `null`).
""".
parse_response(Body) ->
    case json:decode(Body) of
        #{} = Decoded -> parse_object(Decoded);
        Other -> {error, {unexpected_response, json_type(Other)}}
    end.

-doc "The JSON type of a decoded value, for errors that must not carry it.".
-spec json_type(term()) -> array | string | number | boolean | null | object | other.
json_type(V) when is_map(V) -> object;
json_type(V) when is_list(V) -> array;
json_type(V) when is_binary(V) -> string;
json_type(V) when is_number(V) -> number;
json_type(V) when is_boolean(V) -> boolean;
json_type(null) -> null;
json_type(_) -> other.

parse_object(Decoded) ->
    Content = maps:get(~"content", Decoded, []),
    Stop = maps:get(~"stop_reason", Decoded, ~"end_turn"),
    Blocks = [parse_block(B) || B <- Content],
    Base0 = #{
        stop_reason => stop_reason_to_atom(Stop),
        content => Blocks
    },
    Base = with_stop_details(Base0, maps:get(~"stop_details", Decoded, undefined)),
    case maps:get(~"usage", Decoded, undefined) of
        undefined -> {ok, Base};
        Usage -> {ok, Base#{usage => parse_usage(Usage)}}
    end.

parse_usage(Usage) when is_map(Usage) ->
    apply_usage_update(#{input_tokens => 0, output_tokens => 0}, Usage);
parse_usage(_) ->
    #{input_tokens => 0, output_tokens => 0}.

-doc """
`{http_error, Code, Body}` with `Body` cut to 1024 bytes, so an upstream error
page cannot carry megabytes into a turn failure, a log line or the blackboard.
""".
-spec http_error(term(), term()) -> {http_error, term(), term()}.
http_error(Code, Body) when is_binary(Body), byte_size(Body) > ?MAX_ERROR_BODY ->
    {http_error, Code, binary:part(Body, 0, ?MAX_ERROR_BODY)};
http_error(Code, Body) ->
    {http_error, Code, Body}.

%% Map known Anthropic stop_reason values to atoms via an explicit whitelist.
%% Untrusted upstreams (a gateway behind base_url) could otherwise feed novel
%% values into binary_to_atom and exhaust the atom table, so anything outside
%% the known set collapses to the single fixed atom `unknown`.
stop_reason_to_atom(~"end_turn") -> end_turn;
stop_reason_to_atom(~"max_tokens") -> max_tokens;
stop_reason_to_atom(~"stop_sequence") -> stop_sequence;
stop_reason_to_atom(~"tool_use") -> tool_use;
stop_reason_to_atom(~"pause_turn") -> pause_turn;
stop_reason_to_atom(~"refusal") -> refusal;
stop_reason_to_atom(_Other) -> unknown.

parse_block(#{~"type" := ~"text", ~"text" := T}) ->
    #{type => text, text => T};
parse_block(#{~"type" := ~"tool_use", ~"id" := Id, ~"name" := Name, ~"input" := Input}) ->
    #{type => tool_use, id => Id, name => Name, input => Input};
parse_block(#{~"type" := ~"thinking", ~"thinking" := T, ~"signature" := S}) ->
    #{type => thinking, thinking => T, signature => S};
parse_block(#{~"type" := ~"redacted_thinking", ~"data" := D}) ->
    #{type => redacted_thinking, data => D};
parse_block(Other) ->
    unknown_block(Other).

%% Kept as received so the turn can be replayed; warned once per type and
%% calling process, for a bounded number of types.
unknown_block(Block) ->
    Type =
        case Block of
            #{~"type" := T} when is_binary(T) -> binary:part(T, 0, min(byte_size(T), 64));
            _ -> undefined
        end,
    Seen =
        case get({?MODULE, block_types}) of
            L when is_list(L) -> L;
            _ -> []
        end,
    case lists:member(Type, Seen) orelse length(Seen) >= ?MAX_WARNED_BLOCK_TYPES of
        true ->
            Block;
        false ->
            put({?MODULE, block_types}, [Type | Seen]),
            ?LOG_WARNING(#{event => gakudan_llm_unknown_block, type => Type}),
            Block
    end.

api_url(Opts) ->
    to_list(maps:get(base_url, Opts, ?DEFAULT_BASE_URL)) ++ ?MESSAGES_PATH.

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.

api_key(#{api_key := K}) when is_binary(K) -> K;
api_key(_) ->
    case os:getenv("ANTHROPIC_API_KEY") of
        false -> undefined;
        "" -> undefined;
        Val -> list_to_binary(Val)
    end.

ensure_inets() ->
    case inets:start() of
        ok -> ok;
        {error, {already_started, _}} -> ok
    end,
    case ssl:start() of
        ok -> ok;
        {error, {already_started, _}} -> ok
    end.

%%% Streaming %%%

-type sse_acc() :: binary().
-type stream_acc() :: #{
    blocks := #{non_neg_integer() => content_block_acc()},
    stop_reason := undefined | atom(),
    stop_details => map(),
    usage := map()
}.

-type content_block_acc() ::
    #{type := text, text := binary()}
    | #{type := tool_use, id := binary(), name := binary(), partial_json := binary()}
    | #{type := thinking, thinking := binary(), signature := binary()}
    | #{type := redacted_thinking, data := binary()}
    | #{binary() => term()}.

-doc "Stream from Anthropic's Messages API. See [ADR 0005](docs/adr/0005-streaming.md).".
-spec stream_call(gakudan_llm:request(), map(), pid()) ->
    {ok, gakudan_llm:response()} | {error, term()}.
stream_call(Req, Opts, Subscriber) ->
    case api_key(Opts) of
        undefined -> {error, no_api_key};
        Key -> do_stream(Key, Req, Opts, Subscriber)
    end.

do_stream(ApiKey, Req, Opts, Subscriber) ->
    case request_body(Req, Opts) of
        {ok, Body} -> stream_post(ApiKey, Body#{stream => true}, Req, Opts, Subscriber);
        {error, _} = Err -> Err
    end.

stream_post(ApiKey, Body, Req, Opts, Subscriber) ->
    ok = ensure_inets(),
    Headers = [
        {"x-api-key", binary_to_list(ApiKey)},
        {"anthropic-version", ?VERSION},
        {"accept", "text/event-stream"}
    ],
    Request = {api_url(Opts), Headers, "application/json", iolist_to_binary(json:encode(Body))},
    Timeout = request_timeout(maps:get(model, Req), Opts),
    Ref = maps:get(stream_request_id, Opts),
    Subscriber ! {gakudan_llm_stream, Ref, {start, #{model => maps:get(model, Req)}}},
    case
        httpc:request(
            post,
            Request,
            [{timeout, Timeout}],
            [{sync, false}, {stream, self}, {receiver, self()}, {body_format, binary}]
        )
    of
        {ok, ReqId} ->
            stream_loop(ReqId, Subscriber, Ref, <<>>, fresh_stream_acc(), Timeout);
        {error, Reason} ->
            Subscriber ! {gakudan_llm_stream, Ref, {exception, Reason}},
            {error, Reason}
    end.

-doc "Fresh streaming accumulator. Use as the initial state for `feed_stream_chunk/4`.".
-spec fresh_stream_acc() -> stream_acc().
fresh_stream_acc() ->
    #{blocks => #{}, stop_reason => undefined, usage => #{input_tokens => 0, output_tokens => 0}}.

-doc """
Feed one chunk of SSE bytes into the streaming pipeline. Updates the
pending-byte accumulator and the streaming accumulator, emitting
`gakudan_llm:stream_event()` messages to `Subscriber` as side effects.

Returns `{NewPending, NewStreamAcc}`. Call repeatedly with successive
chunks; on `message_stop` arrival call `finalise/1` on the final
accumulator to get the canonical `gakudan_llm:response()`.
""".
-spec feed_stream_chunk(binary(), sse_acc(), stream_acc(), {pid(), reference()}) ->
    {sse_acc(), stream_acc()}.
feed_stream_chunk(Chunk, Pending, Acc, {Subscriber, Ref}) ->
    {Events, NewPending} = parse_sse(Chunk, Pending),
    NewAcc = dispatch_events(Events, Subscriber, Ref, Acc),
    {NewPending, NewAcc}.

stream_loop(ReqId, Subscriber, Ref, Pending, Acc, Timeout) ->
    receive
        {http, {ReqId, stream_start, _Headers}} ->
            stream_loop(ReqId, Subscriber, Ref, Pending, Acc, Timeout);
        {http, {ReqId, stream, Chunk}} ->
            {NewPending, NewAcc} = feed_stream_chunk(Chunk, Pending, Acc, {Subscriber, Ref}),
            stream_loop(ReqId, Subscriber, Ref, NewPending, NewAcc, Timeout);
        {http, {ReqId, stream_end, _Headers}} ->
            Resp = finalise(Acc),
            Subscriber ! {gakudan_llm_stream, Ref, {message_stop, Resp}},
            {ok, Resp};
        {http, {ReqId, {error, Reason}}} ->
            Subscriber ! {gakudan_llm_stream, Ref, {exception, Reason}},
            {error, Reason};
        {http, {ReqId, {{_, Code, _}, _Hdrs, Body}}} when Code >= 400 ->
            Error = http_error(Code, Body),
            Subscriber ! {gakudan_llm_stream, Ref, {exception, Error}},
            {error, Error};
        gakudan_llm_cancel ->
            _ = httpc:cancel_request(ReqId),
            Subscriber ! {gakudan_llm_stream, Ref, {cancelled, #{}}},
            {error, cancelled}
    after Timeout ->
        _ = httpc:cancel_request(ReqId),
        Subscriber ! {gakudan_llm_stream, Ref, {exception, timeout}},
        {error, timeout}
    end.

-doc """
Incremental SSE parser. Delegates to `gakudan_sse:parse/2`; kept as a
re-export for the public surface locked since v0.1 streaming work.
""".
-spec parse_sse(binary(), sse_acc()) -> {[map()], sse_acc()}.
parse_sse(Chunk, Acc) ->
    gakudan_sse:parse(Chunk, Acc).

dispatch_events([], _Sub, _Ref, Acc) ->
    Acc;
dispatch_events([Event | Rest], Sub, Ref, Acc) ->
    NewAcc = apply_anthropic_event(Event, Acc),
    forward(Sub, Ref, Event, NewAcc),
    dispatch_events(Rest, Sub, Ref, NewAcc).

-doc """
Apply a decoded Anthropic SSE event to the streaming accumulator.
Tracks per-index content blocks (text, tool_use, thinking and
redacted_thinking; any other block type is kept as received), running
usage, and the final stop_reason.
""".
-spec apply_anthropic_event(map(), stream_acc()) -> stream_acc().
apply_anthropic_event(#{~"type" := ~"message_start", ~"message" := Msg}, Acc) ->
    UsageUpdate =
        case maps:get(~"usage", Msg, undefined) of
            undefined -> maps:get(usage, Acc);
            U -> apply_usage_update(maps:get(usage, Acc), U)
        end,
    Acc#{usage => UsageUpdate};
apply_anthropic_event(
    #{~"type" := ~"content_block_start", ~"index" := Idx, ~"content_block" := Block},
    Acc
) ->
    NewBlock =
        case Block of
            #{~"type" := ~"text"} ->
                #{type => text, text => <<>>};
            #{~"type" := ~"tool_use", ~"id" := Id, ~"name" := Name} ->
                #{type => tool_use, id => Id, name => Name, partial_json => <<>>};
            #{~"type" := ~"thinking"} ->
                #{
                    type => thinking,
                    thinking => binary_field(~"thinking", Block),
                    signature => binary_field(~"signature", Block)
                };
            #{~"type" := ~"redacted_thinking", ~"data" := D} when is_binary(D) ->
                #{type => redacted_thinking, data => D};
            Other ->
                unknown_block(Other)
        end,
    Blocks = (maps:get(blocks, Acc))#{Idx => NewBlock},
    Acc#{blocks => Blocks};
apply_anthropic_event(
    #{~"type" := ~"content_block_delta", ~"index" := Idx, ~"delta" := Delta},
    Acc
) ->
    Blocks = maps:get(blocks, Acc),
    Block = maps:get(Idx, Blocks),
    Updated = apply_delta(Block, Delta),
    Acc#{blocks => Blocks#{Idx => Updated}};
apply_anthropic_event(#{~"type" := ~"content_block_stop"}, Acc) ->
    Acc;
apply_anthropic_event(#{~"type" := ~"message_delta"} = E, Acc) ->
    Acc1 =
        case maps:get(~"delta", E, #{}) of
            #{~"stop_reason" := SR} = Delta when is_binary(SR) ->
                with_stop_details(
                    Acc#{stop_reason => stop_reason_to_atom(SR)},
                    maps:get(~"stop_details", Delta, undefined)
                );
            _ ->
                Acc
        end,
    case maps:get(~"usage", E, undefined) of
        undefined -> Acc1;
        U -> Acc1#{usage => apply_usage_update(maps:get(usage, Acc1), U)}
    end;
apply_anthropic_event(_Other, Acc) ->
    Acc.

apply_delta(#{type := text, text := T} = Block, #{~"type" := ~"text_delta", ~"text" := D}) ->
    Block#{text => <<T/binary, D/binary>>};
apply_delta(
    #{type := tool_use, partial_json := P} = Block,
    #{~"type" := ~"input_json_delta", ~"partial_json" := D}
) ->
    Block#{partial_json => <<P/binary, D/binary>>};
apply_delta(
    #{type := thinking, thinking := T} = Block, #{~"type" := ~"thinking_delta", ~"thinking" := D}
) when is_binary(D) ->
    Block#{thinking => <<T/binary, D/binary>>};
apply_delta(
    #{type := thinking, signature := S} = Block,
    #{~"type" := ~"signature_delta", ~"signature" := D}
) when is_binary(D) ->
    Block#{signature => <<S/binary, D/binary>>};
apply_delta(Block, _) ->
    Block.

forward(Sub, Ref, #{~"type" := ~"content_block_start", ~"index" := Idx}, NewAcc) ->
    case maps:get(Idx, maps:get(blocks, NewAcc)) of
        #{type := tool_use, id := Id, name := Name} ->
            _ = Sub ! {gakudan_llm_stream, Ref, {tool_use_start, #{id => Id, name => Name}}},
            ok;
        _ ->
            ok
    end;
forward(Sub, Ref, #{~"type" := ~"content_block_delta", ~"index" := Idx, ~"delta" := Delta}, NewAcc) ->
    Block = maps:get(Idx, maps:get(blocks, NewAcc)),
    case {Block, Delta} of
        {#{type := text}, #{~"type" := ~"text_delta", ~"text" := T}} ->
            _ = Sub ! {gakudan_llm_stream, Ref, {text_delta, T}},
            ok;
        {#{type := tool_use, id := Id}, #{~"type" := ~"input_json_delta", ~"partial_json" := P}} ->
            _ =
                Sub !
                    {gakudan_llm_stream, Ref,
                        {tool_use_input_delta, #{id => Id, partial_json => P}}},
            ok;
        _ ->
            ok
    end;
forward(Sub, Ref, #{~"type" := ~"message_delta"} = E, _NewAcc) ->
    case maps:get(~"delta", E, #{}) of
        #{~"stop_reason" := SR} when is_binary(SR) ->
            _ =
                Sub !
                    {gakudan_llm_stream, Ref,
                        {message_delta, #{stop_reason => stop_reason_to_atom(SR)}}},
            ok;
        _ ->
            ok
    end;
forward(_Sub, _Ref, _Other, _NewAcc) ->
    ok.

apply_usage_update(Existing, Update) when is_map(Update) ->
    Counts =
        #{
            Out => maps:get(Json, Update, undefined)
         || {Out, Json} <- [
                {input_tokens, ~"input_tokens"},
                {output_tokens, ~"output_tokens"},
                {cache_creation_input_tokens, ~"cache_creation_input_tokens"},
                {cache_read_input_tokens, ~"cache_read_input_tokens"}
            ]
        },
    maps:merge(Existing, maps:filter(fun(_, V) -> is_integer(V) end, Counts));
apply_usage_update(Existing, _) ->
    Existing.

-doc """
Collapse a fully-streamed accumulator into a canonical
`gakudan_llm:response()`. Blocks are emitted in ascending index
order; tool_use blocks have their accumulated `partial_json` decoded
into the final `input` map.
""".
-spec finalise(stream_acc()) -> gakudan_llm:response().
finalise(#{blocks := Blocks, stop_reason := SR, usage := Usage} = Acc) ->
    Indices = lists:sort(maps:keys(Blocks)),
    Content = [block_to_response(maps:get(I, Blocks)) || I <- Indices],
    Stop =
        case SR of
            undefined -> end_turn;
            S -> S
        end,
    Resp = #{
        stop_reason => Stop,
        content => Content,
        usage => Usage
    },
    case Acc of
        #{stop_details := Details} -> Resp#{stop_details => Details};
        _ -> Resp
    end.

%% Only the refusal category and explanation, as bounded binaries: the
%% upstream may be an untrusted gateway.
with_stop_details(Map, #{} = Details) ->
    Map#{
        stop_details => #{
            category => short_text(maps:get(~"category", Details, null), 64),
            explanation => short_text(maps:get(~"explanation", Details, null), 1024)
        }
    };
with_stop_details(Map, _) ->
    Map.

short_text(T, Max) when is_binary(T), is_integer(Max) -> binary:part(T, 0, min(byte_size(T), Max));
short_text(_, _Max) -> null.

block_to_response(#{type := text, text := T}) ->
    #{type => text, text => T};
block_to_response(#{type := tool_use, id := Id, name := Name, partial_json := P}) ->
    Input =
        case P of
            <<>> -> #{};
            _ -> safe_json_decode(P)
        end,
    #{type => tool_use, id => Id, name => Name, input => Input};
block_to_response(#{type := thinking, thinking := T, signature := S}) ->
    #{type => thinking, thinking => T, signature => S};
block_to_response(Block) ->
    Block.

binary_field(Key, Map) ->
    case maps:get(Key, Map, <<>>) of
        V when is_binary(V) -> V;
        _ -> <<>>
    end.

safe_json_decode(B) ->
    try
        json:decode(B)
    catch
        _:_ -> #{}
    end.
