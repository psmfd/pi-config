#!/usr/bin/env bash
#
# test-bump-pi-runtime.sh — offline unit tests for scripts/bump-pi-runtime.sh
# (#449, ADR-0092). Network-free: `gh` is a PATH shim writing fixture
# responses; the script under test runs from a disposable fixture repo so
# write-path assertions never touch the real vendor pin.
#
# Exit codes: 0 all tests pass, 1 any test fails, 2 environment failure.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

pass=0
fail=0
t_ok()  { printf 'OK    [%s] %s\n' "$1" "$2"; pass=$((pass + 1)); }
t_err() { printf 'ERROR [%s] %s\n' "$1" "$2" >&2; fail=$((fail + 1)); }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# --- Fixture repo: minimal tree the script needs ----------------------------
fx="$work/repo"
mkdir -p "$fx/scripts/lib" "$fx/agent/vendor/pi" "$fx/agent/extensions/subagent"
cp "$SCRIPT_DIR/bump-pi-runtime.sh" "$fx/scripts/"
cp "$SCRIPT_DIR/lib/semver-classify.sh" "$fx/scripts/lib/"
cp "$SCRIPT_DIR/lib/fetch-pi-binary.sh" "$fx/scripts/lib/"
printf 'v0.80.6-psmfd.1\n' > "$fx/agent/vendor/pi/VERSION"
printf '%064d  pi-linux-x64-v0.80.6-psmfd.1.tar.gz\n' 0 > "$fx/agent/vendor/pi/CHECKSUMS"
{
  printf '# pi runtime vendor pin\n\n'
  printf '> **Pinned to pi `v0.80.6-psmfd.1`** (source: PSMFD-attested rebuilds on\n'
  printf '> [`psmfd/pi`](https://github.com/psmfd/pi/releases), upstream base `0.80.6`).\n'
} > "$fx/agent/vendor/pi/README.md"
printf '> **Vendored from pi 0.80.6** stub\n' > "$fx/agent/extensions/subagent/README.md"
git -C "$fx" init -q && git -C "$fx" add -A && \
  git -C "$fx" -c user.name=t -c user.email=t@t commit -qm fixture

# --- gh shim: behavior driven by GH_SHIM_MODE --------------------------------
shim="$work/bin"
mkdir -p "$shim"
cat > "$shim/gh" <<'SHIM'
#!/usr/bin/env bash
mode="${GH_SHIM_MODE:-none}"
case "$1 $2" in
  "auth status") exit 0 ;;
  "api repos/psmfd/pi/releases/latest"*) ;;
esac
case "$*" in
  *"releases/latest"*)
    case "$mode" in
      newer)   printf 'v0.80.7-psmfd.1\n'; exit 0 ;;
      current) printf 'v0.80.6-psmfd.1\n'; exit 0 ;;
      apifail) exit 1 ;;
    esac ;;
  "release download"*)
    # Write a fixture SHA256SUMS into the --dir argument.
    dir=""
    prev=""
    for a in "$@"; do [ "$prev" = "--dir" ] && dir="$a"; prev="$a"; done
    [ -n "$dir" ] || exit 1
    case "$mode" in
      attestfail|badsums|attestok|promote)
        if [ "$mode" = badsums ]; then
          printf 'nothexdigest  pi-linux-x64-v0.80.7-psmfd.1.tar.gz\n' > "$dir/SHA256SUMS"
        else
          # All six platform assets (fetch-pi-binary validates the CURRENT
          # platform's entry, so the fixture must be platform-complete) plus
          # the pi-sbom line the script must exclude.
          {
            for p in darwin-arm64 darwin-x64 linux-arm64 linux-x64; do
              printf '%s  pi-%s-v0.80.7-psmfd.1.tar.gz\n' "${SHIM_ARCHIVE_SHA256:-$(printf '%064d' 1)}" "$p"
            done
            for p in windows-arm64 windows-x64; do
              printf '%064d  pi-%s-v0.80.7-psmfd.1.zip\n' 1 "$p"
            done
            printf '%064d  pi-sbom-v0.80.7-psmfd.1.cdx.json\n' 2
          } > "$dir/SHA256SUMS"
        fi
        exit 0 ;;
      *) exit 1 ;;
    esac ;;
  "attestation verify"*)
    case "$mode" in
      attestfail) exit 1 ;;
      *) exit 0 ;;
    esac ;;
