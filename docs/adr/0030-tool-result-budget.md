# 30. Tool-result budget inside a turn

Date: 2026-12-17

## Status

Accepted

## Context

ADR 0019's context hook shapes the transcript once per turn, before the tool
loop. Inside the loop, `gakudan_turn` appends each assistant turn and its tool
results to the messages and resends all of them on the next call. A turn of N
tool calls therefore sends every earlier tool output again on every call, so
its input grows with roughly N squared.

A coding agent in agent_lab ran 156 calls in one run. Its new input was about
400,000 tokens, but the resent history, billed as cached input, was an estimated
five million tokens and about 70% of the run's cost. Prompt caching made each
resend cheaper but did not stop it, and the `tokens_in` measurement, which
counts only uncached input, hid it.

## Decision

- **An optional agent callback, `tool_result_budget/0`**, returning
  `#{max_tokens := pos_integer(), keep := pos_integer()}`. Without it a turn
  behaves exactly as before. `keep` is at least 1, and the newest tool-result
  message is never elided, so the model always sees what a tool just returned.
- **When the tool output still in full passes `max_tokens`**, estimated from
  its size, the content of every tool result except those in the last `keep`
  tool-result messages is replaced by a one-line stub naming its size. The tool
  call and the result block stay, so tool-call and tool-result pairing is
  intact.
- **The stub is neutral:** "[elided: N bytes of earlier tool output omitted]".
  It does not tell the model to call the tool again, because a tool with side
  effects (sending, creating, paying) would repeat them. A stub is recognised
  only by its exact shape, so tool output that starts like one is still
  elided.
- **Only tool-result content changes.** Assistant turns go back verbatim, as
  before, because models that think reject an edited thinking block.
- **Elision is in batches.** Only tool output still in full counts towards the
  budget, so after a batch the count drops to the newest `keep` results and
  grows again from there. Assistant turns, which are never elided, cannot keep
  the turn over budget and force a stub on every call. A stub is never
  rewritten, so the start of the conversation changes only at a batch and a
  provider's prompt cache covers it in between. Batching needs `max_tokens`
  above the size of the newest `keep` results; below that, elision stubs one
  message per call.
- **The stub replaces stored messages**, not only what is sent, so the next call
  starts from the same prefix and a resumed turn replays the same messages.
- **`[gakudan, llm, request, stop]` gains `tokens_cache_read` and
  `tokens_cache_write`.** `tokens_in` keeps its meaning, so existing consumers
  are unchanged: uncached input on the Anthropic, Vertex and OpenAI backends.
  The Gemini backend reports `promptTokenCount`, which includes cached input,
  and no cache read yet.

## Consequences

- The tool-output part of a long loop grows linearly in its number of calls,
  not quadratically. Assistant turns, including large `tool_use` inputs such as
  whole files written, are still resent on every call, and each stub adds a few
  tokens per call.
- The model loses the text of old tool output. A read-only tool can be called
  again to see it, at the cost of a call. The agent chooses `max_tokens` and
  `keep` to trade that against resending.
- The estimate is bytes over four, computed from sizes, not formatted text, so
  it stays cheap on every call. It is approximate, which is enough for a budget
  that only decides when to elide.
- On Anthropic, gakudan marks only the system prompt and tools for caching, so
  the history is not cached at all there, and elision saves full input price.
