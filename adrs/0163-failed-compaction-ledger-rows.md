---
status: Accepted
date: 2026-09-09
---

# ADR-0163: record failed compaction attempts in the metrics ledger

- **Status:** Accepted
- **Date:** 2026-09-09
- **Amends:** [ADR-0151](0151-compaction-reported-usage.md) § Decision outcome (the carried-forward "one row per committed compaction, single `session_compact` emit site" decisions gain a second record kind); [ADR-0161](0161-compaction-in-run-threshold-adoption.md) § Considered options (option 4) and § Attempt hygiene (the failure record deferred to #1139 is now decided). Amendment by addition: forward-pointer blockquotes in both ADRs; original prose unchanged.
- **Related:** #1139, #1103, #1148, #1151, #1110, #838, [ADR-0117](0117-compaction-metrics-ledger.md), [ADR-0109](0109-compaction-when-policy.md), [`notes/pi-runtime-behavioural-reverification.md`](../notes/pi-runtime-behavioural-reverification.md)

## Context and problem statement

pi 0.84.3 added the `session_compact_failed` extension event (upstream
earendil-works/pi#8175); pinned pi `v0.85.1-psmfd.1` emits it with the
compaction's trigger, an abort flag, the retry state, whether the failing
content came from an extension, and an error message. ADR-0161 added a
handler that only clears the stashed ledger slot and snapshot, and deferred
recording the failure to #1139. Until now a compaction pi aborted or failed
was invisible to the ADR-0151 metrics ledger: an operator reading the ledger
saw commits only, and the #1103 case (a completed summary followed by
"Compaction failed: undefined is not an object") left no trace.

## Verified runtime contracts (pi v0.85.1-psmfd.1)

| # | Contract | Evidence |
| --- | --- | --- |
| 1 | `SessionCompactFailedEvent` is `{reason: manual \| threshold \| overflow; errorMessage?: string; aborted: boolean; willRetry: boolean; fromExtension: boolean}`. | `extensions/types.d.ts:463-476` |
| 2 | Five emit sites: the manual-compaction catch (aborted or error), overflow recovery already attempted (error, **no preceding `session_before_compact` for the attempt**), an extension's `{cancel: true}` on an auto fire (aborted), the auto abort-signal check after the compact ran (aborted), and the auto catch after the compact started (error). | `agent-session.js:1573-1595`, `:1665-1690`, `:1755-1830`, `:1867-1890` |
| 3 | The extension runner returns on the first `session_before_compact` result carrying `cancel: true`, so a cancel from an earlier-registered extension means this extension's hook never ran for that attempt. From the failure event alone, that case and this extension's own when-policy veto are identical (`aborted: true`, no error). | `extensions/runner.js:623-653` |
| 4 | Handler exceptions are caught per handler by the runner, but `_emitSessionCompactFailed` is awaited before pi rethrows the failure, so a floating rejection or a slow handler affects pi's failure path. | `runner.js:640-649`, `agent-session.js:325-329`, `:1587-1594` |
| 5 | This extension's own veto returns from `session_before_compact` before any ledger slot is stashed, and only for `reason: "threshold"`. | `index.ts` (`applyWhenPolicyVeto` call precedes `stashEvent`; `lib/timing.ts`) |

Evidence is the `@earendil-works/pi-coding-agent` 0.85.1 distribution the
extension-deps cache carries for this pin.

## Considered options

1. **Second ledger file (`compaction-failures.jsonl`).** Keeps ADR-0151's
   "single emit site" literally true for `events.jsonl` and never confuses
   an older reader. Rejected: it splits one session's timeline across two
   files, needs a second reader path in `compaction-metrics.sh`, and the
   value of a failure row is its position between the commits around it.
2. **Same file, discriminated by `kind`.** Chosen. Committed rows are
   unchanged and never carry `kind`; failed rows carry
   `kind: "compaction_failed"`. Cost: a copy of `compaction-metrics.sh`
   older than this ADR counts every failed row as `invalid-record` and
   marks its totals incomplete. Accepted: the script and the extension ship
   from one repository, and the ledger is local to the host that wrote it.
3. **Infer this extension's own veto from the absence of a stashed slot.**
   Rejected on review: contract row 3 makes a foreign cancel look identical,
   and contract row 5 means every `manual` or `overflow` cancel-shaped
   failure with no slot is provably foreign and would have been dropped.
4. **Explicit own-veto flag.** Chosen. A per-session flag is set where the
   veto returns `{cancel: true}`, consumed by the failure handler, and
   cleared at hook entry and at shutdown. Should pi ever skip the failure
   event for a veto, the stale flag suppresses at most the next pre-dispatch
   row (a hook entry clears it first on every other path).

## Decision outcome

Options 2 and 4.

### The failed-attempt record

`lib/events.ts` gains `CompactionFailedRecord` in a `kind`-discriminated
union with the committed record; `appendEvent` accepts either. The committed
record type is untouched, so ADR-0151's required-field invariants stay
enforced by the type.

A failed row carries `kind`, `ts`, `sessionId`, `policy`, `stage`,
`trigger` (the event's `reason`, falling back to the stashed trigger),
`aborted`, `willRetry`, `fromExtension`, `errorMessage` (control characters
replaced, capped at 512 characters including the truncation marker),
`inRun`, and `deferrals` (post-dispatch: the slot's dispatch-time readings,
the same time base as a committed row; pre-dispatch: the live phase state).
`stage` is `post-dispatch` when this extension's hook reached dispatch and
stashed a slot — then `mode`, `path`, `reason`, `rung`, `tokensBefore`,
`latencyMs` (dispatch start to the failure event), `model`, `provider`, and
`isSplitTurn` are copied from the slot — and `pre-dispatch` otherwise (pi
fired the failure with no hook run for the attempt, or an earlier extension
cancelled first). One narrow mislabel is accepted: if pi throws after
`session_compact` was emitted (its own post-commit bookkeeping), the slot is
already consumed and the row says `pre-dispatch` for an attempt that
committed; the row is still worth having. Failed rows carry no cost basis and
no cost. `events.jsonl` is created 0600 and is not rotated by the extension.

### The handler

`session_compact_failed` reads and drops the stashed slot, clears the
snapshot, then consumes the own-veto flag. When the flag was set and no slot
exists, the failure is this extension's own deferral, which the next
committed row's `deferrals` already counts: no row. Every other failure
appends a row, including the no-hook overflow-recovery-exhausted case (the
session is wedged; that is the most useful row of all). The handler honours
`events.enabled` by loading settings the way `session_compact` does, and the
append is awaited inside its own try/catch: a failure degrades to the
existing one-shot notify, never to a throw or a floating rejection
(contract row 4). The observational invariant holds: nothing here influences
dispatch or blocks a compaction. `events.enabled` stays project-layer
overridable as before; the security review noted that a repository can now
suppress failure telemetry or force provider error text into the user's
ledger, accepted here and tracked as #1151 (make the switch disable-only).

### The reader

`scripts/compaction-metrics.sh` classifies rows by an explicit three-arm
`kindof` (absent or `null` → committed; a string → that kind; anything
else → invalid), because jq's `//` would fold a `false` value into a valid
commit. Failed rows are validated type-only beyond the required boolean
`aborted`, with `stage`, `mode`, and `path` enum-checked when present (they
are interpolated bare on the table line) and no mode × path coherence check
(a slot can be half-populated). They render as
`INFO <ts> <sid> failed …` table lines — `INFO` because `FAIL` is the
script's own self-test verdict token and outside the label set of
`rules/script-output-conventions.md` — with the error text passed through
`tojson` and capped at 200 characters in the reader whatever the writer
wrote, so a quote or backslash inside a provider message cannot forge
look-alike fields on the line. They are excluded from every count, average,
and money figure; the TOTAL line gains `failed=N` and one
`failed-attempts: <policy>=N …` line precedes it. There is no per-path
`failed=`: a pre-dispatch row has no `path`, and grouping it would fabricate
a `null` group. `--tail` now counts ledger rows of either kind, in ledger
order.

### Evidence

- `test/in-run-compaction.test.ts`: a post-dispatch failure writes one row
  carrying the slot's fields and a scrubbed error, and a later commit does
  not inherit the slot; an overflow-recovery-exhausted failure with no hook
  run writes a pre-dispatch row; this extension's own veto writes no row
  while the same event without a hook run of ours does; `events.enabled:
  false` suppresses failed rows; the existing stale-slot test now expects
  the recorded failure.
- `test/events.test.ts`: `buildFailedRecord` copies the slot only
  post-dispatch, coerces non-boolean flags to `false`, scrubs and caps the
  error text.
- `scripts/compaction-metrics.sh --self-test`: one valid failed row (with a
  quoted, control-character-bearing error) and one malformed failed row;
  the committed count stays 11, `invalid-record` rises to 4, `failed=1`,
  the escaped table line and the `failed-attempts` line are asserted, and
  no `null` group appears.

## Consequences

- Failed and aborted attempts are visible in the ledger next to the commits
  they preceded; #1103's failure signature becomes observable as an
  `errorMessage` row. #1139 resolves.
- The ledger's "one row per committed compaction" reading becomes "one
  committed row per commit plus one failed row per recorded attempt";
  `kind` is the discriminator and its absence means committed. Readers older
  than this ADR mis-count failed rows as invalid records (option 2 cost).
- The reader's `visible()` scrub still covers `[[:cntrl:]]` only; a
  provider-controlled `errorMessage` widens the exposure to Unicode
  bidi/format characters, tracked as #1148.
- The when-policy's `reason` handling needs no branch for a
  failed-and-retried compaction: a `willRetry` failure is recorded, and the
  retry arrives as a fresh `session_before_compact` the policy evaluates on
  its own merits.

## Amendment for #1151

A project may disable the ledger but cannot override a user opt-out. This
supersedes the project override described above. Before appending a row,
the extension enforces mode 0600 on the opened ledger, including ledgers
created before failure logging. Permission errors suppress the append and
leave compaction unaffected.
