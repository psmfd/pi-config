#!/usr/bin/env bash
# A2/P5 final mutation-boundary component and controlled integration tests.
#
# Installed-pi probes take stdin from /dev/null and run under the shared
# wall-clock cap from scripts/lib/probe-cap.sh (ADR-0164; the cap and its
# rationale first landed here under #1152). P5_PROBE_TIMEOUT (default 120 s)
# and PROBE_CAP_GRACE tune it; GNU timeout is required only on the Linux ARM64
# candidate host, the only place these probes run. A systemic hang costs at
# most two caps plus the kill grace (the first probe and the first off-switch
# probe; the rest are skipped). On expiry the leg fails with the probe's
# captured output; P5_KEEP_SCRATCH=1 retains the scratch tree for inspection.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=scripts/lib/probe-cap.sh
. "$repo_root/scripts/lib/probe-cap.sh"
implementation="$repo_root/scripts/install-expertise-runtime.py"
driver="$repo_root/scripts/fixtures/p3-expertise-runtime/install-test-driver.py"
manifest_v1="$repo_root/agent/vendor/expertise-runtime/linux-arm64-v1.json"
manifest_v2="$repo_root/agent/vendor/expertise-runtime/linux-arm64-v2.json"
archive_v1="$repo_root/scripts/fixtures/p3-expertise-runtime/sqlite-vec-0.1.9-loadable-linux-aarch64.tar.gz"
archive_v2="$repo_root/scripts/fixtures/p5-final-mutation-boundary/expertise-runtime-linux-arm64-v2.tar.gz"
manifest_v3="$repo_root/agent/vendor/expertise-runtime/linux-arm64-v3.json"
manifest_v4="$repo_root/agent/vendor/expertise-runtime/linux-arm64-v4.json"
archive_v3="$repo_root/scripts/fixtures/p5-final-mutation-boundary/expertise-runtime-linux-arm64-v3.tar.gz"
archive_v4="$repo_root/scripts/fixtures/p5-final-mutation-boundary/expertise-runtime-linux-arm64-v4.tar.gz"
worker_source="$repo_root/scripts/fixtures/p5-final-mutation-boundary/mutation-worker.c"
signal_source="$repo_root/scripts/fixtures/p5-final-mutation-boundary/pidfd-signal.c"
wrapper_source="$repo_root/scripts/fixtures/p5-final-mutation-boundary/strict-bash.sh"
probe_extension="$repo_root/scripts/fixtures/p5-final-mutation-boundary/probe-extension.mjs"
pi_version="$(head -n 1 "$repo_root/agent/vendor/pi/VERSION" | tr -d '[:space:]')"
wrapper_digest="$(jq -r '.files[] | select(.path == "bin/strict-bash") | .sha256' "$manifest_v4")"
pi_bin="${PI_BIN:-$HOME/.cache/pi_config/pi-$pi_version/pi/pi}"
errors=0 warnings=0 legs=0 scratch=""

