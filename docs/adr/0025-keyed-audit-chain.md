# 25. Keyed audit chain

Date: 2026-12-08

## Status

Accepted. Amends the integrity design of [ADR 0012](0012-audit-logging.md)
for the default `gakudan_audit_kura` sink. Closes issues #68, #69 and #70.

## Context

ADR 0012 chained audit rows with bare SHA-256: `event_hash` over the decoded
event and `row_hash = sha256(prev_hash <> event_hash)`, ordered by an id made of
a millisecond timestamp and a random suffix. A security review with live
Postgres coverage found three faults.

1. **Unkeyed (#68).** Both hashes are computable by anyone who can read the
   table. An attacker with UPDATE on `gakudan_audit` rewrote a
   `guardrail_block` into a `guardrail_allow`, recomputed every hash forward,
   and `verify/2` returned `ok`. That attacker is the one a tamper-evident log
   exists to catch.
2. **Order inferred from the id (#69).** Two events in the same millisecond
   ordered by their random suffix, not by write order, so `verify/2` walked
   them backwards and reported tampering. 5 of 12 runs with a same-millisecond
   guardrail pair did. The `FOR UPDATE` on the run's latest row did not
   serialise writers either: under `READ COMMITTED`, a writer that read the
   head after a commit locks a different row from one still queued on the old
   head, and both chain off the same predecessor.
3. **Decoding the evidence (#70).** `verify/2` and `list/2` ran
   `binary_to_term/1` on the `data` column before checking anything. One
   crafted row of 480 KB created 20,000 atoms; about 52 such rows abort the VM,
   in the process of the operator checking a chain they already suspect.

## Decision

### The chain is an HMAC under a key the database does not hold

Each row stores `seq`, `event_hash = sha256(data bytes)`, `prev_hash` (the
previous row's `row_hash`) and

```
row_hash = HMAC-SHA256(Key, "gakudan_audit_kura/v1" ||
    id, run_id, seq, type, actor_id, tenant, agent_id, turn,
    inserted_at, event_hash, prev_hash)
```

with each field length-prefixed and tagged so no two rows encode alike.
`inserted_at` enters as whole UTC seconds. Covering the lifted columns means
an edit to `actor_id` or `tenant`, which the "every action by this actor"
query reads, breaks the chain as surely as an edit to `data`. MACs are
compared with `crypto:hash_equals/2`.

The key is configured by reference and resolved on every write and verify:

```erlang
audit => {gakudan_audit_kura, #{repo => my_repo, key => {env, "GAKUDAN_AUDIT_KEY"}}}
audit => {gakudan_audit_kura, #{repo => my_repo, key => {my_secrets, audit_key}}}
```

`{env, Name}` reads an OS environment variable; `{Mod, Fun}` calls a
zero-arity function, so a host can read a KMS, a file or `persistent_term`. A
literal binary is refused: the audit spec is part of the run config, which is
held in the run's state and written into its checkpoint snapshot, so a literal
key would land in the database it is meant to be kept from and in any crash
report. The key must be at least 32 bytes.

### No key, no sink

`init/1` returns `{error, {bad_config, missing_key}}` without a key, so
`start_run/1` fails. There is no unkeyed mode.

The alternative was an explicit unkeyed opt-in with a warning. It was
rejected: the only reason to configure this sink is evidence, an unkeyed chain
is not evidence against the adversary that matters, and a warning in a log is
the kind of thing that stays in production for years. Generating a test key is
one line. The cost is that upgrading is a breaking change for every user of
the sink, who must supply a key before their runs start again.

Rotation is out of scope. Rows written under one key verify as tampered under
another, so the key must be kept for as long as the rows are.

### Order is a per-run sequence assigned under the lock

A nullable `seq` integer and a unique index on `(run_id, seq)` are added by a
generated migration. A writer locks the run's *first* row `FOR UPDATE`, which
every writer for the run contends on, then reads the head in a new statement
that sees what the previous writer committed, and inserts `seq = head + 1`.
The unique index catches the cases the lock cannot (two first writes racing,
before there is a row to lock): the loser's transaction is rolled back and
retried against the new head, up to ten times, then fails with
`{error, chain_contended}` into the caller's `on_error` policy.

`verify/2` and `list/2` read rows in `seq` order. The id is unchanged and no
longer carries ordering.

### `verify/2` never decodes

The MAC is over the stored bytes, so verification is hashing. `list/2` still
has to decode to return events; it refuses a blob that is compressed or over
1 MiB, decodes with `binary_to_term/2` `[safe]`, and fails with
`{error, {undecodable, Id}}` rather than create atoms. `record/2` refuses an
event over the same 1 MiB with `{error, {event_too_large, Size}}`, so the sink
cannot write what it will not read. Events are stored with
`term_to_binary/2` `[deterministic]`.

JSON was considered for `data` and rejected: event details carry arbitrary
terms (guardrail reasons, resume origins), so a JSON encoding would either
lose them or need a term-to-JSON scheme of its own, and `list/2` would no
longer return the events that were recorded. With the MAC over raw bytes the
encoding is no longer on the verification path at all.

### Rows from before the key

Existing rows have `seq` null. They cannot be authenticated, and checking
their old SHA-256 would mean decoding them. `verify/2` therefore returns:

- `ok` - every row is keyed and intact;
- `{tampered, Ids}` - keyed rows whose content hash, link or MAC fail;
- `{unverifiable, Ids}` - rows without `seq`, when no keyed row is tampered.

`unverifiable` is never a pass. A run that is in flight across the upgrade
keeps chaining: its first keyed row links to the last legacy row's
`row_hash`, so later keyed rows still verify. A run that started after the
upgrade has no legacy rows; for it, `unverifiable` means someone cleared
`seq` and should be read as tampering.

## Consequences

**Positive.**

- A full rewrite by someone with write access to the table, but not the key,
  is detected (#68).
- Same-millisecond and concurrent fanout events verify clean; concurrent
  writers serialise instead of forking (#69).
- No database content reaches `binary_to_term` on the verification path, and
  the read path cannot create atoms (#70).

**Negative.**

- Breaking for every `gakudan_audit_kura` user: a key is now required, and
  `verify/2` has a new `unverifiable` result.
- The tail is still unanchored: deleting the last rows of a run, or a whole
  run, is not detected, and a holder of the key can append. An external
  record of each run's length and last `row_hash` closes that and is left to
  the host.
- The key is a new secret to manage, and losing it makes every chain
  unverifiable.
- `list/2` fails on an event naming an atom the reading node does not have.
