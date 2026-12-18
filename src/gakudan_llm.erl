-module(gakudan_llm).
-moduledoc """
LLM backend behaviour. Implementations should return a normalised content list
with `#{type => text, text => ...}` and `#{type => tool_use, id => ..., name => ..., input => ...}`
blocks, plus a `stop_reason` of `end_turn` or `tool_use`. Backends for models
that think may also return `thinking` and `redacted_thinking` blocks; they are
sent back unchanged in the assistant turn and skipped by backends that do not
know them. A `stop_reason` of `refusal` (with optional `stop_details`) or
`max_tokens` fails the turn with `{llm_error, {refusal, Details}}` or
`{llm_error, {max_tokens, Usage}}` instead of posting partial output.

Backends should include a `usage` map with `input_tokens` and `output_tokens`
where the underlying provider surfaces them. Telemetry consumers report zero
for backends that omit usage.

The optional `stream_call/3` callback adds token-level streaming. See
[ADR 0005](docs/adr/0005-streaming.md). Backends that do not implement
it transparently fall back to `complete/2` wrapped in a single
`text_delta` event.
""".

-export([stream/4]).
-export([error_class/1]).
-export([tool_use_id/2]).

-export_type([request/0, response/0, content_block/0, usage/0, stream_event/0, tool_choice/0]).

-type content_block() ::
    #{type := text, text := binary()}
    | #{type := tool_use, id := binary(), name := binary(), input := map()}
    | #{type := thinking, thinking := binary(), signature := binary()}
    | #{type := redacted_thinking, data := binary()}.

-type usage() :: #{
    input_tokens := non_neg_integer(),
    output_tokens := non_neg_integer(),
    cache_creation_input_tokens => non_neg_integer(),
    cache_read_input_tokens => non_neg_integer()
}.

-type tool_choice() ::
    auto
    | any
    | none
    | {tool, binary()}.

-type request() :: #{
    model := binary(),
    system := binary(),
    tools := [gakudan_tool:spec()],
    messages := [map()],
    tool_choice => tool_choice(),
    response_format => map(),
    max_tokens => pos_integer(),
    temperature => number(),
    stop_sequences => [binary()]
}.

-type response() :: #{
    stop_reason := end_turn | tool_use | atom(),
    content := [content_block()],
    usage => usage(),
    stop_details => #{category := binary() | null, explanation := binary() | null}
}.

-type stream_event() ::
    {start, #{model := binary()}}
    | {text_delta, binary()}
    | {tool_use_start, #{id := binary(), name := binary()}}
    | {tool_use_input_delta, #{id := binary(), partial_json := binary()}}
    | {message_delta, #{stop_reason => atom()}}
    | {message_stop, response()}
    | {cancelled, map()}
    | {exception, term()}.

-callback complete(request(), Opts :: map()) -> {ok, response()} | {error, term()}.

-callback stream_call(request(), Opts :: map(), Subscriber :: pid()) ->
    {ok, response()} | {error, term()}.

-optional_callbacks([stream_call/3]).

-doc """
Dispatch a streaming LLM call to `Backend`, sending `t:stream_event/0`
messages to `Subscriber`. Falls back to a synthesised single-delta
stream around `complete/2` if the backend does not implement
`stream_call/3`. `Opts` must carry `stream_request_id => reference()`;
each message arrives as `{gakudan_llm_stream, Ref, Event}`.
""".
-spec stream(module(), request(), map(), pid()) -> {ok, response()} | {error, term()}.
stream(Backend, Request, Opts, Subscriber) ->
    case erlang:function_exported(Backend, stream_call, 3) of
        true ->
            Backend:stream_call(Request, Opts, Subscriber);
        false ->
            synthesize_stream(Backend, Request, Opts, Subscriber)
    end.

-doc """
Classify a backend error reason.

One vocabulary, two consumers: `m:gakudan_llm_retry` retries `transient`, and
the run statem ends the run on `credential` rather than idling forever on an
error every later turn will hit identically. Keeping both readings here stops
them drifting - 401 belonged in neither list while they were separate.

- `transient` - worth retrying: timeouts, 429, 5xx, connection-level errors.
- `credential` - the node cannot authenticate: missing, revoked or rejected
  key. Retrying and resuming are both pointless.
- `fatal` - everything else, including other 4xx.
""".
-spec error_class(term()) -> transient | credential | fatal.
error_class(timeout) -> transient;
error_class({http_error, 429, _Body}) -> transient;
error_class({http_error, Code, _Body}) when is_integer(Code), Code >= 500 -> transient;
error_class({failed_connect, _}) -> transient;
error_class(closed) -> transient;
error_class(econnrefused) -> transient;
error_class(no_api_key) -> credential;
error_class({http_error, 401, _Body}) -> credential;
error_class({http_error, 403, _Body}) -> credential;
error_class({bad_config, missing_access_token}) -> credential;
error_class({bad_config, missing_project}) -> credential;
error_class({bad_config, missing_location}) -> credential;
error_class(_Other) -> fatal.

synthesize_stream(Backend, Request, Opts, Subscriber) ->
    Ref = maps:get(stream_request_id, Opts),
    Model = maps:get(model, Request),
    Subscriber ! {gakudan_llm_stream, Ref, {start, #{model => Model}}},
    case Backend:complete(Request, Opts) of
        {ok, Response} = Ok ->
            forward_synthetic_events(Subscriber, Ref, Response),
            Subscriber ! {gakudan_llm_stream, Ref, {message_stop, Response}},
            Ok;
        {error, Reason} = Err ->
            Subscriber ! {gakudan_llm_stream, Ref, {exception, Reason}},
            Err
    end.

forward_synthetic_events(Subscriber, Ref, #{content := Content}) ->
    lists:foreach(
        fun
            (#{type := text, text := Text}) ->
                Subscriber ! {gakudan_llm_stream, Ref, {text_delta, Text}};
            (#{type := tool_use, id := Id, name := Name, input := Input}) ->
                Subscriber ! {gakudan_llm_stream, Ref, {tool_use_start, #{id => Id, name => Name}}},
                Json = iolist_to_binary(json:encode(Input)),
                Subscriber !
                    {gakudan_llm_stream, Ref,
                        {tool_use_input_delta, #{id => Id, partial_json => Json}}};
            (_) ->
                ok
        end,
        Content
    ).

-doc """
A tool-use id from a model backend, kept when it is 1 to 256 bytes of
letters, digits and `_ - . :`, otherwise replaced by `Prefix` and 24 random
hex characters. A gateway behind `base_url` can send anything as the id, and
it reaches the audit trail, the checkpointed response and every later request
to the model. The replacement is stored with the response, so a resumed turn
uses it too.
""".
-spec tool_use_id(term(), binary()) -> binary().
tool_use_id(Id, Prefix) when is_binary(Id), byte_size(Id) > 0, byte_size(Id) =< 256 ->
    case re:run(Id, ~"\\A[A-Za-z0-9_.:-]+\\z", [{capture, none}]) of
        match -> Id;
        nomatch -> fresh_id(Prefix)
    end;
tool_use_id(_Id, Prefix) ->
    fresh_id(Prefix).

fresh_id(Prefix) ->
    <<Prefix/binary, (binary:encode_hex(crypto:strong_rand_bytes(12), lowercase))/binary>>.
