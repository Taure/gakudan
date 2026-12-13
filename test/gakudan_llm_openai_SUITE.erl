-module(gakudan_llm_openai_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    http_round_trip/1,
    http_error_status/1,
    error_body_bounded/1,
    redirect_not_followed/1,
    invalid_header_sends_nothing/1,
    agent_tool_loop/1
]).

all() ->
    [
        http_round_trip,
        http_error_status,
        error_body_bounded,
        redirect_not_followed,
        invalid_header_sends_nothing,
        agent_tool_loop
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(gakudan),
    Config.

end_per_suite(_Config) ->
    ok.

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

error_body_bounded(_Config) ->
    {ok, Server} = mcp_stub_server:start(fun(_Body) -> {500, binary:copy(~"x", 5000)} end),
    try
        {error, {http_error, 500, Body}} = gakudan_llm_openai:complete(
            req(#{}), #{api_key => ~"k", base_url => base_url(Server)}
        ),
        ?assertMatch(<<_:1024/binary>>, Body),
        ?assertEqual(transient, gakudan_llm:error_class({http_error, 500, Body}))
    after
        mcp_stub_server:stop(Server)
    end.

redirect_not_followed(_Config) ->
    {ok, Target} = mcp_stub_server:start(fun(_Body) -> choice(#{content => ~"x"}, ~"stop") end),
    try
        [
            begin
                Location = [
                    "http://127.0.0.1:", integer_to_list(mcp_stub_server:port(Target)), "/v1"
                ],
                {Port, Listener} = redirect_once(Code, Location),
                Url = iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port), "/v1"]),
                Atoms = erlang:system_info(atom_count),
                ?assertMatch(
                    {error, {http_error, Code, _}},
                    gakudan_llm_openai:complete(req(#{}), #{api_key => ~"k", base_url => Url})
                ),
                ?assertEqual(Atoms, erlang:system_info(atom_count)),
                ok = wait_down(Listener)
            end
         || Code <- [301, 302, 307, 308]
        ],
        ?assertEqual([], mcp_stub_server:calls(Target))
    after
        mcp_stub_server:stop(Target)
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

base_url(Server) ->
    iolist_to_binary(["http://127.0.0.1:", integer_to_list(mcp_stub_server:port(Server)), "/v1"]).

redirect_once(Code, Location) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Pid = spawn(fun() ->
        {ok, Sock} = gen_tcp:accept(Listen, 5000),
        _ = gen_tcp:recv(Sock, 0, 5000),
        ok = gen_tcp:send(Sock, [
            "HTTP/1.1 ",
            integer_to_list(Code),
            " Redirect\r\nlocation: ",
            Location,
            "\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
        ]),
        gen_tcp:close(Sock),
        gen_tcp:close(Listen)
    end),
    ok = gen_tcp:controlling_process(Listen, Pid),
    {Port, Pid}.

wait_down(Pid) ->
    Ref = monitor(process, Pid),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after 5000 -> {error, listener_alive}
    end.
