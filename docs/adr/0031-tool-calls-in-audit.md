# 31. Tool calls in the audit trail

Date: 2026-12-18

## Status

Accepted. Extends [ADR 0012](0012-audit-logging.md).

## Context

ADR 0012 set out to answer, with a durable record, who started a run, what
the agents and tools did, which policy decisions fired and when a human
intervened. The seam it shipped records run lifecycle and guardrail
decisions only. Tool calls reach telemetry, which is best-effort, and the
checkpoint cache, which holds only successful results of idempotent tools.
So the one place an agent acts on the world, a tool call, has no record of
record. An operator cannot show after the fact that a tool ran, failed, or
was replayed instead of run again.

## Decision

Three event types join the seam, recorded from the process that runs the
tool (the turn, or its worker when tools run in parallel):

| Event | When | Detail |
| --- | --- | --- |
| `tool_started` | before the tool runs | `#{tool, tool_use_id, iteration}` |
| `tool_finished` | after it returns | the same plus `outcome => ok \| error`, `duration_ms` |
| `tool_replayed` | a cached result is returned instead of running the tool | `#{tool, tool_use_id, iteration}` |

`run_id`, `agent_id`, `turn` and `actor` come from the turn, as for guardrail
events. `tool_use_id` and `iteration` link an event to the transcript and the
checkpoint without copying any content.

**Failure policy.** `tool_started` follows the sink's `on_error`. Under
`fail_closed` a failed write raises before the tool runs, so no tool runs
unrecorded, and the turn fails as for a guardrail event. When tools run in
parallel, each worker whose write fails stops before its tool; the turn
gathers every worker and then fails, so one tool call or several behave
the same. A worker that crashes for any other reason is logged, and the
model gets a fixed "tool worker crashed" result, never the crash reason.

`tool_replayed` also follows `on_error`: the replay is the action it gates,
so under `fail_closed` a failed write fails the resumed turn even though no
tool runs.
`tool_finished` is always best-effort, like `run_stopped`: the side effect
has already happened, and raising would only discard its record and, for a
non-idempotent tool, risk running it again on resume. `gakudan_audit` gains
`record_best_effort/2` for this, and the run statem uses it for
`run_stopped`. It also catches a sink that raises instead of returning
`{error, _}` (a timed-out `gen_server:call` to a producer, say), logs it and
returns `ok`; otherwise such a sink would crash the turn after the side
effect and bring back the double run.

**No content.** Tool input, output and error reasons stay out of the event,
as ADR 0012 requires. A hash of the input was considered and rejected: tool
inputs are often short, guessable values (an account id), so an unkeyed hash
would leak them.

## Consequences

- A sink now sees one or two synchronous writes per tool call. The default
  kura sink is one insert each.
- A `tool_started` without a `tool_finished` means the call did not
  complete normally *or* its `tool_finished` record was dropped by the sink
  (best-effort writes are logged when they fail). It is not by itself proof
  that the tool had no effect.
- With `gakudan_audit_kura`, every write for a run serialises on a lock of
  the run's first row, so the `tool_started` writes of parallel tools run
  one after another and parallel tools no longer start at the same instant.
- The number of tool calls in one model response is not capped here; each
  now costs two audit writes. A cap is a separate change.
- A tool the model names but the agent does not have is not recorded; it
  never runs, and the transcript holds the error block.
