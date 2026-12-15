-module(m20261208224333_update_schema).
-moduledoc false.
-behaviour(kura_migration).
-include_lib("kura/include/kura.hrl").
-export([up/0, down/0]).

-spec up() -> [kura_migration:operation()].
up() ->
    [
        {alter_table, ~"gakudan_runs", [
            {add_column, #kura_column{name = mac, type = string}}
        ]},
        {alter_table, ~"gakudan_steps", [
            {add_column, #kura_column{name = mac, type = string}}
        ]},
        {alter_table, ~"gakudan_tool_results", [
            {add_column, #kura_column{name = mac, type = string}}
        ]}
    ].

-spec down() -> [kura_migration:operation()].
down() ->
    [
        {alter_table, ~"gakudan_tool_results", [
            {drop_column, mac}
        ]},
        {alter_table, ~"gakudan_steps", [
            {drop_column, mac}
        ]},
        {alter_table, ~"gakudan_runs", [
            {drop_column, mac}
        ]}
    ].
