# 1. Telemetry event surface

Date: 2026-05-22

## Status

Accepted (v0.1).

## Context

`gakudan` needs production-grade observability without dragging in opinionated
metric, log, or trace infrastructure. The library will be embedded in apps
that already run their own stack (Prometheus, OpenTelemetry, StatsD, etc.).

The de facto BEAM standard for this is the `telemetry` library: a tiny,
zero-state, zero-dependency event bus. Cowboy, Phoenix, Ecto, and OTP itself
use it. Emitting `telemetry` events is the lowest-friction way to give every
gakudan user observability without forcing a choice.

Once the event names and metadata are emitted, downstream consumers
(dashboards, audit pipelines, evals) pin against them. Renaming events or
reshaping metadata after release is painful. The event surface is therefore
public API and must be locked before tagging v0.1.

## Decision

`gakudan` core depends on `telemetry` and emits the following events.

### Conventions

- Spans (operations with a start and a stop) follow `telemetry:span/3`:
  `[..., start]`, `[..., stop]`, and `[..., exception]` are emitted by the
  library. `duration` is in native time units (convert with
  `erlang.convert_time_unit/3`).
- Non-span events use `telemetry:execute/3` and carry their own measurements.
- All metadata maps include `run_id :: binary()` so consumers can correlate.

### Events

#### `[gakudan, run, start]`

Emitted once per run, after the run statem registers itself.

- Measurements: `#{system_time := integer()}` (native units)
- Metadata: `#{run_id, agents := [atom()], router := module(), llm_backend := module(), max_turns := pos_integer()}`

#### `[gakudan, run, stop]`

Emitted once per run, in the statem's `terminate/3`.

- Measurements: `#{duration := non_neg_integer(), turns := non_neg_integer()}`
- Metadata: `#{run_id, reason := term()}`

#### `[gakudan, turn, start]`

Emitted when a turn worker is dispatched.

- Measurements: `#{system_time := integer()}`
- Metadata: `#{run_id, agent_id := atom(), turn := pos_integer()}`

#### `[gakudan, turn, stop]`

Emitted when the turn worker reports back (complete or failed).

- Measurements: `#{duration := non_neg_integer()}`
- Metadata: `#{run_id, agent_id := atom(), turn := pos_integer(), outcome := ok | failed, reason => term()}`

#### `[gakudan, llm, request, start | stop | exception]`

A `telemetry:span/3` around `LMod:complete/2`. Emitted from the turn worker.

- Span metadata: `#{run_id, agent_id := atom(), backend := module(), model := binary()}`
- Stop measurements (added to `duration`): `#{tokens_in := non_neg_integer(), tokens_out := non_neg_integer()}`
- Stop metadata (added): `#{outcome := ok | error, reason => term()}`

Backends are expected to return `#{usage => #{input_tokens, output_tokens}}`
in the response so the wrapper can fill in token counts. Backends that do
not surface usage report zeros.

#### `[gakudan, tool, run, start | stop | exception]`

A `telemetry:span/3` around `ToolMod:run/1`. Emitted from the turn worker.

- Span metadata: `#{run_id, agent_id := atom(), tool := binary()}`
- Stop metadata (added): `#{outcome := ok | error, reason => term()}`

#### `[gakudan, router, decide, start | stop | exception]`

A `telemetry:span/3` around `RouterMod:next/2`. Emitted from the run statem.

- Span metadata: `#{run_id, router := module()}`
- Stop metadata (added): `#{decision := {next, atom()} | done}`

#### `[gakudan, audit, appended]`

Emitted by `gakudan_audit_kura` after each audit row commits (added in
[ADR 0025](0025-keyed-audit-chain.md)). It is what a host feeds an external
anchor of each run's chain with; the audit key never appears in it.

- Measurements: `#{seq := pos_integer()}`
- Metadata: `#{run_id, row_hash := binary()}`

#### `[gakudan, audit, chain_broken]`

Emitted by `gakudan_audit_kura` when it refuses an append because the run's
head row fails its MAC ([ADR 0025](0025-keyed-audit-chain.md)). The write
returns `{error, chain_head_tampered}` to the sink's `on_error` policy.

- Measurements: `#{}`
- Metadata: `#{run_id, reason := chain_head_tampered}`

#### `[gakudan, resume, attempted | succeeded | failed]`

`telemetry:execute/3`, from the boot resumer (ADR 0004) and, for
`succeeded` and `failed`, from the lease server when it resumes a claimed
run (ADR 0023).

- Measurements: `#{system_time := integer()}` (native units)
- Metadata: `#{run_id}`; `succeeded` adds `turn := non_neg_integer()` and
  `last_step := non_neg_integer()` from the resumed snapshot, so a run that
  resumes behind where it was is visible (ADR 0027); `failed` adds
  `reason := term()`.

#### `[gakudan, claim, refused]`

`telemetry:execute/3`, from `gakudan_checkpointer_kura:claim_runs/3`, each
time a candidate row is refused: its blob is over `max_bytes`, fails its MAC,
or fails a rollback check (ADR 0027). The row is leased to `!refused` for the
claim's TTL, so the event repeats every TTL while the row stays bad.

- Measurements: `#{count := 1}`
- Metadata: `#{run_id, reason := term(), owner_id := binary()}` (`owner_id`
  is the claiming node)

### Stability

The event names, the keys present in measurements, and the keys present in
metadata are stable from v0.1 onward and follow semver: breaking changes
require a major-version bump. Adding new measurement keys, metadata keys,
or new events is a minor bump.

## Consequences

**Positive.**

- Users get production-grade observability via their existing stack without
  any gakudan-specific glue.
- A companion `gakudan_metrics` library can subscribe to these events,
  expose Prometheus metrics, and ship a Grafana dashboard, without changing
  core.
- The eval harness can replay transcripts against the stub and assert on
  the same events (token counts, turn outcomes, tool calls) that production
  observes.
- Cost telemetry is solved on day one: `tokens_in / tokens_out` per
  `llm.request` are first-class.

**Negative.**

- One mandatory dependency: `telemetry`. It is small, dep-free, and
  ubiquitous in the BEAM ecosystem, so the cost is low.
- Event names become part of the public API. Future refactors must preserve
  them or follow semver.
