# 28. Claude 5 models in the Anthropic backend

Date: 2026-12-09

## Status

Accepted.

## Context

`gakudan_llm_anthropic` builds one request body for every Claude model, and
`gakudan_llm_vertex` reuses it. The Claude 5 models break that body in four
places:

- **Thinking is on.** Responses carry `thinking` blocks (with an empty
  `thinking` field unless summaries are requested, and a `signature`) and
  sometimes `redacted_thinking` blocks. A tool-use turn must send them back
  unchanged in the assistant message; a dropped or edited block makes the
  replay fail. The streaming parser crashed on the first
  `content_block_start` of type `thinking`, and `thinking_delta` /
  `signature_delta` were ignored. Thinking also counts against
  `max_tokens`, so the 4096 default can end a turn before any text.
- **Forced tool use is rejected on some of them.** Claude Opus 5.5,
  Sonnet 5.5, Fable 5.1 / 5.2 and Mythos 5.1 / 5.2 return 400 for
  `tool_choice` `any` and `tool`. Haiku 5.5, Opus 5, Sonnet 5 and Fable 5
  still accept it. Our `response_format` path forced a synthetic
  `structured_output` tool, so every structured-output agent failed on the
  models that reject it.
- **Sampling parameters are rejected.** `temperature` returns 400 on every
  Claude 5 model (Sonnet 5.5 and Haiku 5.5 accept only the default value)
  and on Opus 4.7 and 4.8.
- **JSON outputs exist.** `output_config.format` with
  `{type: json_schema, schema}` constrains the final text to the schema, so
  the forced tool is no longer the only way to get structured output.

Older models must keep working unchanged: they do not all support
`output_config.format`, and many deployments pin them.

## Decision

**The body depends on the model family.** `gakudan_llm_anthropic:family/2`
returns `claude5` when the id names a Claude model of major version 5 or
later (`claude-sonnet-5-5`, `claude-opus-5`, `us.anthropic.claude-opus-5-5`,
`claude-sonnet-5-5@...`) and `legacy` otherwise, including the old
`claude-3-5-sonnet-...` form and ids that are not Claude ids at all. The
first purely numeric segment after `claude-` is the major version. A
backend option `family => claude5 | legacy` overrides the guess for a
gateway alias or a house model name. `legacy` keeps today's body byte for
byte.

For `claude5`:

- `response_format` becomes `output_config => #{format => #{type =>
  json_schema, schema => Schema}}`. No synthetic tool, no `tool_choice`.
  The object comes back as a JSON `text` block, which
  `gakudan_structured:extract/1` already reads (the Gemini shape).
- `max_tokens` defaults to 16000 instead of 4096, and the HTTP timeout to
  10 minutes instead of 60 seconds (below).
- `thinking` is not sent: omitting it runs adaptive thinking on every
  Claude 5 model, and `{type: disabled}` returns 400 on some of them.

**Forced tool use and sampling are checked per model, not per family**,
because the family boundary does not match either capability.
`forced_tool_choice/2` and `sampling/2` read the line (`opus`, `sonnet`,
`haiku`, `fable`, `mythos`) and the version from the id, in the new
`claude-<line>-<major>-<minor>` form and the old
`claude-<major>-<minor>-<line>` form, with any platform prefix or snapshot
suffix. An id that names no Claude version (a gateway alias) follows the
`family` option: `claude5` assumes the strict side of both.

- **Forced `tool_choice` is refused** on Opus 5.5 and Sonnet 5.5 (and later
  5.x releases of those lines) and on Fable and Mythos 5.1 and later in the
  5 series, with `{error, {unsupported, {tool_choice, Choice}}}` from
  `complete/2` and `stream_call/3`, before any request. Other models,
  including later major versions nobody has measured yet, get the request as
  written and the API decides; the list grows with the models. We considered sending `auto` plus a
  system instruction naming the tool. We chose refusal: an agent that sets
  `any` or `{tool, Name}` relies on the call being made, and `auto` does
  not guarantee it, so the rewrite would turn a hard guarantee into a
  silent hope. Refusing fails the same way the API would (400), without
  spending a request, with an error that names the cause. `auto` and
  `none` pass through.
