-module(gakudan_mcp_client_tests).
-include_lib("eunit/include/eunit.hrl").

handshake_does_not_follow_redirect_test_() ->
    [{integer_to_list(C), fun() -> handshake_redirect(C) end} || C <- [302, 307]].

handshake_redirect(Code) ->
    {Origin, Target} = redirect_pair(Code),
    ?assertMatch(
        {error, {handshake_failed, {http_error, Code, _}}},
        start(#{base_url => url(Origin)})
    ),
    ?assertEqual(1, length(mcp_stub_server:calls(Origin))),
    ?assertEqual([], mcp_stub_server:calls(Target)),
    stop([Origin, Target]).

token_fetch_does_not_follow_redirect_test() ->
    {Origin, Target} = redirect_pair(307),
    Auth = {oauth2, #{token_url => url(Origin), client_id => ~"c", client_secret => ~"s"}},
    ?assertMatch(
        {error, {handshake_failed, {oauth_token_failed, {token_http_error, 307, _}}}},
        start(#{base_url => url(Target), auth => Auth})
    ),
    ?assertEqual(1, length(mcp_stub_server:calls(Origin))),
    ?assertEqual([], mcp_stub_server:calls(Target)),
    stop([Origin, Target]).

error_body_is_truncated_test_() ->
    [{integer_to_list(C), fun() -> error_body_truncated(C) end} || C <- [401, 500]].

error_body_truncated(Code) ->
    {Big, Server} = big_error_server(Code),
    {error, {handshake_failed, {http_error, Code, Body}}} =
        start(#{base_url => url(Server), auth => {bearer, ~"tok"}}),
    assert_excerpt(Big, Body),
    stop([Server]).

token_error_body_is_truncated_test() ->
    {Big, Server} = big_error_server(400),
    Auth = {oauth2, #{token_url => url(Server), client_id => ~"c", client_secret => ~"s"}},
    {error, {handshake_failed, {oauth_token_failed, {token_http_error, 400, Body}}}} =
        start(#{base_url => url(Server), auth => Auth}),
    assert_excerpt(Big, Body),
    stop([Server]).

start(Config) ->
    process_flag(trap_exit, true),
    Result = gakudan_mcp_client:start_link(Config),
    receive
        {'EXIT', _, _} -> ok
    after 100 ->
        ok
    end,
    process_flag(trap_exit, false),
    Result.

url(Server) ->
    list_to_binary(mcp_stub_server:url(Server) ++ "/").

redirect_pair(Code) ->
    {ok, Target} = mcp_stub_server:start(fun(_) -> #{} end),
    Location = mcp_stub_server:url(Target) ++ "/internal",
    {ok, Origin} = mcp_stub_server:start(fun(_) -> {Code, [{"location", Location}], ~""} end),
    {Origin, Target}.

big_error_server(Code) ->
    Big = binary:copy(~"e", 10_000),
    {ok, Server} = mcp_stub_server:start(fun(_) -> {Code, Big} end),
    {Big, Server}.

assert_excerpt(Big, Body) ->
    ?assertEqual(binary:part(Big, 0, 1024), Body),
    ?assertEqual(1024, binary:referenced_byte_size(Body)).

stop(Servers) ->
    [mcp_stub_server:stop(S) || S <- Servers],
    ok.
