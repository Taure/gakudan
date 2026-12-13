-module(gakudan_llm_openai).
-moduledoc """
OpenAI-compatible Chat Completions adapter.

Speaks `POST {base_url}/chat/completions`, the wire format shared by OpenAI and
by most other providers and gateways (vLLM, Mistral, Berget, OpenRouter, an LLM
control plane). The model id comes from the agent's `model/0` callback.

## Options

- `api_key`: sent as `authorization: Bearer <key>`. Falls back to the
  `OPENAI_API_KEY` env var.
- `base_url`: the API root the backend appends `/chat/completions` to.
  Defaults to `https://api.openai.com/v1`.
- `extra_headers`: `[{Name, Value}]` sent on every request, for example a
  gateway's run or trace id. Names and values are binaries or strings; a name
  must be a valid header token and a value visible ASCII. They cannot set
  `authorization`, `content-type`, `host` or any framing or hop-by-hop header.
  Checkpoints store the run's LLM options, so do not put secrets here.
- `max_tokens`: default output cap when the request has none (4096).
- `max_tokens_param`: `max_tokens` (default) or `max_completion_tokens`, the
  body field that carries the output cap. Reasoning models count their hidden
  reasoning against `max_completion_tokens`, so give them a larger cap.
- `timeout`: HTTP timeout in milliseconds (60000).

Tool calls are translated in both directions: outgoing `tool_use` blocks
become assistant `tool_calls`, outgoing `tool_result` blocks become `tool`
role messages, and incoming `tool_calls` become `tool_use` blocks with their
JSON `arguments` decoded into `input`.

`usage.input_tokens` excludes cached prompt tokens, which are reported as
`cache_read_input_tokens`, matching the Anthropic backend.

Redirects are not followed, and error terms carry at most the first 1024
bytes of a response body, because the upstream is untrusted.

Non-streaming: gakudan replays the completed response as stream events, and
`gakudan:cancel/1` cannot abort a request already in flight.
""".

-behaviour(gakudan_llm).

-export([complete/2]).
-export([build_body/2, translate_messages/1, translate_tools/1, parse_response/1]).
-export([api_url/1, headers/2]).

-define(DEFAULT_BASE_URL, "https://api.openai.com/v1").
-define(COMPLETIONS_PATH, "/chat/completions").
-define(DEFAULT_MAX_TOKENS, 4096).
-define(DEFAULT_TIMEOUT, 60_000).
-define(STRUCTURED_OUTPUT_NAME, ~"structured_output").
-define(MAX_ERROR_BODY, 1024).
-define(DENIED_HEADERS, [
    "authorization",
    "proxy-authorization",
    "content-type",
    "content-length",
    "transfer-encoding",
    "host",
    "connection",
    "te",
    "trailer",
    "upgrade",
    "keep-alive",
    "expect"
]).

-spec complete(gakudan_llm:request(), map()) -> {ok, gakudan_llm:response()} | {error, term()}.
complete(Req, Opts) ->
    case api_key(Opts) of
        undefined -> {error, no_api_key};
        Key -> request(Key, Req, Opts)
    end.

request(Key, Req, Opts) ->
    case headers(Key, Opts) of
        {ok, Headers} -> do_complete(Headers, Req, Opts);
        {error, _} = Error -> Error
    end.

do_complete(Headers, Req, Opts) ->
    ok = ensure_inets(),
    Body = iolist_to_binary(json:encode(build_body(Req, Opts))),
    Request = {api_url(Opts), Headers, "application/json", Body},
    HttpOpts = [{timeout, maps:get(timeout, Opts, ?DEFAULT_TIMEOUT)}, {autoredirect, false}],
    case httpc:request(post, Request, HttpOpts, [{body_format, binary}]) of
        {ok, {{_, 200, _}, _RespHdrs, RespBody}} when is_binary(RespBody) ->
            parse_response(RespBody);
        {ok, {{_, Code, _}, _, RespBody}} ->
            {error, {http_error, Code, excerpt(RespBody)}};
        {error, Reason} ->
            {error, Reason}
    end.

