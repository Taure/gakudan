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
    accepts_valid_config/1
]).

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
        accepts_valid_config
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
    Raw = gakudan_llm_vertex:endpoint(~"proj", ~"europe-west1", ~"claude-x", "rawPredict"),
    ?assertEqual(
        "https://europe-west1-aiplatform.googleapis.com/v1/projects/proj/locations/"
        "europe-west1/publishers/anthropic/models/claude-x:rawPredict",
        Raw
    ),
    Stream = gakudan_llm_vertex:endpoint(~"proj", ~"us-east5", ~"claude-x", "streamRawPredict"),
    ?assert(string:find(Stream, ":streamRawPredict") =/= nomatch).

endpoint_hosts(_Config) ->
    Url = fun(Loc) -> gakudan_llm_vertex:endpoint(~"proj", Loc, ~"claude-x", "rawPredict") end,
    ?assertEqual(
        "https://aiplatform.googleapis.com/v1/projects/proj/locations/global"
        "/publishers/anthropic/models/claude-x:rawPredict",
        Url(~"global")
    ),
    ?assertEqual(
        "https://aiplatform.eu.rep.googleapis.com/v1/projects/proj/locations/eu"
        "/publishers/anthropic/models/claude-x:rawPredict",
        Url(~"eu")
    ),
    ?assertEqual(
        "https://aiplatform.us.rep.googleapis.com/v1/projects/proj/locations/us"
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
