---
status: Accepted
date: 2026-09-09
---

# ADR-0161: compaction-optimizer adopts in-run threshold compaction on pi v0.85.1-psmfd.1

- **Status:** Accepted
- **Date:** 2026-09-09
- **Amends:** [ADR-0109](0109-compaction-when-policy.md) § Contracts we rely on (row 2) and § Deferral ceiling arithmetic (amendment by addition: forward-pointer blockquote in ADR-0109; original prose unchanged)
- **Related:** #1110, #1109, #1139, #1144, #1145, #1146, #844, #772, [ADR-0019](0019-compaction-optimizer-extension.md), [ADR-0108](0108-compaction-output-shrink-ladder.md), [ADR-0151](0151-compaction-reported-usage.md), [`notes/pi-runtime-behavioural-reverification.md`](../notes/pi-runtime-behavioural-reverification.md)

> **Amended by [ADR-0162](0162-split-turn-instruction-retention.md)**
> (2026-09-09): the accepted risk in § In-run consequences recorded — that a
> shrink to the `no-prefix` rung resumes an in-run split cut without the
> run's live user instruction — is discharged. That instruction now renders
> in `## User Turns (verbatim)` at every rung, including `stub`. The rest of
> this ADR's body is unchanged; #1146 closes.
>
> **Amended by [ADR-0163](0163-failed-compaction-ledger-rows.md)**
> (2026-09-10): § Considered options option 4 and § Attempt hygiene deferred
> failed-compaction records to #1139; that design is now decided. The
> `session_compact_failed` handler still drops the stashed slot and
> snapshot, and additionally appends a `kind: "compaction_failed"` row to
> the same ledger. The committed-row model this ADR extended is unchanged.

## Context and problem statement

ADR-0109 was verified on pi v0.80.10, where pi checked the compaction
threshold at two points only: after a low-level agent run ended and before a
new user prompt. Its contract row 2 says a `{cancel: true}` deferral is
"re-checked after every `agent_end`", and its deferral-band arithmetic calls
the ≈3,277-token band "roughly 1–3 turns". Both statements describe a runtime
that no longer exists on the pinned version.

