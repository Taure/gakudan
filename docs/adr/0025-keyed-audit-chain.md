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
zero-arity function, so a host can read a KMS, a file or `persistent_term`.
An `{env, Name}` with a name the OS refuses is `{bad_key, bad_ref}`, not a
raise. A literal binary is refused: the audit spec is part of the run config, which is
held in the run's state and written into its checkpoint snapshot, so a literal
key would land in the database it is meant to be kept from and in any crash
report. The key must be at least 32 bytes; the docs generate it with
`openssl rand -base64 48`.

One key per deployment. The MAC binds the run, not the database, so rows
copied between two deployments that share a key verify in both.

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
`{error, chain_contended}` into the caller's `on_error` policy. kura reports
that violation as `{run_id, "has already been taken"}`, after the index's
first column; that error and no other is retried.

Before appending, the writer recomputes the head row's MAC. A head that does
not authenticate fails the write with `{error, chain_head_tampered}`, so the
`on_error` policy sees it instead of the sink extending a forged chain. A run
whose only rows predate the key chains off the last of them, which cannot be
authenticated.

`verify/2` and `list/2` read rows in `seq` order. The id is unchanged and no
longer carries ordering.

### `verify/2` never decodes, and reads in bounded pages

The MAC is over the stored bytes, so verification is hashing. Rows are read in
pages of 64, keyset-paged on `(seq, id)`, and the blob is selected as
`CASE WHEN length(data) <= 1048576 THEN data END`: a blob over 1 MiB comes
back null and its row counts as tampered, so a page never holds more than
64 MiB of event data however the table was edited. `length/1` counts bytes on
a Postgres `bytea` and a SQLite blob. A read that raises returns
`{error, {read_failed, Class}}`.

`list/2` walks the same pages, verifies the chain, and decodes only when every
row passed; otherwise it returns `{error, {tampered, Ids}}`. Decoding refuses a
compressed blob, uses `binary_to_term/2` `[safe]`, and fails with
`{error, {undecodable, Id}}` rather than create atoms. `record/2` refuses an
event over 1 MiB with `{error, {event_too_large, Size}}`, so the sink cannot
write what it will not read. Events are stored with `term_to_binary/2`
`[deterministic]`.

JSON was considered for `data` and rejected: event details carry arbitrary
terms (guardrail reasons, resume origins), so a JSON encoding would either
lose them or need a term-to-JSON scheme of its own, and `list/2` would no
longer return the events that were recorded. With the MAC over raw bytes the
encoding is no longer on the verification path at all.

### The chain proves content and order, not completeness

`verify/2` returns:

- `{ok, #{rows := N, head := RowHash}}` - every row is keyed and intact;
- `{tampered, Ids}` - rows whose content hash, link or MAC fail, whose blob
  is over 1 MiB, or that have no `seq`;
- `{unverifiable, Ids}` - only with `verify/3` and `#{legacy => allow}`;
- `{error, not_found}` - the run has no rows;
- `{error, {too_many_rows, N}}` - the run has more than `max_rows` rows;
- `{error, {read_failed, Class}}` - reading the rows raised.

The MAC input is total: a column holding a value the writer never produces
(an `inserted_at` of `infinity`, a non-integer `turn`) is encoded like any
other value, so the row fails its MAC and is reported as tampered instead of
crashing the walk. `max_rows` bounds how many rows one call reads; it
defaults to 100000, so a run inflated with junk rows cannot hold a caller in
an unbounded walk, and `#{max_rows => infinity}` lifts it for a caller that
needs every row.

A chain cannot show what is missing from it. Three things leave a chain that
verifies:

- deleting rows from the live head of a run, or the whole run;
- an event that was never written because the sink failed under
  `on_error => log`;
- a run with no rows at all, which verifies as `not_found` whether it never
  audited anything or everything was deleted.

The remedy is an anchor outside the database: the host records each run's
row count and head `row_hash` somewhere the database's writers cannot reach
and compares it with what `verify/2` returns. To make that cheap, every append
emits

```
[gakudan, audit, appended]
  measurements: #{seq := pos_integer()}
  metadata:     #{run_id := binary(), row_hash := binary()}
```

after the transaction commits ([ADR 0001](0001-telemetry-events.md)). The key
never appears in it. `fail_closed` removes the second case for hosts that
need it.

An append that finds the run's head row failing its MAC is refused with
`{error, chain_head_tampered}` and emits

```
[gakudan, audit, chain_broken]
  measurements: #{}
  metadata:     #{run_id := binary(), reason := chain_head_tampered}
```

so a host can alert on it without waiting for the next `verify/2`.

### Rows from before the key

Existing rows have `seq` null, and so does a row whose `seq` a key-less
attacker cleared. If `verify/2` treated null `seq` as merely
`unverifiable`, that attacker could rewrite a post-upgrade run, null every
`seq`, and get the same answer an honest pre-upgrade run gets. So by default
**a row without `seq` is tampered**.

