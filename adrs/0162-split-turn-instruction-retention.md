---
status: Accepted
date: 2026-09-09
---

# ADR-0162: keep the in-flight instruction of a split turn at every shrink-ladder rung

- **Status:** Accepted
- **Date:** 2026-09-09
- **Amends:** [ADR-0108](0108-compaction-output-shrink-ladder.md) § The rung ladder (rung 5, `no-prefix`) and § Unconditional changes (a second always-survives class beside turn #1); [ADR-0161](0161-compaction-in-run-threshold-adoption.md) § In-run consequences recorded (the `no-prefix` accepted risk is discharged). Amendment by addition: forward-pointer blockquotes in both ADRs; original prose unchanged.
- **Related:** #1146, #1110, #254, [ADR-0019](0019-compaction-optimizer-extension.md), [ADR-0109](0109-compaction-when-policy.md), [`notes/pi-runtime-behavioural-reverification.md`](../notes/pi-runtime-behavioural-reverification.md)

## Context and problem statement

When pi cuts inside a turn (`preparation.isSplitTurn`), the messages from
the turn's opener up to the first kept entry arrive as
`preparation.turnPrefixMessages` and are discarded from context together
with `messagesToSummarize`. The deterministic builder rendered those prefix
messages only in `## Turn Prefix (split turn)`, which the ADR-0108 shrink
ladder drops at rung 5 (`no-prefix`) and every rung below. The "turn #1
always survives" guarantee covers `messagesToSummarize` only, so the user
message that opened the cut turn had no survival guarantee.

Before pi 0.84.4 a compaction only ran between agent runs, so a shrink past
`no-prefix` could strand a completed request. Since ADR-0161 adopted in-run
threshold compaction on pinned pi `v0.85.1-psmfd.1`, a compaction can land
between a tool batch and the next assistant response of the same run. A
shrink past `no-prefix` then resumes that run with the instruction it is
still executing absent from both the retained messages and the summary.
ADR-0161 recorded this as an accepted risk until #1146.

## Verified runtime contract (pi v0.85.1-psmfd.1)

| # | Contract | Evidence |
| --- | --- | --- |
| 1 | `turnPrefixMessages` is populated only when `isSplitTurn`; it runs from the cut turn's start index to the first kept entry, and `messagesToSummarize` ends at that start index, so the two ranges are disjoint. | `compaction.js:545-561` |
| 2 | A turn starts at a message whose role is `user`, `bashExecution`, `custom`, `branchSummary`, or `compactionSummary`; `assistant` and `toolResult` never open a turn. So `turnPrefixMessages[0]` is the turn opener, and it is not always a user-role message. | `compaction.js:241-252` (`isTurnStartMessage`) |
| 3 | The prefix holds exactly one turn-start message, at index 0: `findTurnStartIndex` returns the highest turn-start entry at or before the cut, so every later prefix message is `assistant` or `toolResult`. A mid-run steering message is queued as `{role: "user"}` and therefore opens a new turn rather than joining the current prefix. | `compaction.js:284-291`, `:255-260`; `agent-session.js:1046-1057` (`_queueSteer`) |

Evidence is the `@earendil-works/pi-coding-agent` 0.85.1 distribution the
extension-deps cache carries for this pin (`dist/core/compaction/compaction.js`, `dist/core/agent-session.js`).

## Considered options

1. **Keep the prefix section at every rung.** Rejected: the prefix was the
   measured dominant tail that ADR-0108 capped (5.7 K of a 7.6 K-token
   summary); keeping it defeats rung 5.
2. **Append every user-role prefix message to `## User Turns` at every rung,
   outside the keep/elide logic.** Rejected on review: a `role === "user"`
   filter misses turns opened by the other turn-start roles (contract
   row 2), and a design that keeps "later steering messages" describes an
   unreachable state (contract row 3).
3. **Lift the opener, `turnPrefixMessages[0]`, into `## User Turns`.**
   Chosen. One line, present at every rung, so the instruction survives
   `no-prefix` and `stub`; bounded by construction.
4. **Duplicate the opener in both sections.** Rejected: ADR-0108 removed
   `## Goal` as a pure duplicate of turn #1; reintroducing duplication for
   the same content class reverses that decision for no gain.

## Decision outcome

Option 3, implemented in `lib/deterministic-summary.ts`.

### User Turns carries the in-flight turn

- `renderUserTurns` takes the whole `BuildInput`. After the history turns
  (whose keep/elide logic is unchanged at every level), and only when
  `isSplitTurn` with a non-empty prefix, it appends the **in-flight turn**:
  `turnPrefixMessages[0]`, the opener, whatever its turn-start role, as the
  next ordinal after the history turns.
- The in-flight line carries the marker `_(turn in progress at the cut)_`
  in the same italic form as the existing elision markers. A non-user
  opener keeps its role label (`**bashExecution** — …`, as in Turn Prefix),
  so command output or model-authored summary text never reads as a user
  turn to the resumed model (security review of #1146). The wording
  deliberately avoids "split turn" (the name of a section that is absent at
  the rungs where the marker matters most) and "in flight" (already the
  fan-out term in this extension's operator vocabulary).
- **Bound.** Exactly one line at every rung, including `stub` (contract
  row 3 rules out a second turn-start message in the prefix).
- **Body cap.** `min(level cap, TURN_PREFIX_MSG_MAX_CHARS)`: 1000 chars at
  `all`, 500 at `trimmed` and `stub`. The 1000 ceiling holds the `full`
  render at the size the old prefix cap gave it; a longer opener is
  preserved in full by the archive, as before.
- The `(none)` placeholder yields to the in-flight turns: an in-run cut whose
  history holds no user turn (pure tool traffic since the previous boundary)
  is exactly the case the issue targets.

### Turn Prefix carries only the remainder

- `renderTurnPrefix` keeps its last-12 window and per-message cap over the
  original prefix array, but skips index 0. Ordinals index the original
  array (the section starts at `2.`), the "earlier prefix messages elided"
  count excludes the lifted opener (it survives in User Turns), and
  `turn_prefix_messages` in Compaction Metadata still counts every prefix
  message.
- When nothing remains (a prefix that is only the opener), the section is
  omitted.

### Unchanged

- `RUNG_ORDER`, the cumulative drop semantics, the notify values, and
  `HybridResult.reason`.
- Byte-determinism per `(input, rung)`, and monotonic non-growth of output
  down the ladder: the in-flight line is identical at every rung except for
  the shrinking body cap.
- The archive writer still consumes the raw pre-cut snapshot, prefix
  included.

### Evidence

- `test/deterministic-summary.test.ts`: the opener renders at every rung as
  the next ordinal with the marker and exactly once; the Turn Prefix section
  keeps the assistant/tool part with original ordinals; history keep/elide
  is unchanged; the body cap is `min(level cap, 1000)`; a `bashExecution`
  opener keeps its role label; empty history renders the opener rather than
  `(none)`; a non-split input with prefix messages renders nothing; a prefix
  that is only the opener omits the section; an opener outside the last-12
  window is lifted and excluded from the elision count; every rung stays
  byte-deterministic and monotonic.
- `test/in-run-compaction.test.ts`: the in-run ladder fixture that lands on
  `no-prefix` now asserts the current instruction survives that rung.
- The pre-existing zero-turn fixture was updated: with a split-turn prefix
  present, the opener renders instead of `(none)`.

## Consequences

- An in-run compaction that shrinks past `no-prefix` resumes the run with
  the instruction it is executing still in the summary. ADR-0161's accepted
  risk is closed; #1146 resolves.
- Every rung grows by at most the in-flight line for a split turn: about
  1,050 characters at `full` (marker plus the 1000-char cap) and about 550
  at `trimmed-turns` and `stub`. At `full` the same text usually left the
  prefix section, but not always — an opener outside the last-12 window
  previously rendered nowhere, and the marker is longer than the prefix
  line's role label — so the `full` render can be slightly larger than
  before. At `no-prefix` and below the line is text that previously rendered
  nowhere. In `hybrid` mode a stub that fitted `hybrid.maxOutputTokens` only
  marginally can now exhaust the ladder and fall through to pi's summarizer;
  `deterministic` mode emits the over-budget stub as before. Accepted: the
  line is the instruction the run is executing.
- The marker is plain text inside an unescaped renderer, so a message body
  can forge a line that looks like an in-flight turn — the same
  pre-existing property every section header has. The archive remains the
  authoritative record.
- Callers that build `BuildInput` by hand (tests, replay tooling) must set
  `isSplitTurn` for prefix messages to render anywhere, matching pi's own
  construction.
