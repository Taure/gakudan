-module(gakudan_app).
-moduledoc false.

-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    case gakudan_lease:freeze() of
        ok -> gakudan_sup:start_link();
        {error, _} = Err -> Err
    end.

stop(_State) ->
    ok.