The upgrade path is trust on first use, run once as a migration:

1. Before deploying the key, the operator runs
   `gakudan_audit_kura:inventory(#{repo => Repo}, RunId)` on each existing
   run and stores the result somewhere the database's writers cannot reach.
   The inventory is the row count, the greatest `id`, and `digest`: the
   SHA-256, as lowercase hex, over every row in `id` order of
   `<<IdSize:16, Id/binary, DataSize:32, Data/binary>>`.
2. After deploying it, they check each run with `verify/3` and
   `#{legacy => allow}`. A run of legacy rows only returns
   `{unverifiable, Ids}`; a run that returns `{tampered, Ids}` is never
   sealed.
3. They run `gakudan_audit_kura:seal_legacy(State, RunId, Inventory)` on
   each run that passed.

In one transaction, under the same first-row lock writers take,
`seal_legacy/3` assigns `seq` 1..N in id order and computes each row's
`event_hash`, link and MAC over the stored bytes, so later edits are
detected. It computes the digest of the rows it seals inside the same
transaction and rolls back with `{error, {inventory_mismatch, Found}}` unless
the count, the last `id` and the digest all match the inventory. It returns `{ok, N}`, `{error, already_keyed}` when the run has keyed
rows, `{error, not_found}`, `{error, {unsealable, Id}}` for a blob over 1 MiB,
or `{error, {bad_inventory, Inventory}}`. Sealing vouches for whatever the rows
hold at that moment.

Without the inventory, sealing re-trusts a downgrade: an attacker who clears
`seq` on a keyed run, editing some rows on the way, gets a run that looks
legacy, and sealing would key the edits. `seal_legacy/3` also refuses with
`{error, {previously_keyed, Id}}` a row whose `row_hash` is a valid MAC
under the configured key, trying each row at `seq` 1 and at its depth along
the stored `prev_hash` links. That catches a downgrade that left the links
and most rows alone. One that rewrote every row and link leaves no keyed MAC
to find. The inventory, taken before any run was keyed, is what stops it, and
it has to bind content to do so: a count and a last `id` alone let through a
downgrade that clears `seq` and `row_hash` and rewrites a `guardrail_block`
blob into a same-size `guardrail_allow`. The digest does not.

A writer that queued on the first-row lock while a run was being sealed
looks for keyed rows again once it holds the lock, and continues the sealed
chain rather than failing with `chain_head_missing`.

A run that wrote keyed rows before being sealed (one that was in flight when
the key was deployed) cannot be sealed: renumbering would rewrite keyed
evidence. Its first keyed row links to the last legacy row's `row_hash`, so
`verify/3` with `#{legacy => allow}` returns `{unverifiable, LegacyIds}` with
every keyed row checked, and `list/3` with the same option decodes the
legacy rows unauthenticated: anyone with UPDATE on the table can have
written what it returns for them. That opt-in is explicit per call: nothing
in the sink's configuration turns it on for every caller.

The writer does not seal on its own. If it sealed a run whose rows all lack
`seq`, the attacker above would get their rewrite keyed for them.

## Consequences

**Positive.**

- A full rewrite by someone with write access to the table, but not the key,
  is detected (#68).
- Same-millisecond and concurrent fanout events verify clean; concurrent
  writers serialise instead of forking (#69).
- No database content reaches `binary_to_term` on the verification path, the
  read path cannot create atoms, and an inflated row cannot exhaust memory
  (#70).
- Clearing `seq` is detected, and a forged head stops the writer.

**Negative.**

- Breaking for every `gakudan_audit_kura` user: a key is now required,
  `verify/2` returns a summary on success and `not_found` for an empty run,
  `list/2` fails on a tampered run, and existing runs must be sealed.
- The chain does not prove completeness: deletes at the live head, failed
  writes under `on_error => log` and empty runs all verify. A holder of the
  key can append. An external anchor of each run's row count and head
  `row_hash`, fed by `[gakudan, audit, appended]` or `verify/2`, closes that
  and is left to the host.
- Sealing is trust on first use: an edit made to a legacy row before it is
  sealed is not detected afterwards. It needs an inventory (with its content
  digest) taken before the key was deployed; an operator without one cannot
  seal.
- The run snapshot in `gakudan_runs` is decoded and trusted at resume; until it
  is authenticated, a writer of that table can disable guardrails and redirect
  the audit sink, so the chain's guarantee assumes the checkpoint tables are
  not writable by the same adversary. Authenticating the snapshots is the
  follow-up ADR 0027 (authenticated run snapshots).
- The key is a new secret to manage, and losing it makes every chain
  unverifiable.
- `list/2` fails on an event naming an atom the reading node does not have.
