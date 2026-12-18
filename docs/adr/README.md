# Architecture Decision Records

The decision log for gakudan. Each ADR captures the *why* behind a behaviour,
backend, or contract - the context an agent or contributor needs before
changing it.

## When to write one

Write a new ADR for any new behaviour, backend, or change to an existing
contract (a behaviour callback, a public API shape, a persisted format). Small
fixes and refactors that preserve contracts do not need one.

Use the [Nygard format](https://github.com/joelparkerhenderson/architecture-decision-record):
**Context** (the forces), **Decision** (what we chose), **Consequences** (the
trade-offs). Number sequentially; never rewrite a merged ADR - supersede it
with a new one.

## Index

| ADR | Title |
| --- | --- |
| [0001](0001-telemetry-events.md) | Telemetry events |
| [0002](0002-eval-harness.md) | Eval harness |
| [0003](0003-checkpointer-behaviour.md) | Checkpointer behaviour |
| [0004](0004-resume-interrupt-idempotency.md) | Resume / interrupt idempotency |
| [0005](0005-streaming.md) | Streaming |
| [0006](0006-mcp-client.md) | MCP client |
| [0007](0007-parallel-agent-execution.md) | Parallel agent execution |
| [0008](0008-opentelemetry-spans.md) | OpenTelemetry spans |
| [0009](0009-tool-idempotency-supervised-resume.md) | Tool idempotency + supervised resume |
| [0010](0010-guardrails.md) | Guardrails |
| [0011](0011-cloud-provider-backends.md) | Cloud provider backends |
| [0012](0012-audit-logging.md) | Audit logging |
| [0013](0013-cost-budgets.md) | Cost budgets |
| [0014](0014-streaming-cancellation-backpressure.md) | Streaming cancellation + backpressure |
| [0015](0015-mcp-oauth.md) | MCP OAuth 2.1 |
| [0016](0016-llm-request-options.md) | LLM request options |
| [0017](0017-structured-output-validation.md) | Structured output and validation |
| [0018](0018-resilient-llm-backends.md) | Resilient LLM backends (fallback + retry) |
| [0019](0019-context-compaction.md) | Context compaction hook |
| [0020](0020-parallel-tool-calls.md) | Parallel tool calls within a turn |
| [0021](0021-fork-from-checkpoint.md) | Fork from checkpoint |
| [0022](0022-loop-and-auto-routers.md) | Loop and auto (LLM-select) routers |
| [0023](0023-run-leasing.md) | Run leasing for horizontal scale-out |
| [0024](0024-openai-compatible-backend.md) | OpenAI-compatible backend |
| [0025](0025-keyed-audit-chain.md) | Keyed audit chain |
| [0025](0025-mcp-protocol-2026-07-28.md) | MCP client: protocol revision 2026-07-28 (stateless core) |
| [0026](0026-mcp-protocol-2026-07-28.md) | MCP client: protocol revision 2026-07-28 (stateless core) |
| [0027](0027-authenticated-snapshots.md) | Authenticated run snapshots |
| [0028](0028-claude-5-models.md) | Claude 5 models in the Anthropic backend |
| [0029](0029-per-run-agent-options.md) | Per-run agent options, and total config redaction |
| [0030](0030-tool-result-budget.md) | Tool-result budget inside a turn |
| [0031](0031-tool-calls-in-audit.md) | Tool calls in the audit trail |
| [0032](0032-max-tool-calls.md) | Cap on tool calls per model response |