Upstream pi 0.84.4 ([earendil-works/pi#6879](https://github.com/earendil-works/pi/issues/6879))
added a third check point inside the agent run: after a tool batch completes
and its results are appended, before the next assistant response. The bump
in #1109 to `v0.85.1-psmfd.1` brought that runtime in. The 2026-09-09
re-verification (#1127)
recorded row 2 as changed additively and deferred the re-derivation to
issue #1110. No extension-facing API for a non-aborting mid-run compaction exists
in any release through 0.85.1; upstream closed every request for one, so the
native path is the only in-run lever and this ADR adapts to it rather than
building a parallel mechanism.

Three consequences needed a decision:

1. The when-policy's deferral cadence and counter semantics changed under it.
2. Split-turn cuts become routine (an in-run cut lands inside the user turn
   that started the run), so the `isSplitTurn`/`turnPrefixMessages` path of
   the deterministic builder and shrink ladder is exercised on every in-run
   fire rather than incidentally.
3. The metrics ledger (ADR-0151) could not tell an in-run fire from a
   boundary fire, so the pending #844 measurement could not compare them.

## Verified runtime contracts (pi v0.85.1-psmfd.1)

Evidence is the `@earendil-works/pi-coding-agent` 0.85.1 and
`@earendil-works/pi-agent-core` 0.85.1 distributions the extension-deps cache
carries for this pin (`dist/core/agent-session.js`,
`dist/core/compaction/compaction.js`, `dist/core/extensions/types.d.ts`,
`dist/agent.js`, `dist/agent-loop.js`).

| # | Contract | Source |
|---|---|---|
| 1 | Threshold re-check points are (i) before a new user prompt, (ii) between a completed tool batch and the next assistant response of a *continuing* agent run (`_installAgentNextTurnRefresh` wraps `agent.prepareNextTurnWithContext` with `_compactBeforeNextAssistantResponse`), and (iii) after a low-level agent run ends (`_handlePostAgentRun`). The between-turn check is skipped when the completed batch terminates the run and no queued message continues it. | `agent-session.js:274-306`, `:776-778`, `:787-800`, `:1700-1727`; upstream `docs/compaction.md:37` |
| 2 | The in-run check calls `_runAutoCompaction("threshold", false)`, so it emits `session_before_compact` with `reason: "threshold"` and `willRetry: false`, and a `{cancel: true}` returns before `appendCompaction`, mutates no session state, emits `session_compact_failed{reason, aborted: true, willRetry: false, fromExtension: false}`, and the run continues with the unchanged context. | `agent-session.js:282`, `:1768-1785`; `types.d.ts:464-476` |
| 3 | Event ordering: `agent_start` → [`turn_end` → in-run check → `turn_start`]\* → `agent_end` → post-run check → `agent_settled`. pi-agent-core awaits every subscribed listener, and `AgentSession` awaits the extension `agent_end` emit inside that listener, so extension `agent_end` handlers complete before `agent.prompt()` resolves and before the post-run check; `agent_settled` is emitted from the run's `finally` block, strictly after that check. | `agent-loop.js:88-110`, `:147`; `agent.js:417`; `agent-session.js:383-386`, `:469-474`, `:776-786` |
| 4 | `agent_start`/`agent_end` pair on every reachable exit (normal, abort, error stop, the synthetic pair `handleRunFailure` emits after a thrown executor). A nested run is refused with "Agent is already processing" *before* `agent_start`, so a boolean bracket is exact. One user prompt can open several brackets: `_runAgentPrompt` re-enters `agent.continue()` for retry, overflow recovery, and queued messages, each emitting a fresh `agent_start`. The one stranding path is a synchronous listener throwing inside `handleRunFailure`, which runs outside a `try`. | `agent-loop.js:126`, `:155`, `:170`; `agent.js:327-328`, `:342-365`; `agent-session.js:776-778` |
| 5 | `estimateContextTokens(messages)` is the last usable assistant message's provider-reported usage plus a chars/4 estimate of the messages after it; it falls back to a pure chars/4 sum only when no usable usage exists. Both the in-run check and `preparation.tokensBefore` use it. The post-run check uses the last assistant message's reported usage alone when present, so the in-run figure is at least as complete. `estimateTokens` is documented as conservative. | `compaction.js:93-104`, `:131-156`, `:537`; `agent-session.js:1700-1727` |
| 6 | `findCutPoint` may cut at any user or assistant message; `isSplitTurn` is true when the cut does not start a turn and a turn-start index exists before it. Whether an in-run cut splits the current turn depends on where `keepRecentTokens` lands, so `isSplitTurn` is a property of the cut, not a label for in-run fires. | `compaction.js:295-352`, `:553-561` |
| 7 | `session_compact` carries `{compactionEntry, fromExtension, reason, willRetry}`; its `reason` is the committed compaction's trigger. | `agent-session.js:1834-1841` |
| 8 | `ctx.isIdle()` is false during any compaction (idle now includes not compacting), so it cannot distinguish an in-run fire from a boundary fire. | `agent-session.js:620-621`, `:675-678` |

## Considered options

1. **Label in-run fires by `isSplitTurn`.** Rejected: contract 6 makes it a
   property of the cut. A boundary fire whose retained window lands
   mid-turn is also split, and an in-run fire whose window starts at the
   run's user message is not.
2. **Label in-run fires by `ctx.isIdle()`.** Rejected: contract 8.
3. **Label in-run fires with an extension-owned agent-run bracket.** Chosen.
   Contracts 3 and 4 make `agent_start`/`agent_end` an exact bracket around
   the in-run check and place the post-run check outside it.
4. **Record cancelled and failed compactions as ledger rows.** Rejected here:
   ADR-0151 fixes one row per committed compaction at the single
   `session_compact` emit site, and a second record kind would change the
   record model `scripts/compaction-metrics.sh` validates. #1139 owns that
   design. This ADR records the deferrals that preceded each commit on the
   committed row instead.
5. **Protect the turn prefix at every shrink rung for in-run fires.**
   Deferred to #1146: it changes the ADR-0108 ladder and its byte-identical
   rung fixtures, which is a separate decision.
6. **Change `timing.*` defaults for the new cadence.** Rejected until the
   measurement in #1144 exists. The defaults are token-bounded by the
   ceiling; the counter is a secondary stop.

## Decision outcome

### Contract row 2 re-derived

A `{cancel: true}` on a threshold fire stays side-effect-free (contract 2).
It is re-checked at the next continuing tool batch of the same run, then
after the run ends, then before the next prompt (contract 1). The deferral
cadence is therefore per continuing tool batch, not per run, and pi now also
reports the cancel as `session_compact_failed{aborted: true}`. Row 3 of
ADR-0109 (never cancel `reason: "overflow"`) is unchanged and binding: in-run
fires are always `"threshold"` (contract 2), and the veto's strict equality
check keeps overflow untouched.

### Deferral band and defaults

The band is still `reserveTokens − (1 − deferCeilingFraction) × contextWindow`
in tokens (≈3,277 on the 131,072-token workhorse with defaults). It now spans
roughly one to three continuing tool batches rather than turns, and
`maxDeferrals` (10) can be consumed inside one run. The defaults stay: the
ceiling is the stop that bounds cost, and `tokensBefore` on an in-run fire
carries an estimated trailing component (contract 5), so the ceiling is a
token bound with the estimate's conservatism, not an exact one. Re-derive
here before changing either default; #1144 is the measurement gate.

### Agent-run bracket

`shared/phase-state.ts` gains `agentRunStarted`, `agentRunEnded`, and
`agentRunActive`. compaction-optimizer wires `agent_start` and `agent_end`
and also calls `agentRunEnded` from its existing `agent_settled` handler as
the backstop for contract 4's stranding path; `agent_settled` cannot mislabel
a fire because it follows the post-run check (contract 3). `agentRunEnded`
and `agentRunActive` are non-creating lookups so an event after
`session_shutdown` cannot resurrect a cleared session. The flag means "inside
one low-level agent loop", not "while the user waits" (contract 4). A boolean
is exact because nesting is refused before `agent_start`.

### Ledger and archive fields

The committed ledger row gains four optional fields, read once in
`session_before_compact` after the veto and before dispatch:

- `trigger`: pi's `event.reason` coerced to `manual | threshold | overflow`;
  unknown values omit the field. At commit, `session_compact`'s own `reason`
  (contract 7) is authoritative and overrides the stashed value.
- `inRun`: `agentRunActive` at fire time.
- `isSplitTurn`: `preparation.isSplitTurn`.
- `deferrals`: threshold fires the when-policy deferred since the previous
  committed compaction, whatever finally committed (a proactive `manual` fire
  after two deferrals records 2). Read before dispatch because the commit
  handler resets the counter before it builds the record.

The existing `reason` field keeps its meaning (the extension's dispatch
reason). The archive metadata gains `trigger` and `in_run` lines. The
deterministic summary's Compaction Metadata section is unchanged: rung output
is a byte-identical function of its input (ADR-0108).

`scripts/compaction-metrics.sh` validates the new fields by type only
(`trigger` as an optional string, the booleans as optional booleans,
`deferrals` as an optional count) and prints `trigger=<t>` and `in-run` on
the table line. An unrecognized trigger value from a newer writer is a label,
not a reason to drop a compaction's cost from the totals; a wrong type is.

### Attempt hygiene

A fire that ran `session_before_compact` but never committed (pi aborted or
failed the compaction after the hook, or the extension cancelled it) leaves a
stashed ledger slot and snapshot. In-run compaction makes attempts without a
commit routine, so the slot is cleared at the top of every
`session_before_compact` and a `session_compact_failed` handler drops both the
slot and the snapshot. Recording the failure itself remains #1139.

### In-run consequences recorded

- `session_compact` work (ledger append, archive write) now runs inside the
  agent loop, on the path between a tool batch and the next assistant
  response. Both are small local writes; accepted.
- `writeArchive` skips when `ctx.signal` is aborted. `ctx.signal` is the live
  agent-run signal, which only exists during a run, so this branch was
  unreachable for compaction archives before 0.84.4 and is reachable now: an
  abort right after an in-run commit drops that checkpoint's archive. The
  skip now emits a warning; the archive is the primary record in
  `llm-only-with-dump`.
- At the `no-prefix` rung and beyond the deterministic summary omits the turn
  prefix, which for an in-run split cut holds the run's live user
  instruction. An in-run compaction that shrinks that far resumes the run
  without that instruction in context. Accepted risk until #1146; the ladder
  engages only when the full render exceeds `hybrid.maxOutputTokens`.
- A `subagent` is not in flight at any threshold check on the normal path:
  tool executors await `tool_execution_end` before `turn_end`, and every
  check follows a `turn_end` or the run's end. The fan-out defer reason is
  therefore reachable only through a leaked in-flight id (a tool executor
  that throws between `tool_execution_start` and `tool_execution_end` lands
  in `handleRunFailure` without the end event, and `phase-state` removes ids
  by exact tool-call id), and such a leak persists for the session, so it
  can surface at a later in-run check as well as at post-run and pre-prompt
  fires. On the normal path the only in-run defer reason is `mid-phase`.

### Evidence

`agent/extensions/compaction-optimizer/test/in-run-compaction.test.ts` drives
an in-run threshold fire through the fake-pi bus: the split-turn prefix
renders, an over-budget prefix lands on the `no-prefix` rung, the committed
row carries `trigger`/`inRun`/`isSplitTurn`/`deferrals`, a mid-phase in-run
deferral cancels without state and the ceiling fire commits with
`deferrals: 1`, a post-run overflow commit records `inRun: false` with the
carried deferral, `agent_settled` closes a bracket `agent_end` never closed,
a failed attempt's slot and snapshot are not inherited, an unrecognized
reason omits `trigger`, and an aborted run signal at commit skips the archive
with a warning. `shared/test/phase-state.test.ts` covers the bracket and,
through a test-only session count, the non-resurrection rule.
`scripts/compaction-metrics.sh --self-test`
carries one valid in-run row and one row with a malformed `inRun` that only
the new type check rejects.

## Consequences

- ADR-0109's body stays as written for v0.80.10; this ADR is the governing
  record for the re-check cadence and the deferral arithmetic on the current
  pin. `notes/pi-runtime-behavioural-reverification.md` gains a row for the
  contracts above.
- The #844 measurement can split rows by `inRun` and read `deferrals`; #1144
  gates any `timing.*` default change on it.
- The ledger record model is unchanged in kind (one row per committed
  compaction); readers that ignore unknown fields keep working.
- Follow-ups: #1139 (failed-compaction ledger rows), #1144 (measurement
  gate), #1145 (`compaction-metrics.sh --self-test` is not run by
  `validate.sh`), #1146 (protect the in-flight instruction at the `no-prefix`
  rung).
