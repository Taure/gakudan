-module(gakudan_lease).
-moduledoc """
Run-leasing configuration for horizontal scale-out (ADR 0023).

Reads the `lease` map from the `gakudan` application env. Leasing is off by
default; a single-node deployment needs no configuration and behaves exactly
as before.

```erlang
{lease, #{
    enabled => true,
    owner_id => ~"node-a",        % default: node() + a per-boot token
    ttl_ms => 30000,
    renew_interval_ms => 10000,
    claim_interval_ms => 15000,
    claim_batch => 50
}}
```

Each interval, the TTL and the batch must be positive integers, and
`renew_interval_ms` must be below `ttl_ms`; otherwise the lease server does
not start. The lease server reads these values once, when it starts, so a
later change to the env takes effect only when it restarts.

`owner_id` identifies this node across the shared store. Configure a stable
value per node for production; the default combines `node()` with a per-boot
token, which is fine when nodes have distinct names.
""".

-export([
    enabled/0,
    config/0,
    freeze/0,
    owner_id/0,
    ttl_ms/0,
    renew_interval_ms/0,
    claim_interval_ms/0,
    claim_batch/0
]).

-define(DEFAULT_TTL_MS, 30000).
-define(DEFAULT_RENEW_MS, 10000).
-define(DEFAULT_CLAIM_MS, 15000).
-define(DEFAULT_BATCH, 50).

-spec enabled() -> boolean().
enabled() -> maps:get(enabled, config(), false) =:= true.

-spec config() -> map().
config() -> application:get_env(gakudan, lease, #{}).

-doc """
Validate the timing settings and keep them for every later read, so a bad
value set at runtime cannot reach a running lease server or run.
""".
-spec freeze() -> ok | {error, term()}.
freeze() ->
    try
        Settings = #{Key => read(Key) || Key := _ <- defaults()},
        case Settings of
            #{renew_interval_ms := Renew, ttl_ms := Ttl} when Renew < Ttl ->
                persistent_term:put({?MODULE, settings}, Settings);
            _ ->
                {error, {bad_lease_config, renew_interval_not_below_ttl}}
        end
    catch
        error:{bad_lease_config, _, _} = Reason -> {error, Reason}
    end.

-spec ttl_ms() -> pos_integer().
ttl_ms() -> setting(ttl_ms).

-spec renew_interval_ms() -> pos_integer().
renew_interval_ms() -> setting(renew_interval_ms).

-spec claim_interval_ms() -> pos_integer().
claim_interval_ms() -> setting(claim_interval_ms).

-spec claim_batch() -> pos_integer().
claim_batch() -> setting(claim_batch).

setting(Key) ->
    case persistent_term:get({?MODULE, settings}, undefined) of
        #{Key := N} -> N;
        undefined -> read(Key)
    end.

read(Key) ->
    case maps:get(Key, config(), maps:get(Key, defaults())) of
        N when is_integer(N), N > 0 -> N;
        Bad -> error({bad_lease_config, Key, Bad})
    end.

defaults() ->
    #{
        ttl_ms => ?DEFAULT_TTL_MS,
        renew_interval_ms => ?DEFAULT_RENEW_MS,
        claim_interval_ms => ?DEFAULT_CLAIM_MS,
        claim_batch => ?DEFAULT_BATCH
    }.

-spec owner_id() -> gakudan_checkpointer:owner_id().
owner_id() ->
    case persistent_term:get({?MODULE, owner_id}, undefined) of
        undefined ->
            Id = configured_or_default(),
            persistent_term:put({?MODULE, owner_id}, Id),
            Id;
        Id ->
            Id
    end.

configured_or_default() ->
    case maps:get(owner_id, config(), undefined) of
        Bin when is_binary(Bin) -> Bin;
        _ -> default_owner_id()
    end.

default_owner_id() ->
    Node = atom_to_binary(node(), utf8),
    Token = integer_to_binary(erlang:unique_integer([positive])),
    <<Node/binary, "-", Token/binary>>.
