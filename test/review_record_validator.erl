-module(review_record_validator).
-moduledoc false.
-behaviour(gakudan_validator).
-export([validate/2]).

validate(_Schema, #{~"score" := Score, ~"summary" := Summary}) ->
    {ok, {review, Score, Summary}};
validate(_Schema, _Value) ->
    {error, [{~"", not_a_review}]}.