- **`temperature` is dropped with a warning** on every model of major
  version 5 and later and on Opus 4.7 and 4.8 (`?LOG_WARNING` with
  `event => gakudan_llm_temperature_dropped`, logged once per calling
  process, which is once per turn worker, not once per request). Unlike forced tool use,
  temperature is a tuning hint, not a contract the agent's logic depends
  on, and the same agent often runs on other providers through
  `gakudan_llm_fallback` where the value still means something. Refusing
  would break those chains for no safety gain.

**Thinking defaults are a third, separate question.** The Claude 5 models
think when `thinking` is omitted; Opus 4.7 and 4.8 do not. gakudan sends no
`thinking` on any model, so the `claude5` defaults (`max_tokens` 16000,
JSON outputs, the longer timeout) follow the models that think by default,
and Opus 4.7 / 4.8 keep the legacy body apart from the dropped
`temperature`.

**A `claude5` request may run for minutes.** A non-streaming request with
thinking on and 16000 output tokens can take several minutes, so the
`claude5` default HTTP timeout is 600000 ms, matching the 10 minute default
of Anthropic's SDKs. The streaming path uses the same value, both as the
request timeout and as the idle timeout between chunks. `legacy` keeps
60000 ms, and `timeout` in `Opts` overrides both. `gakudan_llm_vertex`
uses the same rule.

**`refusal` and `max_tokens` fail the turn.** A safety classifier can end a
Claude 5 response with `stop_reason: refusal` (HTTP 200, with a
`stop_details` category), and a thinking turn can spend its whole
`max_tokens` before writing any text. Both used to reach the blackboard as
an empty or truncated agent message. `gakudan_turn` now fails the turn with
`{llm_error, {refusal, StopDetails}}` or `{llm_error, {max_tokens, Usage}}`,
whichever backend produced it, and posts nothing as the agent.
`gakudan_llm_anthropic` keeps the refusal's `category` and `explanation`
as `stop_details` (bounded binaries).

For every family, `thinking` and `redacted_thinking` blocks are first-class
content blocks (`t:gakudan_llm:content_block/0`). The non-streaming parser
and the streaming accumulator (`thinking_delta`, `signature_delta`) produce
`#{type => thinking, thinking, signature}` and
`#{type => redacted_thinking, data}`, which encode back to the exact wire
form. Any other unknown block type in a stream is kept as received instead
of crashing, and logged once per type and calling process (at most 16
types) as `gakudan_llm_unknown_block`. `gakudan_turn` already sends the assistant turn back verbatim.
The synthetic streams (`gakudan_llm:stream/4` fallback and the stub) and
`gakudan_llm_gemini` skip the thinking blocks, so a fallback chain that
moves from Claude to Gemini mid-turn does not crash. Thinking is not
streamed to subscribers; there is no `stream_event()` for it.

With `response_format` and no forced tool, the model may call real tools
before answering. `gakudan_turn` now runs those tool calls and loops, and
only treats the response as the structured answer when it has no tool call
other than `structured_output`. On older models nothing changes, because
the forced tool means no other tool is called.

`gakudan_llm_vertex` gets all of this through the shared builder; it now
calls `request_body/2`, so it refuses and warns the same way.

## Consequences

- Structured output, tool use and streaming work on Claude 5 models, on
  the Anthropic API and on Vertex.
- An agent with `tool_choice => any` or `{tool, Name}` cannot run on a
  Claude 5 model until it drops the forced choice. That is deliberate and
  the error says why.
- `output_config.format` accepts a subset of JSON Schema: every object must
  set `additionalProperties => false`, and numeric and string-length
  constraints are not supported. We do not rewrite the schema; a schema
  that the API rejects fails with the API's 400. The README says so.
- Opus 4.7 and 4.8 stay `legacy` (forced structured-output tool, 4096
  `max_tokens`) but get `temperature` dropped like the Claude 5 models.
- 16000 `max_tokens` on every Claude 5 call, times up to the tool-loop limit
  of iterations in one turn, raises the worst-case spend between two budget
  checks (ADR 0013): the budget is checked per turn, so one turn can now
  cost several times what it could with the 4096 default. Set `max_tokens`
  per agent where that matters.
- A model that refuses or runs out of tokens fails its turn instead of
  posting partial text; routers see a failed turn, not an empty answer.
- The family guess is a string rule. A future naming scheme without a
  version number after `claude-` falls back to `legacy` until the rule or
  the option is updated.
