-module(gakudan_llm_vertex).
-moduledoc """
Claude-on-Vertex-AI adapter (GCP).

A thin adapter over `gakudan_llm_anthropic`: Claude on Vertex speaks the
Anthropic Messages API, so this module reuses that module's body builder,
response parser, and streaming pipeline. It supplies only the Vertex
endpoint, the Google bearer auth, and the request-body delta (drop
`model`, add `anthropic_version`). See [ADR 0011](docs/adr/0011-cloud-provider-backends.md).
Claude 5 models get the same request shape as on the Anthropic API
([ADR 0028](docs/adr/0028-claude-5-models.md)).

Config:

```erlang
{gakudan_llm_vertex, #{
    project   => ~"my-gcp-project",
    location  => ~"global",          %% or ~"eu" / ~"us", or a single region
    token_fun => fun my_adc:access_token/0   %% or access_token => ~"ya29..."
}}
```

The model id comes from the agent's `c:gakudan_agent:model/0` (e.g.
`~"claude-sonnet-4-6"`; Claude 4.6 and later take the bare id, older models
an `@` snapshot suffix). Single regions such as `europe-west1` serve Claude
Sonnet 4.6 and earlier; newer models are served only from `global` and the
`us` / `eu` multi-regions. Auth is the host's responsibility:
provide `token_fun` (a `fun/0` returning a fresh token, recommended) or a
static `access_token`, or set `GOOGLE_VERTEX_TOKEN`. gakudan does not
bundle a Google ADC/OAuth implementation.

`project`, `location` and the model id are checked before the URL is built,
so none of them can redirect the request (and the bearer token) to another
host: a value outside the GCP naming rules returns
`{error, {bad_config, bad_project | bad_location | bad_model}}`. A token
that is not a non-empty binary returns `{error, {bad_config, bad_access_token}}`
rather than crashing with the token in the reason.
""".

-behaviour(gakudan_llm).

-export([complete/2, stream_call/3]).
-export([vertex_body/2, endpoint/4]).

-define(ANTHROPIC_VERSION, ~"vertex-2023-10-16").

complete(Req, Opts) ->
    case config(Req, Opts, "rawPredict") of
        {error, _} = Err -> Err;
        {ok, {Url, Token}} -> do_complete(Req, Opts, Url, Token)
    end.

