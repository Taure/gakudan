# 32. Cap on tool calls per model response

Date: 2026-12-19

## Status

Accepted

## Context

ADR 0020 runs every `tool_use` block of one model response in parallel, with
no limit on how many. The model decides the count, so a prompt injection can
too. Each call in a multi-call response costs a process and, with an audit sink configured, two
synchronous audit writes (ADR 0031). With `gakudan_audit_kura` those writes
queue on one row lock and hold connections from the host's pool: measured on
Postgres 16 with a pool of 5, 500 calls in one response held the burst for
2.6 s and pushed the host's own `SELECT 1` to 1.3 s.

`max_tool_iterations/0` caps the model calls in a turn, not the tool calls
in one response.

## Decision

- **An optional agent callback, `max_tool_calls/0`**, returning a positive
  integer. Default 16, which no ordinary response reaches.
- The first `max_tool_calls` blocks run as before. The rest are not run and
  not audited; each gets an error `tool_result`, "not run: more than N tool
  calls in one response", so tool-call and tool-result pairing stays intact
  and the model can ask again with fewer.
- A warning is logged with the run, agent, limit and refused count.
- A bad value raises `{bad_max_tool_calls, Mod, Value}`, as
  `max_tool_iterations/0` does.

## Consequences

- A response with more than 16 tool calls, which ran in full before, now
  runs only 16. An agent that needs more sets the callback.
- The cap bounds one response. A turn can still make
  `max_tool_iterations * max_tool_calls` calls in total.
