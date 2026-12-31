---
status: Accepted
date: 2026-09-08
---

# ADR-0160: ship the final mutation boundary as a full-manifest installed generation

- **Status:** Accepted
- **Date:** 2026-09-08
- **Supersedes:** [ADR-0158](0158-manifest-carried-vendored-runtime-generation.md)
- **Extends:** [ADR-0157](0157-provenance-checked-final-expertise-mutation-executors.md), [ADR-0159](0159-code-owned-native-policy-pins-pi-executable-digest.md)
- **Related:** [#4](https://github.com/psmfd/pi-config/issues/4), #1102, #1105, [`notes/local-expertise-provider-plan.md`](../notes/local-expertise-provider-plan.md)

## Context and problem statement

ADR-0158's schema-v1 runtime generation contains one sqlite-vec library. Its
generation suffix binds only that first file's digest, so it cannot identify the
multi-file P5 closure. Its selector has no migration rule, and the P3 installer
keeps every old generation while P4 requires exactly one. The defects tracked by
issues #1102 and #1105 make a second generation unsafe until both are resolved.

ADR-0157 also requires final `write`, `edit`, and `bash` executors whose changing
operations run behind an installed, digest-attested Landlock boundary. A generic
interpreter would add an unbounded runtime/import closure to the worker. The
existing rollout wrapper accepts advisory states, configured grants, launcher
overrides, and an operator bypass, none of which is suitable for protected local
mutation.

## Decision outcome

### Schema-v2 full-manifest identity and migration

Add manifest schema v2 while retaining schema v1 as trusted migration input. A
v2 generation has the form
`v2-linux-arm64-expertise-runtime-<12 hex>`. Its suffix is the SHA-256 prefix of
the canonical complete manifest after removing only the `generation` field.
This avoids a self-referential digest while binding platform, compatibility,
source, every payload path, archive path, digest, size, mode, role, and version.
The selector schema matches the selected manifest schema and continues to bind
the canonical complete manifest digest.

The installer validates an existing trusted v1 selector and generation before
publishing v2. It then selects v2 atomically, validates it again, and removes
every superseded trusted generation under the install lock. Pruning never runs
before successful selection. Unknown generation entries fail closed. This
resolves #1102 and #1105 and preserves one closed selected generation for P4.

### Closed first-party bundle

The v2 manifest carries one repository source archive containing exactly:

- sqlite-vec `v0.1.9`;
- vendored static `landlock-run` `0.1.1`;
- a static Linux ARM64 mutation worker;
- a static pidfd signal helper for stable shell escalation;
- a strict shell wrapper; and
- the P5 boundary/shared modules plus hashline-edit's complete runtime source,
  prompts, and vendored runtime dependencies as attested projections.

The committed archive is both the production source and the offline required-test
fixture. This differs from ADR-0158's third-party archive-only rule and is why
this ADR supersedes it. `build-bundle.sh` rebuilds it deterministically on the
candidate target, verifies the extracted launcher digest, compiles the worker
with warnings as errors, copies the closed active extension projections, and regenerates
the v2 manifest. The manifest remains the installed inventory authority.

Pi still discovers extension source from the trusted user configuration checkout.
The runtime compares every active boundary/hashline projection to the installed
manifest copy, pins the pi executable/Bun tuple, and rejects grants overlapping
the active extension root, resolved dependency tree, pi cache, or expertise roots.
The installed copies attest the implementation projection; `sourceInfo` remains
provenance, not a signature. P6 retains production discovery, reload/collision,
and protected-root canaries.

### Bounded final executors

The worker is a static C executable with one protocol operation:
`atomic-write <relative-path>`, with content on stdin. It has no shell,
subprocess, database, native-loader, credential, or arbitrary filesystem API.
It opens the workspace grant root, walks path components with no-follow
descriptor-relative calls, creates only missing target directories, refuses
mount crossings and non-regular or multiply linked targets, rechecks an existing
target before replacement, writes and fsyncs a private temporary file, preserves
an existing file's mode, atomically renames, fsyncs the directory, and removes
temporary state on refusal or handled pre-commit termination. Signals are blocked
across rename, directory fsync, and the cleanup-state transition. Once renamed,
every post-publication path reports a committed outcome; the caller does not
force-kill the trusted finite worker and accepts exit-0 commit-wins cancellation.

The pi process computes edit content and validates ordinary tool contracts, but
P5 worker mode owns every final `write` and `edit` filesystem change. Once any
v2 generation exists, hashline-edit fails closed through P5 instead of falling
back to in-process mutation. The protected `write` definition is recreated per
call with the current `ctx.cwd`, preserving the pinned built-in contract and
propagating cancellation to the worker. Hashline's selected edit definition enters
the same backend; after activation its off-switch keeps a refusing edit owner.

The strict `bash` wrapper derives its launcher only from its own installed
directory, requires a full probe on every call, and accepts only explicit
workspace and scratch grants. It never reads `shellPath`, `PATH`, project
configuration, rollout mode, launcher overrides, extra grants, or bypasses.
In v4, the executor starts isolated system Python 3 as a per-command Linux
child subreaper. It passes the wrapper an argv array and waits for adopted
descendants, including detached background jobs. Missing subreaper support
prevents command execution. Output still streams through pi's bounded
accumulator with the session environment and timeout preserved. Cancellation
closes inherited output streams and sends TERM to the captured tree.
After the grace period the executor refreshes the tree and passes each
descendant PID and start time to the installed helper. A two-second alarm
bounds the reaper's wait if signaling fails. Cleanup of concurrent forks
or processes that cannot be signaled remains best effort. The helper opens a pidfd first, checks start time afterward,
and sends SIGKILL only with `pidfd_send_signal`, so PID reuse cannot redirect it.
`auto`, `advisory`, `off`,
partial/unusable probe, unsupported platform, `PI_EXPERTISE_MUTATION_BOUNDARY=0`,
`PI_HASHLINE_EDIT=0`, or `SKIP_BASH_CONFINEMENT=1` leaves protected readiness
unavailable without exposing built-in mutation owners after activation.

### Readiness and phase boundary

On a fresh P5 install, the installer stages the complete runtime in a
private sibling directory. One rename publishes the validated selector and
generation together. An interruption before that rename leaves the active
path absent. An existing damaged root still fails closed. An interruption
after the rename leaves the schema-v2 selector as activation evidence even
if the marker has yet to be written. Both the runtime and its marker must
remain inside the trusted home. Concurrent first installers lock the
private parent until the published tree supplies its own install lock.

For migration of an existing v1 runtime, the visible v2 generation itself
remains activation evidence as specified above. An interruption between
generation publication and selector replacement therefore blocks edits
until a successful retry. This preserves refusal on ambiguous damage.

A persistent private activation marker is written only after atomic schema-v2
selection. Before activation the extension is inert. After activation it keeps
refusing `write`, `edit`, and `bash` owners present even if installed state or an
off-switch invalidates readiness, preventing fallback to built-in executors.
Session start increments a lifecycle generation, revokes old readiness, runs the
complete generation/projection/compatibility/Landlock preflight, and then arms the
new generation. Shutdown revokes it. Every execution repeats the preflight and
canonicalizes each random per-operation grant, rejecting symlink, mount, inode,
ancestor/descendant, active-source, dependency-cache, and protected-root overlap.

P5 proves component behavior and controlled installed-pi workspace integration.
P6 still owns fresh real-entry protected-root canaries for direct, relative,
missing-leaf, alias, interpreter, subprocess, reload, collision, and race paths.
P5 does not open a production local store or enable local expertise mutation.

## Considered options

### Extend schema v1 and keep first-file identity

Rejected. Any changed non-first payload could retain the same directory name,
and selector migration and P4 inventory would remain contradictory.

### Keep old generations after selecting v2

Rejected. P4 intentionally treats the generations directory as closed. A
selected generation is not sufficient if stale executable closure remains
beside it.

### Use a JavaScript, Python, or shell mutation worker

Rejected. Each adds an interpreter, standard library, import resolver, and
runtime files to the trusted executable closure. The small static worker exposes
a narrower protocol and dependency set.

### Reuse the advisory bash wrapper

Rejected. Its configurable launcher, grants, rollout state, and bypass are valid
for ordinary operator use but cannot establish the strict protected-mutation
readiness required by ADR-0157.

### Use full-manifest v2, a static bounded worker, and a separate strict wrapper

Chosen. It closes the generation identity and inventory defects while keeping
final filesystem mutation in a small kernel-confined child.

## Consequences

### Positive

- The generation name now identifies every security-critical payload and field.
- Existing v1 installations migrate atomically and end with one closed v2 tree.
- Final file replacement leaves the pi process and enters a short-lived Landlock
  child with one workspace grant.
- Strict shell execution no longer depends on ambient shell or rollout settings.
- P5 ownership, disk-state, and guard-mutation evidence is a required validation
  stage.

### Negative

- The checked-in first-party binary bundle is larger and target-specific.
- Any boundary-source, worker, wrapper, launcher, native, pi, Bun, or SQLite
  change regenerates the manifest identity and P4 policy digests together.
- Linux ARM64 remains the only production candidate.
- The extension projection in the trusted user checkout remains a same-user
  residual; P6 must verify effective provenance and disk behavior after reload.

### Deferred

- P6 real installed-pi protected-root and race canaries;
- Linux x64, macOS, and Windows confinement;
- read and ambient-credential confinement;
- stronger isolation from arbitrary same-user or in-process code; and
- provider/store mutation activation in later A2/A4-A8 phases.