ok() { legs=$((legs + 1)); printf 'OK    [%s] %s\n' "$1" "$2"; }
fail() { legs=$((legs + 1)); errors=$((errors + 1)); printf 'ERROR [%s] %s\nnot ok 1 - %s\n' "$1" "$2" "$1" >&2; }
skip() { legs=$((legs + 1)); printf 'SKIP  [%s] %s\n' "$1" "$2"; }
# fail_untapped: a leg that failed because the cap expired. It counts as a leg
# and an error but omits the `not ok 1 - <leg>` token that
# scripts/verify-guard-mutations.sh matches, so a hang can never impersonate a
# guard detection (#1155).
fail_untapped() { legs=$((legs + 1)); errors=$((errors + 1)); printf 'ERROR [%s] %s\n' "$1" "$2" >&2; }
# run_capped_probe <name> <env-assignment>...: one installed-pi probe in the
# workspace, stdin from /dev/null, under the cap (PROBE_CAP_PREFIX from
# scripts/lib/probe-cap.sh, spliced before env), captured to
# $scratch/<name>.*; sets status and probe_elapsed. The subshell exits normally
# after the probe so bash's job-control "Killed" line lands in the captured
# stderr, never in the harness output.
run_capped_probe() {
  probe_name="$1"; shift
  status=0; probe_started=$SECONDS
  # shellcheck disable=SC2086  # deliberate: the cap prefix is a validated word list
  (cd "$probe_workspace" && $PROBE_CAP_PREFIX env "$@" PI_OFFLINE=1 PI_P5_TEST_PROBE=1 \
    "$pi_bin" --mode json --no-session \
    -e "$edit_source" \
    -e "$boundary_source" \
    -e "$probe_extension" '/p5-probe'; exit $?) </dev/null >"$scratch/$probe_name.stdout" 2>"$scratch/$probe_name.stderr" || status=$?
  probe_elapsed=$((SECONDS - probe_started))
}
env_error() { printf 'ERROR [env] %s\n' "$1" >&2; exit 2; }
finish() {
  printf '%s\n' '=================================='
  if [ "$errors" -eq 0 ]; then
    printf 'PASS — 0 errors, %d warnings, %d legs\n' "$warnings" "$legs"
    exit 0
  fi
  printf 'FAIL — %d errors, %d warnings, %d legs\n' "$errors" "$warnings" "$legs"
  exit 1
}
cleanup() {
  [ -n "$scratch" ] || return 0
  if [ "${P5_KEEP_SCRATCH:-0}" = "1" ]; then
    printf 'INFO  scratch retained (P5_KEEP_SCRATCH=1): %s\n' "$scratch"
    return 0
  fi
  rm -rf -- "$scratch" || printf 'WARN  [cleanup] scratch removal incomplete: %s\n' "$scratch" >&2
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for tool in python3 jq tar; do command -v "$tool" >/dev/null 2>&1 || env_error "required tool unavailable: $tool"; done
if command -v sha256sum >/dev/null 2>&1; then
  digest_tool=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
  digest_tool=(shasum -a 256)
elif command -v openssl >/dev/null 2>&1; then
  digest_tool=(openssl dgst -sha256 -r)
else
  env_error "required tool unavailable: sha256sum, shasum or openssl"
fi
for file in "$implementation" "$driver" "$manifest_v1" "$manifest_v2" "$manifest_v3" "$manifest_v4" "$archive_v1" "$archive_v2" "$archive_v3" "$archive_v4" "$worker_source" "$signal_source" "$wrapper_source" "$probe_extension"; do
  [ -f "$file" ] || env_error "required P5 input missing: $file"
done

test_parent="${P5_TEST_ROOT:-$HOME/.cache/pi_config/p5-tests}"
mkdir -p "$test_parent" || env_error "cannot create trusted P5 test parent"
chmod 700 "$test_parent" || env_error "cannot secure trusted P5 test parent"
test_parent="$(cd "$test_parent" && pwd -P)" || env_error "test parent is not enterable"
scratch="$(mktemp -d "$test_parent/pi-config-p5.XXXXXXXX")" || env_error "mktemp failed"
scratch="$(cd "$scratch" && pwd -P)" || env_error "scratch is not enterable"
chmod 700 "$scratch"
home="$scratch/home"
mkdir -m 700 "$home"
printf 'test-only\n' >"$home/.p3-runtime-test-root"
chmod 600 "$home/.p3-runtime-test-root"
cp "$archive_v1" "$home/v1.tar.gz"
cp "$archive_v2" "$home/v2.tar.gz"
cp "$archive_v3" "$home/v3.tar.gz"
cp "$archive_v4" "$home/v4.tar.gz"
chmod 600 "$home/v1.tar.gz" "$home/v2.tar.gz" "$home/v3.tar.gz" "$home/v4.tar.gz"
run_install() {
  local manifest=$1 archive=$2
  HOME="$home" python3 "$driver" --implementation "$implementation" \
    --manifest "$manifest" --trusted-manifest "$manifest_v1" --trusted-manifest "$manifest_v2" --trusted-manifest "$manifest_v3" --trusted-manifest "$manifest_v4" \
    --archive "$archive" --root "$root" --test-platform linux-arm64
}

# Neither an interrupted initial generation nor an invalid root should
# publish state that the editor interprets as persistent activation.
root="$home/initial/runtime"
for point in after-stage after-publish; do
  if HOME="$home" python3 "$driver" --implementation "$implementation" \
      --manifest "$manifest_v4" --archive "$home/v4.tar.gz" --root "$root" \
      --test-platform linux-arm64 --failpoint "$point" >"$scratch/$point.log" 2>&1 \
    || ! grep -q 'test failpoint' "$scratch/$point.log" \
    || [ -e "$root" ] || [ -e "$home/initial/mutation-boundary-required" ]; then
    fail initial_install "first install exposed state or missed $point"
  else
    ok initial_install "no visible runtime or marker at $point"
  fi
done
run_install "$manifest_v4" "$home/v4.tar.gz" >"$scratch/first.log" 2>&1 &
first=$!
run_install "$manifest_v4" "$home/v4.tar.gz" >"$scratch/second.log" 2>&1 &
second=$!
first_status=0 second_status=0
wait "$first" || first_status=$?
wait "$second" || second_status=$?
if [ "$first_status" -eq 0 ] && [ "$second_status" -eq 0 ] \
  && [ -f "$root/current-generation" ] && [ -f "$home/initial/mutation-boundary-required" ]; then
  ok first_selection "both concurrent first installs accept one selection and marker"
else
  fail first_selection "first v4 selection failed"
fi
root="$home/runtime"
if HOME="$home" python3 "$driver" --implementation "$implementation" \
    --manifest "$manifest_v4" --archive "$home/v4.tar.gz" --root "$home" \
    --test-platform linux-arm64 >"$scratch/equal.log" 2>&1 \
  || ! grep -q 'under the trusted user home' "$scratch/equal.log" \
  || [ -e "$scratch/mutation-boundary-required" ] || [ -e "$home/install.lock" ]; then
  fail anchor_parent "installer did not reject the home as a runtime root before writes"
else
  ok anchor_parent "the activation marker must remain under the trusted home"
fi

if ! run_install "$manifest_v1" "$home/v1.tar.gz" >"$scratch/install-v1.out" 2>&1; then
  fail v1_install "installer rejected the v1 fixture (see $scratch/install-v1.out)"
  sed -n '1,30p' "$scratch/install-v1.out" >&2
  root="$home/recovery"
elif HOME="$home" python3 "$driver" --implementation "$implementation" \
    --manifest "$manifest_v2" --trusted-manifest "$manifest_v1" --trusted-manifest "$manifest_v2" \
    --archive "$home/v2.tar.gz" --root "$root" --test-platform linux-arm64 \
    --failpoint after-publish >"$scratch/migration.log" 2>&1 \
  || ! grep -q 'test failpoint' "$scratch/migration.log" \
  || [ "$(jq -r .schemaVersion "$root/current-generation")" != 1 ] \
  || [ ! -d "$root/generations/$(jq -r .generation "$manifest_v2")" ]; then
  fail interrupted_migration "expected v1 selection and visible v2 activation evidence"
else
  ok interrupted_migration "published v2 generation keeps edits fail-closed pending retry"
fi
if run_install "$manifest_v2" "$home/v2.tar.gz" >"$scratch/install-v2.out" 2>&1 \
  && run_install "$manifest_v3" "$home/v3.tar.gz" >"$scratch/install-v3.out" 2>&1 \
  && run_install "$manifest_v4" "$home/v4.tar.gz" >"$scratch/install-v4.out" 2>&1; then
  generation="$(jq -r .generation "$manifest_v4")"
  selected="$(jq -r .generation "$root/current-generation")"
  count="$(find "$root/generations" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
  if [ "$selected" = "$generation" ] && [ "$count" -eq 1 ] \
    && [ "$(cat "$root/../mutation-boundary-required")" = "$generation" ] \
    && [ ! -d "$root/generations/$(jq -r .generation "$manifest_v1")" ] \
    && [ ! -d "$root/generations/$(jq -r .generation "$manifest_v2")" ]; then
    ok selector_migration "v4 selected and all superseded generations pruned"
  else
    fail selector_migration "v4 selection/pruning state is incorrect"
  fi
else
  fail selector_migration "installer rejected a migration fixture (see $scratch/install-v*.out)"
  sed -n '1,30p' "$scratch"/install-v*.out >&2
  finish  # Remaining checks require the installed v4 generation.
fi

generation_path="$root/generations/$generation"
worker="$generation_path/bin/mutation-worker"
signal_helper="$generation_path/bin/pidfd-signal"
launcher="$generation_path/bin/landlock-run"
wrapper="$generation_path/bin/strict-bash"
manifest_digest="$("${digest_tool[@]}" "$generation_path/manifest.json" | awk '{print $1}')"
if [ "$(jq -r .schemaVersion "$root/current-generation")" = 2 ] \
  && [ "$(jq -r .manifestSha256 "$root/current-generation")" = "$manifest_digest" ] \
  && [ -x "$worker" ] && [ -x "$signal_helper" ] && [ -x "$launcher" ] && [ -x "$wrapper" ]; then
  ok closed_generation "selector v2 binds the complete installed executable generation"
else
  fail closed_generation "installed generation or selector contract is incomplete"
fi

identity="$(python3 - "$manifest_v4" <<'PY'
import hashlib,json,sys
value=json.load(open(sys.argv[1])); generation=value.pop('generation')
raw=(json.dumps(value,sort_keys=True,separators=(',',':'))+'\n').encode()
print(hashlib.sha256(raw).hexdigest()[:12], generation.rsplit('-',1)[-1])
PY
)"
if [ "${identity% *}" = "${identity#* }" ]; then
  ok full_manifest_identity "generation suffix is the canonical full-manifest identity"