do_complete(#{model := Model} = Req, Opts, Url, Token) ->
    case body(Req, Opts) of
        {ok, Body} -> post(Body, Model, Opts, Url, Token);
        {error, _} = Err -> Err
    end.

post(Body, Model, Opts, Url, Token) ->
    ok = ensure_inets(),
    Request = {Url, auth_headers(Token), "application/json", iolist_to_binary(json:encode(Body))},
    Timeout = gakudan_llm_anthropic:request_timeout(Model, Opts),
    case gakudan_http:post(Request, Timeout) of
        {ok, {{_, 200, _}, _RespHdrs, RespBody}} ->
            gakudan_llm_anthropic:parse_response(RespBody);
        {ok, {{_, Code, _}, _, RespBody}} ->
            {error, gakudan_http:http_error(Code, RespBody)};
        {error, Reason} ->
            {error, Reason}
    end.

-doc "Stream from Claude on Vertex. See [ADR 0005](docs/adr/0005-streaming.md).".
-spec stream_call(gakudan_llm:request(), map(), pid()) ->
    {ok, gakudan_llm:response()} | {error, term()}.
stream_call(Req, Opts, Subscriber) ->
    case config(Req, Opts, "streamRawPredict") of
        {error, _} = Err ->
            Err;
        {ok, {Url, Token}} ->
            do_stream(Req, Opts, Url, Token, Subscriber)
    end.

do_stream(#{model := Model} = Req, Opts, Url, Token, Subscriber) ->
    case body(Req, Opts) of
        {ok, Body} -> stream_post(Body#{stream => true}, Model, Opts, Url, Token, Subscriber);
        {error, _} = Err -> Err
    end.

stream_post(Body, Model, Opts, Url, Token, Subscriber) ->
    ok = ensure_inets(),
    Headers = [{"accept", "text/event-stream"} | auth_headers(Token)],
    Request = {Url, Headers, "application/json", iolist_to_binary(json:encode(Body))},
    Timeout = gakudan_llm_anthropic:request_timeout(Model, Opts),
    Ref = maps:get(stream_request_id, Opts),
    Subscriber ! {gakudan_llm_stream, Ref, {start, #{model => Model}}},
    case gakudan_http:post_stream(Request, Timeout) of
        {ok, ReqId} ->
            stream_loop(
                ReqId, Subscriber, Ref, <<>>, gakudan_llm_anthropic:fresh_stream_acc(), Timeout
            );
        {error, Reason} ->
            Subscriber ! {gakudan_llm_stream, Ref, {exception, Reason}},
            {error, Reason}
    end.

stream_loop(ReqId, Sub, Ref, Pending, Acc, Timeout) ->
    receive
        {http, {ReqId, stream_start, _Headers}} ->
            stream_loop(ReqId, Sub, Ref, Pending, Acc, Timeout);
        {http, {ReqId, stream, Chunk}} ->
            {NewPending, NewAcc} = gakudan_llm_anthropic:feed_stream_chunk(
                Chunk, Pending, Acc, {Sub, Ref}
            ),
            stream_loop(ReqId, Sub, Ref, NewPending, NewAcc, Timeout);
        {http, {ReqId, stream_end, _Headers}} ->
            Resp = gakudan_llm_anthropic:finalise(Acc),
            Sub ! {gakudan_llm_stream, Ref, {message_stop, Resp}},
            {ok, Resp};
        {http, {ReqId, {error, Reason}}} ->
            Sub ! {gakudan_llm_stream, Ref, {exception, Reason}},
            {error, Reason};
        {http, {ReqId, {{_, Code, _}, _Hdrs, Body}}} ->
            Err = gakudan_http:http_error(Code, Body),
            Sub ! {gakudan_llm_stream, Ref, {exception, Err}},
            {error, Err};
        gakudan_llm_cancel ->
            _ = httpc:cancel_request(ReqId),
            Sub ! {gakudan_llm_stream, Ref, {cancelled, #{}}},
            {error, cancelled}
    after Timeout ->
        _ = httpc:cancel_request(ReqId),
        Sub ! {gakudan_llm_stream, Ref, {exception, timeout}},
        {error, timeout}
    end.

-doc """
The Anthropic request body adapted for Vertex: the `model` key is dropped
(it lives in the URL) and `anthropic_version` is added.
""".
-spec vertex_body(gakudan_llm:request(), map()) -> map().
vertex_body(Req, Opts) ->
    adapt(gakudan_llm_anthropic:build_body(Req, Opts)).

body(Req, Opts) ->
    case gakudan_llm_anthropic:request_body(Req, Opts) of
        {ok, Body} -> {ok, adapt(Body)};
        {error, _} = Err -> Err
    end.

adapt(Body) ->
    (maps:remove(model, Body))#{anthropic_version => ?ANTHROPIC_VERSION}.

-doc """
Build the Vertex `publishers/anthropic` prediction URL for `Action`
(`"rawPredict"` or `"streamRawPredict"`).

`global` and the `us` / `eu` multi-regions have their own hosts; any other
location is a single region served from `<location>-aiplatform.googleapis.com`.
Every part is checked against the GCP naming rules first, so no argument can
point the URL at another host.
""".
-spec endpoint(binary(), binary(), binary(), string()) ->
    {ok, string()} | {error, {bad_config, bad_project | bad_location | bad_model | bad_action}}.
endpoint(Project, Location, Model, Action) ->
    maybe
        ok ?= valid(Project, ~B"\A[a-z][a-z0-9-]{4,28}[a-z0-9]\z", bad_project),
        ok ?= location(Location),
        ok ?= valid(Model, ~B"\A[A-Za-z0-9._@-]+\z", bad_model),
        ok ?= action(Action),
        {ok,
            lists:flatten(
                io_lib:format(
                    "https://~s/v1/projects/~s/locations/~s/publishers/anthropic/models/~s:~s",
                    [host(Location), Project, Location, Model, Action]
                )
            )}
    end.

host(~"global") -> "aiplatform.googleapis.com";
host(~"us") -> "aiplatform.us.rep.googleapis.com";
host(~"eu") -> "aiplatform.eu.rep.googleapis.com";
host(Region) -> binary_to_list(Region) ++ "-aiplatform.googleapis.com".

auth_headers(Token) ->
    [{"authorization", "Bearer " ++ binary_to_list(Token)}].

config(#{model := Model}, Opts, Action) ->
    maybe
        {ok, Project} ?= required(project, Opts),
        {ok, Location} ?= required(location, Opts),
        {ok, Url} ?= endpoint(Project, Location, Model, Action),
        {ok, Token} ?= token(Opts),
        {ok, {Url, Token}}
    end.

required(project, #{project := P}) -> {ok, P};
required(project, _) -> {error, {bad_config, missing_project}};
required(location, #{location := L}) -> {ok, L};
required(location, _) -> {error, {bad_config, missing_location}}.

location(L) when L =:= ~"global"; L =:= ~"us"; L =:= ~"eu" -> ok;
location(L) -> valid(L, ~B"\A[a-z]+-[a-z]+[0-9]+\z", bad_location).

action("rawPredict") -> ok;
action("streamRawPredict") -> ok;
action(_) -> {error, {bad_config, bad_action}}.

valid(Value, Pattern, Reason) when is_binary(Value) ->
    case re:run(Value, Pattern, [{capture, none}]) of
        match -> ok;
        nomatch -> {error, {bad_config, Reason}}
    end;
valid(_, _, Reason) ->
    {error, {bad_config, Reason}}.

token(#{token_fun := F}) when is_function(F, 0) -> bearer(F());
token(#{access_token := T}) ->
    bearer(T);
token(_) ->
    case os:getenv("GOOGLE_VERTEX_TOKEN") of
        false -> {error, {bad_config, missing_access_token}};
        "" -> {error, {bad_config, missing_access_token}};
        Val -> {ok, list_to_binary(Val)}
    end.

bearer(T) when is_binary(T), T =/= <<>> -> {ok, T};
bearer(_) -> {error, {bad_config, bad_access_token}}.

ensure_inets() ->
    case inets:start() of
        ok -> ok;
        {error, {already_started, _}} -> ok
    end,
    case ssl:start() of
        ok -> ok;
        {error, {already_started, _}} -> ok
    end.
