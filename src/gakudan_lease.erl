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
    claim_batch => 50,
    stop_wait_ms => 5000          % wait for a stale local copy to stop;
                                  % default: 5000, or ttl_ms / 2 if shorter
}}
```

Each interval, the TTL, the batch and `stop_wait_ms` must be positive
integers no larger than 2^32 - 1, and `renew_interval_ms` and
`stop_wait_ms` must be below `ttl_ms`; otherwise the `gakudan` application
refuses to start with `{bad_lease_config, ...}`. The values are read once,
when the application starts, so a later change to the env takes effect only
on the next application start.

`owner_id` identifies this node across the shared store. Configure a stable
value per node for production; the default combines `node()` with a per-boot
token, which is fine when nodes have distinct names. It is read on first use
and kept for the life of the VM, so changing it needs a VM restart.
""".

-export([
    enabled/0,
    config/0,
    freeze/0,
    owner_id/0,
    ttl_ms/0,
    renew_interval_ms/0,
    claim_interval_ms/0,
    claim_batch/0,
    stop_wait_ms/0
]).

-define(DEFAULT_TTL_MS, 30000).
-define(DEFAULT_RENEW_MS, 10000).
-define(DEFAULT_CLAIM_MS, 15000).
-define(DEFAULT_BATCH, 50).
-define(DEFAULT_STOP_WAIT_MS, 5000).

-spec enabled() -> boolean().
enabled() -> setting(enabled).

-spec config() -> term().
config() -> application:get_env(gakudan, lease, #{}).

-doc """
Validate the lease settings and keep them for every later read until the
next call. `gakudan_app` calls it once per start, so a value set at runtime
reaches neither the lease server nor the runs, even when the server restarts.
""".
-spec freeze() -> ok | {error, term()}.
freeze() ->
    try
        persistent_term:put({?MODULE, settings}, settings(config()))
    catch
        error:{bad_lease_config, _} = Reason -> {error, Reason};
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

-spec stop_wait_ms() -> pos_integer().
stop_wait_ms() -> setting(stop_wait_ms).

setting(Key) ->
    Settings =
        case persistent_term:get({?MODULE, settings}, undefined) of
            #{} = Frozen -> Frozen;
            undefined -> settings(config())
        end,
    maps:get(Key, Settings).

settings(#{enabled := true} = Config) ->
    Settings = stop_wait(Config, #{Key => read(Config, Key) || Key := _ <- defaults()}),
    case Settings of
        #{renew_interval_ms := Renew, ttl_ms := Ttl} when Renew >= Ttl ->
            error({bad_lease_config, renew_interval_not_below_ttl});
        #{stop_wait_ms := Wait, ttl_ms := Ttl} when Wait >= Ttl ->
            error({bad_lease_config, stop_wait_not_below_ttl});
        _ ->
            Settings#{enabled => true}
    end;
settings(Config) when is_map(Config) ->
    (defaults())#{enabled => false};
settings(Config) ->
    error({bad_lease_config, lease, Config}).

%% Unless configured, the stop wait fits inside a short TTL.
stop_wait(#{stop_wait_ms := _}, Settings) ->
    Settings;
stop_wait(_Config, #{ttl_ms := Ttl, stop_wait_ms := Wait} = Settings) ->
    Settings#{stop_wait_ms := min(Wait, Ttl div 2)}.

%% The cap is the longest timeout `erlang:send_after/3` accepts.
read(Config, Key) ->
    case maps:get(Key, Config, maps:get(Key, defaults())) of
        N when is_integer(N), N > 0, N =< 16#FFFFFFFF -> N;
        Bad -> error({bad_lease_config, Key, Bad})
    end.

defaults() ->
    #{
        ttl_ms => ?DEFAULT_TTL_MS,
        renew_interval_ms => ?DEFAULT_RENEW_MS,
        claim_interval_ms => ?DEFAULT_CLAIM_MS,
        claim_batch => ?DEFAULT_BATCH,
        stop_wait_ms => ?DEFAULT_STOP_WAIT_MS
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
    case config() of
        #{owner_id := Bin} when is_binary(Bin) -> Bin;
        _ -> default_owner_id()
    end.

default_owner_id() ->
    Node = atom_to_binary(node(), utf8),
    Token = integer_to_binary(erlang:unique_integer([positive])),
    <<Node/binary, "-", Token/binary>>.
