# P5 final mutation-boundary fixture

Controlled A2/P5 inputs for `scripts/test-p5-final-mutation-boundary.sh` and ADR-0160.

- `mutation-worker.c`: static Linux worker with one `atomic-write <relative-path>` operation. Content arrives on stdin. It uses descriptor-relative no-follow traversal, same-device checks, one-link enforcement, final target recheck, fsync, atomic rename, and refusal/handled-signal cleanup. It has no subprocess or shell operation.
- `pidfd-signal.c`: static narrow escalation helper. It opens a stable pidfd before checking the captured `/proc` start time and sends only SIGTERM/SIGKILL with `pidfd_send_signal`.
- `strict-bash.sh`: installed wrapper that derives only its sibling `landlock-run`, requires a full probe, and accepts one workspace plus one scratch grant. No rollout mode, PATH lookup, launcher override, extra grants, or bypass exists.
- `probe-extension.mjs`: controlled explicit-load pi workspace probe. It records effective owner provenance, invokes the exact registered write/edit/bash definitions, checks session-env and timeout behavior, and snapshots retained owners under off-switches. It makes no protected-root attempt; P6 owns production discovery and those canaries.
- `expertise-runtime-linux-arm64-v<N>.tar.gz`: deterministic checked-in production/fixture bundles pinned by `linux-arm64-v<N>.json`. v4 (pi `v0.85.1-psmfd.1`) is the selected generation; the suite migrates through v2 and v3 before installing v4.
- `build-bundle.sh <N>`: maintainer-only ARM64 build entry for the next generation. It validates the launcher, compiles both static helpers, copies the boundary/shared and complete hashline runtime projection closure, emits a deterministic archive, and regenerates the manifest identity with the compatibility tuple read from `agent/vendor/pi/VERSION` plus explicit `P5_BUNDLE_BUN`/`P5_BUNDLE_SQLITE`. It refuses to rebuild a manifest or bundle that git already tracks; only an untracked build in progress can be rebuilt.

The required suite verifies disk state after every accepted/refused operation. Guard
mutations cover full-manifest identity, pruning, hard-link and commit-window
enforcement, strict/write Landlock routing, pidfd-open/send ordering, and absence
of raw PID/process-group SIGKILL.

## Native rebuild prerequisites

Both build and validation use `${CC:-aarch64-linux-gnu-gcc}` and the same
`check-toolchain.sh` preflight. Use Debian GCC 14.2.0-19 for aarch64-linux-gnu
and the static `libc.a` from Debian arm64 `libc6-dev` version
`2.41-12+deb13u3`. The preflight hashes the archive selected by the
compiler. With binutils 2.44-3, both helpers matched v4 byte for byte
with this package and differed with `2.41-12+deb13u5`.

For an isolated rebuild, verify the Debian snapshot for 2026-09-09 and
the arm64 package against its signed package index. The package SHA-256
is `b2d2660900bd0bfe110b485532367774589d86d2e57b4ed74d8f06e3208a6959`.
Extract it into a private directory with `dpkg-deb -x`. Set `CC` to the
path of a wrapper that passes the following options to
`aarch64-linux-gnu-gcc` before forwarding all arguments. Here `root`
is the absolute extraction directory.

```bash
exec aarch64-linux-gnu-gcc -B"$root/usr/lib/aarch64-linux-gnu/" \
  -isystem "$root/usr/include/aarch64-linux-gnu" -isystem "$root/usr/include" "$@"
```

Keep the host toolchain unchanged. A preflight mismatch is an environment
error (exit 2). Both executable digest checks remain mandatory. Investigate
linker, header and source differences if a rebuild still fails. Never
replace a released generation to make a test pass.