esac
# Model a capped compare response omitting subagent paths (#1130).
case "$*" in *'/compare/'*) printf '0\n'; exit 0 ;; esac
exit 1
SHIM
chmod +x "$shim/gh"
run() { PATH="$shim:$PATH" GH_SHIM_MODE="$1" "$fx/scripts/bump-pi-runtime.sh" "${@:2}"; }

# --- Tests -------------------------------------------------------------------

# Argument validation (exit 2 class)
run none --tag v0.80.7-psmfd.1 --latest >/dev/null 2>&1 && t_err args "mutex accepted" || {
  [ $? -eq 2 ] && t_ok args "--tag/--latest mutual exclusion → exit 2" || t_err args "mutex wrong exit"; }
run none >/dev/null 2>&1 && t_err args "no target accepted" || {
  [ $? -eq 2 ] && t_ok args "missing target → exit 2" || t_err args "missing target wrong exit"; }
run none --tag 'v1.0.0;rm -rf /' >/dev/null 2>&1 && t_err taggate "injection tag accepted" || {
  [ $? -eq 2 ] && t_ok taggate "shell-metacharacter tag refused at the regex gate → exit 2" || t_err taggate "bad tag wrong exit"; }
run none --tag v1.0.0 >/dev/null 2>&1 && t_err taggate "plain upstream tag accepted" || {
  [ $? -eq 2 ] && t_ok taggate "plain vX.Y.Z (emergency-rollback shape) refused → exit 2" || t_err taggate "plain tag wrong exit"; }

# Idempotency and downgrade
run none --tag v0.80.6-psmfd.1 >/dev/null 2>&1 && t_ok idem "already-at-target no-op → exit 0" || t_err idem "no-op returned nonzero"
run none --tag v0.80.5-psmfd.1 >/dev/null 2>&1 && t_err downgrade "base downgrade accepted" || {
  [ $? -eq 2 ] && t_ok downgrade "older base refused → exit 2" || t_err downgrade "downgrade wrong exit"; }
# Same-base lower psmfd.N: fixture pin is -psmfd.1, so use a fixture pinned at .2
printf 'v0.80.6-psmfd.2\n' > "$fx/agent/vendor/pi/VERSION"
run none --tag v0.80.6-psmfd.1 >/dev/null 2>&1 && t_err downgrade "psmfd.N downgrade accepted" || {
  [ $? -eq 2 ] && t_ok downgrade "same-base lower -psmfd.N refused → exit 2" || t_err downgrade "psmfd.N downgrade wrong exit"; }
printf 'v0.80.6-psmfd.1\n' > "$fx/agent/vendor/pi/VERSION"

# --check / --latest resolution
run current --latest --check >/dev/null 2>&1 && t_ok check "--check current → exit 0" || t_err check "--check current returned nonzero"
run newer --latest --check >/dev/null 2>&1 && t_err check "--check behind returned 0" || {
  [ $? -eq 1 ] && t_ok check "--check behind → exit 1" || t_err check "--check behind wrong exit"; }
run apifail --latest --check >/dev/null 2>&1 && t_err check "API failure treated as current" || {
  [ $? -eq 2 ] && t_ok check "latest-resolution API failure → exit 2 (never a silent no-drift)" || t_err check "API failure wrong exit"; }

# Attestation hard stop: nothing written
before_v="$(cat "$fx/agent/vendor/pi/VERSION")"
before_c="$(cat "$fx/agent/vendor/pi/CHECKSUMS")"
run attestfail --tag v0.80.7-psmfd.1 >/dev/null 2>&1 && t_err attest "attestation failure did not fail the run" || {
  [ $? -eq 1 ] && t_ok attest "attestation failure → exit 1 (hard stop)" || t_err attest "attestation failure wrong exit"; }
[ "$(cat "$fx/agent/vendor/pi/VERSION")" = "$before_v" ] && [ "$(cat "$fx/agent/vendor/pi/CHECKSUMS")" = "$before_c" ] \
  && t_ok attest "VERSION/CHECKSUMS untouched after attestation failure" \
  || t_err attest "attestation failure left partial writes"

# Checksum-shape gate on the STAGED copy: nothing written
run badsums --tag v0.80.7-psmfd.1 >/dev/null 2>&1 && t_err shape "malformed digests accepted" || {
  [ $? -eq 1 ] && t_ok shape "non-64-hex staged digests → exit 1" || t_err shape "shape gate wrong exit"; }
