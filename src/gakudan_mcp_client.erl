-module(gakudan_mcp_client).
-moduledoc """
Model Context Protocol client. One gen_server per remote MCP server
endpoint. Speaks the Streamable HTTP transport: JSON-RPC 2.0 POSTed
to a single URL, replies returned in the HTTP body.

Performs the MCP `initialize` handshake on `start_link/1`, caches the
server's tool list, and exposes `list_tools/1`, `get_tool/2`,
`call_tool/3`. Tools are surfaced as `gakudan_tool:ref()` values via
`as_tools/1` so they splice directly into an agent's `tools/0` list.

Auth is `none`, a static `{bearer, Token}`, or `{oauth2, Config}` - the
OAuth 2.1 client-credentials grant for OAuth-gated servers, with the token
fetched, cached, and refreshed automatically.

The bearer token and the client secret are best given by reference:
`{env, Name}` reads an OS environment variable and `{Mod, Fun}` calls a
zero-arity function, each time the secret is needed, so no copy sits in the
config. A literal binary still works, but a supervised client should use a
reference: the supervisor keeps the child spec, start arguments included,
and prints it in its reports. `start_link/1` checks the shape of `auth`
before starting and fails with `{error, {bad_auth, bearer | client_secret |
oauth2 | auth}}`, naming the field and never echoing its value. A reference
that does not resolve at use fails the call with
`{error, {auth_unavailable, bearer | client_secret}}`.

The bearer token, the client secret and the cached access token are
replaced by `redacted` in `sys:get_status/1` and in crash reports, wherever
the client's state appears in them. A result the server sends in the wrong
shape comes back as `{error, {rpc_invalid, Type}}`, `Type` being the JSON
type of the offending value, instead of crashing the client. Server text in
errors (`{http_error, Code, Body}`, `{token_http_error, Code, Body}` and the
`rpc_error` message) has every occurrence of the secret sent with the request
(bearer token, access token, or client secret both raw and form-encoded)
replaced by `[redacted]`, then is cut to 512 bytes. See
[ADR 0006](docs/adr/0006-mcp-client.md) and
[ADR 0015](docs/adr/0015-mcp-oauth.md).
""".

-behaviour(gen_server).

-export([start_link/1, list_tools/1, get_tool/2, call_tool/3, as_tools/1, stop/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, format_status/1]).

-export_type([config/0, auth/0, oauth_config/0, secret/0, tool_spec/0]).

-type config() :: #{
    name => atom(),
    transport => http,
    base_url := binary(),
    auth => auth(),
    timeout_ms => non_neg_integer(),
    protocol_version => binary()
}.

-type auth() :: none | {bearer, secret()} | {oauth2, oauth_config()}.

-type oauth_config() :: #{
    token_url := binary(),
    client_id := binary(),
    client_secret := secret(),
    scope => binary()
}.

-type secret() :: binary() | {env, string() | binary()} | {module(), atom()}.

-type tool_spec() :: gakudan_tool:spec().

-define(DEFAULT_TIMEOUT, 30_000).
-define(DEFAULT_PROTOCOL, ~"2025-06-18").
-define(MAX_ERROR_TEXT, 512).

-record(state, {
    name :: atom() | undefined,
    base_url :: binary(),
    auth :: auth(),
    timeout :: non_neg_integer(),
    protocol :: binary(),
    next_id = 1 :: pos_integer(),
    server_info :: undefined | map(),
    tools = #{} :: #{binary() => tool_spec()},
    token_cache :: undefined | #{access_token := binary(), expires_at := integer()}
}).

