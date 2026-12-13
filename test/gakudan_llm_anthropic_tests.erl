-module(gakudan_llm_anthropic_tests).
-include_lib("eunit/include/eunit.hrl").

-define(REQ, #{
    model => ~"claude-test",
    system => ~"",
    tools => [],
    messages => [#{role => user, content => ~"hi"}]
}).

complete_does_not_follow_redirect_test_() ->
    [{integer_to_list(C), fun() -> complete_redirect(C) end} || C <- [302, 307]].

complete_redirect(Code) ->
    {Origin, Target} = redirect_pair(Code),
    ?assertMatch(
        {error, {http_error, Code, _}}, gakudan_llm_anthropic:complete(?REQ, opts(Origin))
    ),
    ?assertEqual(1, length(mcp_stub_server:calls(Origin))),
    ?assertEqual([], mcp_stub_server:calls(Target)),
    stop([Origin, Target]).

stream_does_not_follow_redirect_test() ->
    {Origin, Target} = redirect_pair(307),
    Ref = make_ref(),
    Opts = (opts(Origin))#{stream_request_id => Ref},
    ?assertMatch(
        {error, {http_error, 307, _}}, gakudan_llm_anthropic:stream_call(?REQ, Opts, self())
    ),
    ?assertMatch({exception, {http_error, 307, _}}, last_event(Ref)),
    ?assertEqual([], mcp_stub_server:calls(Target)),
    ?assertEqual(1, length(mcp_stub_server:calls(Origin))),
    stop([Origin, Target]).

complete_truncates_error_body_test() ->
    {Big, Server} = big_error_server(),
    {error, {http_error, 500, Body}} = gakudan_llm_anthropic:complete(?REQ, opts(Server)),
    assert_excerpt(Big, Body),
    stop([Server]).

stream_truncates_error_body_test() ->
    {Big, Server} = big_error_server(),
    Ref = make_ref(),
    Opts = (opts(Server))#{stream_request_id => Ref},
    {error, {http_error, 500, Body}} = gakudan_llm_anthropic:stream_call(?REQ, Opts, self()),
    assert_excerpt(Big, Body),
    {exception, {http_error, 500, EventBody}} = last_event(Ref),
    assert_excerpt(Big, EventBody),
    stop([Server]).

opts(Server) ->
    #{api_key => ~"k", base_url => mcp_stub_server:url(Server), timeout => 5000}.

redirect_pair(Code) ->
    {ok, Target} = mcp_stub_server:start(fun(_) -> #{} end),
    Location = mcp_stub_server:url(Target) ++ "/internal",
    {ok, Origin} = mcp_stub_server:start(fun(_) -> {Code, [{"location", Location}], ~""} end),
    {Origin, Target}.

big_error_server() ->
    Big = binary:copy(~"e", 10_000),
    {ok, Server} = mcp_stub_server:start(fun(_) -> {500, Big} end),
    {Big, Server}.

assert_excerpt(Big, Body) ->
    ?assertEqual(binary:part(Big, 0, 1024), Body),
    ?assertEqual(1024, binary:referenced_byte_size(Body)).

last_event(Ref) ->
    last_event(Ref, none).

last_event(Ref, Last) ->
    receive
        {gakudan_llm_stream, Ref, Event} -> last_event(Ref, Event)
    after 0 ->
        Last
    end.

stop(Servers) ->
    [mcp_stub_server:stop(S) || S <- Servers],
    ok.
