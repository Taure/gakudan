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
  `#{max_tokens := pos_integer(), keep := non_neg_integer()}`. Without it a turn
  behaves exactly as before.
- **When a turn's messages pass `max_tokens`**, estimated from byte size as in
  `gakudan_context_trim`, the content of every tool result except those in the
  last `keep` tool-result messages is replaced by a one-line stub naming its
  size. The tool call and the result block stay, so tool-call and tool-result
  pairing is intact and the model can call the tool again.
- **Only tool-result content changes.** Assistant turns go back verbatim, as
  before, because models that think reject an edited thinking block.
- **Elision is in batches.** It runs only when the budget is passed, and a stub
  is never rewritten, so the start of the conversation changes rarely and a
  provider's prompt cache still covers it between batches.
- **The stub replaces stored messages**, not only what is sent, so the next call
  starts from the same prefix and a resumed turn replays the same messages.
- **`[gakudan, llm, request, stop]` gains `tokens_cache_read` and
  `tokens_cache_write`.** `tokens_in` keeps its meaning (uncached input), so
  existing consumers are unchanged.

## Consequences

- A long tool loop costs roughly linear, not quadratic, in its number of calls.
- The model loses the text of old tool output. It must call the tool again to
  see it, which costs one call. The agent chooses `max_tokens` and `keep` to
  trade that against resending.
- The estimate is bytes over four, like ADR 0019's: approximate, which is
  enough for a budget that only decides when to elide.
