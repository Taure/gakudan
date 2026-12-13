# 24. OpenAI-compatible backend

Date: 2026-12-13

## Status

Accepted. Adds `gakudan_llm_openai`. Builds on [ADR 0011](0011-cloud-provider-backends.md)
(backend count grows deliberately when the marginal cost is small) and
[ADR 0016](0016-llm-request-options.md) (request options).

## Context

The Chat Completions format (`POST /chat/completions`) is the common wire
format of the LLM market. OpenAI speaks it, and so do most other providers and
self-hosted servers: Mistral, vLLM, Ollama, OpenRouter, and EU hosts such as
Berget. LLM gateways expose it too; sekisho serves it under `/openai/v1`.
gakudan had only Anthropic-shaped backends (Anthropic, Vertex) and Gemini, so
none of these could run a gakudan agent.

A gateway often needs per-run metadata on every request, for example a run or
trace id that ties each call to its run in the gateway's ledger. No backend
could send a header beyond its own fixed set.

## Decision

- **One backend for the format, not one per provider.**
  `gakudan_llm_openai` takes `base_url` (default
  `https://api.openai.com/v1`) and appends `/chat/completions`. The key goes
  in `authorization: Bearer`, from `api_key` or `OPENAI_API_KEY`.
- **Translation in the backend, not in core.** The turn loop keeps its
  Anthropic-shaped messages. The backend maps `tool_use` blocks to assistant
  `tool_calls` (arguments as a JSON string), each `tool_result` to a `tool`
  role message placed before any text in the same message, and the reverse on
  the response. The stop reason is `tool_use` exactly when the response
  carries tool calls: servers disagree on `finish_reason` (some report `stop`
  alongside calls, some `tool_calls` with none), and a `tool_use` with no calls
  would make the turn loop call the model again for nothing. Other
  `finish_reason` values map through a whitelist, as in the other backends, so
  an untrusted gateway cannot grow the atom table. A `refusal` becomes a text
  block with stop reason `refusal`.
- **`extra_headers` option.** `[{Name, Value}]` sent on every request. The
  caller chooses the run id (`start_run/1` accepts `run_id`) and puts the same
  value in a header, so every call of the run carries it without a core
  change. A name must be an RFC 9110 token and a value visible ASCII, and
  `authorization`, `content-type`, `host` and the framing and hop-by-hop
  headers are refused, so a header built from untrusted input cannot add a
  second credential or smuggle a request. A bad entry returns
  `{error, {invalid_header, _}}` before anything is sent.
- **Structured output** uses `response_format: {type: json_schema}`; the reply
  comes back as a JSON text block, which `gakudan_structured` already decodes.
- **The output cap field** is `max_tokens` by default, the field compatible
  servers accept; `max_tokens_param => max_completion_tokens` switches to the
  field OpenAI's reasoning models require.
- **Non-streaming for now.** Only `complete/2`. gakudan replays the result as
  stream events.
- **The upstream is untrusted.** Redirects are not followed
  (`autoredirect` is off): a followed redirect lets a hostile gateway point
  the node at internal addresses, and a novel scheme crashes httpc with the
  request, key included, in the crash report. Error terms carry at most 1024
  bytes of a response body, because they are logged, checkpointed and shown to
  the model on the next turn. A body that is not the expected shape is
  `{error, {invalid_response, Excerpt}}`.
- **Usage** reports `input_tokens` without cached prompt tokens, which go in
  `cache_read_input_tokens`. OpenAI's `prompt_tokens` includes them, and the
  turn loop adds both fields, so passing `prompt_tokens` through would count
  cached tokens twice against budgets.
- Malformed tool-call `arguments` pass through as `#{~"arguments" => Raw}` so
  the tool reports the problem, instead of failing the turn.

## Consequences

**Positive.**

- Any Chat Completions provider or gateway can run a gakudan agent, including
  EU-hosted models.
- Per-run metadata reaches a gateway with no change to the run machinery.
- Errors use the existing vocabulary (`no_api_key`, `{http_error, Code, Body}`),
  so `gakudan_llm_retry`, `gakudan_llm_fallback` and credential teardown work
  unchanged.

**Negative.**

- The existing backends still follow redirects and copy whole bodies into
  errors; that is fixed separately (issue #84).
- No response size limit: httpc reads the whole body. A cap needs async
  streaming with a byte counter, which fits a future `stream_call/3`.
- No token streaming, and `gakudan:cancel/1` cannot abort a request in flight;
  it takes effect when the request returns. A `stream_call/3` can follow.
- Checkpoints store a run's LLM options and redact only `api_key`,
  `access_token` and `token_fun`. `extra_headers` are stored as given, so they
  must not carry secrets. This is documented on the option.
- Providers differ in which optional fields they accept (`json_schema`
  strictness, `tool_choice: required`). The backend sends the standard shape
  and does not paper over provider gaps.
