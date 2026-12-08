-module(gakudan_llm_vertex_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    body_drops_model_adds_version/1,
    body_keeps_messages_and_system/1,
    endpoint_urls/1,
    endpoint_hosts/1,
    requires_project/1,
    requires_location/1,
    requires_token/1,
    rejects_bad_location/1,
    rejects_bad_project/1,
    rejects_bad_model/1,
    accepts_valid_config/1,
    endpoint_validates/1,
    rejects_bad_token/1,
    bad_token_not_logged/1,
    claude5_body_matches_anthropic/1,
    claude5_refuses_forced_tool_choice/1
]).
-export([log/2]).

all() ->
    [
        body_drops_model_adds_version,
        body_keeps_messages_and_system,
        endpoint_urls,
        endpoint_hosts,
        requires_project,
        requires_location,
        requires_token,
        rejects_bad_location,
        rejects_bad_project,
        rejects_bad_model,
        accepts_valid_config,
        endpoint_validates,
        rejects_bad_token,
        bad_token_not_logged,
        claude5_body_matches_anthropic,
        claude5_refuses_forced_tool_choice
    ].

init_per_suite(Config) ->
    os:unsetenv("GOOGLE_VERTEX_TOKEN"),
    Config.

end_per_suite(_Config) ->
    ok.

req() ->
    #{
        model => ~"claude-sonnet-4-6",
        system => ~"be helpful",
        tools => [],
        messages => [#{role => user, content => ~"hi"}]
    }.