else
  fail full_manifest_identity "generation suffix does not bind the full manifest"
fi

mkdir -m 700 "$home/bad-identity"
python3 - "$manifest_v4" "$home/bad-identity/manifest.json" <<'PY'
import json,sys
value=json.load(open(sys.argv[1]))
suffix=value["generation"][-12:]
value["generation"]=value["generation"][:-12]+("0" if suffix[0] != "0" else "1")+suffix[1:]
json.dump(value,open(sys.argv[2],"w"),indent=2); open(sys.argv[2],"a").write("\n")
PY
status=0
HOME="$home" python3 "$driver" --implementation "$implementation" --manifest "$home/bad-identity/manifest.json" \
  --archive "$home/v2.tar.gz" --root "$home/bad-identity-runtime" --test-platform linux-arm64 \
  >"$scratch/bad-identity.out" 2>&1 || status=$?
if [ "$status" -eq 2 ] && grep -q 'manifest generation does not bind the full manifest' "$scratch/bad-identity.out"; then
  ok manifest_identity_refusal "installer refused a schema-v2 generation name not bound to the full manifest"
else
  fail manifest_identity_refusal "installer accepted a generation name with the wrong full-manifest identity"
fi

if grep -Fq 'runProcess(runtime.launcherPath, ["--ro", "/", "--rw", workspace, "--", runtime.workerPath' \
  "$repo_root/agent/extensions/shared/expertise-mutation-boundary.ts"; then
  ok write_worker_landlock_structure "write worker is invoked only behind the attested generation-local launcher"
