-module(m20261208215705_alter_gakudan_audit).
-moduledoc false.
-behaviour(kura_migration).
-include_lib("kura/include/kura.hrl").
-export([up/0, down/0]).

-spec up() -> [kura_migration:operation()].
up() ->
    [
        {alter_table, ~"gakudan_audit", [
            {add_column, #kura_column{name = seq, type = integer}}
        ]},
        {create_index, ~"gakudan_audit", [run_id, seq], #{unique => true}}
    ].

-spec down() -> [kura_migration:operation()].
down() ->
    [
        {drop_index, ~"gakudan_audit_run_id_seq_index"},
        {alter_table, ~"gakudan_audit", [
            {drop_column, seq}
        ]}
    ].
