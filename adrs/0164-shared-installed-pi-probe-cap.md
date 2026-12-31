---
status: Accepted
date: 2026-09-10
---

# ADR-0164: bound every installed-pi harness probe with a shared wall-clock cap

- **Status:** Accepted
- **Date:** 2026-09-10
- **Related:** #1155, #1152, #1154, [ADR-0068](0068-shared-semver-classify-library.md) (the shared `scripts/lib` precedent), [ADR-0156](0156-capability-confined-native-expertise-loading.md), [ADR-0157](0157-provenance-checked-final-expertise-mutation-executors.md), [ADR-0159](0159-code-owned-native-policy-pins-pi-executable-digest.md), [ADR-0160](0160-full-manifest-final-mutation-generation.md) (the harnesses whose evidence runs under the cap; none of their decisions change), [`notes/pi-runtime-behavioural-reverification.md`](../notes/pi-runtime-behavioural-reverification.md) (A10)

## Context and problem statement

Three required `validate.sh` stages launch the pinned pi runtime: the P2
tool-ownership probe (ADR-0157), the P4 native-preflight suite (ADR-0156,
ADR-0159), and the P5 final mutation boundary (ADR-0160). #1152 showed that a
stalled probe blocks the validator with no output; the fix gave P5 alone a
wall-clock cap (`timeout --foreground -k`), expiry detection keyed on elapsed
time, and captured-output diagnostics. #1154 closed the stdin root cause for
every stage, but P2 and P4 still had no bound on any other stall: their 21
and 41 pi launches inherited the validator's patience.

Adding the cap to P2 and P4 raised three questions the P5-local version never
faced. macOS ships no GNU `timeout`, and the setup-smoke job runs both suites
on `macos-latest` under bash 3.2. P4's leg names are matched by
`scripts/verify-guard-mutations.sh` through the `not ok 1 - <leg>` token, so
a cap that fails every remaining leg after an expiry would let a hang
certify a guard mutation as detected. And P2's collision legs treat a
non-zero pi exit as their pass condition, so a killed probe could read as a
pass.

## Decision outcome

### One library, three consumers

`scripts/lib/probe-cap.sh` owns the cap: `probe_cap_resolve` (GNU `timeout`
or Homebrew `gtimeout`, absolute path, character-allowlisted, checked for
`--foreground -k` support), `probe_cap_validate`, `probe_cap_prefix`,
`probe_timed_out`, `probe_cap_exit_note`, `probe_stream`, and
`probe_diagnostics`, plus a `--self-test` that `validate.sh` runs as stage
6f-quinquies. P2, P4, and P5 source it; the P5-local copies are gone. The cap is a
plain prefix string spliced unquoted immediately before each harness's
`env -i` (or `env`), so `env` execs pi as timeout's direct child; the binary
is resolved once, by absolute path, from the harness PATH before any
scrubbing. A shell function cannot be spliced into `env -i`, and arrays and
`"$@"`-only helpers are nounset hazards on bash 3.2.

### Every installed-pi launch is capped

All 21 P2 launches (including the version probe, under its own 30 s cap
routed to the exit-2 path), the single P4 `probe()` that drives all 41 legs,
and both P5 probes run under the prefix. Expiry is exit 124 or 137 with
elapsed time at or above the cap. After the first expiry in a run, the
remaining pi probes in that harness are not launched; each reports itself as
not evaluated and the summary names the expiring probe and the count, so a
systemic hang costs one cap plus grace (P5 keeps its two-cap shape). Leg
names and counts are unchanged in every harness.

### Expiry never impersonates a guard detection

A leg that fails because the cap expired, or that an earlier expiry left
unevaluated, prints `ERROR [leg] ...` without the `not ok 1 - <leg>` token.
`verify-guard-mutations.sh` then lands on its fail-closed "failed, but not
via the named test(s)" branch. P2's collision sites check the probe outcome
before their non-zero-is-pass branch, so a killed probe proves nothing about
the collision.

### Platform posture

A harness that finds no GNU `timeout` exits 2 on Linux (Debian baseline,
coreutils always present) and warns and runs uncapped elsewhere; `validate.sh`
surfaces that warning on a passing run, since it otherwise discards harness
output on success. The setup-smoke macOS job installs Homebrew coreutils,
non-fatally, so CI exercises the capped path there too.

### Knobs

`P2_PROBE_TIMEOUT` (default 180 s, above the RPC client's worst case of
about 155 s: ten requests at 15 s each plus its 5 s teardown wait), `P4_PROBE_TIMEOUT` and `P5_PROBE_TIMEOUT`
(default 120 s), `PROBE_CAP_GRACE` (default 5 s, the `-k` grace), and
`P2_KEEP_SCRATCH`, `P4_KEEP_SCRATCH`, `P5_KEEP_SCRATCH` to retain the scratch
tree. Per-suite names follow the existing `P4_TEST_ROOT` and
`P5_REQUIRE_CANDIDATE` pattern and keep the already-published P5 strings.

## Considered options

### Lockstep copies of the P5 helpers in P2 and P4

Rejected. ADR-0058's lockstep comment for the SemVer classifier drifted and
was superseded by the shared library of ADR-0068; three consumers is past the
threshold where a comment holds. A library change also triggers the
setup-smoke macOS job through its `scripts/lib/**` path filter, which a copy
inside `scripts/*.sh` would not.

### A pure-bash watchdog for hosts without GNU timeout

Rejected. It needs background jobs, a second job for the TERM-to-KILL
escalation, and a different call shape at every site, none of it usable as a
prefix, and it would run only on macOS, so the Debian path would never
exercise it. `scripts/lib/gh-verify-user.sh` keeps its own watchdog for a
single 10 s `gh api` call, where those costs do not apply.

### Fail closed everywhere

Rejected. Exiting 2 on macOS for a missing optional tool would turn every
setup-smoke macOS run red; the job's 15-minute limit remains the backstop
there, and the WARN is surfaced.

### Cap the P2 RPC legs on pi rather than on the node client

Not needed. The client is the process the prefix bounds; pi exits on RPC
stdin EOF within seconds of the client dying (verified against the pinned
generation), and the client now forwards SIGTERM to its child, with a SIGKILL
fallback inside the cap's grace, so teardown does not depend on pipe-close
timing and pi's own handler still runs.

## Consequences

### Positive

- No installed-pi probe can stall the validator indefinitely on Linux, and a
  hang is diagnosed by the captured output rather than by a 70-minute wait.
- A timeout cannot manufacture guard-mutation evidence.
- One implementation of the cap, exercised by a self-test on every validator
  run.

### Negative

- Assertions that consume a not-evaluated probe's output still fail with
  their own messages, so an expiry inflates P2's error count beyond the one
  probe. The summary line names the cause.
- `--foreground` signals pi alone; pi's own SIGTERM handler is what reaps the
  detached children it tracks, best-effort. A probe whose descendants outlive
  the grace leaves them behind.

### Deferred

- Tuning the RPC client's per-request budget instead of the P2 default. The
  client's error messages are better than an expiry, so the default stays
  above its worst case.