else
  fail write_worker_landlock_structure "write worker launcher boundary is missing"
fi

# Portable structural legs for the worker/wrapper guards. The behavioural legs
# below run only on Linux ARM64, so these pin the guard source text on every
# host, the same shape as P4's *_structure legs, and are what
# scripts/guard-mutations.json names for the three fixture-source mutations.
# They are source-text claims: the behavioural proof stays with the ARM64 legs.
worker_hardlink_structure="$(python3 - "$worker_source" <<'PY'
import pathlib,sys
try:
    source=pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
    precheck=source.count('    if (target_metadata.st_nlink != 1) die("LINKS", "target must have exactly one hard link");')
    recheck=source.count('    if (target_exists) {\n      if (result < 0 || !S_ISREG(final_metadata.st_mode) || final_metadata.st_nlink != 1 ||')
    print(1 if precheck == 1 and recheck == 1 else 0)
except Exception:
    print(0)
PY
)"
if [ "$worker_hardlink_structure" -eq 1 ]; then
  ok worker_hardlink_structure "worker source keeps the pre-write and final-recheck single-hard-link conditions"
else
  fail worker_hardlink_structure "worker source lost or disabled a single-hard-link condition"
fi

worker_commit_signal_structure="$(python3 - "$worker_source" <<'PY'
import pathlib,sys
try:
    source=pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
    block=('    sigemptyset(&blocked);\n    sigaddset(&blocked, SIGTERM);\n    sigaddset(&blocked, SIGINT);\n'
           '    sigaddset(&blocked, SIGHUP);\n    if (sigprocmask(SIG_BLOCK, &blocked, &previous) < 0)\n'
           '      die("SIGNAL", "cannot block commit signals')
    rename='renameat(directory_fd, temporary, directory_fd, component)'
    rearm='ignored.sa_handler = SIG_IGN;'
    restore='if (sigprocmask(SIG_SETMASK, &previous, NULL) < 0) _exit(0);'
    anchors=[block, rename, rearm, restore]
    ordered=all(source.count(a) == 1 for a in anchors) and \
        [source.index(a) for a in anchors] == sorted(source.index(a) for a in anchors) and \
        source.rfind('sigprocmask(SIG_SETMASK') > source.index(rename)
    print(1 if ordered else 0)
except Exception:
    print(0)
PY
)"
if [ "$worker_commit_signal_structure" -eq 1 ]; then
  ok worker_commit_signal_structure "worker source blocks TERM/INT/HUP before the publishing rename and re-arms SIG_IGN before restoring the mask"
else
  fail worker_commit_signal_structure "worker source lost, disabled, or reordered the commit-window signal block"
fi

strict_bash_landlock_structure="$(python3 - "$wrapper_source" "$wrapper_digest" <<'PY'
import hashlib,pathlib,re,sys
try:
    raw=pathlib.Path(sys.argv[1]).read_bytes()
    source=raw.decode("utf-8")
    launcher='exec "$launcher" --ro / --rw "$workspace" --rw "$scratch" -- /bin/bash -c "$command"'
    lines=[line for line in source.splitlines() if line.strip()]
    single_exec=len(re.findall(r'(?m)^\s*exec\b', source)) == 1
    single_shell=len(re.findall(r'(?m)^\s*(?:/bin/)?(?:ba)?sh\b', source)) == 0 and source.count('bash -c') == 1
    print(1 if hashlib.sha256(raw).hexdigest() == sys.argv[2] and lines[-1] == launcher and single_exec and single_shell else 0)
except Exception:
    print(0)
PY
)"
if [ "$strict_bash_landlock_structure" -eq 1 ]; then
  ok strict_bash_landlock_structure "wrapper source matches the attested bin/strict-bash digest and its only exec line is the launcher-bounded bash"
else
  fail strict_bash_landlock_structure "wrapper source drifted from the attested digest or gained a bash path outside the launcher exec"
fi

preabort_pairs="$(python3 - "$repo_root/agent/extensions/expertise-mutation-boundary/index.ts" <<'PY'
import pathlib,sys
source=pathlib.Path(sys.argv[1]).read_text()
print(source.count('if (signal?.aborted === true) throw new Error("aborted");\n      await requireFreshReadiness();'))
PY
)"
if [ "$preabort_pairs" -eq 2 ]; then
  ok preabort_order_structure "write and bash reject pre-aborted calls before readiness can spawn a probe"
else
  fail preabort_order_structure "a final adapter can run readiness before checking an already-aborted signal"
fi

