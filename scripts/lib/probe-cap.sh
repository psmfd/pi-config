#!/usr/bin/env bash
#
# probe-cap.sh — sourceable wall-clock cap for installed-pi probes, shared by
# scripts/test-p2-tool-ownership.sh, scripts/test-p4-native-preflight.sh, and
# scripts/test-p5-final-mutation-boundary.sh (ADR-0164, #1155; the P5-local
# original is #1152).
#
# Why a cap: pi reads a non-tty stdin to EOF before it runs a prompt in every
# mode except rpc, and the print/json modes handle SIGTERM by killing the
# detached children they track and then running an unbounded disposeRuntime()
# (notes/pi-runtime-behavioural-reverification.md, A10). The harnesses feed
# stdin from /dev/null, so the cap is the backstop for every other stall. It
# bounds the harness's wall time, not the probe's descendants: the mutation
# boundary spawns its bash children detached, so the cap runs
# `timeout --foreground` (Ctrl-C still reaches pi, only pi is signalled) with
# `-k` as the SIGKILL fallback for a disposeRuntime() that outlives the grace.
#
# Usage:
#   . "$ROOT_DIR/scripts/lib/probe-cap.sh"
#   probe_cap_resolve                 # PROBE_CAP_BIN = absolute GNU timeout, or ""
#   probe_cap_validate NAME VALUE     # positive integer, else ERROR line + return 1
#   probe_cap_prefix CAP [GRACE]      # PROBE_CAP_PREFIX = "<bin> --foreground -k G C" or ""
#   $PROBE_CAP_PREFIX env -i ... pi   # splice UNQUOTED before env -i (see below)
#   probe_timed_out STATUS ELAPSED CAP
#   probe_cap_exit_note STATUS        # "exit N", naming timeout's own 125-127
#   probe_stream LABEL FILE ; probe_diagnostics NAME STDERR STDOUT
#   scripts/lib/probe-cap.sh --self-test
#
# PROBE_CAP_PREFIX is a plain string spliced unquoted immediately before the
# harness's `env -i` (or `env`): one splice point covers every launch, and
# `env` execs pi, so pi is timeout's direct child. The binary is resolved
# once, by absolute path, from the harness PATH (where Homebrew's gtimeout
# lives) before any `env -i` scrubbing. An empty prefix expands to zero words
# and satisfies `set -u`; probe_cap_resolve only accepts an absolute path made
# of [[:alnum:]/._-] and probe_cap_prefix re-checks it with the cap and grace,
# so the unquoted splice cannot word-split or glob. No arrays and no
# "$@"-only helpers: both are nounset hazards on bash 3.2, the macOS system
# bash that runs the harnesses in the setup-smoke job.
#
# Availability policy: a harness that finds no GNU timeout must exit 2 on
# Linux (Debian baseline; coreutils is always present) and must warn and run
# uncapped elsewhere. PROBE_CAP_GRACE (default 5) is the -k grace in seconds.
#
# Expiry: timeout exits 124 after SIGTERM and 137 after the -k SIGKILL, but a
# probe can exit 124 itself and an outside SIGKILL also yields 137, so
# probe_timed_out also requires elapsed time at or above the cap. Wrap the
# capped subshell as `( ...; exit $? ) </dev/null >out 2>err || status=$?`:
# the trailing exit keeps the subshell a real bash, so any job-control
# "Killed" line lands in the captured stderr, never in the harness output.
# A capped call must sit in a tested context (`if`, `||`), or a harness that
# runs `set -e` aborts on expiry.
#
# Output (--self-test): OK lines to stdout, WARN/ERROR lines to stderr per
#   agent/rules/script-output-conventions.md. The sourced helpers print
#   nothing on stdout; probe_stream/probe_diagnostics write to stderr.
# Exit codes (--self-test only): 0 pass, 1 failure, 2 environment failure
#   (scratch directory could not be created).
#
# The caller owns `set -uo pipefail` and every exit decision; this file sets
# no shell options at top level.

