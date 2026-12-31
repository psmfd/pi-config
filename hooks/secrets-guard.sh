#!/usr/bin/env bash
#
# secrets-guard.sh — git pre-commit hook
#
# Blocks commits containing unencrypted Ansible vault files and common secret
# patterns (PEM private keys, AWS access keys, GitHub tokens, signed JWTs,
# Authorization: Bearer literals, SSH private key file paths).
#
# This is a git pre-commit hook, not a pi extension. The pi-extension
# counterpart lives at agent/extensions/secrets-guard/index.ts and uses the
# same pattern set.
#
# Install (per repo):
#   ln -s "$(git rev-parse --show-toplevel)/hooks/secrets-guard.sh" \
#         "$(git rev-parse --show-toplevel)/.git/hooks/pre-commit"
# Or run pi_config setup with:
#   INSTALL_GIT_HOOKS=1 ./setup.sh
#
# Override mechanisms (lowest blast radius first):
#   SKIP_SECRETS_GUARD=1 git commit ...     one-shot env-var bypass
#   .secrets-guard-allowlist (repo root)    per-path glob allowlist
#   git commit --no-verify                  emergency bypass (all hooks)
#
# Exit codes:
#   0 — pass (no findings)
#   1 — fail (findings present)
#   2 — environment failure
#
# Targets bash 3.2+ (no associative arrays, no ${var,,}).

set -uo pipefail
# Git text can contain invalid UTF-8. Match ASCII detectors byte by byte.
export LC_ALL=C

VERBOSE="${SECRETS_GUARD_VERBOSE:-false}"

warn()   { echo "WARN  [$1] $2"; }
err()    { echo "ERROR [$1] $2" >&2; }
detail() { if [ "$VERBOSE" = "true" ]; then echo "      $*"; fi; }

if [ "${SKIP_SECRETS_GUARD:-}" = "1" ]; then
  warn "skip" "SKIP_SECRETS_GUARD=1 set — secrets guard bypassed"
  exit 0
fi

for required_command in git grep head mktemp sed; do
  if ! command -v "$required_command" >/dev/null 2>&1; then
    err "env" "$required_command is required but not on PATH — commit blocked"
    exit 2
  fi
done

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
if [ -z "$REPO_ROOT" ]; then
  err "env" "not inside a git repository"
  exit 2
fi

# --- Allowlist -------------------------------------------------------------
ALLOWLIST_FILE="$REPO_ROOT/.secrets-guard-allowlist"
ALLOWLIST_PATTERNS=()
if [ -f "$ALLOWLIST_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$line" ] && continue
    case "$line" in \#*|[[:space:]]\#*) continue ;; esac
    ALLOWLIST_PATTERNS+=("$line")
  done < "$ALLOWLIST_FILE"
fi

is_allowlisted() {
  local path="$1" pat
  for pat in ${ALLOWLIST_PATTERNS[@]+"${ALLOWLIST_PATTERNS[@]}"}; do
    # shellcheck disable=SC2254
    case "$path" in $pat) return 0 ;; esac
  done
  return 1
}

is_skip_pattern() {
  case "$1" in
    *.example|*.sample|*.template|*.j2) return 0 ;;
    molecule/*|*/molecule/*) return 0 ;;
  esac
  return 1
}

is_vault_named() {
  case "$1" in
    *vault.yml|*vault.yaml|*vault*.yml|*vault*.yaml) return 0 ;;
    */host_vars/*/vault*|*/group_vars/*/vault*) return 0 ;;
    host_vars/*/vault*|group_vars/*/vault*) return 0 ;;
  esac
  return 1
}

is_sensitive_path() {
  local base="${1##*/}"
  case "$base" in
    id_rsa|id_dsa|id_ecdsa|id_ed25519) return 0 ;;
    # FIDO2 hardware-backed keys, OpenSSH 8.2+ (#796, ADR-0111).
    id_ecdsa_sk|id_ed25519_sk) return 0 ;;
    id_rsa.pem|id_dsa.pem|id_ecdsa.pem|id_ed25519.pem) return 0 ;;
  esac
  case "$1" in
    *.[pP][eE][mM]|*.[kK][eE][yY]) return 0 ;;
  esac
  return 1
}

blocked() {
  err "scan" "$1 — commit blocked"
  exit 2
}

# Stage zero is explicit so names such as "1:note" stay literal. Only the
# bounded prefix reaches the scanners. Never save blob contents to disk.
staged_prefix() {
  local statuses size
  git cat-file blob ":0:$1" 2>/dev/null | head -c 524288
  statuses=("${PIPESTATUS[@]}")
  [[ "${statuses[1]}" == 0 ]] || return 2
  # head may close the pipe early on a large blob.
  if [[ "${statuses[0]}" == 141 ]]; then
    size="$(git cat-file -s ":0:$1" 2>/dev/null)" || return 2
    [[ "$size" =~ ^[0-9]+$ && "$size" -gt 524288 ]] || return 2
  elif [[ "${statuses[0]}" != 0 ]]; then
    return 2
  fi
}

# Vault encryption header (covers 1.1 and 1.2 with vault IDs)
# shellcheck disable=SC2016
VAULT_HEADER_RE='^\$ANSIBLE_VAULT;[0-9]+\.[0-9]+;[A-Z0-9]+'