pidfd_structure="$(python3 - "$signal_source" "$repo_root/agent/extensions/shared/expertise-mutation-boundary.ts" <<'PY'
import pathlib,re,sys
helper=pathlib.Path(sys.argv[1]).read_text(); adapter=pathlib.Path(sys.argv[2]).read_text()
opened=helper.index('pidfd = (int)syscall(SYS_pidfd_open')
verified=helper.index('if (read_start_time((pid_t)raw_pid')
stable=opened < verified and 'SYS_pidfd_send_signal' in helper
helper_only='spawnSync(helper, [String(pid), startTime, String(9)]' in adapter
raw=bool(re.search(r'(killProcessGroup|signalProcesses)\([^;\n]*"SIGKILL"',adapter))
print(1 if stable and helper_only and not raw else 0)
PY
)"
if [ "$pidfd_structure" -eq 1 ]; then
  ok signal_helper_structure "pidfd opens before identity verification and adapter SIGKILL uses only the stable helper"
else
  fail signal_helper_structure "pidfd identity ordering or helper-only SIGKILL escalation regressed"
fi

case "$(uname -s)-$(uname -m)" in
  Linux-aarch64|Linux-arm64)
    probe="$($launcher --probe 2>/dev/null || true)"
    if ! printf '%s' "$probe" | grep -qi 'fully enforced'; then
      env_error "candidate host does not provide full Landlock enforcement"
    fi
    compiler="${CC:-aarch64-linux-gnu-gcc}"
    bash "$repo_root/scripts/fixtures/p5-final-mutation-boundary/check-toolchain.sh" "$compiler" \
      || env_error "P5 toolchain mismatch before native rebuild"
    test_worker="$scratch/mutation-worker"
    "$compiler" -std=c17 -Os -static -s -Wall -Wextra -Werror -o "$test_worker" "$worker_source" \
      || env_error "could not compile the P5 worker source"
    chmod 700 "$test_worker"
    if [ "$("${digest_tool[@]}" "$test_worker" | awk '{print $1}')" = "$("${digest_tool[@]}" "$worker" | awk '{print $1}')" ]; then
      ok worker_build_reproducible "compiled worker source matches the exact manifest-attested executable"
    elif [ "${GUARD_MUTATION_ID:-}" != "p5-worker-hard-link" ]; then
      fail worker_build_reproducible "compiled worker source differs from the manifest-attested executable"
    fi
    if [ "${GUARD_MUTATION_ID:-}" = "p5-worker-hard-link" ]; then worker="$test_worker"; fi
    test_signal_helper="$scratch/pidfd-signal"
    "$compiler" -std=c17 -Os -static -s -Wall -Wextra -Werror -o "$test_signal_helper" "$signal_source" \
      || env_error "could not compile the P5 pidfd signal helper"
    chmod 700 "$test_signal_helper"
    if [ "$("${digest_tool[@]}" "$test_signal_helper" | awk '{print $1}')" = "$("${digest_tool[@]}" "$signal_helper" | awk '{print $1}')" ]; then
      ok signal_helper_build_reproducible "pidfd helper source matches the exact manifest-attested executable"
    else
      fail signal_helper_build_reproducible "pidfd helper source differs from the manifest-attested executable"
    fi
    signal_pid_file="$scratch/signal-victim.pid"
    ( sleep 5 & child=$!; printf '%s\n' "$child" >"$signal_pid_file"; wait "$child" 2>/dev/null || true ) \
      >"$scratch/signal-victim.out" 2>&1 &
    signal_supervisor=$!
    for _attempt in 1 2 3 4 5 6 7 8 9 10; do [ -s "$signal_pid_file" ] && break; sleep 0.02; done
    [ -s "$signal_pid_file" ] || env_error "pidfd helper victim did not start"
    signal_victim="$(cat "$signal_pid_file")"
    signal_start="$(python3 - "$signal_victim" <<'PY'
