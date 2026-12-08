# 27. Authenticated run snapshots

Date: 2026-12-08

## Status

Accepted. Amends [ADR 0003](0003-checkpointer-behaviour.md) for the default
`gakudan_checkpointer_kura` backend, and the resume paths of
[ADR 0004](0004-resume-interrupt-idempotency.md),
[ADR 0021](0021-fork-from-checkpoint.md) and
[ADR 0023](0023-run-leasing.md). Found in the security review of the keyed
audit chain (ADR 0025, a separate change).

## Context

`gakudan_checkpointer_kura` stored each snapshot, step record and tool result
as `term_to_binary` and read it back with `binary_to_term/1`, without
`[safe]` and without checking where the bytes came from. The resumer, the
lease server and `fork_from` then started a run with the snapshot's own
`config`.

That config is the run: its agents, its guardrails, its audit sink and the
key references inside it, including `{Mod, Fun}` references that are called.
So anyone who can write `gakudan_runs` can:

- create atoms on every node that loads the row, and with enough rows abort
  the VM, from the resumer at boot;
- resume a run with its guardrails removed and its audit sink pointed
  elsewhere, which also defeats the audit chain;
- name any exported zero-arity function as a key reference and have it
  called.

A forged step record or tool result is replayed instead of re-running the
call (ADR 0009), so the same writer can also put words in the model's mouth
or fake a tool's output.

## Decision

### Every blob carries a MAC under a key the database does not hold

`gakudan_checkpointer_kura` requires `key`, a reference resolved by the new
`gakudan_key` module: `{env, Name}` or `{Mod, Fun}`, at least 32 bytes, a
literal refused, resolved on each use. It is the same scheme as the audit
key. A separate key is recommended, though the domain tags below keep a MAC
made for one purpose from verifying for another if a host shares one.

Each of `gakudan_runs`, `gakudan_steps` and `gakudan_tool_results` gets a
nullable `mac` column (generated migration). On save:

```
mac = HMAC-SHA256(Key, len || "gakudan_snapshot/v1" || len || run_id || len || blob)
mac = HMAC-SHA256(Key, len || "gakudan_step/v1" || len || run_id || len || step_id || len || blob)
mac = HMAC-SHA256(Key, len || "gakudan_tool_result/v1" || len || run_id || len || tool_step_id || len || blob)
```

with 64-bit length prefixes. Binding the run id and record id means a valid
blob copied to another run or row does not verify. The step and tool-result
MACs bind the run id the caller asks for, not the row's `run_id` column.

On load the MAC is compared with `crypto:hash_equals/2` (after a length
check) **before** a byte is decoded. A blob that verifies is decoded with
`binary_to_term/2` `[safe]`, refusing a compressed one; a valid MAC limits
who could have written it, `[safe]` limits what happens if the key leaks.

Results:

- `{error, snapshot_tampered}` (`step_tampered`, `tool_result_tampered`) - a
  MAC mismatch, or a blob over `max_bytes`;
- `{error, snapshot_unauthenticated}` (and the step and tool-result forms) -
  no MAC;
- `{error, snapshot_undecodable}` - an intact blob that names an atom this
  node does not have, or is not a map.

### Size bound

`max_bytes` (default 64 MiB) is refused on save with
`{error, {snapshot_too_large, Size}}`, and on load the blob is selected as
`CASE WHEN length(data) <= max_bytes THEN data END`, so an inflated row is
never read into memory and counts as tampered.

### No key, no checkpointer

`init/1` returns `{error, {bad_config, missing_key}}` without a key. The same
reasoning as ADR 0025: an unauthenticated checkpointer is exactly the hole
this closes, and an opt-out would stay switched on.

### Resume refuses what does not verify, and never crashes

- The resumer logs `gakudan_resume_load_failed` with the reason, emits
  `[gakudan, resume, failed]`, and moves on. It does not mark the run failed:
  that would mean writing a snapshot built from content it does not trust,
  and the row is left as evidence. A snapshot without a usable `config`, or
  any raise while resuming one run, is logged and skipped too.
- `claim_runs/3` neither claims nor returns a run that does not verify, and
  logs `gakudan_claim_unverified`.
- `fork_from` fails with the load error.
- A step record or tool result that does not verify fails the call with
  `{error, {checkpoint, Reason}}`: it is neither replayed nor re-executed.
  `load_step/3` and `load_tool_result/3` may now return errors other than
  `not_found`.

### The snapshot's config is trusted once it verifies

The review asked whether the resumer should take the security-relevant parts
of the config (audit sink, key references, guardrails) from the host's
current configuration instead of the snapshot. It does not, for two reasons.

1. There is no host-level source for most of it. Guardrails, agents, tools
   and the audit spec are per-run arguments to `start_run/1`; the app env only
   holds fallbacks (`default_audit`, `default_checkpointer`). Overriding the
   parts that have a fallback would silently move a run that chose its own
   sink onto the default one.
2. With the MAC, the snapshot is as trustworthy as the `start_run/1` call that
   produced it: only a holder of the checkpoint key can write one that
   verifies. A `{Mod, Fun}` key reference in a verified snapshot was put there
   by the host.

What the MAC does not stop is replay of an older verified snapshot of the
same run (rolling its state back). The config does not change over a run's
life, so a rollback cannot swap guardrails, but it can rewind the transcript
and status. Closing it needs a counter outside the database, as the audit
chain's head anchor does, and is left out.

### Rows written before the key

They have no MAC and are refused. `gakudan_checkpointer_kura:seal_legacy/1`
is the one-off upgrade step: after deploying the key, and before resuming
runs, it MACs every row of the three tables that has none, as it stands, in
pages, and reports the counts and any row over `max_bytes` it skipped. It is
trust on first use: it vouches for whatever the rows hold when it runs. There
is no permanent opt-in to accept unauthenticated rows.

## Consequences

**Positive.**

- A writer of the checkpoint tables without the key cannot change a run's
  config, transcript, cached LLM responses or cached tool output, and cannot
  create atoms through them.
- The audit chain's guarantee (ADR 0025) no longer depends on the checkpoint
  tables being out of the adversary's reach, apart from the rollback above.

**Negative.**

- Breaking for every `gakudan_checkpointer_kura` user: a key is required,
  existing rows must be sealed, and runs in flight across the upgrade stay
  paused until they are.
- `[safe]` decoding fails for a snapshot naming an atom the node has not
  loaded yet. In a release every module is loaded at boot; in an interactive
  shell, a resume can fail as `snapshot_undecodable` until the agent, router
  and tool modules are loaded.
- Rolling a run back to an older snapshot of itself is not detected.
- One more secret to manage; losing it makes every checkpoint unreadable.
- `gakudan_key` duplicates the resolver the keyed audit chain introduced
  (ADR 0025, a separate change); whichever lands second switches
  `gakudan_audit_kura` to it.