# Scan the capped staged prefix once. Keep the six detectors aligned with
# secrets-guard/index.ts and shared/secret-scan.ts.
SECRET_PATTERNS='-----BEGIN (RSA |EC |OPENSSH |DSA |PGP |ENCRYPTED )?PRIVATE KEY|(^|[^A-Z0-9])(AKIA|ASIA|ABIA|ACCA)[A-Z0-9]{16}([^A-Z0-9]|$)|gh[oprsu]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{82,}|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}|[Aa]uthorization: [Bb]earer [A-Za-z0-9._~+/=-]{20,}'

errors=0
warnings=0
scanned=0
skipped_count=0

# A single NUL-delimited listing supplies binary flags and literal paths.
# Without rename detection, copy/rename destinations appear as additions.
# Gitlinks have no blob in the parent repository. Deletions add no content.
cd "$REPO_ROOT" || blocked "cannot enter repository"
listing="$(mktemp "${TMPDIR:-/tmp}/secrets-guard.XXXXXXXX")" || blocked "cannot create staged-file list"
trap 'rm -f "$listing"' EXIT
trap 'exit 2' HUP INT TERM
git diff --cached --no-ext-diff --no-textconv --no-renames --ignore-submodules=all --numstat --diff-filter=ACMRT -z >"$listing" ||
  blocked "staged-file enumeration failed"

# Never mistake a truncated list or read failure for normal EOF.
printf 'END\0' >>"$listing" || blocked "cannot finish staged-file list"
while true; do
  IFS= read -r -d '' record || blocked "incomplete staged-file list"
  [[ "$record" != END ]] || break
  added=${record%%$'\t'*}
  rest=${record#*$'\t'}
  removed=${rest%%$'\t'*}
  staged_path=${rest#*$'\t'}
  [[ "$record" != "$rest" && "$rest" != "$staged_path" && -n "$staged_path" ]] ||
    blocked "malformed staged-file list"

  # A file replaced by a gitlink can still appear as a type change.
  entry="$(git --literal-pathspecs ls-files --stage -- "$staged_path")" ||
    blocked "cannot inspect staged mode"
  case "$entry" in
    "160000 "*) continue ;;
    "100644 "*|"100755 "*|"120000 "*) ;;
    *) blocked "invalid staged mode" ;;
  esac

  if is_allowlisted "$staged_path"; then
    warn "allowlist" "$staged_path matches allowlist — skipped"
    warnings=$((warnings + 1))
    skipped_count=$((skipped_count + 1))
    continue
  fi

  if is_skip_pattern "$staged_path"; then
    detail "skip $staged_path (skip-pattern)"
    skipped_count=$((skipped_count + 1))
    continue
  fi

  scanned=$((scanned + 1))

  if is_sensitive_path "$staged_path"; then
    err "sensitive-path" "$staged_path looks like a private key or sensitive file"
    errors=$((errors + 1))
    continue
  fi

  if is_vault_named "$staged_path"; then
    # Consume the whole prefix to distinguish a bad header from a read error.
    {
      staged_prefix "$staged_path" | sed -n '1p' | grep -E -- "$VAULT_HEADER_RE" >/dev/null
      status=("${PIPESTATUS[@]}")
    } || true
    [[ "${status[0]}" == 0 && "${status[1]}" == 0 ]] || blocked "cannot read staged vault $staged_path"
    case "${status[2]}" in
      0) : ;;
      1) err "vault" "$staged_path matches vault-naming pattern but is not encrypted"
         errors=$((errors + 1)); continue ;;
      *) blocked "cannot check staged vault $staged_path" ;;
    esac
  fi

  if [[ "$added" == - && "$removed" == - ]]; then
    # Either side can make a diff binary. Compare just the staged destination
    # with the empty tree before excluding it from content matching.
    empty_tree="$(git hash-object -t tree --stdin </dev/null)" || blocked "cannot identify empty tree"
    counts="$(git --literal-pathspecs diff --cached --no-ext-diff --no-textconv --no-renames \
      --numstat "$empty_tree" -- "$staged_path")" || blocked "cannot classify staged content"
    case "$counts" in
      -$'\t'-$'\t'*) detail "skip $staged_path (binary)"; continue ;;
      [0-9]*$'\t'0$'\t'*) ;;
      *) blocked "invalid staged content classification" ;;
    esac
  fi

  {
    staged_prefix "$staged_path" | grep -E -- "$SECRET_PATTERNS" >/dev/null
    status=("${PIPESTATUS[@]}")
  } || true
  [[ "${status[0]}" == 0 ]] || blocked "cannot read staged content for $staged_path"
  scan_status=${status[1]}
  case "$scan_status" in
    0) err "secret" "$staged_path contains a secret pattern"
       errors=$((errors + 1)) ;;
    1) ;;
    *) blocked "content scanner failed for $staged_path" ;;
  esac
done <"$listing" || blocked "cannot open staged-file list"

if (( scanned == 0 && skipped_count == 0 )); then
  echo "OK    [scan] no staged files to check"
fi

echo "=================================="
if [ "$errors" -gt 0 ]; then
  echo "FAIL — $errors errors, $warnings warnings ($scanned files scanned, $skipped_count skipped)"
  echo ""
  echo "Override options (lowest blast radius first):"
  echo "  SKIP_SECRETS_GUARD=1 git commit ...    one-shot bypass (auditable)"
  echo "  Add path to .secrets-guard-allowlist   known false positives"
  echo "  git commit --no-verify                 emergency bypass (all hooks)"
  exit 1
fi
echo "PASS — 0 errors, $warnings warnings ($scanned files scanned, $skipped_count skipped)"
exit 0