[ "$(cat "$fx/agent/vendor/pi/VERSION")" = "$before_v" ] \
  && t_ok shape "VERSION untouched after shape failure" \
  || t_err shape "shape failure left partial writes"

# Dirty-tree guard on the scoped file set
printf 'dirty\n' >> "$fx/agent/vendor/pi/CHECKSUMS"
run attestok --tag v0.80.7-psmfd.1 >/dev/null 2>&1 && t_err dirty "dirty target files accepted" || {
  [ $? -eq 2 ] && t_ok dirty "dirty target files refused → exit 2" || t_err dirty "dirty guard wrong exit"; }
git -C "$fx" checkout -q -- agent/vendor/pi/CHECKSUMS

# --- Promote/write path (review finding: previously untested) ----------------
# Stub the composed validators so the test exercises THIS script's
# orchestration (they have their own suites); pre-stage the fetch cache
# (cache hits skip download — #109) so promotion is reachable offline. The
# paired manifest hashes match the target archive despite the older pairing;
# the manifest-regen stub must fire.
for stub in validate-pi-vendor.sh check-ext-ref-drift.sh validate-subagent-drift.sh; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/stub-calls.log"\nexit 0\n' "$stub" "$work" > "$fx/scripts/$stub"
  chmod +x "$fx/scripts/$stub"
done
tree="$work/archive-tree"
mkdir -p "$tree/pi/examples/extensions/subagent"
printf 'index baseline\n' > "$tree/pi/examples/extensions/subagent/index.ts"
printf 'agents baseline\n' > "$tree/pi/examples/extensions/subagent/agents.ts"
node - "$tree" "$fx/agent/extensions/subagent/PATCH_MANIFEST.json" <<'NODE'
const fs = require('node:fs'), crypto = require('node:crypto');
const [tree, output] = process.argv.slice(2);
const trackedFiles = Object.fromEntries(['index.ts', 'agents.ts'].map(name => [name, {
  upstreamSha256: crypto.createHash('sha256').update(fs.readFileSync(`${tree}/pi/examples/extensions/subagent/${name}`, 'utf8').replace(/\r$/gm, '')).digest('hex'),
}]));
fs.writeFileSync(output, JSON.stringify({ manifestVersion: 2, pinnedPiVersion: 'v0.80.6-psmfd.1', upstreamRelativePath: 'examples/extensions/subagent', trackedFiles }));
NODE
git -C "$fx" add -A && git -C "$fx" -c user.name=t -c user.email=t@t commit -qm stubs
fixture_commit="$(git -C "$fx" rev-parse HEAD)"
fxcache="$work/cache/pi_config"
mkdir -p "$fxcache/pi-v0.80.7-psmfd.1/pi" "$fxcache/downloads"
printf '#!/bin/sh\necho 0.80.7\n' > "$fxcache/pi-v0.80.7-psmfd.1/pi/pi"
chmod +x "$fxcache/pi-v0.80.7-psmfd.1/pi/pi"
make_archive() {
  tar -czf "$fxcache/downloads/pi-linux-x64-v0.80.7-psmfd.1.tar.gz" -C "$tree" pi
  SHIM_ARCHIVE_SHA256="$(shasum -a 256 "$fxcache/downloads/pi-linux-x64-v0.80.7-psmfd.1.tar.gz" | awk '{print $1}')"
  export SHIM_ARCHIVE_SHA256
}
make_archive

if PATH="$shim:$PATH" GH_SHIM_MODE=promote XDG_CACHE_HOME="$work/cache" \
    "$fx/scripts/bump-pi-runtime.sh" --tag v0.80.7-psmfd.1 --no-exec-self-test >/dev/null 2>&1; then
  t_ok promote "write path completed → exit 0"
else
  t_err promote "write path failed (exit $?)"
fi
[ "$(cat "$fx/agent/vendor/pi/VERSION")" = "v0.80.7-psmfd.1" ] \
  && t_ok promote "VERSION promoted" || t_err promote "VERSION not promoted"
grep -q 'pi-linux-x64-v0.80.7-psmfd.1.tar.gz' "$fx/agent/vendor/pi/CHECKSUMS" \
  && t_ok promote "CHECKSUMS promoted" || t_err promote "CHECKSUMS not promoted"
grep -q 'pi-sbom' "$fx/agent/vendor/pi/CHECKSUMS" \
  && t_err promote "pi-sbom line leaked into CHECKSUMS" || t_ok promote "pi-sbom excluded from CHECKSUMS"
