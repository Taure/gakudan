-module(ct_eunit).
-moduledoc """
A Common Test suite's cases as eunit tests, so the mutation gate, which runs
eunit only, counts them. Each case runs in its own process, as in Common Test.
""".

-export([cases/1, cases/2]).

-spec cases(module()) -> [{string(), term()}].
cases(Suite) ->
    [
        {atom_to_list(Case), {spawn, {timeout, 60, fun() -> run(Suite, Case, []) end}}}
     || Case <- Suite:all()
    ].

-doc "Only `Cases`, wrapped in the suite's `init_per_suite/1` and `end_per_suite/1`.".
-spec cases(module(), [atom()]) -> term().
cases(Suite, Cases) ->
    {setup, fun() -> hook(Suite, init_per_suite, [[]], []) end,
        fun(Config) -> hook(Suite, end_per_suite, [Config], ok) end, fun(Config) ->
            [
                {atom_to_list(Case), {spawn, {timeout, 60, fun() -> run(Suite, Case, Config) end}}}
             || Case <- Cases
            ]
        end}.

run(Suite, Case, Config0) ->
    Config = hook(Suite, init_per_testcase, [Case, Config0], Config0),
    try
        Suite:Case(Config)
    after
        hook(Suite, end_per_testcase, [Case, Config], ok)
    end.

hook(Suite, Fun, Args, Default) ->
    {module, Suite} = code:ensure_loaded(Suite),
    case erlang:function_exported(Suite, Fun, length(Args)) of
        true -> apply(Suite, Fun, Args);
        false -> Default
    end.
