-module(gakudan_http).
-moduledoc false.

-export([post/2, post_stream/2, excerpt/1]).

-define(EXCERPT_BYTES, 1024).

-type request() :: {uri_string:uri_string(), [{string(), string()}], string(), iodata()}.

-spec post(request(), timeout()) -> {ok, dynamic()} | {error, term()}.
post(Request, Timeout) ->
    httpc:request(post, Request, http_opts(Timeout), [{body_format, binary}]).

-spec post_stream(request(), timeout()) -> {ok, term()} | {error, term()}.
post_stream(Request, Timeout) ->
    httpc:request(
        post,
        Request,
        http_opts(Timeout),
        [{sync, false}, {stream, self}, {receiver, self()}, {body_format, binary}]
    ).

http_opts(Timeout) ->
    [{timeout, Timeout}, {autoredirect, false}].

-spec excerpt(binary()) -> binary().
excerpt(Body) ->
    binary:copy(binary:part(Body, 0, min(byte_size(Body), ?EXCERPT_BYTES))).