-doc """
The request headers: the bearer key followed by any `extra_headers`.

Returns `{error, {invalid_header, Entry}}` for an entry that is not a
`{Name, Value}` pair of binaries or strings, and `{error, {invalid_header,
Name}}` for a name that is not a header token or is reserved, or a value that
is not visible ASCII.
""".
-spec headers(binary(), map()) -> {ok, [{string(), string()}]} | {error, term()}.
headers(Key, Opts) ->
    case extra_headers(maps:get(extra_headers, Opts, []), []) of
        {ok, Extra} -> {ok, [{"authorization", "Bearer " ++ to_list(Key)} | Extra]};
        {error, _} = Error -> Error
    end.

extra_headers([], Acc) ->
    {ok, lists:reverse(Acc)};
extra_headers([{Name, Value} | Rest], Acc) when
    (is_binary(Name) orelse is_list(Name)), (is_binary(Value) orelse is_list(Value))
->
    N = to_list(Name),
    V = to_list(Value),
    case valid_name(N) andalso lists:all(fun field_char/1, V) of
        true -> extra_headers(Rest, [{N, V} | Acc]);
        false -> {error, {invalid_header, Name}}
    end;
extra_headers([Bad | _], _Acc) ->
    {error, {invalid_header, Bad}};
extra_headers(Bad, _Acc) ->
    {error, {invalid_header, Bad}}.

valid_name(N) ->
    N =/= [] andalso lists:all(fun token_char/1, N) andalso
        not lists:member(string:lowercase(N), ?DENIED_HEADERS).

token_char(C) when is_integer(C), C >= $a, C =< $z -> true;
token_char(C) when is_integer(C), C >= $A, C =< $Z -> true;
token_char(C) when is_integer(C), C >= $0, C =< $9 -> true;
token_char(C) -> lists:member(C, "!#$%&'*+-.^_`|~").

