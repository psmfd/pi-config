# Expertise runtime generation

This manifest-carried surface installs the Linux ARM64 runtime and final mutation boundary required by A2/P3-P5. ADR-0160 supersedes ADR-0158 for schema v2.

## Shipped manifests

- `linux-arm64-v1.json`: trusted migration input containing sqlite-vec `v0.1.9` only. Its schema-v1 generation suffix binds the first installed-file digest.
- `linux-arm64-v2.json`: the first P5 generation (trusted migration input) containing sqlite-vec, static `landlock-run` `0.1.1`, the static bounded mutation worker, strict bash wrapper, and the boundary/hashline runtime projection closure. Its suffix binds the canonical full manifest with only `generation` omitted.
- `linux-arm64-v3.json`: migration input with the same payload set rebuilt for pi `v0.85.1-psmfd.1`; only the projected boundary policy module and the compatibility tuple changed.
- `linux-arm64-v4.json` qualifies the workspace override hint and uses isolated system Python 3 (`/usr/bin/python3 -I -S`) as a Linux child subreaper for P5 bash. Background descendants now count toward the operation lifetime even after closing their output. Timeout and cancellation close inherited pipes and signal adopted children. Missing subreaper support prevents shell execution. All native payloads are byte-identical to v3.

v1 and v2 carry the pi `v0.84.2-psmfd.1`, Bun `1.3.10`, and SQLite `3.51.2` compatibility tuple; v3 and v4 carry pi `v0.85.1-psmfd.1` with the same Bun and SQLite versions. P4 enforces the selected tuple and the code-owned pi executable/ELF policy.

## Installer

`scripts/install-expertise-runtime.py`, wrapped by `scripts/install-expertise-runtime.sh`:

1. loads every `linux-arm64-v<N>.json` as the trusted migration set and targets the highest version;
2. validates the passwd-derived home, prohibited repository/cache roots, owner, modes, links, and path ancestry;
3. acquires schema v1 from its digest-addressed upstream archive cache, or schema v2 from the exact checked-in repository bundle;
4. extracts only regular members in the closed manifest inventory through no-follow exclusive files;
5. validates every installed path, size, mode, link count, digest, and the canonical installed manifest;
6. publishes the private generation and selector atomically under the install lock;
7. writes the persistent private P5 activation marker after v2 selection; and
8. prunes every superseded trusted generation and revalidates the one remaining tree.

The selector schema matches its manifest schema and binds the canonical full manifest SHA-256. Interrupted staging stays inert; interrupted publication is validated before a later selection. Unknown generation inventory fails closed.

Production installation uses:

```bash
scripts/install-expertise-runtime.sh
scripts/install-expertise-runtime.sh --check-manifest
```

The production entry exposes no root, platform, manifest, archive, or source override. Exit codes are 0 success/revalidation, 1 classified refusal, 2 configuration/environment failure, and 3 unexpected filesystem failure.

## Schema-v2 bundle

`scripts/fixtures/p5-final-mutation-boundary/expertise-runtime-linux-arm64-v<N>.tar.gz` is the checked-in production source and offline test fixture for `linux-arm64-v<N>.json`; superseded bundles stay checked in as migration fixtures. `build-bundle.sh <N>` builds the next one on Linux ARM64 from:

- the P3 sqlite-vec archive;
- the exact installed `landlock-run` binary after checking its extracted digest;
- `mutation-worker.c` and `pidfd-signal.c` compiled as static ARM64 executables
  with warnings as errors;
- `strict-bash.sh`; and
- the boundary/shared modules and hashline-edit's runtime source, prompts, and
  vendored runtime dependencies.

Rebuilding changes the bundle digest, full-manifest generation identity, canonical manifest/selector digests, and therefore `PRODUCTION_NATIVE_POLICY` and the P5 policy constant in `agent/extensions/shared/expertise-mutation-boundary.ts` (which is itself projected into the bundle, so update it first). Update them as one change; the `policy_generation_structure` leg of `scripts/test-p4-native-preflight.sh` fails when any of them drifts, including a repo edit to a projected extension source without a rebuild. Never edit a shipped manifest in place after release; `build-bundle.sh` refuses a `linux-arm64-v<N>.json` or bundle that git already tracks, and takes the embedded Bun and SQLite versions only as explicit `P5_BUNDLE_BUN`/`P5_BUNDLE_SQLITE` inputs. Add `linux-arm64-v<N+1>.json` and retain older manifests as selector-migration inputs until every supported installation has advanced.

Schema-v2 requires exactly one `native-library`, `worker`, `signal-helper`,
`wrapper`, and `launcher` role. Extension/data roles may repeat. Executable roles
require mode `0700`; other payloads require `0600`. Paths are unique normalized
POSIX relatives.

## P4 and P5 checks

`agent/extensions/shared/expertise-native-runtime.ts` independently checks the exact selected schema-v2 generation tree, selector/manifest hashes, sqlite-vec bytes and ELF/ABI profile, pi executable digest, and live pi/Bun/SQLite/glibc tuple before its one private load.

`agent/extensions/shared/expertise-mutation-boundary.ts` revalidates the exact
root/generation inventories, every schema-v2 payload, active source projections, runtime
tuple, full probe, and canonical disjoint grants before readiness and every
mutation. After activation, invalid/off-switch state retains refusing owners rather
than exposing built-ins. The worker exposes only descriptor-relative atomic
replacement beneath one workspace root and uses commit-wins cancellation after
publication. The strict wrapper accepts no ambient launcher, rollout, extra-grant,
or bypass selection. Shell SIGKILL escalation uses only the manifest-attested
pidfd helper after pidfd-first start-time identity verification.

Required stages:

- `9b-p3`: portable schema-v1 installer regression coverage;
- `9b-p4`: native policy and loader-free rejection legs, plus candidate-host production load legs;
- `9b-p5`: schema migration/pruning, full-manifest identity, worker/wrapper disk effects, and controlled installed-pi final-owner integration; and
- guard-mutation verification proving generation, worker, Landlock routing,
  commit-window, and pidfd/helper-only escalation guards go red.

P6 still owns fresh protected-root alias, reload, collision, and race canaries. P5 does not activate a local expertise store.

## Trust and licensing

The generation is digest-attested and inaccessible to supported final executors, not immutable against the operating user or arbitrary in-process code. Landlock confines child writes, not reads or ambient credentials. Same-user replacement and the native pathname reopen race remain explicit residuals.

sqlite-vec is used under MIT from its Apache-2.0/MIT dual license. `landlock-run` is BSD-3-Clause and remains pinned by `agent/vendor/landlock-run/`.
