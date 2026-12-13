-module(gakudan_http).
-moduledoc false.

%% Every outbound httpc request in gakudan goes through here, so the options
%% that keep an untrusted upstream from steering the client live in one place
%% (gakudan_http_tests checks no other module calls httpc:request).

-export([post/2, post_stream/2, excerpt/1, http_error/2]).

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
    [{timeout, Timeout}, {autoredirect, false}, {autoretry, 0}].

-spec http_error(integer(), term()) -> {http_error, integer(), binary()}.
http_error(Code, Body) ->
    {http_error, Code, excerpt(Body)}.

%% At most ?EXCERPT_BYTES of an untrusted body, detached from the parent, and
%% never ending inside a UTF-8 character: error terms reach the next request's
%% JSON through the blackboard, and a split character makes json:encode fail.
-spec excerpt(term()) -> binary().
excerpt(Body) when is_binary(Body) ->
    Part = binary:part(Body, 0, min(byte_size(Body), ?EXCERPT_BYTES)),
    binary:copy(utf8_prefix(Part));
excerpt(_) ->
    <<>>.

utf8_prefix(Part) ->
    case unicode:characters_to_binary(Part) of
        {incomplete, Valid, _} when is_binary(Valid) -> Valid;
        _ -> Part
    end.
