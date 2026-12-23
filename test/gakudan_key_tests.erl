-module(gakudan_key_tests).
-include_lib("eunit/include/eunit.hrl").

-export([key/0, short/0, crash/0]).

-define(VAR, "GAKUDAN_KEY_TESTS_KEY").

key() -> binary:copy(~"k", 32).
short() -> ~"short".
crash() -> error(vault_down).

callback_key_test() ->
    ?assertEqual({ok, key()}, gakudan_key:resolve({?MODULE, key})).

env_key_test() ->
    os:unsetenv(?VAR),
    ?assertEqual({error, {bad_key, unset}}, gakudan_key:resolve({env, ?VAR})),
    os:putenv(?VAR, binary_to_list(key())),
    try
        ?assertEqual({ok, key()}, gakudan_key:resolve({env, list_to_binary(?VAR)}))
    after
        os:unsetenv(?VAR)
    end.

refusals_test() ->
    ?assertEqual({error, {bad_key, literal}}, gakudan_key:resolve(key())),
    ?assertEqual({error, {bad_key, too_short}}, gakudan_key:resolve({?MODULE, short})),
    ?assertEqual({error, {bad_key, {unavailable, error}}}, gakudan_key:resolve({?MODULE, crash})),
    ?assertEqual({error, {bad_key, bad_ref}}, gakudan_key:resolve({env, "A=B"})),
    ?assertEqual({error, {bad_key, bad_ref}}, gakudan_key:resolve({env, [foo]})),
    ?assertEqual(
        {error, {bad_key, bad_ref}},
        gakudan_key:resolve({env, gakudan_test_typing:improper($A, $B)})
    ),
    ?assertEqual({error, {bad_key, bad_ref}}, gakudan_key:resolve({env, <<16#ff>>})),
    ?assertEqual({error, {bad_key, bad_ref}}, gakudan_key:resolve(undefined)).

utf8_env_name_test() ->
    Var = ~"GAKUDAN_KEY_TESTS_NYCKEL_Ö",
    Name = [C || <<C/utf8>> <= Var],
    os:putenv(Name, binary_to_list(key())),
    try
        ?assertEqual({ok, key()}, gakudan_key:resolve({env, Var}))
    after
        os:unsetenv(Name)
    end.

mac_separates_domains_and_parts_test() ->
    Mac = gakudan_key:mac(key(), ~"a/v1", [~"run", ~"blob"]),
    ?assertEqual(64, byte_size(Mac)),
    ?assertNotEqual(Mac, gakudan_key:mac(key(), ~"b/v1", [~"run", ~"blob"])),
    ?assertNotEqual(Mac, gakudan_key:mac(key(), ~"a/v1", [~"runb", ~"lob"])),
    ?assertNotEqual(Mac, gakudan_key:mac(binary:copy(~"x", 32), ~"a/v1", [~"run", ~"blob"])).

equal_test() ->
    ?assert(gakudan_key:equal(~"abc", ~"abc")),
    ?assertNot(gakudan_key:equal(~"abc", ~"abd")),
    ?assertNot(gakudan_key:equal(~"abc", ~"abcd")).

key_id_test() ->
    Id = gakudan_key:key_id(key()),
    ?assertEqual(16, byte_size(Id)),
    ?assertEqual(Id, gakudan_key:key_id(key())),
    ?assertNotEqual(Id, gakudan_key:key_id(binary:copy(~"j", 32))),
    <<Expected:8/binary, _/binary>> = crypto:mac(hmac, sha256, key(), ~"gakudan/key-id"),
    ?assertEqual(binary:encode_hex(Expected, lowercase), Id).