-doc """
Start an MCP client. Registers the process under `name` (atom) if
given, else returns the pid only. Performs the `initialize` handshake
and caches the server's tool list before returning.
""".
-spec start_link(config()) -> {ok, pid()} | {error, term()}.
start_link(#{base_url := _} = Config) ->
    case check_auth(maps:get(auth, Config, none)) of
        ok -> start(maps:get(name, Config, undefined), Config);
        {error, _} = Err -> Err
    end.

start(undefined, Config) ->
    gen_server:start_link(?MODULE, Config, []);
start(Name, Config) when is_atom(Name) ->
    gen_server:start_link({local, Name}, ?MODULE, Config, []).

check_auth(none) ->
    ok;
check_auth({bearer, Token}) ->
    valid(is_secret(Token), bearer);
check_auth({oauth2, #{token_url := Url, client_id := Id, client_secret := Secret}}) when
    is_binary(Url), is_binary(Id)
->
    valid(is_secret(Secret), client_secret);
check_auth({oauth2, #{token_url := _, client_id := _, client_secret := _}}) ->
    {error, {bad_auth, oauth2}};
check_auth({oauth2, #{}}) ->
    {error, {bad_auth, client_secret}};
check_auth(_) ->
    {error, {bad_auth, auth}}.

valid(true, _Field) -> ok;
valid(false, Field) -> {error, {bad_auth, Field}}.

is_secret(S) when is_binary(S) -> S =/= <<>>;
is_secret({env, Name}) -> is_binary(Name) orelse io_lib:char_list(Name);
is_secret({Mod, Fun}) -> is_atom(Mod) andalso is_atom(Fun);
is_secret(_) -> false.

-doc "Return the cached tool list. The cache is populated at start_link.".
-spec list_tools(atom() | pid()) -> {ok, [tool_spec()]} | {error, term()}.
list_tools(Ref) ->
    gen_server:call(Ref, list_tools, infinity).

-doc "Look up a single tool spec by name.".
-spec get_tool(atom() | pid(), binary()) -> {ok, tool_spec()} | {error, not_found}.
get_tool(Ref, Name) when is_binary(Name) ->
    gen_server:call(Ref, {get_tool, Name}, infinity).

-doc "Invoke a tool on the server. Synchronous; blocks until reply or timeout.".
-spec call_tool(atom() | pid(), binary(), map()) -> gakudan_tool:output().
call_tool(Ref, Name, Input) when is_binary(Name), is_map(Input) ->
    gen_server:call(Ref, {call_tool, Name, Input}, infinity).

-doc """
Return the list of tools as `gakudan_tool:ref()` entries ready to splice
into an agent's `tools/0`. Each entry is `{gakudan_mcp_tool, Opts}`
where `Opts` carries the client name and tool name.
""".
-spec as_tools(atom() | pid()) -> {ok, [gakudan_tool:ref()]} | {error, term()}.
as_tools(Ref) ->
    case list_tools(Ref) of
        {ok, Specs} ->
            {ok, [
                {gakudan_mcp_tool, #{client => Ref, name => maps:get(name, S)}}
             || S <- Specs
            ]};
        Err ->
            Err
    end.

-spec stop(atom() | pid()) -> ok.
stop(Ref) ->
    gen_server:stop(Ref).

init(Config) ->
    State = #state{
        name = maps:get(name, Config, undefined),
        base_url = maps:get(base_url, Config),
        auth = maps:get(auth, Config, none),
        timeout = maps:get(timeout_ms, Config, ?DEFAULT_TIMEOUT),
        protocol = maps:get(protocol_version, Config, ?DEFAULT_PROTOCOL)
    },
    ok = ensure_inets(),
    case handshake(State) of
        {ok, State1} ->
            case refresh_tools(State1) of
                {ok, State2} -> {ok, State2};
                {error, Reason} -> {stop, {tools_refresh_failed, Reason}}
            end;
        {error, Reason} ->
            {stop, {handshake_failed, Reason}}
    end.

handle_call(list_tools, _From, #state{tools = Tools} = State) ->
    {reply, {ok, maps:values(Tools)}, State};
handle_call({get_tool, Name}, _From, #state{tools = Tools} = State) ->
    case maps:find(Name, Tools) of
        {ok, Spec} -> {reply, {ok, Spec}, State};
        error -> {reply, {error, not_found}, State}
    end;
handle_call({call_tool, Name, Input}, _From, State) ->
    {Reply, State1} = do_call_tool(Name, Input, State),
    {reply, Reply, State1};
handle_call(_Req, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) -> {noreply, State}.

handle_info(_Msg, State) -> {noreply, State}.

format_status(Status) ->
    maps:map(fun(_Key, Value) -> scrub(Value) end, Status).

%% The state can surface anywhere in a crash report - as the state, inside the
%% reason, or as a function argument in a stacktrace - so every copy is
%% redacted, not just the top-level one.
scrub(#state{} = State) ->
    State#state{
        auth = redact_auth(State#state.auth), token_cache = redact_cache(State#state.token_cache)
    };
scrub(List) when is_list(List) ->
    scrub_list(List);
scrub(Tuple) when is_tuple(Tuple) ->
    list_to_tuple([scrub(E) || E <- tuple_to_list(Tuple)]);
scrub(Map) when is_map(Map) ->
    maps:map(fun(_K, V) -> scrub(V) end, Map);
scrub(Term) ->
    Term.

scrub_list([H | T]) -> [scrub(H) | scrub_list(T)];
scrub_list([]) -> [];
scrub_list(Tail) -> scrub(Tail).

redact_auth({bearer, _}) -> {bearer, redacted};
redact_auth({oauth2, #{} = Cfg}) -> {oauth2, Cfg#{client_secret => redacted}};
redact_auth(Auth) -> Auth.

redact_cache(undefined) -> undefined;
redact_cache(_) -> redacted.

%% --- protocol helpers ---

handshake(State) ->
    Params = #{
        protocolVersion => State#state.protocol,
        capabilities => #{},
        clientInfo => #{name => ~"gakudan", version => ~"0.3"}
    },
    case json_rpc_call(~"initialize", Params, State) of
        {ok, Result, State1} ->
            {ok, State1#state{server_info = Result}};
        {error, _} = Err ->
            Err
    end.

refresh_tools(State) ->
    case json_rpc_call(~"tools/list", #{}, State) of
        {ok, #{~"tools" := Tools}, State1} when is_list(Tools) ->
            {ok, State1#state{tools = parse_tools(Tools)}};
        {ok, #{} = Result, State1} when not is_map_key(~"tools", Result) ->
            {ok, State1#state{tools = #{}}};
        {ok, #{~"tools" := Tools}, _State1} ->
            {error, {rpc_invalid, json_type(Tools)}};
        {ok, Result, _State1} ->
            {error, {rpc_invalid, json_type(Result)}};
        {error, _} = Err ->
            Err
    end.

parse_tools(ToolsJson) ->
    #{
        Name => #{
            name => Name,
            description => maps:get(~"description", T, ~""),
            input_schema => maps:get(~"inputSchema", T, #{})
        }
     || #{~"name" := Name} = T <- ToolsJson,
        is_binary(Name)
    }.

do_call_tool(Name, Input, State) ->
    Params = #{name => Name, arguments => Input},
    case json_rpc_call(~"tools/call", Params, State) of
        {ok, Result, State1} ->
            {tool_result_from_mcp(Result), State1};
        {error, Reason} ->
            {{error, Reason}, State}
    end.

tool_result_from_mcp(#{} = Result) ->
    case {maps:get(~"content", Result, []), maps:get(~"isError", Result, false)} of
        {Content, true} when is_list(Content) -> {error, collect_text_blocks(Content)};
        {Content, false} when is_list(Content) -> {ok, collect_text_blocks(Content)};
        {Content, _} when not is_list(Content) -> {error, {rpc_invalid, json_type(Content)}};
        {_, IsError} -> {error, {rpc_invalid, json_type(IsError)}}
    end;
tool_result_from_mcp(Result) ->
    {error, {rpc_invalid, json_type(Result)}}.

json_type(V) when is_map(V) -> object;
json_type(V) when is_list(V) -> array;
json_type(V) when is_binary(V) -> string;
json_type(V) when is_number(V) -> number;
json_type(V) when is_boolean(V) -> boolean;
json_type(null) -> null;
json_type(_) -> other.

%% A server that echoes the request (Authorization header, form body) would
%% otherwise hand the secret back to the caller inside the error.
bounded(Text, Secrets) when is_binary(Text) ->
    case [S || S <- Secrets, is_binary(S), S =/= <<>>] of
        [] -> truncate(Text);
        Patterns -> truncate(binary:replace(Text, Patterns, ~"[redacted]", [global]))
    end;
bounded(Text, _) ->
    truncate(Text).

%% gakudan_http:excerpt/1 keeps a cut from ending inside a UTF-8 character.
truncate(Text) when is_binary(Text) ->
    gakudan_http:excerpt(binary:part(Text, 0, min(byte_size(Text), ?MAX_ERROR_TEXT)));
truncate(Other) ->
    json_type(Other).

collect_text_blocks(Blocks) ->
    Texts = [T || #{~"type" := ~"text", ~"text" := T} <- Blocks, is_binary(T)],
    iolist_to_binary(lists:join(~"\n", Texts)).

%% --- JSON-RPC framing over HTTP ---

json_rpc_call(Method, Params, State) ->
    Id = State#state.next_id,
    State1 = State#state{next_id = Id + 1},
    Body = #{
        jsonrpc => ~"2.0",
        id => Id,
        method => Method,
        params => Params
    },
    case http_post(State1, Body) of
        {ok, ResponseJson, Token, State2} ->
            interpret_response(ResponseJson, Token, State2);
        {error, Reason, _State2} ->
            {error, Reason}
    end.

interpret_response(Json, Token, State) when is_map(Json) ->
    case maps:find(~"error", Json) of
        {ok, ErrObj} ->
            {error, {rpc_error, mcp_error_code(ErrObj), mcp_error_message(ErrObj, [Token])}};
        error ->
            case maps:find(~"result", Json) of
                {ok, Result} -> {ok, Result, State};
                error -> {error, {rpc_invalid, object}}
            end
    end;
interpret_response(Json, _Token, _State) ->
    {error, {rpc_invalid, json_type(Json)}}.

mcp_error_code(#{~"code" := C}) when is_integer(C) -> C;
mcp_error_code(_) -> 0.

mcp_error_message(#{~"message" := M}, Secrets) -> bounded(M, Secrets);
mcp_error_message(_, _) -> ~"".

http_post(State, BodyMap) ->
    http_post(State, BodyMap, true).

http_post(State, BodyMap, RetryOn401) ->
    case resolve_auth(State) of
        {ok, Token, State1} ->
            case do_post(State1, BodyMap, auth_headers(Token)) of
                {ok, {{_, 401, _}, _Hdrs, RespBody}} ->
                    case {RetryOn401, State1#state.auth} of
                        {true, {oauth2, _}} ->
                            %% Token may have been revoked early: refetch once.
                            http_post(State1#state{token_cache = undefined}, BodyMap, false);
                        _ ->
                            {error, {http_error, 401, bounded(RespBody, [Token])}, State1}
                    end;
                {ok, {{_, Code, _}, _Hdrs, RespBody}} when Code >= 200, Code < 300 ->
                    case decode_body(RespBody) of
                        {ok, Json} -> {ok, Json, Token, State1};
                        {error, Reason} -> {error, Reason, State1}
                    end;
                {ok, {{_, Code, _}, _Hdrs, RespBody}} ->
                    {error, {http_error, Code, bounded(RespBody, [Token])}, State1};
                {error, Reason} ->
                    {error, Reason, State1}
            end;
        {error, Reason, State1} ->
            {error, Reason, State1}
    end.

do_post(State, BodyMap, AuthHeaders) ->
    Url = binary_to_list(State#state.base_url),
    Headers = [{"accept", "application/json"} | AuthHeaders],
    Body = iolist_to_binary(json:encode(BodyMap)),
    Request = {Url, Headers, "application/json", Body},
    gakudan_http:post(Request, State#state.timeout).

decode_body(<<>>) ->
    {error, empty_response};
decode_body(Body) ->
    try
        {ok, json:decode(Body)}
    catch
        Class:Reason -> {error, {decode_failed, Class, Reason}}
    end.

resolve_auth(#state{auth = none} = State) ->
    {ok, none, State};
resolve_auth(#state{auth = {bearer, Ref}} = State) ->
    case secret(Ref) of
        {ok, Token} -> {ok, Token, State};
        error -> {error, {auth_unavailable, bearer}, State}
    end;
resolve_auth(#state{auth = {oauth2, Cfg}} = State) ->
    case ensure_token(Cfg, State) of
        {ok, Token, State1} -> {ok, Token, State1};
        {error, Reason} -> {error, {oauth_token_failed, Reason}, State}
    end.

auth_headers(none) ->
    [];
auth_headers(Token) ->
    [{"authorization", binary_to_list(<<"Bearer ", Token/binary>>)}].

ensure_token(Cfg, State) ->
    Now = erlang:system_time(second),
    case State#state.token_cache of
        #{access_token := Token, expires_at := ExpiresAt} when ExpiresAt > Now ->
            {ok, Token, State};
        _ ->
            fetch_and_cache(Cfg, State)
    end.

fetch_and_cache(Cfg, State) ->
    case fetch_token(Cfg, State#state.timeout) of
        {ok, Token, ExpiresIn} ->
            %% Clamp the safety skew so a short-lived token still caches for a
            %% positive window rather than being born expired.
            Skew = min(30, ExpiresIn div 2),
            ExpiresAt = erlang:system_time(second) + ExpiresIn - Skew,
            Cache = #{access_token => Token, expires_at => ExpiresAt},
            {ok, Token, State#state{token_cache = Cache}};
        {error, _} = Err ->
            Err
    end.

fetch_token(#{client_secret := Ref} = Cfg, Timeout) ->
    case secret(Ref) of
        {ok, Secret} -> fetch_token(Cfg, Secret, Timeout);
        error -> {error, {auth_unavailable, client_secret}}
    end.

fetch_token(#{token_url := Url, client_id := Id} = Cfg, Secret, Timeout) ->
    SecretParam = {"client_secret", binary_to_list(Secret)},
    Params =
        [
            {"grant_type", "client_credentials"},
            {"client_id", binary_to_list(Id)},
            SecretParam
        ] ++ scope_param(maps:get(scope, Cfg, undefined)),
    case uri_string:compose_query(Params) of
        Form when is_list(Form) -> post_token(Url, Form, Secret, SecretParam, Timeout)
    end.

post_token(Url, Form, Secret, SecretParam, Timeout) ->
    Request =
        {
            binary_to_list(Url),
            [{"accept", "application/json"}],
            "application/x-www-form-urlencoded",
            Form
        },
    case gakudan_http:post(Request, Timeout) of
        {ok, {{_, Code, _}, _Hdrs, Body}} when Code >= 200, Code < 300 ->
            parse_token(Body);
        {ok, {{_, Code, _}, _Hdrs, Body}} ->
            {error, {token_http_error, Code, bounded(Body, [Secret, form_value(SecretParam)])}};
        {error, Reason} ->
            {error, Reason}
    end.

form_value({Key, _} = Param) ->
    Prefix = length(Key) + 1,
    case uri_string:compose_query([Param]) of
        {error, _, _} -> <<>>;
        Query -> after_prefix(unicode:characters_to_binary(Query), Prefix)
    end.

after_prefix(Bin, Prefix) when is_binary(Bin), byte_size(Bin) >= Prefix ->
    binary:part(Bin, Prefix, byte_size(Bin) - Prefix);
after_prefix(_, _) ->
    <<>>.

scope_param(undefined) -> [];
scope_param(Scope) when is_binary(Scope) -> [{"scope", binary_to_list(Scope)}].

parse_token(Body) ->
    case decode_body(Body) of
        {ok, #{~"access_token" := Token} = Json} when is_binary(Token) ->
            {ok, Token, expires_in(maps:get(~"expires_in", Json, 3600))};
        {ok, _} ->
            {error, no_access_token};
        {error, _} = Err ->
            Err
    end.

%% Some servers omit or mis-type expires_in; fall back to a sane default
%% rather than crash on the arithmetic.
expires_in(N) when is_integer(N), N > 0 -> N;
expires_in(_) -> 3600.

%% Resolved on every use and never stored, so the secret is in this process
%% only while a request is being built.
secret(Secret) when is_binary(Secret) ->
    {ok, Secret};
secret({env, Name}) ->
    try unicode:characters_to_list(Name) of
        Var when is_list(Var) -> env(Var);
        _ -> error
    catch
        error:_ -> error
    end;
secret({Mod, Fun}) when is_atom(Mod), is_atom(Fun) ->
    try Mod:Fun() of
        Secret when is_binary(Secret), Secret =/= <<>> -> {ok, Secret};
        _ -> error
    catch
        _:_ -> error
    end;
secret(_) ->
    error.

env(Var) ->
    try os:getenv(Var) of
        false -> error;
        "" -> error;
        Value -> {ok, unicode:characters_to_binary(Value)}
    catch
        error:_ -> error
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