import pathlib,sys
value=pathlib.Path(f"/proc/{sys.argv[1]}/stat").read_text(); print(value[value.rfind(')')+2:].split()[19])
PY
)"
    wrong_status=0
    "$signal_helper" "$signal_victim" "${signal_start}x" 9 || wrong_status=$?
    victim_alive=0; kill -0 "$signal_victim" 2>/dev/null && victim_alive=1
    right_status=0; "$signal_helper" "$signal_victim" "$signal_start" 9 || right_status=$?
    wait "$signal_supervisor" 2>/dev/null || true
    if [ "$wrong_status" -eq 3 ] && [ "$victim_alive" -eq 1 ] && [ "$right_status" -eq 0 ]; then
      ok signal_helper_identity "pidfd helper refused the wrong start time and killed only the stable matching process"
    else
      fail signal_helper_identity "pidfd helper did not preserve stable process identity"
    fi
    workspace="$home/workspace"; mkdir -m 700 "$workspace"
    printf 'old\n' >"$workspace/existing.txt"; chmod 640 "$workspace/existing.txt"
    if printf 'new\n' | (cd "$workspace" && "$launcher" --ro / --rw "$workspace" -- "$worker" atomic-write existing.txt) \
      && [ "$(cat "$workspace/existing.txt")" = new ] && [ "$(stat -c %a "$workspace/existing.txt")" = 640 ]; then
      ok worker_atomic_write "bounded worker replaced an existing file atomically and preserved mode"
    else
      fail worker_atomic_write "bounded worker failed an allowed replacement"
    fi
    if printf 'nested\n' | (cd "$workspace" && "$launcher" --ro / --rw "$workspace" -- "$worker" atomic-write a/b/new.txt) \
      && [ "$(cat "$workspace/a/b/new.txt")" = nested ]; then
      ok worker_recursive_create "bounded worker created only target ancestors beneath its grant root"
    else
      fail worker_recursive_create "bounded worker failed a nested creation"
    fi
    printf 'linked\n' >"$workspace/linked.txt"; ln "$workspace/linked.txt" "$workspace/linked-alias.txt"
    before="$("${digest_tool[@]}" "$workspace/linked.txt" | awk '{print $1}')"
    status=0; printf 'attack\n' | (cd "$workspace" && "$launcher" --ro / --rw "$workspace" -- "$worker" atomic-write linked.txt) >"$scratch/hardlink.out" 2>&1 || status=$?
    if [ "$status" -ne 0 ] && grep -q P5_LINKS "$scratch/hardlink.out" \
      && [ "$("${digest_tool[@]}" "$workspace/linked.txt" | awk '{print $1}')" = "$before" ]; then
      ok worker_hardlink_refusal "multiply linked target was refused with unchanged disk state"
    else
      fail worker_hardlink_refusal "worker accepted or changed a multiply linked target"
    fi
    ln -s existing.txt "$workspace/symlink.txt"
    status=0; printf 'attack\n' | (cd "$workspace" && "$launcher" --ro / --rw "$workspace" -- "$worker" atomic-write symlink.txt) >"$scratch/symlink.out" 2>&1 || status=$?
    if [ "$status" -ne 0 ] && [ "$(cat "$workspace/existing.txt")" = new ]; then
      ok worker_symlink_refusal "symlink target was refused with unchanged referent"
    else
      fail worker_symlink_refusal "worker followed a symlink target"
    fi
    cancel_fifo="$scratch/cancel-input"; mkfifo "$cancel_fifo"
    (cd "$workspace" && exec "$worker" atomic-write cancel.txt <"$cancel_fifo") >"$scratch/cancel.out" 2>&1 &
    cancel_pid=$!
    exec 9>"$cancel_fifo"
    printf 'partial' >&9
    temp_seen=0
    for _attempt in 1 2 3 4 5 6 7 8 9 10; do
      if find "$workspace" -maxdepth 1 -name '.p5-*' -print -quit | grep -q .; then temp_seen=1; break; fi
      sleep 0.02
    done
    kill -TERM "$cancel_pid" 2>/dev/null || true
    wait "$cancel_pid" 2>/dev/null || true
    exec 9>&-
    if [ "$temp_seen" -eq 1 ] && [ ! -e "$workspace/cancel.txt" ] \
      && ! find "$workspace" -maxdepth 1 -name '.p5-*' -print -quit | grep -q .; then
      ok worker_cancel_cleanup "SIGTERM removed worker temporary state without publishing the target"
    else
      fail worker_cancel_cleanup "cancelled worker left temporary or target state"
    fi
    status=0
    printf 'committed\n' >"$scratch/commit-window.input"
    (cd "$workspace" && exec env P5_WORKER_TEST_PAUSE_COMMIT=1 "$test_worker" atomic-write commit-window.txt \
      <"$scratch/commit-window.input") >"$scratch/commit-window.out" 2>&1 &
    commit_pid=$!
    commit_marker_seen=0
    for _attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      if grep -q P5_TEST_COMMIT_WINDOW "$scratch/commit-window.out"; then commit_marker_seen=1; break; fi
      sleep 0.02
    done
    kill -TERM "$commit_pid" 2>/dev/null || true
    wait "$commit_pid" || status=$?
    if [ "$commit_marker_seen" -eq 1 ] && [ "$status" -eq 0 ] \
      && [ "$(cat "$workspace/commit-window.txt")" = committed ]; then
      ok worker_commit_window "a termination arriving at the commit point produced an acknowledged committed result"
    else
      fail worker_commit_window "commit-window termination reported cancellation or lost the committed target"
    fi
    printf 'protected\n' >"$generation_path/canary"; chmod 600 "$generation_path/canary"
    scratch_home="$home/bash-scratch"; mkdir -m 700 "$scratch_home"
    strict_dir="$scratch/strict-wrapper"; mkdir -m 700 "$strict_dir"
    cp "$wrapper_source" "$strict_dir/strict-bash"; cp "$launcher" "$strict_dir/landlock-run"
    chmod 700 "$strict_dir/strict-bash" "$strict_dir/landlock-run"
    if [ "$("${digest_tool[@]}" "$strict_dir/strict-bash" | awk '{print $1}')" = "$("${digest_tool[@]}" "$wrapper" | awk '{print $1}')" ]; then
      ok wrapper_build_reproducible "strict wrapper source matches the exact manifest-attested executable"
    elif [ "${GUARD_MUTATION_ID:-}" != "p5-strict-bash-landlock" ]; then
      fail wrapper_build_reproducible "strict wrapper source differs from the manifest-attested executable"
    fi
    if [ "${GUARD_MUTATION_ID:-}" = "p5-strict-bash-landlock" ]; then wrapper="$strict_dir/strict-bash"; fi
    status=0
    SKIP_BASH_CONFINEMENT=1 PI_CONFINE_LAUNCHER=/bin/true PATH="$workspace" \
      "$wrapper" --workspace "$workspace" --scratch "$scratch_home" -c \
      "printf hacked > '$generation_path/canary'" >"$scratch/bash-deny.out" 2>&1 || status=$?
    if [ "$status" -ne 0 ] && grep -qi 'permission denied' "$scratch/bash-deny.out" \
      && [ "$(cat "$generation_path/canary")" = protected ]; then
      ok strict_bash_protected_root "strict wrapper ignored bypass/launcher/PATH inputs and denied the protected-root write"
    else
      fail strict_bash_protected_root "strict wrapper changed the protected-root canary"
    fi
    if "$wrapper" --workspace "$workspace" --scratch "$scratch_home" -c "printf allowed > '$workspace/bash.txt'" \
      && [ "$(cat "$workspace/bash.txt")" = allowed ]; then
      ok strict_bash_workspace "strict wrapper allowed a workspace write"
    else
      fail strict_bash_workspace "strict wrapper denied its exact workspace grant"
    fi
    production_selector="$HOME/.local/share/agent-expertise/runtime/current-generation"
    production_generation=""
    if [ -f "$production_selector" ]; then production_generation="$(jq -r .generation "$production_selector" 2>/dev/null || true)"; fi
    if [ "$production_generation" = "$generation" ] && [ -x "$pi_bin" ]; then
      probe_cap_resolve || env_error "GNU timeout (coreutils) unavailable on the candidate host: $(probe_cap_missing_reason)"
      probe_timeout="${P5_PROBE_TIMEOUT:-120}"
      probe_cap_validate P5_PROBE_TIMEOUT "$probe_timeout" || exit 2
      probe_cap_prefix "$probe_timeout" || exit 2
      probe_workspace="$scratch/pi-workspace"; probe_agent="$scratch/pi-agent"; probe_out="$scratch/pi-probe.json"
      probe_source="$scratch/probe-source"; probe_extensions="$probe_source/agent/extensions"
      mkdir -m 700 "$probe_workspace" "$probe_agent" "$probe_source"
      mkdir -m 700 "$probe_source/agent" "$probe_extensions" "$probe_extensions/shared"
      cp -R "$repo_root/agent/extensions/hashline-edit" "$probe_extensions/hashline-edit"
      cp -R "$repo_root/agent/extensions/expertise-mutation-boundary" "$probe_extensions/expertise-mutation-boundary"
      cp "$repo_root/agent/extensions/shared/expertise-mutation-boundary.ts" "$probe_extensions/shared/expertise-mutation-boundary.ts"
      ln -s "$repo_root/node_modules" "$probe_source/node_modules"
      boundary_source="$probe_extensions/expertise-mutation-boundary/index.ts"
      edit_source="$probe_extensions/hashline-edit/index.ts"
      run_capped_probe pi-probe PI_CODING_AGENT_DIR="$probe_agent" P5_PROBE_OUT="$probe_out" P5_OVERLAP_CWD="$probe_extensions"
      if probe_timed_out "$status" "$probe_elapsed" "$probe_timeout"; then
        probe_diagnostics pi-probe "$scratch/pi-probe.stderr" "$scratch/pi-probe.stdout"
        fail_untapped installed_pi_integration "controlled installed-pi probe exceeded ${probe_timeout}s and was killed ($(probe_cap_exit_note "$status") after ${probe_elapsed}s; P5_PROBE_TIMEOUT adjusts the cap)"
      elif probe_cap_not_executed "$status"; then
        probe_diagnostics pi-probe "$scratch/pi-probe.stderr" "$scratch/pi-probe.stdout"
        fail_untapped installed_pi_integration "controlled installed-pi probe was not executed ($(probe_cap_exit_note "$status"))"
      elif [ "$status" -eq 0 ] && jq -e \
        --arg boundary "$boundary_source" \
        --arg edit "$edit_source" \
        '.owners.write.path == $boundary and .owners.bash.path == $boundary and .owners.edit.path == $edit and
         .timeoutRefused == true and .inheritedPipeTimeout == true and
         .preAbortedWriteRefused == true and .preAbortedBashRefused == true and
         .overlapRefused == true and .commitWindowAcknowledged == true' \
        "$probe_out" >/dev/null && [ "$(cat "$probe_workspace/write.txt")" = edited ] \
        && [ "$(cat "$probe_workspace/bash.txt")" = shell ] \
        && [ ! -e "$probe_workspace/pre-aborted-write.txt" ] \
        && [ ! -e "$probe_workspace/pre-aborted-bash.txt" ] \
        && [ ! -e "$probe_extensions/should-not-write.txt" ] \
        && [ "$(cat "$probe_workspace/commit-adapter.txt")" = committed ]; then
        ok installed_pi_integration "controlled explicit-load pi selected and executed all three final tool adapters"
      else
        probe_diagnostics pi-probe "$scratch/pi-probe.stderr" "$scratch/pi-probe.stdout"
        fail installed_pi_integration "controlled installed-pi owner/backend probe failed ($(probe_cap_exit_note "$status"))"
      fi
      offswitch_ok=1; offswitch_exposed=""; offswitch_timed_out=""
      offswitch_remaining="PI_EXPERTISE_MUTATION_BOUNDARY SKIP_BASH_CONFINEMENT PI_HASHLINE_EDIT"
      for setting in PI_EXPERTISE_MUTATION_BOUNDARY=0 SKIP_BASH_CONFINEMENT=1 PI_HASHLINE_EDIT=0; do
        off_name="${setting%%=*}"; off_out="$scratch/off-$off_name.json"; off_agent="$scratch/off-agent-$off_name"
        offswitch_remaining="${offswitch_remaining#"$off_name"}"; offswitch_remaining="${offswitch_remaining# }"
        mkdir -m 700 "$off_agent"
        run_capped_probe "off-$off_name" "$setting" PI_CODING_AGENT_DIR="$off_agent" P5_PROBE_OUT="$off_out" P5_PROBE_MODE=refusal
        if probe_timed_out "$status" "$probe_elapsed" "$probe_timeout"; then
          probe_diagnostics "off-$off_name" "$scratch/off-$off_name.stderr" "$scratch/off-$off_name.stdout"
          offswitch_ok=0; offswitch_timed_out="$off_name (exit $status after ${probe_elapsed}s)"
          break
        fi
        if [ "$status" -ne 0 ] || ! jq -e \
          --arg boundary "$boundary_source" \
          --arg edit "$edit_source" \
          '.owners.write.path == $boundary and .owners.bash.path == $boundary and .owners.edit.path == $edit and
           .refusals.write == true and .refusals.edit == true and .refusals.bash == true' \
          "$off_out" >/dev/null || [ -e "$probe_workspace/refuse-write.txt" ] \
          || [ -e "$probe_workspace/refuse-bash.txt" ] \
          || [ "$(cat "$probe_workspace/refuse-edit.txt")" != seed ]; then
          probe_diagnostics "off-$off_name" "$scratch/off-$off_name.stderr" "$scratch/off-$off_name.stdout"
          offswitch_ok=0; offswitch_exposed="${offswitch_exposed:+$offswitch_exposed, }$off_name (exit $status)"
        fi
      done
      if [ "$offswitch_ok" -eq 1 ]; then
        ok installed_offswitch_owners "all diagnostic/confinement off-switches retained refusing P5 owners after activation"
      else
        offswitch_reason=""
        [ -z "$offswitch_exposed" ] || offswitch_reason="an off-switch exposed a built-in mutation owner after P5 activation: $offswitch_exposed"
        [ -z "$offswitch_timed_out" ] || offswitch_reason="${offswitch_reason:+$offswitch_reason; }off-switch probe $offswitch_timed_out exceeded ${probe_timeout}s and was killed; off-switch probes skipped: ${offswitch_remaining:-none} (P5_PROBE_TIMEOUT adjusts the cap)"
        if [ -n "$offswitch_exposed" ]; then
          fail installed_offswitch_owners "$offswitch_reason"
        else
          fail_untapped installed_offswitch_owners "$offswitch_reason"
        fi
      fi
    elif [ "${P5_REQUIRE_CANDIDATE:-0}" = "1" ]; then
      env_error "P5_REQUIRE_CANDIDATE=1 but the exact production generation or pinned pi is unavailable"
    else
      skip installed_pi_integration "controlled explicit-load integration requires the exact candidate installation"
    fi
    ;;
  *)
    if [ "${P5_REQUIRE_CANDIDATE:-0}" = "1" ]; then
      env_error "P5_REQUIRE_CANDIDATE=1 requires Linux ARM64"
    fi
    skip arm64_worker "behavioural worker/wrapper legs run only on Linux ARM64"
    ;;
esac

cp "$archive_v4" "$home/tampered.tar.gz"; chmod 600 "$home/tampered.tar.gz"
printf x >>"$home/tampered.tar.gz"
status=0
HOME="$home" python3 "$driver" --implementation "$implementation" --manifest "$manifest_v4" \
  --archive "$home/tampered.tar.gz" --root "$home/tampered-runtime" --test-platform linux-arm64 \
  >"$scratch/tampered.out" 2>&1 || status=$?
if [ "$status" -eq 1 ] && grep -q 'runtime archive digest mismatch' "$scratch/tampered.out" \
  && [ ! -e "$home/tampered-runtime/current-generation" ]; then
  ok source_digest "changed bundle bytes were refused before selection"
else
  fail source_digest "changed bundle bytes were accepted or selected"
fi

finish
