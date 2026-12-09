-module(gakudan_key).
-moduledoc """
Secrets given by reference, and the HMAC helpers built on them.

A key is configured as `{env, Name}`, which reads an OS environment variable,
or `{Mod, Fun}`, which calls a zero-arity function so a host can read a KMS, a
file or `persistent_term`. It is resolved each time it is used, so it never
sits in a run's config, state, snapshot or crash report. A literal binary is
refused for that reason. Keys must be at least 32 bytes; generate one with
`openssl rand -base64 48`.

`mac/3` is HMAC-SHA256 over a domain tag and length-prefixed parts, so a MAC
computed for one purpose never verifies for another.
""".

-export([resolve/1, mac/3, equal/2, key_id/1]).

-export_type([ref/0]).

-type ref() :: {env, string() | binary()} | {module(), atom()}.

-define(MIN_KEY_BYTES, 32).

-doc """
Resolve a key reference. Errors are `{bad_key, Reason}` with `Reason` one of
`unset`, `too_short`, `not_binary`, `literal`, `bad_ref` or
`{unavailable, Class}` when the callback raised.
""".
-spec resolve(term()) -> {ok, binary()} | {error, {bad_key, term()}}.
resolve({env, Var}) when is_binary(Var); is_list(Var) ->
    name(Var);
resolve({Mod, Fun}) when is_atom(Mod), is_atom(Fun) ->
    try Mod:Fun() of
        Key -> check(Key)
    catch
        Class:_ -> {error, {bad_key, {unavailable, Class}}}
    end;
resolve(Key) when is_binary(Key) ->
    {error, {bad_key, literal}};
resolve(_) ->
    {error, {bad_key, bad_ref}}.

name(Var) ->
    try unicode:characters_to_list(Var) of
        Name when is_list(Name) -> getenv(Name);
        _ -> {error, {bad_key, bad_ref}}
    catch
        error:_ -> {error, {bad_key, bad_ref}}
    end.

getenv(Name) ->
    try os:getenv(Name) of
        false -> {error, {bad_key, unset}};
        Value -> check(unicode:characters_to_binary(Value))
    catch
        error:_ -> {error, {bad_key, bad_ref}}
    end.

check(Key) when is_binary(Key), byte_size(Key) >= ?MIN_KEY_BYTES -> {ok, Key};
check(Key) when is_binary(Key) -> {error, {bad_key, too_short}};
check(_) -> {error, {bad_key, not_binary}}.

-doc "HMAC-SHA256 under `Key` over `Domain` and each of `Parts`, as lowercase hex.".
-spec mac(binary(), binary(), [binary()]) -> binary().
mac(Key, Domain, Parts) ->
    Input = [prefixed(Domain) | [prefixed(P) || P <- Parts]],
    binary:encode_hex(crypto:mac(hmac, sha256, Key, Input), lowercase).

prefixed(B) when is_binary(B) -> [<<(byte_size(B)):64>>, B].

-doc """
A short public fingerprint of `Key`: the first 8 bytes of
HMAC-SHA256(Key, `gakudan/key-id`), as lowercase hex. Stored beside a MAC so
a node can tell a row written under another key from a tampered one.
""".
-spec key_id(binary()) -> binary().
key_id(Key) ->
    <<Id:8/binary, _/binary>> = crypto:mac(hmac, sha256, Key, ~"gakudan/key-id"),
    binary:encode_hex(Id, lowercase).

-doc "Constant-time comparison that is false, not a raise, on a length mismatch.".
-spec equal(binary(), binary()) -> boolean().
equal(A, B) when is_binary(A), is_binary(B) ->
    byte_size(A) =:= byte_size(B) andalso crypto:hash_equals(A, B).
