-module(m20261209014327_alter_gakudan_runs).
-moduledoc false.
-behaviour(kura_migration).
-include_lib("kura/include/kura.hrl").
-export([up/0, down/0]).

-spec up() -> [kura_migration:operation()].
up() ->
    [
        {alter_table, ~"gakudan_runs", [
            {add_column, #kura_column{name = key_id, type = string}}
        ]}
    ].

-spec down() -> [kura_migration:operation()].
down() ->
    [
        {alter_table, ~"gakudan_runs", [
            {drop_column, key_id}
        ]}
    ].
