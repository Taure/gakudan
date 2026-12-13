-module(gakudan_http_tests).
-include_lib("eunit/include/eunit.hrl").

excerpt_keeps_short_body_test() ->
    ?assertEqual(~"short", gakudan_http:excerpt(~"short")),
    ?assertEqual(~"", gakudan_http:excerpt(~"")).

excerpt_bounds_test() ->
    ?assertEqual(1023, byte_size(gakudan_http:excerpt(binary:copy(~"y", 1023)))),
    ?assertEqual(1024, byte_size(gakudan_http:excerpt(binary:copy(~"y", 1024)))),
    ?assertEqual(1024, byte_size(gakudan_http:excerpt(binary:copy(~"y", 1025)))).

excerpt_keeps_prefix_test() ->
    Big = crypto:strong_rand_bytes(5000),
    ?assertEqual(binary:part(Big, 0, 1024), gakudan_http:excerpt(Big)).

excerpt_detaches_from_parent_test() ->
    Big = binary:copy(~"z", 100_000),
    ?assertEqual(1024, binary:referenced_byte_size(gakudan_http:excerpt(Big))).

post_returns_redirect_test_() ->
    [{integer_to_list(Code), fun() -> post_returns_redirect(Code) end} || Code <- [302, 307, 308]].

post_returns_redirect(Code) ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, Target} = mcp_stub_server:start(fun(_) -> #{} end),
    {ok, Origin} = redirect_to(Code, mcp_stub_server:url(Target) ++ "/internal"),
    Result = gakudan_http:post(request(Origin), 5000),
    ?assertMatch({ok, {{_, Code, _}, _, _}}, Result),
    ?assertEqual(1, length(mcp_stub_server:calls(Origin))),
    ?assertEqual([], mcp_stub_server:calls(Target)),
    stop([Origin, Target]).

post_novel_scheme_creates_no_atom_test() ->
    {ok, _} = application:ensure_all_started(inets),
    Scheme = "zq" ++ integer_to_list(erlang:unique_integer([positive])) ++ "x",
    {ok, Target} = mcp_stub_server:start(fun(_) -> #{} end),
    Port = integer_to_list(mcp_stub_server:port(Target)),
    {ok, Origin} = redirect_to(307, Scheme ++ "://127.0.0.1:" ++ Port ++ "/p"),
    ?assertMatch({ok, {{_, 307, _}, _, _}}, gakudan_http:post(request(Origin), 5000)),
    ?assertError(badarg, list_to_existing_atom(Scheme)),
    ?assertEqual([], mcp_stub_server:calls(Target)),
    stop([Origin, Target]).

post_stream_delivers_redirect_whole_test() ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, Target} = mcp_stub_server:start(fun(_) -> #{} end),
    {ok, Origin} = redirect_to(307, mcp_stub_server:url(Target) ++ "/internal"),
    {ok, ReqId} = gakudan_http:post_stream(request(Origin), 5000),
    receive
        {http, {ReqId, Result}} ->
            ?assertMatch({{_, 307, _}, _, _}, Result)
    after 5000 ->
        error(no_response)
    end,
    ?assertEqual([], mcp_stub_server:calls(Target)),
    stop([Origin, Target]).

redirect_to(Code, Location) ->
    mcp_stub_server:start(fun(_) -> {Code, [{"location", Location}], ~"moved"} end).

request(Server) ->
    {mcp_stub_server:url(Server) ++ "/", [], "application/json", ~"{}"}.

stop(Servers) ->
    [mcp_stub_server:stop(S) || S <- Servers],
    ok.