# probe_cap_resolve: sets PROBE_CAP_BIN, or leaves it empty and returns 1.
# PROBE_CAP_REJECTED then names a candidate that was found but refused (not
# an absolute allowlisted path, or no GNU --foreground/-k support) so the
# harness can say why rather than "not found".
probe_cap_resolve() {
  local candidate path
  PROBE_CAP_BIN=""; PROBE_CAP_REJECTED=""
  for candidate in timeout gtimeout; do
    path="$(command -v "$candidate" 2>/dev/null)" || continue
    case "$path" in /*) ;; *) PROBE_CAP_REJECTED="$path"; continue ;; esac
    case "$path" in *[![:alnum:]/._-]*) PROBE_CAP_REJECTED="$path"; continue ;; esac
    "$path" --foreground -k 1 1 true >/dev/null 2>&1 || { PROBE_CAP_REJECTED="$path"; continue; }
    PROBE_CAP_BIN="$path"
    return 0
  done
  return 1
}

# probe_cap_missing_reason: one clause for the harness's env error.
probe_cap_missing_reason() {
  if [ -n "${PROBE_CAP_REJECTED:-}" ]; then
    printf 'found %s but it is not an allowlisted absolute path or lacks GNU --foreground/-k support' "$PROBE_CAP_REJECTED"
  else
    printf 'no timeout or gtimeout on PATH'
  fi
}

# probe_cap_validate <name> <value>: digits first (an arithmetic error on
# '' or 'abc' would abort a set -e caller), then a base-10 check so 00 cannot
# silently disable the cap (GNU timeout treats 0 as no limit).
probe_cap_validate() {
  case "$2" in
    ''|*[!0-9]*)
      printf 'ERROR [env] %s must be a positive integer number of seconds: %s\n' "$1" "$2" >&2
      return 1 ;;
  esac
  if [ "$((10#$2))" -le 0 ]; then
    printf 'ERROR [env] %s must be a positive integer number of seconds: %s\n' "$1" "$2" >&2
    return 1
  fi
  return 0
}

# The exact WARN a harness prints when it runs uncapped; validate.sh matches
# this token in captured harness output, so it is defined once here.
# shellcheck disable=SC2034  # consumed by the sourcing harnesses and validate.sh
PROBE_CAP_UNCAPPED_TOKEN="installed-pi probes run uncapped"

# probe_cap_prefix <cap> [grace]: composes PROBE_CAP_PREFIX from the resolved
# binary; empty when no GNU timeout was found. Every interpolated value is
# validated here, not by caller discipline: the cap and grace must be positive
# integers and the binary must still be an absolute allowlisted path, so the
# unquoted splice cannot word-split or glob.
probe_cap_prefix() {
  local cap="$1" grace="${2:-${PROBE_CAP_GRACE:-5}}"
  probe_cap_validate "probe cap" "$cap" || return 1
  probe_cap_validate PROBE_CAP_GRACE "$grace" || return 1
  case "${PROBE_CAP_BIN:-}" in
    '') ;;
    /*) case "$PROBE_CAP_BIN" in *[![:alnum:]/._-]*)
          printf 'ERROR [env] PROBE_CAP_BIN is not an allowlisted absolute path: %s\n' "$PROBE_CAP_BIN" >&2; return 1 ;;
        esac ;;
    *) printf 'ERROR [env] PROBE_CAP_BIN is not an absolute path: %s\n' "$PROBE_CAP_BIN" >&2; return 1 ;;
  esac
  if [ -n "${PROBE_CAP_BIN:-}" ]; then
    PROBE_CAP_PREFIX="$PROBE_CAP_BIN --foreground -k $grace $cap"
  else
    PROBE_CAP_PREFIX=""
  fi
  return 0
}

# probe_timed_out <status> <elapsed> <cap>
probe_timed_out() { { [ "$1" -eq 124 ] || [ "$1" -eq 137 ]; } && [ "$2" -ge "$3" ]; }

# probe_cap_exit_note <status>: attributes timeout's own exit codes to the cap
# rather than to the probe, but only while a cap is in effect; on an uncapped
# run those codes are the probe's own.
probe_cap_exit_note() {
  if [ -z "${PROBE_CAP_PREFIX:-}" ]; then printf 'exit %s' "$1"; return 0; fi
  case "$1" in
    125) printf 'exit 125: the timeout command itself failed' ;;
    126) printf 'exit 126: timeout could not execute the probe command' ;;
    127) printf 'exit 127: timeout could not find the probe command' ;;
    *) printf 'exit %s' "$1" ;;
  esac
}

# probe_cap_not_executed <status>: true when a capped run's status says
# timeout never ran the probe (125-127). Such a leg was not evaluated and must
# not emit a TAP failure token either.
probe_cap_not_executed() {
  [ -n "${PROBE_CAP_PREFIX:-}" ] && [ "$1" -ge 125 ] && [ "$1" -le 127 ]
}

# probe_stream <label> <file>: head and tail of a captured stream, or (empty).
# The dump lands in the stream verify-guard-mutations.sh scans for TAP tokens,
# so the fail-closed guarantee also assumes a probe never prints a
# `not ok N - <leg>` line naming a registered leg.
probe_stream() {
  local lines
  printf -- '--- %s ---\n' "$1" >&2
  if [ ! -s "$2" ]; then printf '(empty)\n' >&2; return 0; fi
  lines=$(wc -l <"$2")
  if [ "$lines" -le 20 ]; then
    cat "$2" >&2
  else
    sed -n '1,10p' "$2" >&2
    printf -- '... %d lines elided ...\n' "$((lines - 20))" >&2
    tail -n 10 "$2" >&2
  fi
  return 0
}

# probe_diagnostics <name> <stderr-file> <stdout-file>
probe_diagnostics() { probe_stream "$1 stderr" "$2"; probe_stream "$1 stdout" "$3"; }

# --- self-test -------------------------------------------------------------
_probe_cap_self_test() {
  local failures=0 scratch status started elapsed
  _pc_ok() { printf 'OK    [probe-cap] %s\n' "$1"; }
  _pc_fail() { printf 'ERROR [probe-cap] %s\n' "$1" >&2; failures=$((failures + 1)); }

  # Pure helpers first: no binary needed.
  probe_cap_validate T 120 >/dev/null 2>&1 && _pc_ok "validate accepts 120" || _pc_fail "validate rejected 120"
  probe_cap_validate T 010 >/dev/null 2>&1 && _pc_ok "validate accepts 010" || _pc_fail "validate rejected 010"
  for bad in '' 00 abc 12x -5; do
    if probe_cap_validate T "$bad" >/dev/null 2>&1; then _pc_fail "validate accepted '$bad'"; else _pc_ok "validate rejects '$bad'"; fi
  done
  probe_timed_out 124 5 5 && _pc_ok "124 at the cap is an expiry" || _pc_fail "124 at the cap not classified"
  probe_timed_out 137 6 5 && _pc_ok "137 past the cap is an expiry" || _pc_fail "137 past the cap not classified"
  if probe_timed_out 124 4 5; then _pc_fail "124 below the cap classified as expiry"; else _pc_ok "124 below the cap is not an expiry"; fi
  if probe_timed_out 0 100 5; then _pc_fail "exit 0 classified as expiry"; else _pc_ok "exit 0 is never an expiry"; fi
  if probe_timed_out 1 100 5; then _pc_fail "exit 1 classified as expiry"; else _pc_ok "exit 1 is never an expiry"; fi
  PROBE_CAP_PREFIX="x"; [ "$(probe_cap_exit_note 127)" = "exit 127: timeout could not find the probe command" ] && _pc_ok "exit note names 127 under a cap" || _pc_fail "exit note for 127 wrong"
  [ "$(probe_cap_exit_note 3)" = "exit 3" ] && _pc_ok "exit note passes 3 through" || _pc_fail "exit note for 3 wrong"
  PROBE_CAP_PREFIX=""; [ "$(probe_cap_exit_note 127)" = "exit 127" ] && _pc_ok "exit note is plain when uncapped" || _pc_fail "exit note attributed 127 while uncapped"
  if probe_cap_not_executed 126; then _pc_fail "not-executed true while uncapped"; else _pc_ok "not-executed is false while uncapped"; fi
  PROBE_CAP_PREFIX="x"; probe_cap_not_executed 126 && _pc_ok "126 under a cap is not-executed" || _pc_fail "126 under a cap not classified"
  if probe_cap_not_executed 124; then _pc_fail "124 classified as not-executed"; else _pc_ok "124 is not not-executed"; fi
  PROBE_CAP_PREFIX=""
  PROBE_CAP_BIN="/usr/bin/timeout"; if probe_cap_prefix "1 /bin/sh" 1 >/dev/null 2>&1; then _pc_fail "prefix accepted a non-integer cap"; else _pc_ok "prefix rejects a non-integer cap"; fi
  PROBE_CAP_BIN="/tmp/evil timeout"; if probe_cap_prefix 5 1 >/dev/null 2>&1; then _pc_fail "prefix accepted a binary path with a space"; else _pc_ok "prefix rejects a binary path with a space"; fi
  PROBE_CAP_BIN="relative/timeout"; if probe_cap_prefix 5 1 >/dev/null 2>&1; then _pc_fail "prefix accepted a relative binary"; else _pc_ok "prefix rejects a relative binary"; fi
  PROBE_CAP_BIN=""

  scratch="$(mktemp -d "${TMPDIR:-/tmp}/probe-cap-selftest.XXXXXX")" || { printf 'ERROR [env] mktemp failed\n' >&2; return 2; }
  PROBE_CAP_SELFTEST_SCRATCH="$scratch"
  printf '#!/usr/bin/env bash\nsleep 30\n' >"$scratch/hang.sh"
  printf '#!/usr/bin/env bash\ntrap "" TERM\nsleep 30\n' >"$scratch/term-immune.sh"
  printf '#!/usr/bin/env bash\nexit 124\n' >"$scratch/e124.sh"
  printf '#!/usr/bin/env bash\nfor i in $(seq 1 30); do echo "line $i" >&2; done\nexit 3\n' >"$scratch/noisy.sh"
  chmod +x "$scratch"/*.sh
  : >"$scratch/empty"

  probe_stream empty "$scratch/empty" 2>"$scratch/diag"
  grep -qx '(empty)' "$scratch/diag" && _pc_ok "probe_stream marks an empty stream" || _pc_fail "probe_stream empty marker missing"
  seq 1 30 >"$scratch/long"
  probe_stream long "$scratch/long" 2>"$scratch/diag"
  if grep -q '^... 10 lines elided ...$' "$scratch/diag" && grep -qx '1' "$scratch/diag" && grep -qx '30' "$scratch/diag" && ! grep -qx '15' "$scratch/diag"; then
    _pc_ok "probe_stream elides the middle of a long stream"
  else
    _pc_fail "probe_stream elision wrong"
  fi

  if ! probe_cap_resolve; then
    case "$(uname -s)" in
      Linux) _pc_fail "no GNU timeout on Linux (coreutils missing)" ;;
      *) printf 'WARN  [probe-cap] no GNU timeout on %s; capped-run cases skipped\n' "$(uname -s)" >&2 ;;
    esac
    [ "$failures" -eq 0 ]
    return
  fi
  _pc_ok "resolved GNU timeout at $PROBE_CAP_BIN"

  probe_cap_prefix 1 1 || _pc_fail "probe_cap_prefix failed"
  started=$SECONDS; status=0
  # shellcheck disable=SC2086  # deliberate unquoted prefix splice
  ( $PROBE_CAP_PREFIX env -i PATH="$PATH" "$scratch/hang.sh"; exit $? ) </dev/null >"$scratch/hang.out" 2>"$scratch/hang.err" || status=$?
  elapsed=$((SECONDS - started))
  if probe_timed_out "$status" "$elapsed" 1 && [ "$status" -eq 124 ]; then _pc_ok "hang under env -i is killed by SIGTERM (exit 124 after ${elapsed}s)"; else _pc_fail "hang stub: exit $status after ${elapsed}s"; fi
  ! grep -q 'Killed' "$scratch/hang.err" || _pc_fail "job-control line leaked into captured stderr"

  started=$SECONDS; status=0
  # shellcheck disable=SC2086
  ( $PROBE_CAP_PREFIX "$scratch/term-immune.sh"; exit $? ) </dev/null >/dev/null 2>"$scratch/immune.err" || status=$?
  elapsed=$((SECONDS - started))
  if probe_timed_out "$status" "$elapsed" 1 && [ "$status" -eq 137 ]; then _pc_ok "TERM-immune stub is killed by the -k grace (exit 137 after ${elapsed}s)"; else _pc_fail "TERM-immune stub: exit $status after ${elapsed}s"; fi

  probe_cap_prefix 5 || _pc_fail "probe_cap_prefix failed"
  started=$SECONDS; status=0
  # shellcheck disable=SC2086
  ( $PROBE_CAP_PREFIX "$scratch/e124.sh"; exit $? ) </dev/null >/dev/null 2>&1 || status=$?
  elapsed=$((SECONDS - started))
  if [ "$status" -eq 124 ] && ! probe_timed_out "$status" "$elapsed" 5; then _pc_ok "a probe exiting 124 itself is not an expiry"; else _pc_fail "exit-124 stub: status $status elapsed $elapsed"; fi

  status=0
  # shellcheck disable=SC2086
  ( $PROBE_CAP_PREFIX "$scratch/noisy.sh"; exit $? ) </dev/null >"$scratch/noisy.out" 2>"$scratch/noisy.err" || status=$?
  probe_diagnostics noisy "$scratch/noisy.err" "$scratch/noisy.out" 2>"$scratch/diag"
  if [ "$status" -eq 3 ] && grep -q 'line 1$' "$scratch/diag" && grep -q '10 lines elided' "$scratch/diag" && grep -q 'line 30$' "$scratch/diag" && grep -q '(empty)' "$scratch/diag"; then
    _pc_ok "diagnostics show head, elision, tail, and the empty stdout"
  else
    _pc_fail "noisy stub diagnostics wrong (status $status)"
  fi

  PROBE_CAP_BIN=""; probe_cap_prefix 5 || _pc_fail "probe_cap_prefix failed with no binary"
  [ -z "$PROBE_CAP_PREFIX" ] && _pc_ok "empty prefix when no GNU timeout" || _pc_fail "prefix not empty without a binary"
  status=0
  # shellcheck disable=SC2086
  ( $PROBE_CAP_PREFIX "$scratch/e124.sh"; exit $? ) </dev/null >/dev/null 2>&1 || status=$?
  [ "$status" -eq 124 ] && _pc_ok "empty prefix runs the command bare" || _pc_fail "empty prefix run: status $status"
  PROBE_CAP_GRACE=abc probe_cap_prefix 5 >/dev/null 2>&1 && _pc_fail "bad PROBE_CAP_GRACE accepted" || _pc_ok "bad PROBE_CAP_GRACE rejected"

  [ "$failures" -eq 0 ]
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    --self-test)
      set -uo pipefail
      PROBE_CAP_SELFTEST_SCRATCH=""
      trap '[ -z "$PROBE_CAP_SELFTEST_SCRATCH" ] || rm -rf -- "$PROBE_CAP_SELFTEST_SCRATCH"' EXIT
      _probe_cap_self_test; probe_cap_rc=$?
      case "$probe_cap_rc" in
        0) printf 'PASS — probe-cap self-test\n'; exit 0 ;;
        2) printf 'FAIL — probe-cap self-test (environment)\n'; exit 2 ;;
        *) printf 'FAIL — probe-cap self-test\n'; exit 1 ;;
      esac ;;
    *)
      printf 'usage: %s --self-test (or source it)\n' "$0" >&2
      exit 2 ;;
  esac
fi