body_drops_model_adds_version(_Config) ->
    Body = gakudan_llm_vertex:vertex_body(req(), #{}),
    ?assertEqual(error, maps:find(model, Body)),
    ?assertEqual(~"vertex-2023-10-16", maps:get(anthropic_version, Body)).

body_keeps_messages_and_system(_Config) ->
    Body = gakudan_llm_vertex:vertex_body(req(), #{}),
    ?assertMatch([#{role := user}], maps:get(messages, Body)),
    ?assert(maps:is_key(system, Body)),
    ?assert(maps:is_key(max_tokens, Body)).

endpoint_urls(_Config) ->
    {ok, Raw} = gakudan_llm_vertex:endpoint(~"proj-1", ~"europe-west1", ~"claude-x", "rawPredict"),
    ?assertEqual(
        "https://europe-west1-aiplatform.googleapis.com/v1/projects/proj-1/locations/"
        "europe-west1/publishers/anthropic/models/claude-x:rawPredict",
        Raw
    ),
    {ok, Stream} = gakudan_llm_vertex:endpoint(
        ~"proj-1", ~"us-east5", ~"claude-x", "streamRawPredict"
    ),
    ?assert(string:find(Stream, ":streamRawPredict") =/= nomatch).

endpoint_hosts(_Config) ->
    Url = fun(Loc) ->
        {ok, U} = gakudan_llm_vertex:endpoint(~"proj-1", Loc, ~"claude-x", "rawPredict"),
        U
    end,
    ?assertEqual(
        "https://aiplatform.googleapis.com/v1/projects/proj-1/locations/global"
        "/publishers/anthropic/models/claude-x:rawPredict",
        Url(~"global")
    ),
    ?assertEqual(
        "https://aiplatform.eu.rep.googleapis.com/v1/projects/proj-1/locations/eu"
        "/publishers/anthropic/models/claude-x:rawPredict",
        Url(~"eu")
    ),
    ?assertEqual(
        "https://aiplatform.us.rep.googleapis.com/v1/projects/proj-1/locations/us"
        "/publishers/anthropic/models/claude-x:rawPredict",
        Url(~"us")
    ).

requires_project(_Config) ->
    ?assertEqual(
        {error, {bad_config, missing_project}},
        gakudan_llm_vertex:complete(req(), #{})
    ).

requires_location(_Config) ->
    ?assertEqual(
        {error, {bad_config, missing_location}},
        gakudan_llm_vertex:complete(req(), #{project => ~"my-project"})
    ).

requires_token(_Config) ->
    ?assertEqual(
        {error, {bad_config, missing_access_token}},
        gakudan_llm_vertex:complete(req(), #{project => ~"my-project", location => ~"global"})
    ).

opts(Overrides) ->
    maps:merge(
        #{
            project => ~"my-project",
            location => ~"europe-west1",
            token_fun => fun() -> error(token_requested) end
        },
        Overrides
    ).

rejects_bad_location(_Config) ->
    Bad = [
        ~"evil.example/x?",
        ~"u@evil.example/",
        ~"europe-west1\n",
        ~"europe-west1.evil.example",
        ~"Europe-West1",
        ~"europe-west",
        ~"",
        ~"global\n"
    ],
    [
        ?assertEqual(
            {error, {bad_config, bad_location}},
            gakudan_llm_vertex:complete(req(), opts(#{location => L})),
            L
        )
     || L <- Bad
    ],
    ?assertEqual(
        {error, {bad_config, bad_location}},
        gakudan_llm_vertex:stream_call(req(), opts(#{location => ~"evil.example/x?"}), self())
    ).

rejects_bad_project(_Config) ->
    Bad = [
        ~"proj",
        ~"my-project\n",
        ~"my-project/../x",
        ~"My-project",
        ~"1my-project",
        ~"my-project-",
        ~"a-very-long-project-identifier-x"
    ],
    [
        ?assertEqual(
            {error, {bad_config, bad_project}},
            gakudan_llm_vertex:complete(req(), opts(#{project => P})),
            P
        )
     || P <- Bad
    ].

rejects_bad_model(_Config) ->
    Bad = [~"claude-x\n", ~"claude/../x", ~"claude-x?y", ~"claude x", ~"claude:x", ~""],
    [
        ?assertEqual(
            {error, {bad_config, bad_model}},
            gakudan_llm_vertex:complete((req())#{model := M}, opts(#{})),
            M
        )
     || M <- Bad
    ].

accepts_valid_config(_Config) ->
    Valid = [
        {~"global", ~"claude-sonnet-4-6"},
        {~"us", ~"claude-3-5-sonnet-v2@20241022"},
        {~"eu", ~"claude-opus-4-1@20250805"},
        {~"us-east5", ~"claude.x_y"}
    ],
    [
        ?assertError(
            token_requested,
            gakudan_llm_vertex:complete((req())#{model := M}, opts(#{location => L}))
        )
     || {L, M} <- Valid
    ].

endpoint_validates(_Config) ->
    Ep = fun(P, L, M, A) -> gakudan_llm_vertex:endpoint(P, L, M, A) end,
    ?assertEqual(
        {error, {bad_config, bad_project}},
        Ep(~"evil.example/x?", ~"global", ~"claude-x", "rawPredict")
    ),
    ?assertEqual(
        {error, {bad_config, bad_location}},
        Ep(~"proj-1", ~"evil.example/x?", ~"claude-x", "rawPredict")
    ),
    ?assertEqual(
        {error, {bad_config, bad_model}},
        Ep(~"proj-1", ~"global", ~"claude/../x", "rawPredict")
    ),
    ?assertEqual(
        {error, {bad_config, bad_action}},
        Ep(~"proj-1", ~"global", ~"claude-x", "predict?x=1")
    ),
    ?assertEqual(
        {error, {bad_config, bad_project}},
        Ep("proj-1", ~"global", ~"claude-x", "rawPredict")
    ).

rejects_bad_token(_Config) ->
    [
        ?assertEqual(
            {error, {bad_config, bad_access_token}},
            gakudan_llm_vertex:complete(req(), opts(#{token_fun => fun() -> T end})),
            T
        )
     || T <- ["ya29.charlist", ~"", undefined, {ok, ~"ya29.x"}]
    ],
    ?assertEqual(
        {error, {bad_config, bad_access_token}},
        gakudan_llm_vertex:complete(req(), maps:remove(token_fun, opts(#{access_token => ""})))
    ),
    ?assertEqual(
        {error, {bad_config, bad_access_token}},
        gakudan_llm_vertex:stream_call(req(), opts(#{token_fun => fun() -> "ya29.x" end}), self())
    ).

bad_token_not_logged(_Config) ->
    Secret = "ya29.do-not-log-this-token",
    ok = logger:add_handler(?MODULE, ?MODULE, #{level => all, config => #{pid => self()}}),
    try
        Result = gakudan_llm_vertex:complete(req(), opts(#{token_fun => fun() -> Secret end})),
        ?assertEqual({error, {bad_config, bad_access_token}}, Result),
        ?assertEqual(nomatch, string:find(io_lib:format("~0p", [Result]), Secret))
    after
        ok = logger:remove_handler(?MODULE)
    end,
    Logged = drain_logs([]),
    [
        ?assertEqual(nomatch, string:find(io_lib:format("~0p", [E]), Secret))
     || E <- Logged
    ].

log(Event, #{config := #{pid := Pid}}) ->
    Pid ! {logged, Event}.

drain_logs(Acc) ->
    receive
        {logged, E} -> drain_logs([E | Acc])
    after 100 -> Acc
    end.

claude5_body_matches_anthropic(_Config) ->
    Schema = #{type => ~"object"},
    Req = (req())#{model => ~"claude-sonnet-5-5", response_format => Schema, temperature => 1.0},
    Body = gakudan_llm_vertex:vertex_body(Req, #{}),
    ?assertEqual(
        #{format => #{type => ~"json_schema", schema => Schema}}, maps:get(output_config, Body)
    ),
    ?assertNot(maps:is_key(temperature, Body)),
    ?assertNot(maps:is_key(tool_choice, Body)),
    ?assertNot(maps:is_key(model, Body)).

claude5_refuses_forced_tool_choice(_Config) ->
    Req = (req())#{model => ~"claude-sonnet-5-5", tool_choice => {tool, ~"echo"}},
    Opts = #{project => ~"my-project", location => ~"global", access_token => ~"t"},
    ?assertEqual(
        {error, {unsupported, {tool_choice, {tool, ~"echo"}}}},
        gakudan_llm_vertex:complete(Req, Opts)
    ),
    ?assertEqual(
        {error, {unsupported, {tool_choice, {tool, ~"echo"}}}},
        gakudan_llm_vertex:stream_call(Req, Opts#{stream_request_id => make_ref()}, self())
    ).
