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

`max_bytes` (default 8 MiB) is refused on save with
`{error, {snapshot_too_large, Size}}`, and on load the blob is selected as
`CASE WHEN length(data) <= max_bytes THEN data END`, so an inflated row is
never read into memory and counts as tampered. 8 MiB is far above a real
snapshot (a run's transcript and config) and bounds what a resumer or a
claiming node reads per row; a host with very long transcripts raises it.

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
- `claim_runs/3` only considers rows that have a MAC, so legacy rows never
  enter a batch. It first selects candidate run ids with `length(data)`,
  oldest first, without reading any blob. Each candidate is then handled in
  its own short transaction: the row is locked `FOR UPDATE SKIP LOCKED` (the
  lease condition checked again), a blob over `max_bytes` is refused unread,
  and otherwise the blob is read and verified. A valid snapshot is leased to
  the caller. A refused one (a MAC mismatch, a blob that does not decode on
  this node, or a failed rollback check below) is leased for the normal TTL
  to the owner `!refused`, with `data`, `mac` and `status` untouched, and
  `[gakudan, claim, refused]` is emitted with the run id and the reason
  (ADR 0001). The row drops out of the following claims, so refused rows,
  being the oldest, no longer fill every `ORDER BY updated_at LIMIT n` batch
  and starve the other runs, and it is tried again once the lease lapses.
  There is no permanent quarantine: a transient edit that is undone, a node
  that was deployed with the wrong key, or a raised `max_bytes` all heal
  without an operator.
- One `claim_runs/3` call reads at most `claim_max_bytes` of blobs (default
  64 MiB) and takes no new candidate after `claim_max_ms` (default 5000 ms),
  both `init/1` options, so junk rows cannot hold a claim for long. The lease
  server runs each claim in a linked worker process, so a slow claim never
  delays lease renewal.
- Each run row stores `key_id`, the first 8 bytes of
  HMAC-SHA256(key, `gakudan/key-id`) in hex (`gakudan_key:key_id/1`). A claim
  only considers rows with no `key_id` or its own, so a node deployed with
  the wrong key skips every row instead of refusing good runs, and logs
  `gakudan_claim_foreign_key` at warning once per node when it sees one.
- The resumer and the lease server refuse a snapshot whose status is
  `completed` or `{error, _}` (`gakudan_checkpointer:resumable/1`), and
  `[gakudan, resume, succeeded]` carries the resumed `turn` and `last_step`
  so a run that went backwards shows up in telemetry.
- A supervised restart of a run (its statem restarted under the run
  supervisor) that finds a snapshot it cannot load stops the run with
  `{snapshot_refused, Reason}` and writes nothing, so the row stays as
  evidence. Only `not_found` starts the run fresh. Before, any load error
  started it fresh and its first save overwrote the row (#83).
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
and status. Closing it fully needs a counter outside the database, as the
audit chain's head anchor does, and is left out. Two cheap checks narrow it:

- the blob's status must match the row's `status` column, or the load fails
  with `snapshot_status_mismatch` (both are written together, so they only
  differ when one was edited);
- step records are append-only and a run's steps never get ahead of its
  latest snapshot by more than the fanout that snapshot records
  (`turn + length(fanout.agents)`). The run's latest 64 step records are
  selected by `run_id` alone, newest first, reading at most twice
  `max_bytes` of blobs; each is verified, and if the turn decoded from a
  verified blob is beyond that bound the load fails with
  `snapshot_rolled_back`. Neither the `turn` column nor any other column
  decides the outcome, so editing it hides nothing. Unverified step rows are
  ignored.

These checks catch an accidental rollback (a restored backup of one table, a
script that rewrote the wrong row) and an edit of the columns. They do not
catch an adversarial rollback by a writer of the database who also deletes
the later step rows, or edits `inserted_at` to push them out of the window:
nothing left in the database contradicts the old snapshot. Detecting that
needs an anchor outside the checkpoint tables, for example the snapshot MAC
recorded in the keyed audit chain (ADR 0025) on every save and compared on
load. That is future work.

The lease columns (`owner_id`, `lease_expires_at`, ADR 0023) are not covered
by the MAC either. A writer of the database can already choose which node owns
a run. Since a claim reports the row's `owner_id` as `prior_owner`, the same
writer can also make a node keep a live copy it would otherwise stop. That is
no new capability, but it is a lease decision taken on unauthenticated
data.

### Rows written before the key

They have no MAC and are refused. `gakudan_checkpointer_kura:seal_legacy/2`
is a one-off upgrade step, never a fix for `snapshot_unauthenticated`: it
turns whatever the rows hold into verified snapshots, so on a live system it
would launder an attacker's row. It therefore:

- takes a content-bound inventory, `seal_legacy(State, #{RunId => Digest})`.
  `gakudan_checkpointer_kura:inventory(#{repo => Repo}, RunIds)` computes
  it: per run, the SHA-256 over the snapshot row, the step records by
  `step_id` and the tool results by `tool_step_id`, each framed with its
  kind, id and size. The operator takes it **before deploying the key**,
  while no node is running, and stores it where the database's writers
  cannot reach;
- seals each run in its own transaction, under a lock on its run row,
  recomputing the digest over the rows as it seals them, and rolls the run
  back and reports it under `refused` (`inventory_mismatch`) unless the
  digest matches. A row edited between inventory and seal is never keyed,
  and a run the inventory does not list is never touched;
- MACs only rows that have none, setting `key_id` on run rows;
- logs every sealed row at warning (`gakudan_checkpoint_sealed`);
- returns the sealed rows, the rows over `max_bytes` it skipped, and the
  refused runs.

Old and new nodes must not run together during the upgrade: an old node
writes rows without a MAC, which the new ones refuse and which sealing would
then have to vouch for. Stop every node, take the inventory, deploy the key and
the new version, seal the inventoried runs, then start the nodes. There is no permanent
opt-in to accept unauthenticated rows.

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
- Rolling a run back to an older snapshot of itself is detected only when
  the status column or a later verified step record gives it away; an
  adversary who deletes the later step rows is not detected.
- A refused run is retried, and refused again, every lease TTL until it
  verifies, emitting `[gakudan, claim, refused]` each time.
- One more secret to manage; losing it makes every checkpoint unreadable.
- `gakudan_key` duplicates the resolver the keyed audit chain introduced
  (ADR 0025, a separate change); whichever lands second switches
  `gakudan_audit_kura` to it.