grep -qF 'Pinned to pi `v0.80.7-psmfd.1`' "$fx/agent/vendor/pi/README.md" \
  && t_ok promote "README pin header rewritten" || t_err promote "README header not rewritten"
grep -q 'upstream base `0.80.7`' "$fx/agent/vendor/pi/README.md" \
  && t_ok promote "README upstream base rewritten" || t_err promote "README base not rewritten"
grep -q '^validate-pi-vendor.sh' "$work/stub-calls.log" \
  && t_ok promote "validate-pi-vendor invoked post-promotion" || t_err promote "validate-pi-vendor not invoked"
grep -q -- '--fix --target extension-deps' "$work/stub-calls.log" \
  && t_ok promote "runtime-coupled pin fix invoked" || t_err promote "coupled-pin fix not invoked"
grep -q -- '--regenerate' "$work/stub-calls.log" \
  && t_ok promote "PATCH_MANIFEST regeneration fired (audit=unchanged, tree clean)" \
  || t_err promote "manifest regeneration did not fire on the pure-pin-refresh path"

# Real CLI orchestration; isolate the composed fetch helper from the network.
# Keep real checksum helpers; override only network/cache acquisition.
cat >> "$fx/scripts/lib/fetch-pi-binary.sh" <<'FETCH'
fetch_pi_binary() {
  local cache=""
  while [ "$#" -gt 0 ]; do
    case "$1" in --cache-dir) cache="$2"; shift 2 ;; *) shift ;; esac
  done
  mkdir -p "$cache/downloads"
  if [ "$cache" != "$AUDIT_CACHE" ]; then
    cp "$AUDIT_CACHE/downloads/"* "$cache/downloads/"
  fi
}
_fpb_self_test() { fetch_pi_binary "$@"; }
FETCH
audit_case() {
  local label="$1" expected="$2" mode="${3:-write}" rc=0
  git -C "$fx" checkout -q "$fixture_commit" -- agent
  case "$label" in
    malformed) printf '{' > "$fx/agent/extensions/subagent/PATCH_MANIFEST.json" ;;
    pairing) printf '> **Vendored from pi 9.0.0** stub\n' > "$fx/agent/extensions/subagent/README.md" ;;
    missing-manifest) rm "$fx/agent/extensions/subagent/PATCH_MANIFEST.json" ;;
  esac
  git -C "$fx" add agent && git -C "$fx" -c user.name=t -c user.email=t@t commit --allow-empty -qm "$label"
  : > "$work/stub-calls.log"
  cp -R "$fx/agent" "$work/agent-before-$label-$mode"
  local args=(--tag v0.80.7-psmfd.1 --no-exec-self-test)
  [ "$mode" = dry ] && args+=(--dry-run)
  PATH="$shim:$PATH" GH_SHIM_MODE=promote XDG_CACHE_HOME="$work/cache" AUDIT_CACHE="$fxcache" \
    "$fx/scripts/bump-pi-runtime.sh" "${args[@]}" > "$work/audit.log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ] && grep -q "audit: $expected" "$work/audit.log"; then
    t_ok "$label-$mode" "audit=$expected"
  else
    t_err "$label-$mode" "wrong status/exit"
  fi
  if [ "$expected" != unchanged ] || [ "$mode" = dry ]; then
    if grep -q -- '--regenerate' "$work/stub-calls.log"; then
      t_err "$label-$mode" "unsafe regeneration invoked"
    elif diff -rq "$work/agent-before-$label-$mode/extensions/subagent" "$fx/agent/extensions/subagent" >/dev/null; then
      t_ok "$label-$mode" "manifest bytes untouched, regeneration not called"
    else
      t_err "$label-$mode" "subagent files changed"
    fi
  else
    if grep -q -- '--regenerate' "$work/stub-calls.log"; then
      t_ok "$label-$mode" "unchanged permits regeneration"
    else
      t_err "$label-$mode" "missing regeneration"
    fi
  fi
  if [ "$mode" = dry ]; then
    if diff -rq "$work/agent-before-$label-$mode" "$fx/agent" >/dev/null; then
      t_ok "$label-$mode" "dry-run repository bytes unchanged"
    else
      t_err "$label-$mode" "dry-run wrote repository"
    fi
  fi
}
printf 'index changed\n' > "$tree/pi/examples/extensions/subagent/index.ts"
make_archive
audit_case truncated changed
audit_case truncated changed dry
printf 'index baseline\r\n' > "$tree/pi/examples/extensions/subagent/index.ts"
make_archive
audit_case crlf unchanged
audit_case crlf unchanged dry
rm "$tree/pi/examples/extensions/subagent/agents.ts"
make_archive
audit_case missing-source unknown
audit_case missing-source unknown dry
printf 'agents baseline\n' > "$tree/pi/examples/extensions/subagent/agents.ts"
make_archive
audit_case malformed unknown
audit_case pairing unknown
audit_case missing-manifest unknown

