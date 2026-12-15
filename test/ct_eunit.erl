-module(ct_eunit).
-moduledoc """
A Common Test suite's cases as eunit tests, so the mutation gate, which runs
eunit only, counts them. Each case runs in its own process, as in Common Test.
""".

-export([cases/1]).

-spec cases(module()) -> [{string(), term()}].
cases(Suite) ->
    [
        {atom_to_list(Case), {spawn, {timeout, 60, fun() -> run(Suite, Case) end}}}
     || Case <- Suite:all()
    ].

run(Suite, Case) ->
    Config = per_case(Suite, init_per_testcase, [Case, []], []),
    try
        Suite:Case(Config)
    after
        per_case(Suite, end_per_testcase, [Case, Config], ok)
    end.

per_case(Suite, Fun, Args, Default) ->
    case erlang:function_exported(Suite, Fun, 2) of
        true -> apply(Suite, Fun, Args);
        false -> Default
    end.
