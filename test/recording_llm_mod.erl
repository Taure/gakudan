-module(recording_llm_mod).
-moduledoc false.

-behaviour(gakudan_llm).

-export([complete/2, stream_call/3]).

complete(#{messages := Msgs} = Req, #{seen := Tab} = Opts) ->
    true = ets:insert(Tab, {erlang:unique_integer([monotonic, positive]), Msgs}),
    gakudan_llm_stub:complete(Req, Opts).

stream_call(#{messages := Msgs} = Req, #{seen := Tab} = Opts, Sink) ->
    true = ets:insert(Tab, {erlang:unique_integer([monotonic, positive]), Msgs}),
    gakudan_llm_stub:stream_call(Req, Opts, Sink).
