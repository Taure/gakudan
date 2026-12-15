-module(one_child_sup).
-moduledoc false.
-behaviour(supervisor).
-export([init/1]).

init(Spec) ->
    {ok, {#{strategy => one_for_one, intensity => 1, period => 5}, [Spec]}}.
