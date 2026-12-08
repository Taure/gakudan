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
- **Forced tool use is rejected.** Claude Sonnet 5.5, Opus 5.5, Haiku 5.5
  and Fable 5.1+ return 400 for `tool_choice` `any` and `tool`. Our
  `response_format` path forced a synthetic `structured_output` tool, so
  every structured-output agent failed on these models.
- **Sampling parameters are rejected.** Non-default `temperature` returns
  400 on the Claude 5 models (and on Opus 4.7 and 4.8).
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
- **Forced `tool_choice` is refused** with
  `{error, {unsupported, {tool_choice, Choice}}}` from `complete/2` and
  `stream_call/3`, before any request. We considered sending `auto` plus a
  system instruction naming the tool. We chose refusal: an agent that sets
  `any` or `{tool, Name}` relies on the call being made, and `auto` does
  not guarantee it, so the rewrite would turn a hard guarantee into a
  silent hope. Refusing fails the same way the API would (400), without
  spending a request, with an error that names the cause. `auto` and
  `none` pass through.
- **`temperature` is dropped with a warning** (`?LOG_WARNING` with
  `event => gakudan_llm_temperature_dropped`). Unlike forced tool use,
  temperature is a tuning hint, not a contract the agent's logic depends
  on, and the same agent often runs on other providers through
  `gakudan_llm_fallback` where the value still means something. Refusing
  would break those chains for no safety gain.
- `max_tokens` defaults to 16000 instead of 4096. A `max_tokens` in the
  request or in `Opts` still wins.
- `thinking` is not sent: omitting it runs adaptive thinking on every
  Claude 5 model, and `{type: disabled}` returns 400 on some of them.

For every family, `thinking` and `redacted_thinking` blocks are first-class
content blocks (`t:gakudan_llm:content_block/0`). The non-streaming parser
and the streaming accumulator (`thinking_delta`, `signature_delta`) produce
`#{type => thinking, thinking, signature}` and
`#{type => redacted_thinking, data}`, which encode back to the exact wire
form. Any other unknown block type in a stream is kept as received instead
of crashing. `gakudan_turn` already sends the assistant turn back verbatim.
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
- Opus 4.7 and 4.8 also reject `temperature` but are `legacy` here, because
  they still accept forced tool use. Set `family => claude5` for them if
  you pass temperature, or stop passing it.
- The family guess is a string rule. A future naming scheme without a
  version number after `claude-` falls back to `legacy` until the rule or
  the option is updated.