field_char(C) -> is_integer(C) andalso (C =:= $\t orelse (C >= 16#20 andalso C =< 16#7E)).

-doc """
Build the JSON-encodable Chat Completions body from a gakudan request.

A non-empty system prompt becomes the first `system` message. Optional request
fields map to `tool_choice`, `response_format` (a `json_schema`),
`temperature` and `stop`. A `max_tokens` in the request takes precedence over
one in `Opts`.
""".
-spec build_body(gakudan_llm:request(), map()) -> map().
build_body(#{model := Model, system := Sys, tools := Tools, messages := Msgs} = Req, Opts) ->
    System =
        case Sys of
            <<>> -> [];
            _ -> [#{role => ~"system", content => Sys}]
        end,
    Base = #{
        model => Model,
        messages => System ++ translate_messages(Msgs),
        max_tokens_param(Opts) => max_tokens(Req, Opts)
    },
    Base1 =
        case Tools of
            [] -> Base;
            _ -> Base#{tools => translate_tools(Tools)}
        end,
    apply_request_options(Base1, Req).

max_tokens_param(#{max_tokens_param := max_completion_tokens}) -> max_completion_tokens;
max_tokens_param(_) -> max_tokens.

max_tokens(Req, Opts) ->
    case maps:get(max_tokens, Req, undefined) of
        undefined -> maps:get(max_tokens, Opts, ?DEFAULT_MAX_TOKENS);
        N -> N
    end.

apply_request_options(Body, Req) ->
    Body1 = maybe_field(Body, temperature, temperature, Req),
    Body2 = maybe_field(Body1, stop, stop_sequences, Req),
    Body3 =
        case maps:get(tool_choice, Req, undefined) of
            undefined -> Body2;
            Choice -> Body2#{tool_choice => tool_choice(Choice)}
        end,
    case maps:get(response_format, Req, undefined) of
        undefined ->
            Body3;
        Schema ->
            Body3#{
                response_format => #{
                    type => ~"json_schema",
                    json_schema => #{name => ?STRUCTURED_OUTPUT_NAME, schema => Schema}
                }
            }
    end.

maybe_field(Body, OutKey, ReqKey, Req) ->
    case maps:get(ReqKey, Req, undefined) of
        undefined -> Body;
        V -> Body#{OutKey => V}
    end.

tool_choice(auto) -> ~"auto";
tool_choice(any) -> ~"required";
tool_choice(none) -> ~"none";
tool_choice({tool, Name}) -> #{type => ~"function", function => #{name => Name}}.

-doc """
Translate gakudan messages into Chat Completions messages.

An assistant message's `tool_use` blocks become its `tool_calls`. A message's
`tool_result` blocks become one `tool` message each, placed before any text in
the same message so they directly follow the assistant call they answer.
""".
-spec translate_messages([map()]) -> [map()].
translate_messages(Msgs) ->
    [Out || M <- Msgs, Out <- translate_message(M)].

-spec translate_message(map()) -> [map()].
translate_message(#{role := Role, content := C}) when is_binary(C) ->
    [#{role => role(Role), content => C}];
translate_message(#{role := assistant, content := Blocks}) when is_list(Blocks) ->
    Calls = [tool_call(B) || #{type := tool_use} = B <- Blocks],
    Text = block_text(Blocks),
    Msg = #{role => ~"assistant", content => null_if_empty(Text)},
    case Calls of
        [] -> [Msg];
        _ -> [Msg#{tool_calls => Calls}]
    end;
translate_message(#{role := Role, content := Blocks}) when is_list(Blocks) ->
    Results = [
        #{role => ~"tool", tool_call_id => Id, content => to_text(C)}
     || #{type := tool_result, tool_use_id := Id, content := C} <- Blocks
    ],
    case block_text(Blocks) of
        <<>> -> Results;
        Text -> Results ++ [#{role => role(Role), content => Text}]
    end.

role(user) -> ~"user";
role(assistant) -> ~"assistant";
role(system) -> ~"system".

tool_call(#{id := Id, name := Name, input := Input}) ->
    #{
        id => Id,
        type => ~"function",
        function => #{name => Name, arguments => iolist_to_binary(json:encode(Input))}
    }.

block_text(Blocks) ->
    iolist_to_binary([T || #{type := text, text := T} <- Blocks]).

null_if_empty(<<>>) -> null;
null_if_empty(Text) -> Text.

to_text(B) when is_binary(B) -> B;
to_text(L) when is_list(L) -> iolist_to_binary(L);
to_text(Other) -> iolist_to_binary(io_lib:format("~p", [Other])).

-doc "Translate gakudan tool specs into Chat Completions `function` tools.".
-spec translate_tools([gakudan_tool:spec()]) -> [map()].
translate_tools(Tools) ->
    [
        #{type => ~"function", function => #{name => N, description => D, parameters => S}}
     || #{name := N, description := D, input_schema := S} <- Tools
    ].

-doc """
Decode a Chat Completions response into a gakudan response.

The first choice is used. The stop reason is `tool_use` exactly when the
response carries tool calls, whatever its `finish_reason`, because servers
disagree on it. A `refusal` becomes a text block with stop reason `refusal`.
A body that is not the expected shape returns `{error, {invalid_response,
Excerpt}}`.
""".
-spec parse_response(binary()) -> {ok, gakudan_llm:response()} | {error, term()}.
parse_response(Body) ->
    try
        {ok, response(json:decode(Body))}
    catch
        error:_ -> {error, {invalid_response, excerpt(Body)}}
    end.

response(#{} = Decoded) ->
    {Content, Stop} =
        case maps:get(~"choices", Decoded, []) of
            [] -> {[], end_turn};
            [#{~"message" := #{} = Message} = Choice | _] -> choice(Message, Choice)
        end,
    Base = #{stop_reason => Stop, content => Content},
    case maps:get(~"usage", Decoded, null) of
        #{} = Usage -> Base#{usage => usage(Usage)};
        null -> Base
    end.

choice(Message, Choice) ->
    Calls =
        case maps:get(~"tool_calls", Message, null) of
            null -> [];
            L when is_list(L) -> [tool_use(C) || C <- L]
        end,
    Refusal = maps:get(~"refusal", Message, null),
    Text = text(maps:get(~"content", Message, null)),
    if
        Calls =/= [] -> {Text ++ Calls, tool_use};
        is_binary(Refusal), Refusal =/= <<>> -> {[#{type => text, text => Refusal}], refusal};
        true -> {Text, finish_reason(maps:get(~"finish_reason", Choice, null))}
    end.

text(null) ->
    [];
text(T) when is_binary(T) ->
    [#{type => text, text => T} || T =/= <<>>];
text(Parts) when is_list(Parts) ->
    text(iolist_to_binary([T || #{~"type" := ~"text", ~"text" := T} <- Parts, is_binary(T)])).

tool_use(#{~"function" := #{~"name" := Name} = Function} = Call) when
    is_binary(Name), Name =/= <<>>
->
    #{
        type => tool_use,
        id => tool_call_id(Call),
        name => Name,
        input => arguments(maps:get(~"arguments", Function, <<>>))
    }.

tool_call_id(#{~"id" := Id}) when is_binary(Id), Id =/= <<>> -> Id;
tool_call_id(_) ->
    iolist_to_binary([~"oai_tu_", integer_to_binary(erlang:unique_integer([positive]))]).

%% A model can emit malformed argument JSON. Pass it through under one key so
%% the tool's own validation reports it, rather than failing the whole turn.
arguments(<<>>) ->
    #{};
arguments(Args) when is_binary(Args) ->
    try json:decode(Args) of
        #{} = Map -> Map;
        _ -> #{~"arguments" => Args}
    catch
        error:_ -> #{~"arguments" => Args}
    end;
arguments(#{} = Map) ->
    Map;
arguments(_) ->
    #{}.

%% Map known finish_reason values to atoms via an explicit whitelist. An
%% untrusted upstream (a gateway behind base_url) could otherwise feed novel
%% values into binary_to_atom and exhaust the atom table. Tool use is decided
%% from the parsed calls, so `tool_calls` without any calls is not `tool_use`.
finish_reason(~"stop") -> end_turn;
finish_reason(~"length") -> max_tokens;
finish_reason(~"content_filter") -> refusal;
finish_reason(null) -> end_turn;
finish_reason(_) -> unknown.

usage(Usage) ->
    Prompt = count(maps:get(~"prompt_tokens", Usage, 0)),
    Base = #{
        input_tokens => Prompt, output_tokens => count(maps:get(~"completion_tokens", Usage, 0))
    },
    case maps:get(~"prompt_tokens_details", Usage, null) of
        #{~"cached_tokens" := Cached} when is_integer(Cached), Cached > 0, Cached =< Prompt ->
            Base#{input_tokens => Prompt - Cached, cache_read_input_tokens => Cached};
        _ ->
            Base
    end.

count(N) when is_integer(N), N >= 0 -> N;
count(_) -> 0.

excerpt(Body) when is_binary(Body) ->
    binary:copy(utf8_prefix(binary:part(Body, 0, min(byte_size(Body), ?MAX_ERROR_BODY))));
excerpt(_) ->
    <<>>.

%% Cutting at a byte count can split a UTF-8 character. The error is shown to
%% the model on the next turn, and a split character makes json:encode fail on
%% every later request, so drop the incomplete tail.
utf8_prefix(Part) ->
    case unicode:characters_to_binary(Part) of
        {incomplete, Valid, _} when is_binary(Valid) -> Valid;
        _ -> Part
    end.

-doc "The completions endpoint: `base_url` followed by `/chat/completions`.".
-spec api_url(map()) -> string().
api_url(Opts) ->
    Base = trim_slash(list_to_binary(to_list(maps:get(base_url, Opts, ?DEFAULT_BASE_URL)))),
    binary_to_list(Base) ++ ?COMPLETIONS_PATH.

-spec trim_slash(binary()) -> binary().
trim_slash(<<>>) ->
    <<>>;
trim_slash(Url) ->
    case binary:last(Url) of
        $/ -> trim_slash(binary:part(Url, 0, byte_size(Url) - 1));
        _ -> Url
    end.

-spec to_list(binary() | string()) -> string().
to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.

api_key(#{api_key := K}) when is_binary(K), K =/= <<>> -> K;
api_key(_) ->
    case os:getenv("OPENAI_API_KEY") of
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