# Real manifest writer: a poisoned warm cache must not become provenance.
git -C "$fx" checkout -q "$fixture_commit" -- agent
cp "$tree/pi/examples/extensions/subagent/"*.ts "$fx/agent/extensions/subagent/"
git -C "$fx" add agent && git -C "$fx" -c user.name=t -c user.email=t@t commit -qm local-sources
fixture_commit="$(git -C "$fx" rev-parse HEAD)"
cp "$SCRIPT_DIR/validate-subagent-drift.sh" "$fx/scripts/real-validate-subagent-drift.sh"
cat > "$fx/scripts/validate-subagent-drift.sh" <<STUB
#!/usr/bin/env bash
echo "validate-subagent-drift.sh \$*" >> "$work/stub-calls.log"
exec "$fx/scripts/real-validate-subagent-drift.sh" "\$@"
STUB
mkdir -p "$fxcache/pi-v0.80.7-psmfd.1/pi/examples/extensions/subagent"
for name in index.ts agents.ts; do
  printf 'poisoned cache\n' > "$fxcache/pi-v0.80.7-psmfd.1/pi/examples/extensions/subagent/$name"
done
audit_case poisoned-cache unchanged
if node - "$fx/agent/extensions/subagent/PATCH_MANIFEST.json" "$work/agent-before-poisoned-cache-write/extensions/subagent/PATCH_MANIFEST.json" <<'NODE'
const fs = require('node:fs');
const [after, before] = process.argv.slice(2).map(p => JSON.parse(fs.readFileSync(p, 'utf8')));
if (after.pinnedPiVersion !== 'v0.80.7-psmfd.1') process.exit(1);
for (const name of ['index.ts', 'agents.ts']) {
  if (after.trackedFiles[name].upstreamSha256 !== before.trackedFiles[name].upstreamSha256) process.exit(1);
}
NODE
then
  t_ok provenance "real writer retains archive-verified hashes despite poisoned cache"
else
  t_err provenance "real writer recorded unverified cache hashes"
fi

# A validly attested archive from another release must not pass by renaming.
# The shim accepts its attestation; the target checksum still binds the old bytes.
printf 'different release package\n' > "$tree/pi/release-marker"
tar -czf "$fxcache/downloads/pi-linux-x64-v0.80.7-psmfd.1.tar.gz" -C "$tree" pi
for mode in write dry; do
  git -C "$fx" checkout -q "$fixture_commit" -- agent
  git -C "$fx" -c user.name=t -c user.email=t@t commit --allow-empty -qm archive-substitution
  cp -R "$fx/agent" "$work/before-substitution-$mode"
  : > "$work/stub-calls.log"
  args=(--tag v0.80.7-psmfd.1 --no-exec-self-test)
  [ "$mode" = dry ] && args+=(--dry-run)
  rc=0
  PATH="$shim:$PATH" GH_SHIM_MODE=promote XDG_CACHE_HOME="$work/cache" AUDIT_CACHE="$fxcache" \
    "$fx/scripts/bump-pi-runtime.sh" "${args[@]}" > "$work/substitution-$mode.log" 2>&1 || rc=$?
  if [ "$rc" -eq 1 ] && grep -q 'ERROR \[checksum-archive\]' "$work/substitution-$mode.log"; then
    t_ok "substitution-$mode" "target checksum rejects attested wrong-release bytes"
  else
    t_err "substitution-$mode" "wrong-release archive not rejected by checksum gate"
  fi
  if diff -rq "$work/before-substitution-$mode" "$fx/agent" >/dev/null && [ ! -s "$work/stub-calls.log" ]; then
    t_ok "substitution-$mode" "no repository writes or post-promotion validators"
  else
    t_err "substitution-$mode" "archive substitution reached promotion"
  fi
done

printf '==================================\n'
if [ "$fail" -eq 0 ]; then
  printf 'PASS — %d test(s), 0 failure(s)\n' "$pass"
  exit 0
fi
printf 'FAIL — %d test(s), %d failure(s)\n' "$pass" "$fail"
exit 1
