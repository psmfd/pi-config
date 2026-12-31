#!/usr/bin/env bash
#
# validate.sh — pi_config repo validator
#
# Verifies that every authored surface (skills, agents, prompts, rules,
# extensions, ADRs, AGENTS.md, README) is well-formed and internally
# consistent. Required test/lint/typecheck surfaces must actually run;
# missing Node/npx or missing required check scripts are validation errors.
# Exits non-zero on any error.
#
# Run:
#   ./scripts/validate.sh           normal output
#   VERBOSE=1 ./scripts/validate.sh detailed per-file output
#
# stdin is redirected to /dev/null at startup (#1154), so no `< /dev/null` is
# needed when running from an agent harness or any caller whose stdin never
# reaches EOF.
#
# Designed for CI and pre-PR gates. See agent/rules/post-implementation-review.md.
#
# Exit codes:
#   0 — all checks passed (warnings allowed)
#   1 — one or more validation errors
#   2 — environment failure (missing dependency, not in repo)

set -uo pipefail

# Detach fd 0 (#1154). Under an agent harness (and in a GitHub Actions step)
# the validator's stdin is a socket or pipe that never reaches EOF; a child
# that reads stdin to EOF before it works (pi does, in every mode except rpc —
# #1152) blocks forever, and any descendant could read from or write to that
# channel. No stage reads the validator's own stdin: every `read` below is fed
# by a here-string, heredoc, pipe, or process substitution, and the validator
# is a CI gate with no interactive step. Scope: only fd 0 changes; fds 1/2 and
# the controlling tty are untouched. Top-level children inherit /dev/null; a
# command inside a `while read` body inherits that loop's fd 0 and still needs
# its own redirect. An unredirected `read` loop would now iterate zero times
# instead of hanging, so keep every loop explicitly fed. npx assumes --yes off
# a non-tty; every npx call site passes --yes with a pinned version. In default
# (non-POSIX) mode bash does not exit on a failed redirect-only `exec`, so the
# guard keeps this fail-closed on the exit-2 environment contract; under POSIX
# mode the shell exits on the redirect error itself. §9f-bis checks the line
# is still here, above the first stage, and in effect.
exec </dev/null || { echo "validate.sh: cannot detach stdin from /dev/null" >&2; exit 2; }

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || { echo "validate.sh: cannot cd to $REPO_DIR" >&2; exit 1; }

VERBOSE="${VERBOSE:-0}"

# --- Output helpers --------------------------------------------------------
RED=""; GRN=""; YLW=""; BLU=""; RST=""
if [ -t 1 ]; then
  RED="$(printf '\033[31m')"; GRN="$(printf '\033[32m')"
  YLW="$(printf '\033[33m')"; BLU="$(printf '\033[34m')"
  RST="$(printf '\033[0m')"
fi

errors=0
warnings=0
checks=0

err()  { echo "${RED}ERROR${RST} $*" >&2; errors=$((errors + 1)); }
warn() { echo "${YLW}WARN${RST}  $*"; warnings=$((warnings + 1)); }
ok()   { if [ "$VERBOSE" = "1" ]; then echo "${GRN}ok${RST}    $*"; fi; checks=$((checks + 1)); }
info() { echo "${BLU}==>${RST} $*"; }
# skip(): a check whose ABSENT environment is the expected state (today only
# the expertise-audit stage — the loopback API is per-machine, #693). Counts
# as a passed check; deliberately NOT a warn. Every sibling stage still
# treats missing env as err() per the header philosophy.
skip() { echo "${YLW}SKIP${RST}  $*"; checks=$((checks + 1)); }

resolve_path_from() {
  local base_dir="$1" target="$2"

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$base_dir" "$target" <<'PY'
import os
import sys
base_dir = os.path.expanduser(sys.argv[1])
target = sys.argv[2]
print(os.path.realpath(os.path.join(base_dir, target)))
PY
    return
  fi

  if command -v realpath >/dev/null 2>&1; then
    (cd "$base_dir" 2>/dev/null && realpath "$target")
    return
  fi

  if command -v readlink >/dev/null 2>&1 && readlink -f / >/dev/null 2>&1; then
    (cd "$base_dir" 2>/dev/null && readlink -f "$target")
    return
  fi

  return 1
}

# --- Frontmatter helpers ---------------------------------------------------

# Extract YAML frontmatter block (between the first pair of `---` lines).
extract_frontmatter() {
  awk '/^---$/{c++; next} c==1{print} c==2{exit}' "$1"
}

# Read a top-level scalar key from a frontmatter block. Handles bare,
# single-quoted, and double-quoted values. Does NOT handle multi-line scalars,
# nested structures, or arrays — sufficient for our flat frontmatter.
fm_value() {
  local fm="$1" key="$2"
  printf '%s\n' "$fm" \
    | sed -nE "s/^${key}:[[:space:]]*//p" \
    | head -n1 \
    | sed -E "s/^'(.*)'[[:space:]]*$/\1/; s/^\"(.*)\"[[:space:]]*$/\1/; s/[[:space:]]+$//"
}

fm_has_key() {
  # Counted, not `grep -q` — an early match SIGPIPEs the producer, and under
  # pipefail that 141 misreads as "key absent" (#1016; see the §6b-quinquies
  # note for the full mechanism). Same discipline at every piped grep below.
  local fm_hits
  fm_hits="$(printf '%s\n' "$1" | grep -cE "^$2:" || true)"
  [ "${fm_hits:-0}" -gt 0 ]
}

# --- 1. Skills -------------------------------------------------------------
info "Validating agent/skills/*/SKILL.md"
for d in agent/skills/*/; do
  [ -d "$d" ] || continue
  skill_name="$(basename "$d")"
  skill_file="${d}SKILL.md"
  if [ ! -f "$skill_file" ]; then
    err "skills: $skill_name has no SKILL.md"
    continue
  fi
  fm="$(extract_frontmatter "$skill_file")"
  if [ -z "$fm" ]; then
    err "skills: $skill_file has no YAML frontmatter"
    continue
  fi
  name="$(fm_value "$fm" name)"
  desc="$(fm_value "$fm" description)"
  if [ -z "$name" ]; then
    err "skills: $skill_file frontmatter missing 'name'"
  elif [ "$name" != "$skill_name" ]; then
    err "skills: $skill_file frontmatter name='$name' does not match directory '$skill_name'"
  fi
  if [ -z "$desc" ]; then
    err "skills: $skill_file frontmatter missing 'description'"
  else
    # Byte-length check per agent/rules/skill-description-style.md
    # (100–180 byte target, 200 byte hard ceiling, em-dash = 3 bytes).
    # `wc -c` is POSIX-defined as bytes regardless of locale.
    desc_bytes=$(printf '%s' "$desc" | wc -c | tr -d ' ')
    desc_bytes=${desc_bytes:-0}
    if [ "$desc_bytes" -lt 100 ]; then
      err "skills: $skill_name description is $desc_bytes bytes (rule: 100–180 byte target; under floor)"
    elif [ "$desc_bytes" -gt 200 ]; then
      err "skills: $skill_name description is $desc_bytes bytes (rule: 200 byte hard ceiling)"
    elif [ "$desc_bytes" -gt 180 ]; then
      warn "skills: $skill_name description is $desc_bytes bytes (over 180-byte soft cap, under 200 ceiling)"
    fi
    # Topic-inventory item-count check (3–8 comma-separated items between
    # the em-dash separator and the trailing period). Uses bash parameter
    # expansion for first-match em-dash semantics without subshell cost.
    # NOTE: items containing a literal ', ' (e.g. parentheticals like
    # '(macOS, Linux)') will be over-counted; the rule shape discourages this.
    case "$desc" in
      *'— '*)
        inv=${desc#*— }
        inv=${inv%.}
        item_count=$(printf '%s' "$inv" | awk -F', ' '{print NF}')
        item_count=${item_count:-0}
        if [ "$item_count" -lt 3 ]; then
          err "skills: $skill_name description has $item_count topic-inventory item(s) (rule: 3–8)"
        elif [ "$item_count" -gt 8 ]; then
          err "skills: $skill_name description has $item_count topic-inventory items (rule: 3–8)"
        fi
        ;;
      *)
        warn "skills: $skill_name description missing em-dash separator (rule shape: '<Domain> reference for the <name> subagent — <items>.')"
        ;;
    esac
  fi
  ok "skills: $skill_name"
done

# --- 2. Agent wrappers -----------------------------------------------------
info "Validating agent/agents/*.md"
agent_count=0
for f in agent/agents/*.md; do
  [ -f "$f" ] || continue
  agent_count=$((agent_count + 1))
  agent_name="$(basename "$f" .md)"
  fm="$(extract_frontmatter "$f")"
  if [ -z "$fm" ]; then
    err "agents: $f has no YAML frontmatter"
    continue
  fi
  name="$(fm_value "$fm" name)"
  desc="$(fm_value "$fm" description)"
  if [ -z "$name" ]; then
    err "agents: $f frontmatter missing 'name'"
  elif [ "$name" != "$agent_name" ]; then
    err "agents: $f frontmatter name='$name' does not match filename '$agent_name'"
  fi
  if [ -z "$desc" ]; then
    err "agents: $f frontmatter missing 'description'"
  fi
  if ! fm_has_key "$fm" tools; then
    err "agents: $f frontmatter missing 'tools' (required by subagent extension)"
  fi
  mode="$(fm_value "$fm" mode)"
  if [ -z "$mode" ]; then
    err "agents: $f frontmatter missing 'mode' (required by catalog generator; use 'read-only' or 'interactive')"
  elif [ "$mode" != "read-only" ] && [ "$mode" != "interactive" ]; then
    err "agents: $f frontmatter mode='$mode' is not one of: read-only, interactive"
  fi
  # context-files (ADR-0124, #889): optional; the subagent extension treats any
  # value other than the literal 'inherit' as the suppressed default, so an
  # unrecognized value is a silent no-op — fail it here instead.
  cfiles="$(fm_value "$fm" context-files)"
  if fm_has_key "$fm" context-files && [ "$cfiles" != "none" ] && [ "$cfiles" != "inherit" ]; then
    err "agents: $f frontmatter context-files='$cfiles' is not one of: none, inherit"
  fi
  ok "agents: $agent_name"
done

# --- 3. Prompts ------------------------------------------------------------
info "Validating agent/prompts/*.md"
for f in agent/prompts/*.md; do
  [ -f "$f" ] || continue
  pname="$(basename "$f" .md)"
  if ! [[ "$pname" =~ ^[a-z][a-z0-9-]*$ ]]; then
    err "prompts: $f filename '$pname' is not a valid kebab-case slash-command name"
    continue
  fi
  if [ ! -s "$f" ]; then
    err "prompts: $f is empty"
    continue
  fi
  ok "prompts: /$pname"
done

# --- 4. Rules --------------------------------------------------------------
info "Validating agent/rules/*.md"
for f in agent/rules/*.md; do
  [ -f "$f" ] || continue
  rname="$(basename "$f" .md)"
  fm="$(extract_frontmatter "$f")"
  if [ -z "$fm" ]; then
    err "rules: $f has no YAML frontmatter"
    continue
  fi
  desc="$(fm_value "$fm" description)"
  if [ -z "$desc" ]; then
    err "rules: $f frontmatter missing 'description'"
  fi
  ok "rules: $rname"
done

# --- 4a. Active GitHub Flow policy consistency -----------------------------
# ADR-0036 makes `dev` the normal integration target and `main` the stable
# promotion target. PR #720 reached `main` because the always-loaded AGENTS
# synopsis and github-flow rule still described the superseded single-branch
# model. Guard the two active instruction surfaces against that regression.
info "Validating active GitHub Flow policy (ADR-0036)"
gf_rule="agent/rules/github-flow.md"
gf_agents="agent/AGENTS.md"
gf_skill="agent/skills/gitflow-expert/SKILL.md"
gf_bad=0
# Each surface is checked independently: `grep -q` across both files would
# pass when EITHER file carries a phrase, so a partial revert of one surface
# could slip through the union check (recovery review of #720).
# shellcheck disable=SC2016 # Backticks are literal Markdown in policy text.
for gf_required in \
  '`dev`** is the integration branch' \
  '`main`** is the stable release branch' \
  '`dev` → `main` promotion PR' \
  'Carve-out: `stable-hotfix`-labeled urgent fixes' \
  'must never infer urgency'; do
  if ! grep -qF "$gf_required" "$gf_rule"; then
    err "github-flow: $gf_rule missing required ADR-0036 statement: $gf_required"
    gf_bad=1
  fi
done
# shellcheck disable=SC2016 # Backticks are literal Markdown in policy text.
for gf_required in \
  '`dev` is the protected integration branch' \
  'normal topic branches start from and target `dev`' \
  '`dev` → `main` promotion PRs' \
  '`stable-hotfix` label'; do
  if ! grep -qF "$gf_required" "$gf_agents"; then
    err "github-flow: $gf_agents missing required ADR-0036 statement: $gf_required"
    gf_bad=1
  fi
done
# The gitflow-expert skill is mostly repo-agnostic background, but its
# binding-policy section (issue #724) must keep naming this repo's actual
# model so the skill never again teaches only the canonical single-main flow.
# Positive presence only — the generic sections legitimately describe other
# models, so this surface is deliberately excluded from the stale-phrase scan
# below.
# shellcheck disable=SC2016 # Backticks are literal Markdown in policy text.
for gf_required in \
  '`dev` is the integration branch' \
  '`stable-hotfix` carve-out' \
  'ADR-0036' \
  'ADR-0101'; do
  if ! grep -qF "$gf_required" "$gf_skill"; then
    err "github-flow: $gf_skill missing required ADR-0036 statement: $gf_required"
    gf_bad=1
  fi
done
# shellcheck disable=SC2016 # Backticks are literal Markdown in policy text.
for gf_stale in \
  '`main`** is both the integration branch and the stable branch' \
  'Feature branches target `main`' \
  'Create from `main`' \
  'All PRs squash-merge to `main`' \
  'urgent stable fix that is immediately propagated' \
  'propagate back to `dev` immediately'; do
  if grep -qF "$gf_stale" "$gf_rule" "$gf_agents"; then
    err "github-flow: active guidance contains superseded single-branch policy: $gf_stale"
    gf_bad=1
  fi
done
if [ "$gf_bad" -eq 0 ]; then
  ok "github-flow: active guidance matches dev-integration/main-promotion policy"
fi

# --- 5. AGENTS.md catalog sync --------------------------------------------
info "Validating agent/AGENTS.md catalog"
AGENTS_MD="agent/AGENTS.md"
if [ ! -f "$AGENTS_MD" ]; then
  err "AGENTS.md: $AGENTS_MD missing"
else
  if ! grep -qF "<!-- BEGIN agent-catalog" "$AGENTS_MD"; then
    err "AGENTS.md: missing BEGIN agent-catalog marker"
  fi
  if ! grep -qF "<!-- END agent-catalog" "$AGENTS_MD"; then
    err "AGENTS.md: missing END agent-catalog marker"
  fi
  # shellcheck disable=SC2016  # sed \1 backref is not a shell expansion
  catalog_names="$(awk '
    /<!-- BEGIN agent-catalog/{inblock=1; next}
    /<!-- END agent-catalog/{inblock=0; next}
    inblock && /^\| `[a-z][a-z0-9-]*` \| (read-only|interactive) \|/{print}
  ' "$AGENTS_MD" | sed -E 's/^\| `([a-z][a-z0-9-]*)` \|.*/\1/' | sort)"
  agent_files="$(for f in agent/agents/*.md; do [ -f "$f" ] && basename "$f" .md; done | sort)"
  catalog_rows="$(printf '%s\n' "$catalog_names" | sed '/^$/d' | wc -l | tr -d ' ')"
  if [ "$catalog_rows" != "$agent_count" ]; then
    err "AGENTS.md: catalog has $catalog_rows row(s) but agent/agents/ has $agent_count file(s) — run scripts/regen-agent-catalog.sh"
  fi
  # Name-parity check: every catalog row must have a wrapper file and vice versa.
  # Catches the "invoked an agent that doesn't exist" failure mode at PR time
  # rather than at runtime (where the parallel-mode aggregation in the subagent
  # extension surfaces the failure as ambiguous `(no output)` — see pi_config
  # issue #44 and rules/agent-first-selection.md "Skills Are Not Agents").
  missing_wrappers="$(comm -23 <(printf '%s\n' "$catalog_names" | sed '/^$/d') <(printf '%s\n' "$agent_files"))"
  missing_catalog="$(comm -13 <(printf '%s\n' "$catalog_names" | sed '/^$/d') <(printf '%s\n' "$agent_files"))"
  if [ -n "$missing_wrappers" ]; then
    while IFS= read -r n; do
      [ -n "$n" ] && err "AGENTS.md: catalog lists '$n' but agent/agents/$n.md does not exist"
    done <<< "$missing_wrappers"
  fi
  if [ -n "$missing_catalog" ]; then
    while IFS= read -r n; do
      [ -n "$n" ] && err "AGENTS.md: agent/agents/$n.md exists but is not in the catalog table — run scripts/regen-agent-catalog.sh"
    done <<< "$missing_catalog"
  fi
  if [ -z "$missing_wrappers" ] && [ -z "$missing_catalog" ] && [ "$catalog_rows" = "$agent_count" ]; then
    # Content-drift check (#31): catches edits to wrapper frontmatter that
    # weren't followed by `scripts/regen-agent-catalog.sh`. Row-count and
    # name-parity alone cannot detect description/mode drift.
    if drift_out="$(./scripts/regen-agent-catalog.sh --check 2>&1 >/dev/null)"; then
      # Surface any non-fatal `warn:` lines the generator emitted (e.g. a
      # description containing `|`, which validate.sh's frontmatter loops do
      # not independently catch). Empty on a clean run.
      if [ -n "$drift_out" ]; then
        printf '%s\n' "$drift_out" >&2
        warn "AGENTS.md: catalog regenerated with non-fatal warnings (see above)"
      fi
      ok "AGENTS.md: catalog in sync ($agent_count agents, names + content match)"
    else
      printf '%s\n' "$drift_out" >&2
      err "AGENTS.md: catalog content drift detected — run scripts/regen-agent-catalog.sh"
    fi
  fi
fi

# --- 5a. Static authored-prompt budget (ADR-0150, #1067) -------------------
info "Validating static authored-prompt budgets (ADR-0150)"
if [ ! -x scripts/validate-prompt-budget.sh ]; then
  err "prompt-budget: scripts/validate-prompt-budget.sh missing or not executable"
elif prompt_budget_stage_out="$(scripts/validate-prompt-budget.sh 2>&1)"; then
  ok "prompt-budget: regression suite and selected authored-surface check passed"
else
  printf '%s\n' "$prompt_budget_stage_out" >&2
  err "prompt-budget: required validation stage failed"
fi

# --- 6. Vendored extensions ------------------------------------------------
info "Validating agent/extensions/*"
for d in agent/extensions/*/; do
  [ -d "$d" ] || continue
  ext_name="$(basename "$d")"
  # A directory without index.ts is a non-loadable library module (e.g. shared/),
  # not a pi extension — pi auto-loads only `*/index.ts` (ADR-0030). Validate it
  # as a library: require README.md + tsconfig.json, skip the loadable checks.
  if [ ! -f "${d}index.ts" ]; then
    if [ ! -f "${d}README.md" ]; then
      err "extensions: library $ext_name missing README.md"
      continue
    fi
    if [ ! -f "${d}tsconfig.json" ]; then
      err "extensions: library $ext_name missing tsconfig.json"
      continue
    fi
    ok "extensions: $ext_name (library)"
    continue
  fi
  if [ ! -f "${d}README.md" ]; then
    err "extensions: $ext_name missing README.md"
    continue
  fi
  # Vendored extensions (subagent) must declare source pi version.
  if [ "$ext_name" = "subagent" ]; then
    if ! grep -qE "[Pp]i [0-9]+\.[0-9]+\.[0-9]+" "${d}README.md"; then
      err "extensions: $ext_name (vendored) README must cite source pi version"
    fi
  fi
  ok "extensions: $ext_name"
done

# --- 6a. Subagent vendored-source drift check (pi_config #582) -------------
# Diff-signature manifest: fails when agent/extensions/subagent/{index,agents}.ts
# drifts from the pinned pi snapshot in a way not recorded in
# agent/extensions/subagent/PATCH_MANIFEST.json. Closes the audit trap that
# let patches #4a–d accumulate in the vendored source between the 0.75.4
# and 0.80.2 re-pairs (pi_config #136, #296, #396). Sibling of
# validate-pi-vendor.sh; tightens the vendored-source contract that
# ADR-0001 governs.
info "Validating agent/extensions/subagent/ vendored-source drift (#582)"
if [ -x scripts/validate-subagent-drift.sh ]; then
  if scripts/validate-subagent-drift.sh >/dev/null; then
    ok "subagent drift: manifest matches vendored source"
  else
    # Re-run to surface the actual error messages to the operator; the
    # dry gate above only checks the exit code.
    scripts/validate-subagent-drift.sh || true
    err "subagent drift: manifest mismatch (see ERROR lines above)"
  fi
else
  err "subagent drift: scripts/validate-subagent-drift.sh is missing or not executable"
fi

# Hashline-edit vendored-source drift (#976, ADR-0134). Hermetic sibling of
# the subagent check above: the pristine upstream snapshot is a committed,
# sha256-pinned tarball, so no cache population is required.
info "Validating agent/extensions/hashline-edit/ vendored-source drift (#976)"
if [ -x scripts/validate-hashline-drift.sh ]; then
  if scripts/validate-hashline-drift.sh >/dev/null; then
    ok "hashline drift: manifest matches vendored source"
  else
    scripts/validate-hashline-drift.sh || true
    err "hashline drift: manifest mismatch (see ERROR lines above)"
  fi
else
  err "hashline drift: scripts/validate-hashline-drift.sh is missing or not executable"
fi

# --- 6a-bis. Expertise audit (#601, ADR-0095) -------------------------------
# Runs AFTER the drift check (6a) so a manifest mismatch fails fast before
# any network-touching work. Unlike every sibling stage, an absent loopback
# agent-expertise-api or missing PR context is a SKIP, not an error — the
# API is a per-machine local service no CI runner provisions yet (#693);
# scripts/expertise-audit.sh documents the full skip-vs-fail discipline
# (auth failures and telemetry inconsistencies still fail loud).
info "Running expertise audit (#601)"
if [ -x scripts/expertise-audit.sh ]; then
  if ea_output="$(scripts/expertise-audit.sh 2>&1)"; then
    printf '%s\n' "$ea_output" | grep -E "^(SKIP|WARN|canonical_blob_sha=)" || true
    ea_skips="$(printf '%s\n' "$ea_output" | grep -c "^SKIP" || true)"
    if [ "${ea_skips:-0}" -gt 0 ]; then
      skip "expertise-audit: skipped (see line above)"
    else
      ok "expertise-audit: passed"
    fi
  else
    ea_status=$?
    printf '%s\n' "$ea_output" >&2
    if [ "$ea_status" -eq 2 ]; then
      err "expertise-audit: environment failure with a reachable API (exit 2)"
    else
      err "expertise-audit: audit failed (exit $ea_status)"
    fi
  fi
else
  err "expertise-audit: scripts/expertise-audit.sh missing or not executable"
fi

# --- 6b. Secrets-guard SKIP_PATH_GLOBS smoke test --------------------------
# Per ADR-0006 § Consequences, `drafts/**` and `.review/**` must remain in
# scope for secrets-guard content scans. They are gitignored / never-merged
# respectively, which means a casual reader of secrets-guard/index.ts might
# think "these are not real content, skip them" — but the whole point of
# scanning drafts/ is to prevent secrets leaking through the working-artifact
# area into a later merge, and the whole point of scanning .review/ is to
# prevent secrets in Tier 3 payloads even on the never-merged feature branch.
# This smoke test asserts neither glob appears in SKIP_PATH_GLOBS.
info "Secrets-guard SKIP_PATH_GLOBS smoke test"
sg_index="agent/extensions/secrets-guard/index.ts"
if [ ! -f "$sg_index" ]; then
  err "secrets-guard: $sg_index missing (cannot run smoke test)"
else
  sg_block="$(awk '/^const SKIP_PATH_GLOBS = \[/,/^\];/' "$sg_index")"
  if [ -z "$sg_block" ]; then
    err "secrets-guard: could not extract SKIP_PATH_GLOBS block from $sg_index"
  else
    sg_bad=0
    # Grep is shape-based, intentionally loose: it flags any occurrence of
    # `drafts` or `.review` as a path-component-start inside the array body,
    # case-insensitive, regardless of how the entry is spelled (regex literal,
    # quoted string, with or without trailing terminators). False-positive
    # cost is acceptable — the only realistic trigger is an actual SKIP_PATH_GLOBS
    # entry for these directories, which is what we want to fail.
    sg_drafts_hits="$(printf '%s\n' "$sg_block" | grep -ciE '(^|[^A-Za-z0-9_])drafts' || true)"
    if [ "${sg_drafts_hits:-0}" -gt 0 ]; then
      err "secrets-guard: SKIP_PATH_GLOBS appears to include drafts/** (ADR-0006 § Consequences)"
      sg_bad=1
    fi
    sg_review_hits="$(printf '%s\n' "$sg_block" | grep -ciE '(^|[^A-Za-z0-9_])\.review' || true)"
    if [ "${sg_review_hits:-0}" -gt 0 ]; then
      err "secrets-guard: SKIP_PATH_GLOBS appears to include .review/** (ADR-0006 § Consequences, ADR-0007)"
      sg_bad=1
    fi
    if [ "$sg_bad" -eq 0 ]; then
      ok "secrets-guard: SKIP_PATH_GLOBS does not skip drafts/** or .review/**"
    fi
  fi
fi

# --- 6b-bis. Secret-pattern lockstep gate (#499, #922, ADR-0071/0088) ------
# Verify the shared fragments plus each engine's JWT expression.
# The staged Git hook and V8 use different matching strategies.
info "Secret-pattern lockstep gate (#499, #922)"
sp_files="agent/extensions/secrets-guard/index.ts agent/extensions/shared/secret-scan.ts hooks/secrets-guard.sh"
sp_ts_files="agent/extensions/secrets-guard/index.ts agent/extensions/shared/secret-scan.ts"
sp_common_fragments=(
  'ENCRYPTED '
  '(AKIA|ASIA|ABIA|ACCA)[A-Z0-9]{16}'
  'gh[oprsu]_[A-Za-z0-9]{36,}'
  'github_pat_[A-Za-z0-9_]{82,}'
  '[Aa]uthorization: [Bb]earer [A-Za-z0-9._~+/=-]{20,}'
)
sp_jwt_ts='(?:^|[^A-Za-z0-9_-])(?=[A-Za-z0-9_-]*eyJ[A-Za-z0-9_-]{10})[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
sp_jwt_hook='eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
sp_bad=0
for sp_file in $sp_files; do
  if [ ! -f "$sp_file" ]; then
    err "secret-lockstep: $sp_file missing (cannot verify pattern parity)"
    sp_bad=1
    continue
  fi
  sp_active="$(grep -vE '^[[:space:]]*(#|//|\*|/\*)' "$sp_file")"
  for sp_frag in "${sp_common_fragments[@]}"; do
    sp_hits="$(printf '%s\n' "$sp_active" | grep -cF -- "$sp_frag" || true)"
    if [ "${sp_hits:-0}" -eq 0 ]; then
      err "secret-lockstep: $sp_file active lines are missing canonical pattern fragment: $sp_frag"
      sp_bad=1
    fi
  done
done
for sp_file in $sp_ts_files; do
  sp_active="$(grep -vE '^[[:space:]]*(#|//|\*|/\*)' "$sp_file")"
  sp_jwt_hits="$(printf '%s\n' "$sp_active" | grep -cF -- "$sp_jwt_ts" || true)"
  if [ "${sp_jwt_hits:-0}" -eq 0 ]; then
    err "secret-lockstep: $sp_file active lines are missing canonical JWT regex"
    sp_bad=1
  fi
done
sp_active="$(grep -vE '^[[:space:]]*#' hooks/secrets-guard.sh)"
if ! grep -Fq -- "$sp_jwt_hook" <<<"$sp_active"; then
  err "secret-lockstep: staged scanner is missing the JWT expression"
  sp_bad=1
fi
if [ "$sp_bad" -eq 0 ]; then
  ok "secret-lockstep: all 3 copies carry the canonical detector semantics"
fi

# --- 6b-ter. Vault-naming + sensitive-basename lockstep gate (#796, ADR-0111)
# The vault-naming and sensitive-basename detectors are a TWO-file lockstep
# (hooks/secrets-guard.sh pre-commit layer + secrets-guard/index.ts in-session
# layer; shared/secret-scan.ts carries neither). They drifted unnoticed (#796:
# the in-session copy start-anchored 'vault', letting prod-vault.yml plaintext
# through) because 6b-bis only gates the six content patterns. Same mechanics:
# fixed-string fragments against active (non-comment) lines of both files.
info "Vault/sensitive-path lockstep gate (#796)"
vp_bad=0
vp_check() {
  # $1 = file, $2 = fragment, $3 = comment-strip regex for the file's language.
  # (The TS strip regex treats leading `*` as a block-comment line; a shell
  # `case` pattern like `*vault*.yml)` ALSO starts with `*`, so the shell
  # file gets a #-only strip.)
  local active vp_hits
  active="$(grep -vE "$3" "$1")"
  vp_hits="$(printf '%s\n' "$active" | grep -cF -- "$2" || true)"
  if [ "${vp_hits:-0}" -eq 0 ]; then
    err "vault-lockstep: $1 active lines are missing fragment: $2"
    vp_bad=1
  fi
}
vp_ts_comments='^[[:space:]]*(#|//|\*|/\*)'
vp_sh_comments='^[[:space:]]*#'
# In-session copy: vault anywhere in the basename; FIDO2 basenames present.
vp_check agent/extensions/secrets-guard/index.ts 'path.includes("vault") && /\.ya?ml$/' "$vp_ts_comments"
vp_check agent/extensions/secrets-guard/index.ts '"id_ecdsa_sk"' "$vp_ts_comments"
vp_check agent/extensions/secrets-guard/index.ts '"id_ed25519_sk"' "$vp_ts_comments"
# Pre-commit copy: unanchored vault glob; FIDO2 basenames present.
vp_check hooks/secrets-guard.sh '*vault*.yml|*vault*.yaml' "$vp_sh_comments"
vp_check hooks/secrets-guard.sh 'id_ecdsa_sk|id_ed25519_sk' "$vp_sh_comments"
if [ "$vp_bad" -eq 0 ]; then
  ok "vault-lockstep: both layers carry the vault-naming + sensitive-basename set"
fi

# --- 6b-quater-pre. token-meter UNTAGGED lockstep gate (#521, #966) ---------
# The `untagged` sentinel is a TWO-file lockstep: record.ts owns it, and the
# jq program in scripts/token-meter.sh must default a missing `.policy` to the
# same literal. Drift silently splits pre-#521 and untagged records into two
# CLI buckets.
#
# This lived as a unit test inside the token-meter suite until #966. That suite
# SHIPS to psmfd/pi-token-meter, where the CLI script does not exist (targets.yml
# ships only agent/extensions/token-meter), so the assertion could never resolve
# its path there and failed the mirror's CI unconditionally from 2026-07-24. The
# invariant is monorepo-scoped, so it belongs in the monorepo's gate — see the
# self-containment gate below for the structural rule that keeps it there.
#
# Stronger than the test it replaces: the sentinel is EXTRACTED from record.ts
# rather than assumed, so a rename on either side fails, and a record.ts that
# stops declaring it in the expected shape is an error rather than a vacuously
# passing grep.
info "token-meter UNTAGGED lockstep gate (#521)"
tm_record="agent/extensions/token-meter/record.ts"
tm_cli="scripts/token-meter.sh"
tm_bad=0
tm_sentinel=""
if [ ! -f "$tm_record" ]; then
  err "token-meter-lockstep: $tm_record missing (cannot extract the sentinel)"
  tm_bad=1
elif [ ! -f "$tm_cli" ]; then
  err "token-meter-lockstep: $tm_cli missing (cannot verify the jq default)"
  tm_bad=1
else
  tm_sentinel="$(sed -nE 's/^export const UNTAGGED = "([^"]*)".*$/\1/p' "$tm_record")"
  tm_count="$(printf '%s' "$tm_sentinel" | grep -c . || true)"
  if [ "$tm_count" -ne 1 ]; then
    err "token-meter-lockstep: expected exactly one 'export const UNTAGGED = \"...\";' in $tm_record, found $tm_count — the gate cannot extract the sentinel"
    tm_bad=1
  else
    # Counted, not `grep -q` — the sentinel matches early in the file, which
    # is exactly the condition that SIGPIPEs the upstream `grep -v` and turned
    # this gate into a random fail-closed on required CI (#1016).
    tm_hits="$(grep -vE '^[[:space:]]*#' "$tm_cli" | grep -cF "\"$tm_sentinel\"" || true)"
    if [ "${tm_hits:-0}" -eq 0 ]; then
      err "token-meter-lockstep: $tm_cli active lines do not carry record.ts's sentinel literal \"$tm_sentinel\" — the jq \`policyof\` default and UNTAGGED have drifted (#521)"
      tm_bad=1
    fi
  fi
fi
if [ "$tm_bad" -eq 0 ]; then
  ok "token-meter-lockstep: record.ts UNTAGGED and the CLI jq default agree (\"$tm_sentinel\")"
fi

# --- 6b-quater. Cross-extension shipped-import gate (#635, ADR-0088) --------
# Generalizes ADR-0065's ../shared/ resolution check into a systemic dev-time
# gate: an extension must never hard-import a relative path into a DIFFERENT
# extension that is excluded from the config mirror (and therefore shipped, if
# at all, as its own standalone overlay mirror — never as a sibling on disk in a
# distributed install). That is exactly #635: config-mirror-shipped
# expertise-indexer imported ../expertise-client/… which is excluded. ../shared/
# imports are governed by inline_stage/verify_inline_imports (ADR-0065) and are
# explicitly out of scope here. Path resolution is by real cd+pwd (not slug
# string-match) so same-extension imports (test/ -> ../lib/x.ts, ../foo.ts)
# never false-positive. Fails at dev-time/pre-merge — strictly earlier than the
# sync-mirror.sh staged-tree backstop (verify_no_orphan_cross_imports).
info "Cross-extension shipped-import gate (#635)"
# Extract the pi-config target's exclude: list, extension basenames only
# (block-scalar parse style of the 6b-sexies gate; no yq).
xi_excluded="$(awk '
  /^  - name: pi-config$/ {intgt=1; next}
  intgt && /^  - name: / {exit}
  intgt && /^    exclude:/ {inx=1; next}
  intgt && inx && /^    [a-z]/ {inx=0}
  intgt && inx && /^      - agent\/extensions\// {
    sub(/^      - agent\/extensions\//, ""); print
  }
' mirror/targets.yml | sort -u)"
xi_excluded_has() { case "
$xi_excluded
" in *"
$1
"*) return 0 ;; *) return 1 ;; esac; }
xi_bad=0
xi_root="$(pwd)"
while IFS= read -r xi_file; do
  [ -n "$xi_file" ] || continue
  xi_e="${xi_file#agent/extensions/}"; xi_e="${xi_e%%/*}"   # importing extension
  while IFS= read -r xi_spec; do
    [ -n "$xi_spec" ] || continue
    xi_resolved="$(cd "$(dirname "$xi_file")/$(dirname "$xi_spec")" 2>/dev/null && pwd)" || xi_resolved=""
    case "$xi_resolved" in
      "$xi_root"/agent/extensions/*)
        xi_other="${xi_resolved#"$xi_root"/agent/extensions/}"; xi_other="${xi_other%%/*}"
        [ "$xi_other" = "$xi_e" ] && continue      # same extension (test/->../lib) — legal
        [ "$xi_other" = "shared" ] && continue     # ADR-0065's domain, not this gate's
        if xi_excluded_has "$xi_e"; then
          err "cross-ext-import: $xi_file imports '../$xi_other/…' but $xi_e is a standalone/excluded extension that never co-ships a sibling"
          xi_bad=1
        elif xi_excluded_has "$xi_other"; then
          err "cross-ext-import: $xi_file imports '../$xi_other/…' but $xi_other is excluded from the config mirror (mirror/targets.yml) — unresolvable on a distributed install (#635)"
          xi_bad=1
        fi
        ;;
      *) : ;;   # resolves outside agent/extensions/ — out of scope
    esac
  done < <(grep -oE '(from|import)[[:space:]]+"(\.\./)+[^"]+\.ts"' "$xi_file" \
             | sed -E 's/^(from|import)[[:space:]]+"//; s/"$//')
done < <(git ls-files -- agent/extensions | grep -E '\.ts$')
if [ "$xi_bad" -eq 0 ]; then
  ok "cross-ext-import: no unresolvable cross-extension imports in shipped extensions"
fi

# --- 6b-quinquies. Tool-free extension self-declaration gate (#990, ADR-0139)
# ADR-0137 states that repo-dash "registers no tools" and calls that the
# load-bearing constraint: the model's GitHub reach stays github-read's typed,
# domain-gated surface, and repo-dash widens what the OPERATOR sees without
# widening what the MODEL can request. That claim was enforced by prose alone —
# a doc comment and a README section — while the ADR it cites as precedent
# (ADR-0088) protects its own boundary with a real gate. One future commit
# adding a pi.registerTool call would have shipped with no signal at all.
#
# The check is bidirectional and derived entirely from source, so there is no
# ledger to drift — the ADR-0074 failure shape (a hand-kept list that silently
# disagrees with reality) has no place to occur here:
#   Set A = extensions whose OWN index.ts carries the marker line
#           `// PI-EXTENSION-CAPABILITY: no-registerTool`
#   Set B = extensions with ZERO real pi.registerTool( call sites anywhere in
#           their own tracked non-test .ts files
#   A \ B -> declared tool-free but registers one: the ADR-0137 regression.
#   B \ A -> tool-free but undeclared: without this direction, deleting the
#            marker would silently disable the gate for that extension.
#
# Scope is deliberately narrow and that is worth stating plainly: this proves
# only that no new model-callable TOOL SCHEMA is registered. It is necessary but
# not sufficient for "does not widen model reach" — hooks (pi.on) and
# ctx.ui.setEditorText are separate vectors, addressed by separate controls
# (repo-dash's sanitizeTitle and its tests) rather than by this gate. Aliasing,
# destructuring, line-wrapped member access, and registration indirected through
# a shared helper are accepted, documented gaps: none occurs anywhere in the
# corpus, and a gate nobody can reason about is worse than a simple one whose
# limits are written down. See ADR-0139.
#
# Discovery is anchored to ^agent/extensions/<name>/index.ts$ rather than a bare
# /index.ts$: hashline-edit vendors a third-party vendor/jsdiff/index.ts, which
# an unanchored pattern counts as a 23rd "extension".
info "Tool-free extension self-declaration gate (#990)"
tf_marker='// PI-EXTENSION-CAPABILITY: no-registerTool'
tf_bad=0

tf_all="$(git ls-files -- agent/extensions \
  | grep -E '^agent/extensions/[^/]+/index\.ts$' \
  | sed -E 's#^agent/extensions/([^/]+)/index\.ts$#\1#' | sort -u)"
if [ -z "$tf_all" ]; then
  err "tool-free-gate: found no agent/extensions/*/index.ts at the expected depth — extension discovery is broken; refusing to pass vacuously"
  tf_bad=1
fi

# Set A — read from each extension's OWN index.ts, exact whole-line match.
tf_declared=""
while IFS= read -r tf_e; do
  [ -n "$tf_e" ] || continue
  if grep -qxF "$tf_marker" "agent/extensions/$tf_e/index.ts" 2>/dev/null; then
    tf_declared="$tf_declared
$tf_e"
  fi
done < <(printf '%s\n' "$tf_all")

# Complement of Set B — extensions with a real call site. Comment lines are
# stripped because prose genuinely collides: web-fetch/index.ts carries
# "pi.registerTool (#826)" in a docblock, which matches the call pattern. Test
# files are excluded because expertise-client/test/coexist.test.ts holds
# pi.registerTool(...) inside string literals by design.
tf_files="$(git ls-files -- agent/extensions | grep -E '\.ts$' | grep -v '/test/')"
tf_registering=""
if [ -z "$tf_files" ]; then
  err "tool-free-gate: no non-test .ts files found under agent/extensions — cannot determine which extensions register tools"
  tf_bad=1
else
  # The call-site regex lives in a variable and the explanatory comments sit
  # OUTSIDE the command substitution below on purpose (#1040): bash 3.2's
  # old-style $() scanner mishandles the unbalanced '(' in a quoted pattern
  # combined with paren-bearing comment lines inside the substitution — the
  # mis-parse then surfaces as a phantom syntax error hundreds of lines later.
  # Bash 4+ parses either form; the macOS setup-smoke job runs /bin/bash 3.2.
  #
  # Inner re-test rationale: comment lines are removed so a docblock mention
  # alone never counts as a registration. Counted, NOT `grep -q` — `-q` exits
  # on the first match, which SIGPIPEs the upstream `grep -v`; under
  # `set -o pipefail` that 141 becomes the pipeline's status and the file
  # scores as "no match". It only bites when the match is early enough in a
  # long file that the producer has not finished — package-agent-broker
  # (match at line 313) silently dropped out of this set while shorter files
  # passed. That is fail-OPEN for the declared-but-registers direction, so
  # the early exit must stay gone.
  tf_call_re='(^|[^A-Za-z0-9_.])pi\.registerTool[[:space:]]*\('
  tf_comment_re='^[[:space:]]*(//|\*|/\*)'
  tf_registering="$(printf '%s\n' "$tf_files" \
    | xargs grep -lE "$tf_call_re" 2>/dev/null \
    | while IFS= read -r tf_f; do
        [ -n "$tf_f" ] || continue
        tf_hits="$(grep -vE "$tf_comment_re" "$tf_f" \
                     | grep -cE "$tf_call_re" || true)"
        if [ "${tf_hits:-0}" -gt 0 ]; then
          printf '%s\n' "$tf_f"
        fi
      done \
    | sed -nE 's#^agent/extensions/([^/]+)/.*#\1#p' | sort -u)"
fi

tf_has() {   # $1 = needle, $2 = newline-delimited haystack
  case "
$2
" in *"
$1
"*) return 0 ;; *) return 1 ;; esac
}

while IFS= read -r tf_e; do
  [ -n "$tf_e" ] || continue
  if tf_has "$tf_e" "$tf_declared"; then
    if tf_has "$tf_e" "$tf_registering"; then
      err "tool-free-gate: agent/extensions/$tf_e/index.ts declares '$tf_marker' but the extension has a real pi.registerTool(...) call site — the declaration is false (ADR-0137/ADR-0139)"
      tf_bad=1
    fi
  elif ! tf_has "$tf_e" "$tf_registering"; then
    err "tool-free-gate: agent/extensions/$tf_e registers no tools but does not declare '$tf_marker' on its own line in index.ts (ADR-0139)"
    tf_bad=1
  fi
done < <(printf '%s\n' "$tf_all")

if [ "$tf_bad" -eq 0 ]; then
  ok "tool-free-gate: every extension's no-registerTool declaration matches its real call sites"
fi

# --- 6b-sexies. Mirror-target onboarding lockstep gate (#512, ADR-0074) ----
# A mirror EXTENSION target must be declared in lockstep across three files:
#   mirror/targets.yml               — the outbound sync manifest
#   .github/workflows/sync-mirrors.yml — the mirror-sync App-token repositories: scope
#   install.sh (EXT_MIRRORS)         — what the one-shot installer wires via pi install
# PR #509 added pi-token-meter to the first and third but not the second (and
# never created the mirror repo), so the v1.10.0 promotion sync failed on main
# and skipped release.yml (#512). This static, offline gate asserts the three
# extension sets are identical and fails the PR that introduces the drift.
# Repo-existence / App-authorization (network + installer App) are caught by the
# sync-mirror.sh onboarding preflight; this gate is the deterministic backstop.
# pi-config is the base clone target, not a pi-install extension, so it is
# excluded from the EXT_MIRRORS comparison by design.
info "Mirror-target onboarding lockstep gate (#512)"
mt_bad=0
mt_targets="$(grep -E '^  - name: pi-' mirror/targets.yml | sed -E 's/^  - name: (pi-[a-z0-9-]+).*/\1/' | grep -vx pi-config | sort -u)"
# Block-scalar parse: skip blanks, end only on DEDENT (indent <= the
# `repositories:` key), and flag any other in-block line as MALFORMED — a
# stray comment/typo must fail the gate loudly, not silently truncate the
# extracted set (which would exempt every target listed after it).
mt_repos_raw="$(awk '
  /^[[:space:]]*repositories:[[:space:]]*\|/ {f=1; match($0,/[^ ]/); ind=RSTART; next}
  f {
    if (!NF) next
    match($0,/[^ ]/)
    if (RSTART<=ind) exit
    if ($0 ~ /^[[:space:]]+pi-[a-z0-9-]+[[:space:]]*$/) {gsub(/[[:space:]]/,""); print}
    else {print "MALFORMED:" $0}
  }' .github/workflows/sync-mirrors.yml)"
mt_repos_malformed="$(printf '%s\n' "$mt_repos_raw" | grep '^MALFORMED:' || true)"
if [ -n "$mt_repos_malformed" ]; then
  while IFS= read -r mt_ln; do
    [ -n "$mt_ln" ] && err "mirror-lockstep: sync-mirrors.yml repositories: block has an unexpected line (not a pi-* slug):${mt_ln#MALFORMED:}"
  done <<MT_REPOS_MALFORMED
$mt_repos_malformed
MT_REPOS_MALFORMED
  mt_bad=1
fi
mt_repos="$(printf '%s\n' "$mt_repos_raw" | grep -v '^MALFORMED:' | grep -vx pi-config | sort -u)"
mt_install="$(awk '/^EXT_MIRRORS=\(/{f=1;next} f&&/^\)/{f=0} f{print}' install.sh | grep -oE 'pi-[a-z0-9-]+' | sort -u)"
# Every EXT_MIRRORS entry must be a well-formed name@vX.Y.Z pin (ADR-0075). The
# set comparison above matches on the bare name, so a version-less or typo'd
# entry (e.g. `pi-token-meter` with no `@v...`) would pass the lockstep gate yet
# break install.sh's `${entry%@*}`/`${entry##*@}` split at runtime — fail it here.
mt_malformed="$(awk '/^EXT_MIRRORS=\(/{f=1;next} f&&/^\)/{f=0} f && NF && $0 !~ /^[[:space:]]+pi-[a-z0-9-]+@v[0-9]+\.[0-9]+\.[0-9]+[[:space:]]*$/ {print}' install.sh)"
if [ -n "$mt_malformed" ]; then
  while IFS= read -r mt_ln; do
    [ -n "$mt_ln" ] && err "mirror-lockstep: install.sh EXT_MIRRORS entry is not a well-formed name@vX.Y.Z pin:$mt_ln"
  done <<MT_MALFORMED
$mt_malformed
MT_MALFORMED
  mt_bad=1
fi
# Report every membership gap between two sorted sets, actionably.
mt_report() { # $1 label-A  $2 set-A  $3 label-B  $4 set-B  — items in A not in B
  local only; only="$(comm -23 <(printf '%s\n' "$2") <(printf '%s\n' "$4"))"
  if [ -n "$only" ]; then
    while IFS= read -r m; do
      [ -n "$m" ] && err "mirror-lockstep: '$m' is in $1 but missing from $3"
    done <<MT_EOF
$only
MT_EOF
    mt_bad=1
  fi
}
mt_report "mirror/targets.yml" "$mt_targets" "sync-mirrors.yml repositories:" "$mt_repos"
mt_report "sync-mirrors.yml repositories:" "$mt_repos" "mirror/targets.yml" "$mt_targets"
mt_report "mirror/targets.yml" "$mt_targets" "install.sh EXT_MIRRORS" "$mt_install"
mt_report "install.sh EXT_MIRRORS" "$mt_install" "mirror/targets.yml" "$mt_targets"
if [ "$mt_bad" -ne 0 ]; then
  err "mirror-lockstep: onboard the missing target(s) per docs/outbound-mirror-sync.md § Adding a new mirror target — create the repo, run scripts/add-mirror-to-installation.sh, and add it to all three files in lockstep"
else
  ok "mirror-lockstep: extension targets consistent across targets.yml, sync-mirrors.yml, install.sh"
fi

# --- 6b-septies. Mirrored-extension test self-containment gate (#966) ------
# A mirrored extension's test suite ships with it. In the mirror the extension
# sits at the REPO ROOT, so test/ is one level down and anything the tests reach
# for two-or-more levels up is outside what the mirror contains — the read
# resolves above the repository and throws. That is #966: token-meter's suite
# read ../../../../scripts/token-meter.sh (valid here, nonexistent there) and
# failed psmfd/pi-token-meter's CI unconditionally for 18 days.
#
# Third sibling of the self-containment family: ADR-0065 gates `../shared/`
# import RESOLUTION, ADR-0088 §6b-quater gates cross-extension IMPORTS, and this
# gates filesystem READS in shipped tests. Same invariant, three mechanisms.
#
# Scope is deliberately the MIRRORED extensions only, read from targets.yml
# (never a second hardcoded list — ADR-0074's lesson). subagent and
# package-agent-broker legitimately reach the repo root for agent wrappers and
# fixtures; they are monorepo-only and never ship, so the escape is harmless
# there and a blanket rule would be wrong.
#
# Detection is the path-SEGMENT form (`join(x, "..", "..", …)`) rather than any
# occurrence of "../../": an embedded literal is either an import specifier
# (governed by ADR-0065 inlining, which rewrites it at stage time) or test DATA
# such as safeSessionKey("../../etc/passwd"). Matching those would make the gate
# noisy enough to be disabled, which is worse than not having it.
info "Mirrored-extension test self-containment gate (#966)"
me_bad=0
me_dirs="$(grep -E '^[[:space:]]+strip_prefix:[[:space:]]*agent/extensions/' mirror/targets.yml \
  | sed -E 's/^[[:space:]]+strip_prefix:[[:space:]]*//' | sed -E 's/[[:space:]]+$//' | sort -u)"
if [ -z "$me_dirs" ]; then
  err "mirror-test-escape: no 'strip_prefix: agent/extensions/...' entries in mirror/targets.yml — cannot determine which extensions ship, refusing to pass vacuously"
  me_bad=1
fi
while IFS= read -r me_dir; do
  [ -n "$me_dir" ] || continue
  if [ ! -d "$me_dir" ]; then
    err "mirror-test-escape: mirror/targets.yml strip_prefix names a missing directory: $me_dir"
    me_bad=1
    continue
  fi
  [ -d "$me_dir/test" ] || continue
  me_hits="$(grep -nE '"\.\."[[:space:]]*,[[:space:]]*"\.\."' "$me_dir"/test/*.ts 2>/dev/null || true)"
  if [ -n "$me_hits" ]; then
    while IFS= read -r me_ln; do
      [ -n "$me_ln" ] && err "mirror-test-escape: shipped test reads above the extension root (breaks in the mirror, where the extension IS the repo root): $me_ln"
    done <<ME_HITS
$me_hits
ME_HITS
    me_bad=1
  fi
done <<ME_DIRS
$me_dirs
ME_DIRS
if [ "$me_bad" -eq 0 ]; then
  ok "mirror-test-escape: no mirrored extension's tests read above the extension root"
fi

# --- 6c. Pi vendor (agent/vendor/pi/) --------------------------------------
# Per ADR-0009 (Pi runtime acquisition strategy). Network-free structural
# check that VERSION + CHECKSUMS + README are consistent and that the
# expected six-platform asset set is fully represented.
info "Validating agent/vendor/pi/ (ADR-0009)"
if [ -x scripts/validate-pi-vendor.sh ]; then
  if scripts/validate-pi-vendor.sh; then
    ok "pi vendor: structurally consistent"
  else
    err "pi vendor: structural validation failed (see ERROR lines above)"
  fi
else
  err "pi vendor: scripts/validate-pi-vendor.sh is missing or not executable"
fi

# --- 6d. Nvm vendor (agent/vendor/nvm/) ------------------------------------
# Per ADR-0010 (setup.sh install-trust posture). Mirrors 6c; same pattern,
# different asset inventory (single install.sh).
info "Validating agent/vendor/nvm/ (ADR-0010)"
if [ -x scripts/validate-nvm-vendor.sh ]; then
  if scripts/validate-nvm-vendor.sh; then
    ok "nvm vendor: structurally consistent"
  else
    err "nvm vendor: structural validation failed (see ERROR lines above)"
  fi
else
  err "nvm vendor: scripts/validate-nvm-vendor.sh is missing or not executable"
fi

# --- 6e. Toolchain vendor pins (agent/vendor/{gh,yq,shellcheck}/) ---
# Per ADR-0011. Each validator mirrors 6c/6d: VERSION + CHECKSUMS + README
# structural shape, no network. yq additionally requires the README to call
# out the mikefarah-vs-kislyuk disambiguation.
for pin in gh yq shellcheck; do
  info "Validating agent/vendor/${pin}/ (ADR-0011)"
  validator="scripts/validate-${pin}-vendor.sh"
  if [ -x "$validator" ]; then
    if "$validator"; then
      ok "${pin} vendor: structurally consistent"
    else
      err "${pin} vendor: structural validation failed (see ERROR lines above)"
    fi
  else
    err "${pin} vendor: ${validator} is missing or not executable"
  fi
done

# --- 6e-bis. Gitleaks vendor pin (agent/vendor/gitleaks/) -----------------
# Per ADR-0037 (secret-scanner tooling strategy). Validated separately from
# the ADR-0011 loop because it is a security scanner with its own governing
# ADR, while still using the same sha256-pinned GitHub release-asset pattern.
info "Validating agent/vendor/gitleaks/ (ADR-0037)"
if [ -x scripts/validate-gitleaks-vendor.sh ]; then
  if scripts/validate-gitleaks-vendor.sh; then
    ok "gitleaks vendor: structurally consistent"
  else
    err "gitleaks vendor: structural validation failed (see ERROR lines above)"
  fi
else
  err "gitleaks vendor: scripts/validate-gitleaks-vendor.sh is missing or not executable"
fi

# --- 6e-bash-parser. bash-parser vendor pin (agent/vendor/bash-parser/) ----
# Per ADR-0040 (attestation trust posture) / ADR-0099 (#506). First-party
# attested release consumed by bash-destructive-guard; same sha256-pinned
# GitHub release-asset pattern as gitleaks, validated separately under its own
# governing ADRs.
info "Validating agent/vendor/bash-parser/ (#506, ADR-0040)"
if [ -x scripts/validate-bash-parser-vendor.sh ]; then
  if scripts/validate-bash-parser-vendor.sh; then
    ok "bash-parser vendor: structurally consistent"
  else
    err "bash-parser vendor: structural validation failed (see ERROR lines above)"
  fi
else
  err "bash-parser vendor: scripts/validate-bash-parser-vendor.sh is missing or not executable"
fi

# --- 6e-landlock-run. landlock-run vendor pin (agent/vendor/landlock-run/) --
# Per ADR-0146 (#1046). Phase 2a bash-tool write-confinement launcher,
# BSD-3-Clause, npm-registry platform tarballs, Linux-only fetch — the
# structural check itself is platform-independent and network-free.
info "Validating agent/vendor/landlock-run/ (#1046, ADR-0146)"
if [ -x scripts/validate-landlock-run-vendor.sh ]; then
  if scripts/validate-landlock-run-vendor.sh; then
    ok "landlock-run vendor: structurally consistent"
  else
    err "landlock-run vendor: structural validation failed (see ERROR lines above)"
  fi
else
  err "landlock-run vendor: scripts/validate-landlock-run-vendor.sh is missing or not executable"
fi

# --- 6e-quater. scan-secrets self-test (ADR-0048) --------------------------
# The repo-agnostic secret scanner ships hermetic assertions (range / null-SHA
# parsing) that need neither gitleaks nor a repo. Gate them so a regression in
# the parsing logic is caught here rather than at scan time.
info "Running scripts/scan-secrets.sh --self-test (ADR-0048)"
if [ -x scripts/scan-secrets.sh ]; then
  if scripts/scan-secrets.sh --self-test >/dev/null; then
    ok "scan-secrets: self-test passed"
  else
    err "scan-secrets: self-test failed (run: scripts/scan-secrets.sh --self-test)"
  fi
else
  err "scan-secrets: scripts/scan-secrets.sh is missing or not executable"
fi

# --- 6e-ter. cocoindex-code vendor pin (agent/vendor/cocoindex-code/) -------
# Per ADR-0033 (pin-not-copy record: PyPI engine version + embedding-model
# checksums). Validated separately from the 6e loop because its acquisition
# model (PyPI tool + HuggingFace model) differs from the ADR-0011 binary pins.
info "Validating agent/vendor/cocoindex-code/ (ADR-0033)"
if [ -x scripts/validate-cocoindex-code-vendor.sh ]; then
  if scripts/validate-cocoindex-code-vendor.sh; then
    ok "cocoindex-code vendor: structurally consistent"
  else
    err "cocoindex-code vendor: structural validation failed (see ERROR lines above)"
  fi
else
  err "cocoindex-code vendor: scripts/validate-cocoindex-code-vendor.sh is missing or not executable"
fi

# --- 6f. install-helpers libraries -----------------------------------------
# Smoke-tests scripts/lib/platform-detect.sh and scripts/lib/install-helpers.sh
# in their self-test modes. These are network-free (install-helpers self-test
# runs in dry-run mode) and exercise the same code paths setup.sh consumes.
info "Validating scripts/lib/{platform-detect,install-helpers}.sh"
for lib in scripts/lib/platform-detect.sh scripts/lib/install-helpers.sh; do
  if [ ! -x "$lib" ]; then
    err "install-helpers: $lib is missing or not executable"
    continue
  fi
  if "$lib" --self-test >/dev/null 2>&1; then
    ok "install-helpers: $(basename "$lib") self-test"
  else
    err "install-helpers: $(basename "$lib") --self-test failed"
  fi
done

# --- 6f-bis. semver-classify shared library self-test (ADR-0068) -----------
# Canonical coverage for the Conventional-Commits classifier + SemVer arithmetic
# shared by release.sh and sync-mirror.sh. Network-free, pure functions.
info "Validating scripts/lib/semver-classify.sh (ADR-0068)"
if [ ! -x scripts/lib/semver-classify.sh ]; then
  err "semver-classify: scripts/lib/semver-classify.sh is missing or not executable"
elif scripts/lib/semver-classify.sh --self-test >/dev/null 2>&1; then
  ok "semver-classify: self-test passed"
else
  err "semver-classify: self-test failed (run: scripts/lib/semver-classify.sh --self-test)"
fi

# --- 6f-quinquies. probe-cap shared library self-test (ADR-0164) -----------
# The wall-clock cap shared by the P2/P4/P5 installed-pi harnesses: GNU
# timeout resolution, expiry classification (exit 124/137 plus elapsed time),
# and the captured-output diagnostics, exercised against hang, TERM-immune,
# exit-124, and noisy stubs. Network-free; about five seconds.
info "Validating scripts/lib/probe-cap.sh (ADR-0164)"
# Sourced as well as self-tested: the P2/P4 stages below match the lib's
# PROBE_CAP_UNCAPPED_TOKEN in captured harness output, so the token is never
# a second hand-kept string.
probe_cap_token=""
if [ ! -x scripts/lib/probe-cap.sh ]; then
  err "probe-cap: scripts/lib/probe-cap.sh is missing or not executable"
elif scripts/lib/probe-cap.sh --self-test >/dev/null 2>&1; then
  ok "probe-cap: self-test passed"
  # shellcheck source=scripts/lib/probe-cap.sh
  . scripts/lib/probe-cap.sh
  probe_cap_token="$PROBE_CAP_UNCAPPED_TOKEN"
else
  err "probe-cap: self-test failed (run: scripts/lib/probe-cap.sh --self-test)"
fi

# --- 6f-ter. Release-signer allowed-signers lockstep (ADR-0087) ------------
# The release-tag verification key is embedded inline in install.sh (standalone,
# cannot source a lib) AND tracked in scripts/lib/release-signers.txt (consumed
# by update.sh). The two must not drift. Pre-rollout, both carry a placeholder;
# the check WARNs (not errors) until the real key lands (#627).
info "Validating release-signer allowed-signers lockstep (ADR-0087)"
rs_file="scripts/lib/release-signers.txt"
rs_embedded="$(grep -E "^RELEASE_SIGNER_ALLOWED_SIGNERS=" install.sh 2>/dev/null | sed -E "s/^RELEASE_SIGNER_ALLOWED_SIGNERS='(.*)'\$/\1/")"
if [ -z "$rs_embedded" ]; then
  err "release-signer: RELEASE_SIGNER_ALLOWED_SIGNERS not found in install.sh"
elif [ ! -f "$rs_file" ]; then
  err "release-signer: $rs_file is missing"
elif [ "$(printf '%s' "$rs_embedded" | grep -c "REPLACE_WITH_REAL_PUBLIC_KEY" || true)" -gt 0 ]; then
  warn "release-signer: pre-rollout placeholder key; lockstep with $rs_file deferred until the real key lands (ADR-0087, #627)"
else
  rs_active="$(grep -vE '^[[:space:]]*(#|$)' "$rs_file")"
  rs_hits="$(printf '%s\n' "$rs_active" | grep -cxF "$rs_embedded" || true)"
  if [ "${rs_hits:-0}" -gt 0 ]; then
    ok "release-signer: install.sh embedded key matches an active signer in $rs_file"
  else
    err "release-signer: install.sh embedded key does NOT match an active signer line in $rs_file (lockstep drift)"
  fi
fi

# --- 6f-quater. sync-mirror version-bump self-test (ADR-0058) --------------
# Network-free check of the Conventional-Commits bump helpers that compute an
# extension mirror's next version (#415). Catches a regression in the
# classify/bump/compare logic without touching any mirror.
info "Running scripts/sync-mirror.sh --self-test (ADR-0058)"
if [ ! -x scripts/sync-mirror.sh ]; then
  err "sync-mirror: scripts/sync-mirror.sh is missing or not executable"
elif scripts/sync-mirror.sh --self-test >/dev/null 2>&1; then
  ok "sync-mirror: version-bump self-test passed"
else
  err "sync-mirror: version-bump self-test failed (run: scripts/sync-mirror.sh --self-test)"
fi

info "Running scripts/add-mirror-to-installation.sh --self-test (ADR-0064)"
if [ ! -x scripts/add-mirror-to-installation.sh ]; then
  err "add-mirror-to-installation: scripts/add-mirror-to-installation.sh is missing or not executable"
elif scripts/add-mirror-to-installation.sh --self-test >/dev/null 2>&1; then
  ok "add-mirror-to-installation: JWT self-test passed"
else
  err "add-mirror-to-installation: JWT self-test failed (run: scripts/add-mirror-to-installation.sh --self-test)"
fi

# --- 7. ADRs ---------------------------------------------------------------
info "Validating adrs/*.md"
# bash 3.2 (the macOS system bash, used by the setup-smoke workflow) lacks
# `declare -A`. Use a space-delimited string accumulator of `num=path` pairs
# and a case-glob scan for portability. ADR filenames cannot contain spaces
# (NNNN-kebab-name.md convention), so the splitter is safe.
adr_seen_list=""
shopt -s nullglob
for f in adrs/[0-9]*.md; do
  base="$(basename "$f")"
  num="$(printf '%s' "$base" | sed -nE 's/^([0-9]+)-.*$/\1/p')"
  if [ -z "$num" ]; then
    err "adrs: $f filename does not match NNNN-name.md"
    continue
  fi
  prior=""
  for entry in $adr_seen_list; do
    case "$entry" in
      "${num}="*) prior="${entry#*=}"; break ;;
    esac
  done
  if [ -n "$prior" ]; then
    err "adrs: ADR number $num used by both $f and $prior"
    continue
  fi
  adr_seen_list="$adr_seen_list ${num}=${f}"
  ok "adrs: ADR-$num"
done
shopt -u nullglob

# --- 8. Intra-repo markdown link check (cheap) ----------------------------
info "Checking intra-repo markdown links"
# The inner loop reads awk's output via process substitution rather than a
# pipe so it runs in the parent shell — `err()` calls below mutate the
# parent's `errors` counter, which the PASS/FAIL summary relies on.
# (Previous shape: `awk '...' | while ...; done` ran the inner loop in a
# subshell, dropping every `err()` increment. See #90.)
while IFS= read -r mdfile; do
  # Extract relative-link targets from `[text](path)` where path doesn't
  # start with http(s):, mailto:, #, or contain a query/fragment we can't
  # resolve. Also skip absolute paths (those are not intra-repo).
  while IFS= read -r link; do
    # Strip fragment / query
    target="${link%%#*}"
    target="${target%%\?*}"
    [ -z "$target" ] && continue
    # Resolve relative to the file's directory
    dir="$(dirname "$mdfile")"
    full="$(resolve_path_from "$dir" "$target" 2>/dev/null || true)"
    if [ -z "$full" ] || [ ! -e "$full" ]; then
      err "links: $mdfile -> '$link' (target not found)"
    fi
  done < <(awk '
    {
      while (match($0, /\[[^]]*\]\([^)]+\)/)) {
        whole = substr($0, RSTART, RLENGTH)
        paren = index(whole, "](")
        if (paren > 0) {
          url = substr(whole, paren + 2, length(whole) - paren - 2)
          if (url !~ /^(https?:|mailto:|#)/ && url !~ /^\//) {
            print url
          }
        }
        $0 = substr($0, RSTART + RLENGTH)
      }
    }
  ' "$mdfile")
done < <(find . -name '*.md' \
            -not -path '*/node_modules/*' \
            -not -path './.worktrees/*' \
            -not -path './.wt_tmp/*' \
            -not -path './.git/*' \
            -not -path './agent/sessions/*' \
            -not -path './agent/skills/*/references/*' \
            -not -path './docs/archive/*' \
            -not -path './.review/*' \
            -not -path './drafts/*' \
            -not -path './mirror/readme/*' \
            -not -path './agent/extensions/compaction-optimizer/archive/*')
# Excluded paths:
#  - */node_modules, .git:         dependency / VCS internals. The node_modules prune is
#                                 depth-agnostic: a root-only './node_modules/*' misses the
#                                 nested installs under session worktrees (#958).
#  - .worktrees, .wt_tmp:          ADR-0120 per-session worktrees and manual scratch
#                                 worktrees — full repo copies whose markdown is not this
#                                 checkout's authored content; gitignored, never merged
#  - agent/sessions:               runtime session artifacts (not authored content)
#  - agent/skills/*/references:    cross-skill paths resolved at runtime, not authored intra-repo links
#  - docs/archive:                 frozen reference for rescinded substrates (ADR-0020); the relative
#                                  paths inside archived files resolved against the file's original
#                                  location and are intentionally broken at the new location
#  - .review:                      Tier 3 working-artifact area per ADR-0006/0007; gitignored, never
#                                  merged, may contain speculative or stale cross-references during planning
#  - drafts:                       working-artifact area per ADR-0006; gitignored, never merged,
#                                  may contain speculative or stale cross-references during drafting
#  - mirror/readme:                curated mirror READMEs (ADR-0059) whose links are authored
#                                  relative to the MIRROR root (where they ship as README.md),
#                                  not to this source location — validated on the mirror, not here
#  - agent/extensions/compaction-optimizer/archive: runtime session archives per ADR-0019; gitignored,
#                                  never merged; relative paths inside reflect the original session
#                                  capture location and are intentionally not validated here

# --- 9. Setup.sh sanity ----------------------------------------------------
info "Checking setup.sh"
if [ ! -x setup.sh ]; then
  err "setup.sh: not executable"
fi
if ! grep -qE 'agent/extensions' setup.sh; then
  err "setup.sh: does not reference agent/extensions (count check missing?)"
fi
if ! grep -qE '\.example\.json' setup.sh; then
  err "setup.sh: missing the runtime-config seeding step (ADR-0049)"
fi

# --- 9a. Operator runtime config templates (ADR-0049) ----------------------
# The live agent/{settings,models}.json are gitignored and operator-owned; the
# repo ships generic *.example templates that setup.sh §2c seeds from. Guard the
# templates so the seed source cannot silently rot or the live files re-enter
# tracking.
info "Validating operator runtime config templates (ADR-0049)"
for cfg in settings models; do
  tmpl="agent/${cfg}.example.json"
  if [ ! -f "$tmpl" ]; then
    err "config template: $tmpl is missing"
    continue
  fi
  if [ ! -s "$tmpl" ]; then
    err "config template: $tmpl is empty"
  fi
  # settings.json.example is strict JSON; models.json.example is JSONC
  # (line comments + trailing commas), so only the former is jq-validated.
  if [ "$cfg" = "settings" ] && command -v jq >/dev/null 2>&1; then
    if jq empty "$tmpl" >/dev/null 2>&1; then
      ok "config template: $tmpl is valid JSON"
    else
      err "config template: $tmpl does not parse as JSON"
    fi
  else
    ok "config template: $tmpl present"
  fi
  # The live file must be gitignored (not tracked).
  live="agent/${cfg}.json"
  if git ls-files --error-unmatch "$live" >/dev/null 2>&1; then
    err "config: $live is tracked but must be gitignored and operator-owned (ADR-0049)"
  else
    ok "config: $live is not tracked"
  fi
done

# --- 9b. compaction-optimizer test suite ----------------------------------
info "Running compaction-optimizer test suite"
if [ -x scripts/test-compaction-optimizer.sh ]; then
  if co_output="$(scripts/test-compaction-optimizer.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$co_output"
    fi
    ok "compaction-optimizer: tests passed"
  else
    co_status=$?
    printf '%s\n' "$co_output" >&2
    if [ "$co_status" -eq 2 ]; then
      err "compaction-optimizer: test environment unavailable (node/npx); required check skipped"
    else
      err "compaction-optimizer: test suite failed (exit $co_status)"
    fi
  fi
else
  err "compaction-optimizer: scripts/test-compaction-optimizer.sh missing or not executable; required check skipped"
fi

# --- 9b-shared. shared/ foundation test suite (#329, ADR-0030) -------------
info "Running shared/ foundation test suite"
if [ -x scripts/test-shared.sh ]; then
  if sh_output="$(scripts/test-shared.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$sh_output"
    fi
    ok "shared: tests passed"
  else
    sh_status=$?
    printf '%s\n' "$sh_output" >&2
    if [ "$sh_status" -eq 2 ]; then
      err "shared: test environment unavailable (node/npx); required check skipped"
    else
      err "shared: test suite failed (exit $sh_status)"
    fi
  fi
else
  err "shared: scripts/test-shared.sh missing or not executable; required check skipped"
fi

# --- 9b-auto-router. auto-router test suite (#330, ADR-0031) ---------------
info "Running auto-router test suite"
if [ -x scripts/test-auto-router.sh ]; then
  if ar_output="$(scripts/test-auto-router.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$ar_output"
    fi
    ok "auto-router: tests passed"
  else
    ar_status=$?
    printf '%s\n' "$ar_output" >&2
    if [ "$ar_status" -eq 2 ]; then
      err "auto-router: test environment unavailable (node/npx); required check skipped"
    else
      err "auto-router: test suite failed (exit $ar_status)"
    fi
  fi
else
  err "auto-router: scripts/test-auto-router.sh missing or not executable; required check skipped"
fi

# --- 9b-subagent. subagent test suite (#519, ADR-0076) ---------------------
info "Running subagent test suite"
if [ -x scripts/test-subagent.sh ]; then
  if sa_output="$(scripts/test-subagent.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$sa_output"
    fi
    ok "subagent: tests passed"
  else
    sa_status=$?
    printf '%s\n' "$sa_output" >&2
    if [ "$sa_status" -eq 2 ]; then
      err "subagent: test environment unavailable (node/npx); required check skipped"
    else
      err "subagent: test suite failed (exit $sa_status)"
    fi
  fi
else
  err "subagent: scripts/test-subagent.sh missing or not executable; required check skipped"
fi

# --- 9b-bash-sandbox. pi-bash-sandbox wrapper test suite (#507, ADR-0097) --
info "Running bash-sandbox wrapper test suite"
if [ -x scripts/test-bash-sandbox.sh ]; then
  if bs_output="$(scripts/test-bash-sandbox.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$bs_output"
    fi
    ok "bash-sandbox: tests passed"
  else
    bs_status=$?
    printf '%s\n' "$bs_output" >&2
    if [ "$bs_status" -eq 2 ]; then
      err "bash-sandbox: test environment unavailable; required check skipped"
    else
      err "bash-sandbox: test suite failed (exit $bs_status)"
    fi
  fi
else
  err "bash-sandbox: scripts/test-bash-sandbox.sh missing or not executable; required check skipped"
fi

# --- 9b-bash-confinement. Phase 2a policy extension suite (#1046, ADR-0146) -
info "Running bash-confinement extension test suite"
if [ -x scripts/test-bash-confinement.sh ]; then
  if bc_output="$(scripts/test-bash-confinement.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$bc_output"
    fi
    ok "bash-confinement: tests passed"
  else
    bc_status=$?
    printf '%s\n' "$bc_output" >&2
    if [ "$bc_status" -eq 2 ]; then
      err "bash-confinement: test environment unavailable; required check skipped"
    else
      err "bash-confinement: test suite failed (exit $bc_status)"
    fi
  fi
else
  err "bash-confinement: scripts/test-bash-confinement.sh missing or not executable; required check skipped"
fi

# --- 9b-landlock-canary. Phase 2a enforcement canaries (#1046, ADR-0146) ---
# Linux-only by nature (self-SKIPs on other hosts — the repo's first per-OS
# suite skip); on a Landlock-capable kernel it exercises the composed wrapper
# end-to-end against the vendored launcher. A probe-unusable kernel WARNs and
# skips enforcement cases loudly rather than passing silently.
info "Running landlock enforcement canary suite"
if [ -x scripts/test-landlock-canary.sh ]; then
  if llc_output="$(scripts/test-landlock-canary.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ] || printf '%s' "$llc_output" | grep -q '^SKIP\|^WARN'; then
      printf '%s\n' "$llc_output"
    fi
    ok "landlock-canary: suite passed (or platform-skipped; see output)"
  else
    llc_status=$?
    printf '%s\n' "$llc_output" >&2
    if [ "$llc_status" -eq 2 ]; then
      err "landlock-canary: test environment unavailable; required check skipped"
    else
      err "landlock-canary: canary suite failed (exit $llc_status)"
    fi
  fi
else
  err "landlock-canary: scripts/test-landlock-canary.sh missing or not executable; required check skipped"
fi

# --- 9b-context-manager. context-manager test suite (#331/#334, ADR-0032) --
info "Running context-manager test suite"
if [ -x scripts/test-context-manager.sh ]; then
  if cm_output="$(scripts/test-context-manager.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$cm_output"
    fi
    ok "context-manager: tests passed"
  else
    cm_status=$?
    printf '%s\n' "$cm_output" >&2
    if [ "$cm_status" -eq 2 ]; then
      err "context-manager: test environment unavailable (node/npx); required check skipped"
    else
      err "context-manager: test suite failed (exit $cm_status)"
    fi
  fi
else
  err "context-manager: scripts/test-context-manager.sh missing or not executable; required check skipped"
fi

# --- 9b-indexing. indexing test suite (#336, ADR-0033) ---------------------
info "Running indexing test suite"
if [ -x scripts/test-indexing.sh ]; then
  if ix_output="$(scripts/test-indexing.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$ix_output"
    fi
    ok "indexing: tests passed"
  else
    ix_status=$?
    printf '%s\n' "$ix_output" >&2
    if [ "$ix_status" -eq 2 ]; then
      err "indexing: test environment unavailable (node/npx); required check skipped"
    else
      err "indexing: test suite failed (exit $ix_status)"
    fi
  fi
else
  err "indexing: scripts/test-indexing.sh missing or not executable; required check skipped"
fi

# --- 9a-ter-artifact-handoff. artifact-handoff test suite (#824, ADR-0006/0007) ---
info "Running artifact-handoff test suite"
if [ -x scripts/test-artifact-handoff.sh ]; then
  if ah_output="$(scripts/test-artifact-handoff.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$ah_output"
    fi
    ok "artifact-handoff: tests passed"
  else
    ah_status=$?
    printf '%s\n' "$ah_output" >&2
    if [ "$ah_status" -eq 2 ]; then
      err "artifact-handoff: test environment unavailable (node/npx); required check skipped"
    else
      err "artifact-handoff: test suite failed (exit $ah_status)"
    fi
  fi
else
  err "artifact-handoff: scripts/test-artifact-handoff.sh missing or not executable; required check skipped"
fi

# --- 9a-quater-web-fetch. web-fetch test suite (#826, ADR-0015) ------------
info "Running web-fetch test suite"
if [ -x scripts/test-web-fetch.sh ]; then
  if wf_output="$(scripts/test-web-fetch.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$wf_output"
    fi
    ok "web-fetch: tests passed"
  else
    wf_status=$?
    printf '%s\n' "$wf_output" >&2
    if [ "$wf_status" -eq 2 ]; then
      err "web-fetch: test environment unavailable (node/npx); required check skipped"
    else
      err "web-fetch: test suite failed (exit $wf_status)"
    fi
  fi
else
  err "web-fetch: scripts/test-web-fetch.sh missing or not executable; required check skipped"
fi

# --- 9a-quinquies-github-read. typed GitHub/Git read suites (#875, ADR-0123) ---
info "Running github-read test suite"
if [ -x scripts/test-github-read.sh ]; then
  if ghr_output="$(scripts/test-github-read.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$ghr_output"
    fi
    ok "github-read: tests passed"
  else
    ghr_status=$?
    printf '%s\n' "$ghr_output" >&2
    if [ "$ghr_status" -eq 2 ]; then
      err "github-read: test environment unavailable (node/npx); required check skipped"
    else
      err "github-read: test suite failed (exit $ghr_status)"
    fi
  fi
else
  err "github-read: scripts/test-github-read.sh missing or not executable; required check skipped"
fi

# --- 9a-sexies-repo-dash. repo-dash test suite (#981, ADR-0137) ------------
info "Running repo-dash test suite"
if [ -x scripts/test-repo-dash.sh ]; then
  if rd_output="$(scripts/test-repo-dash.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$rd_output"
    fi
    ok "repo-dash: tests passed"
  else
    rd_status=$?
    printf '%s\n' "$rd_output" >&2
    if [ "$rd_status" -eq 2 ]; then
      err "repo-dash: test environment unavailable (node/npx); required check skipped"
    else
      err "repo-dash: test suite failed (exit $rd_status)"
    fi
  fi
else
  err "repo-dash: scripts/test-repo-dash.sh missing or not executable; required check skipped"
fi

# --- 9b-cache-meter. cache-meter test suite (#338, ADR-0034) ---------------
info "Running cache-meter test suite"
if [ -x scripts/test-cache-meter.sh ]; then
  if cmt_output="$(scripts/test-cache-meter.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$cmt_output"
    fi
    ok "cache-meter: tests passed"
  else
    cmt_status=$?
    printf '%s\n' "$cmt_output" >&2
    if [ "$cmt_status" -eq 2 ]; then
      err "cache-meter: test environment unavailable (node/npx); required check skipped"
    else
      err "cache-meter: test suite failed (exit $cmt_status)"
    fi
  fi
else
  err "cache-meter: scripts/test-cache-meter.sh missing or not executable; required check skipped"
fi

# --- 9b-cache-ratio. cache-ratio analysis self-test (#338, ADR-0034) -------
# Regression-tests the analysis logic against fixtures. The LIVE measurement is
# operator-run (real provider sessions) and is intentionally NOT CI-gated.
info "Running cache-ratio analysis self-test"
if [ -x scripts/analyze-cache-ratio.sh ]; then
  if car_output="$(scripts/analyze-cache-ratio.sh --self-test 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$car_output"
    fi
    ok "cache-ratio: analysis self-test passed"
  else
    car_status=$?
    printf '%s\n' "$car_output" >&2
    if [ "$car_status" -eq 2 ]; then
      err "cache-ratio: self-test environment unavailable (jq); required check skipped"
    else
      err "cache-ratio: analysis self-test failed (exit $car_status)"
    fi
  fi
else
  err "cache-ratio: scripts/analyze-cache-ratio.sh missing or not executable; required check skipped"
fi

# --- 9b-routing-matrix. routing-matrix analysis self-test (#351) -----------
# Regression-tests the taskType x model aggregation against fixtures. The LIVE
# measurement comes from real routed sessions and is intentionally NOT CI-gated.
info "Running routing-matrix analysis self-test"
if [ -x scripts/analyze-routing-matrix.sh ]; then
  if arm_output="$(scripts/analyze-routing-matrix.sh --self-test 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$arm_output"
    fi
    ok "routing-matrix: analysis self-test passed"
  else
    arm_status=$?
    printf '%s\n' "$arm_output" >&2
    if [ "$arm_status" -eq 2 ]; then
      err "routing-matrix: self-test environment unavailable (jq); required check skipped"
    else
      err "routing-matrix: analysis self-test failed (exit $arm_status)"
    fi
  fi
else
  err "routing-matrix: scripts/analyze-routing-matrix.sh missing or not executable; required check skipped"
fi

# --- 9b-routing-matrix-bis. routing-matrix.json integrity/staleness (#352) --
# Structural + staleness guard for the hand-authored capability floor
# (ADR-0078). Does NOT re-check capable[] membership in TASK_TYPES — that is
# auto-router/test/routing-matrix.test.ts, which imports TASK_TYPES from
# types.ts directly (zero lockstep risk). This section covers what that test
# does not: strict provider/id key format, lastReviewed validity/staleness
# (WARN — the file is human-reviewed, never auto-bumped), and a best-effort
# cross-reference against agent frontmatter model: pins (WARN only — a new
# capability-floor row may legitimately precede agent adoption; this must
# never FAIL a correct-but-not-yet-pinned addition).
info "Validating routing-matrix.json integrity (#352)"
MX="agent/extensions/shared/routing-matrix.json"
if [ ! -f "$MX" ]; then
  err "routing-matrix: $MX missing"
elif ! command -v jq >/dev/null 2>&1; then
  err "routing-matrix: jq not found; integrity guard cannot run (required)"
elif ! jq empty "$MX" >/dev/null 2>&1; then
  err "routing-matrix: $MX does not parse as JSON"
else
  ok "routing-matrix: $MX is valid JSON"

  mx_model_count="$(jq -r '.models | length' "$MX" 2>/dev/null)"
  if [ -z "$mx_model_count" ] || [ "$mx_model_count" = "0" ]; then
    err "routing-matrix: .models is missing or empty in $MX"
  else
    ok "routing-matrix: $mx_model_count model row(s) present"
  fi

  # Key format: stricter than the TS test's loose provider/id split. The id
  # part may itself contain slashes (e.g. openrouter/meta/llama-3).
  mx_keys="$(jq -r '.models | keys[]' "$MX" 2>/dev/null)"
  mx_bad_keys=0
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    if ! [[ "$k" =~ ^[a-z0-9-]+/[A-Za-z0-9._/-]+$ ]]; then
      err "routing-matrix: model key '$k' is not a well-formed provider/id"
      mx_bad_keys=1
    fi
  done <<MX_KEYS
$mx_keys
MX_KEYS
  [ "$mx_bad_keys" -eq 0 ] && ok "routing-matrix: all model keys are well-formed provider/id"

  # lastReviewed: malformed is a structural FAIL; stale-but-valid is a WARN.
  # jq's strptime/mktime/now avoid GNU-vs-BSD `date` portability entirely.
  # The staleness threshold is single-sourced from the matrix's own
  # staleAfterDays field (#686) — auto-router's `(stale)` flag reads the same
  # field — so this gate FAILs if the field is missing or non-numeric rather
  # than silently reintroducing a duplicated literal.
  mx_stale_days="$(jq -r '.staleAfterDays // empty' "$MX" 2>/dev/null)"
  mx_age_days="$(jq -r '
    ((.lastReviewed | strptime("%Y-%m-%d") | mktime)) as $reviewed
    | ((now - $reviewed) / 86400 | floor)
  ' "$MX" 2>/dev/null)"
  if ! [[ "$mx_stale_days" =~ ^[1-9][0-9]*$ ]]; then
    err "routing-matrix: staleAfterDays in $MX is missing or not a positive integer (single source of the staleness threshold, #686)"
  elif [ -z "$mx_age_days" ]; then
    err "routing-matrix: lastReviewed in $MX is missing or not a valid YYYY-MM-DD date"
  elif [ "$mx_age_days" -gt "$mx_stale_days" ]; then
    warn "routing-matrix: lastReviewed is $mx_age_days day(s) old (>$mx_stale_days); re-review the capability floor and bump lastReviewed with a rationale"
  else
    ok "routing-matrix: lastReviewed is $mx_age_days day(s) old (<=$mx_stale_days)"
  fi

  # ADR-0094/#656: wrapper `model:` pins are an escape hatch, not the routing
  # mechanism — matrix rows are capability data consumed via the
  # lever/tag/tier/matrix policy path, so the old pin cross-reference is
  # retired. Two replacements: (a) tier values, when present, must be one of
  # the recognized enum (ERROR — a typo'd tier silently degrades a row to
  # untiered); (b) first-party wrappers should not carry `model:` pins (WARN —
  # the escape hatch is for evals and bad-version dodges, not steady state).
  mx_bad_tier=0
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    case "$t" in frontier|capable|fast) ;; *)
      err "routing-matrix: unrecognized tier '$t' — must be frontier|capable|fast"
      mx_bad_tier=1 ;;
    esac
  done <<MX_TIERS
$(jq -r '.models[] | select(.tier != null) | .tier' "$MX" 2>/dev/null)
MX_TIERS
  [ "$mx_bad_tier" -eq 0 ] && ok "routing-matrix: all tier values are in the recognized enum"

  # #660 refresh audit block: optional; when present, at/tool/source must be
  # strings or the strict loader rejects the policy.
  if jq -e '.refresh' "$MX" >/dev/null 2>&1; then
    if jq -e '.refresh | (.at|type=="string") and (.tool|type=="string") and (.source|type=="string")' "$MX" >/dev/null 2>&1; then
      ok "routing-matrix: refresh audit block shape valid"
    else
      err "routing-matrix: refresh block present but malformed (at/tool/source must be strings) — the strict loader will reject it"
    fi
  fi

  for f in agent/agents/*.md; do
    [ -f "$f" ] || continue
    fm="$(extract_frontmatter "$f")"
    pin="$(fm_value "$fm" model)"
    [ -n "$pin" ] && warn "agent $(basename "$f"): carries a model: pin ('$pin') — the escape hatch is discouraged for first-party wrappers; prefer capability-tier/local-llm (ADR-0094, #656)"
  done
fi

# --- 9b-compaction-metrics. compaction ledger self-test (#1145, ADR-0151) ---
# Regression-tests the ledger parsing and rollup logic against the script's
# embedded fixture (mktemp under TMPDIR; no ~/.pi and no network). The LIVE report is
# operator-run against a real events.jsonl and is intentionally NOT CI-gated.
info "Running compaction-metrics ledger self-test"
if [ -x scripts/compaction-metrics.sh ]; then
  if cmx_output="$(scripts/compaction-metrics.sh --self-test 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$cmx_output"
    fi
    ok "compaction-metrics: ledger self-test passed"
  else
    cmx_status=$?
    printf '%s\n' "$cmx_output" >&2
    if [ "$cmx_status" -eq 2 ]; then
      err "compaction-metrics: self-test environment unavailable (jq); required check skipped"
    else
      err "compaction-metrics: ledger self-test failed (exit $cmx_status)"
    fi
  fi
else
  err "compaction-metrics: scripts/compaction-metrics.sh missing or not executable; required check skipped"
fi

# --- 9b-token-meter. token-meter test suite (ADR-0073) ---------------------
info "Running token-meter test suite"
if [ -x scripts/test-token-meter.sh ]; then
  if tmt_output="$(scripts/test-token-meter.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$tmt_output"
    fi
    ok "token-meter: tests passed"
  else
    tmt_status=$?
    printf '%s\n' "$tmt_output" >&2
    if [ "$tmt_status" -eq 2 ]; then
      err "token-meter: test environment unavailable (node/npx); required check skipped"
    else
      err "token-meter: test suite failed (exit $tmt_status)"
    fi
  fi
else
  err "token-meter: scripts/test-token-meter.sh missing or not executable; required check skipped"
fi

# --- 9b-plain-english. plain-english test suite (#1022, ADR-0142) ----------
info "Running plain-english test suite"
if [ -x scripts/test-plain-english.sh ]; then
  if pe_output="$(scripts/test-plain-english.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$pe_output"
    fi
    ok "plain-english: tests passed"
  else
    pe_status=$?
    printf '%s\n' "$pe_output" >&2
    if [ "$pe_status" -eq 2 ]; then
      err "plain-english: test environment unavailable (node/npx); required check skipped"
    else
      err "plain-english: test suite failed (exit $pe_status)"
    fi
  fi
else
  err "plain-english: scripts/test-plain-english.sh missing or not executable; required check skipped"
fi

# --- 9b-prefill-meter. prefill-meter test suite (#891, ADR-0125) -----------
info "Running prefill-meter test suite"
if [ -x scripts/test-prefill-meter.sh ]; then
  if pfm_output="$(scripts/test-prefill-meter.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$pfm_output"
    fi
    ok "prefill-meter: tests passed"
  else
    pfm_status=$?
    printf '%s\n' "$pfm_output" >&2
    if [ "$pfm_status" -eq 2 ]; then
      err "prefill-meter: test environment unavailable (node/npx); required check skipped"
    else
      err "prefill-meter: test suite failed (exit $pfm_status)"
    fi
  fi
else
  err "prefill-meter: scripts/test-prefill-meter.sh missing or not executable; required check skipped"
fi

# --- 9b-payload-tuner. payload-tuner test suite (#769, ADR-0106) -----------
info "Running payload-tuner test suite"
if [ -x scripts/test-payload-tuner.sh ]; then
  if pt_output="$(scripts/test-payload-tuner.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$pt_output"
    fi
    ok "payload-tuner: tests passed"
  else
    pt_status=$?
    printf '%s\n' "$pt_output" >&2
    if [ "$pt_status" -eq 2 ]; then
      err "payload-tuner: test environment unavailable (node/npx); required check skipped"
    else
      err "payload-tuner: test suite failed (exit $pt_status)"
    fi
  fi
else
  err "payload-tuner: scripts/test-payload-tuner.sh missing or not executable; required check skipped"
fi

# --- 9b-worktree. worktree test suite (#859, ADR-0120) ---------------------
info "Running worktree test suite"
if [ -x scripts/test-worktree.sh ]; then
  if wtt_output="$(scripts/test-worktree.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$wtt_output"
    fi
    ok "worktree: tests passed"
  else
    wtt_status=$?
    printf '%s\n' "$wtt_output" >&2
    if [ "$wtt_status" -eq 2 ]; then
      err "worktree: test environment unavailable (node/npx/git); required check skipped"
    else
      err "worktree: test suite failed (exit $wtt_status)"
    fi
  fi
else
  err "worktree: scripts/test-worktree.sh missing or not executable; required check skipped"
fi

# --- 9b-hashline. hashline-edit test suite (#976, ADR-0134/0135) -----------
info "Running hashline-edit test suite"
if [ -x scripts/test-hashline-edit.sh ]; then
  if hlt_output="$(scripts/test-hashline-edit.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$hlt_output"
    fi
    ok "hashline-edit: tests passed"
  else
    hlt_status=$?
    printf '%s\n' "$hlt_output" >&2
    if [ "$hlt_status" -eq 2 ]; then
      err "hashline-edit: test environment unavailable (node/npx); required check skipped"
    else
      err "hashline-edit: test suite failed (exit $hlt_status)"
    fi
  fi
else
  err "hashline-edit: scripts/test-hashline-edit.sh missing or not executable; required check skipped"
fi

# --- 9b-p2. installed-pi mutation-tool ownership feasibility (ADR-0157) ----
info "Running installed-pi P2 tool-ownership probe"
if [ -x scripts/test-p2-tool-ownership.sh ]; then
  if p2o_output="$(scripts/test-p2-tool-ownership.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$p2o_output"
    fi
    ok "P2 tool ownership: installed-pi probes passed"
    # The harness output is discarded on success, so surface the one WARN
    # that changes what the pass means (ADR-0164).
    case "$p2o_output" in
      *"${probe_cap_token:-installed-pi probes run uncapped}"*) warn "P2 tool ownership: installed-pi probes ran uncapped (no GNU timeout on this host)" ;;
    esac
  else
    p2o_status=$?
    printf '%s\n' "$p2o_output" >&2
    if [ "$p2o_status" -eq 2 ]; then
      err "P2 tool ownership: environment unavailable (jq/node/sha256 tool, GNU timeout on Linux, pinned pi cache or version; see probe output above); required check skipped"
    else
      err "P2 tool ownership: probe failed (exit $p2o_status)"
    fi
  fi
else
  err "P2 tool ownership: scripts/test-p2-tool-ownership.sh missing or not executable; required check skipped"
fi

# --- 9b-p3. digest-attested expertise runtime installation (ADR-0156/0157) --
info "Running P3 expertise runtime installation tests"
if [ -x scripts/test-p3-expertise-runtime-install.sh ]; then
  if p3r_output="$(scripts/test-p3-expertise-runtime-install.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$p3r_output"
    fi
    ok "P3 expertise runtime: installation tests passed"
  else
    p3r_status=$?
    printf '%s\n' "$p3r_output" >&2
    if [ "$p3r_status" -eq 2 ]; then
      err "P3 expertise runtime: environment unavailable (python3/find/id, a sha256 tool, GNU or BSD stat, or a fixture could not be built; see output above); required check skipped"
    else
      err "P3 expertise runtime: installation tests failed (exit $p3r_status)"
    fi
  fi
else
  err "P3 expertise runtime: scripts/test-p3-expertise-runtime-install.sh missing or not executable; required check skipped"
fi

# --- 9b-p4. fail-closed expertise native preflight (ADR-0156) --------------
info "Running P4 expertise native-preflight tests"
if [ -x scripts/test-p4-native-preflight.sh ]; then
  if p4n_output="$(scripts/test-p4-native-preflight.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$p4n_output"
    fi
    ok "P4 expertise native preflight: installed-pi probes passed"
    case "$p4n_output" in
      *"${probe_cap_token:-installed-pi probes run uncapped}"*) warn "P4 expertise native preflight: installed-pi probes ran uncapped (no GNU timeout on this host)" ;;
    esac
  else
    p4n_status=$?
    printf '%s\n' "$p4n_output" >&2
    if [ "$p4n_status" -eq 2 ]; then
      err "P4 expertise native preflight: environment unavailable (python3/jq/node/id, GNU timeout on Linux, pinned pi, or fixture install; see output above); required check skipped"
    else
      err "P4 expertise native preflight: probes failed (exit $p4n_status)"
    fi
  fi
else
  err "P4 expertise native preflight: scripts/test-p4-native-preflight.sh missing or not executable; required check skipped"
fi

# --- 9b-p5. final expertise mutation boundary (ADR-0157/0160) --------------
info "Running P5 final mutation-boundary tests"
if [ -x scripts/test-p5-final-mutation-boundary.sh ]; then
  if p5m_output="$(scripts/test-p5-final-mutation-boundary.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$p5m_output"
    fi
    ok "P5 expertise mutation boundary: component and controlled integration tests passed"
  else
    p5m_status=$?
    printf '%s\n' "$p5m_output" >&2
    if [ "$p5m_status" -eq 2 ]; then
      err "P5 expertise mutation boundary: environment unavailable (python3/jq/tar/sha256, GNU timeout, pinned pi, fixture, compiler, or full Landlock on candidate host; see output above); required check skipped"
    else
      err "P5 expertise mutation boundary: tests failed (exit $p5m_status)"
    fi
  fi
else
  err "P5 expertise mutation boundary: scripts/test-p5-final-mutation-boundary.sh missing or not executable; required check skipped"
fi

# --- 9b-token-cli. token-meter CLI self-test (ADR-0073) --------------------
info "Running token-meter CLI self-test"
if [ -x scripts/token-meter.sh ]; then
  if tmc_output="$(scripts/token-meter.sh --self-test 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$tmc_output"
    fi
    ok "token-meter: CLI self-test passed"
  else
    tmc_status=$?
    printf '%s\n' "$tmc_output" >&2
    if [ "$tmc_status" -eq 2 ]; then
      err "token-meter: CLI self-test environment unavailable (jq); required check skipped"
    else
      err "token-meter: CLI self-test failed (exit $tmc_status)"
    fi
  fi
else
  err "token-meter: scripts/token-meter.sh missing or not executable; required check skipped"
fi

# --- 9b-0. expertise-client test suite (#317, ADR-0028) --------------------
info "Running expertise-client test suite"
if [ -x scripts/test-expertise-client.sh ]; then
  if ec_output="$(scripts/test-expertise-client.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$ec_output"
    fi
    ok "expertise-client: tests passed"
  else
    ec_status=$?
    printf '%s\n' "$ec_output" >&2
    if [ "$ec_status" -eq 2 ]; then
      err "expertise-client: test environment unavailable (node/npx); required check skipped"
    else
      err "expertise-client: test suite failed (exit $ec_status)"
    fi
  fi
else
  err "expertise-client: scripts/test-expertise-client.sh missing or not executable; required check skipped"
fi

# --- 9b-0-bis. expertise-indexer test suite (#598, epic #595) --------------
info "Running expertise-indexer test suite"
if [ -x scripts/test-expertise-indexer.sh ]; then
  if ei_output="$(scripts/test-expertise-indexer.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$ei_output"
    fi
    ok "expertise-indexer: tests passed"
  else
    ei_status=$?
    printf '%s\n' "$ei_output" >&2
    if [ "$ei_status" -eq 2 ]; then
      err "expertise-indexer: test environment unavailable (node/npx); required check skipped"
    else
      err "expertise-indexer: test suite failed (exit $ei_status)"
    fi
  fi
else
  err "expertise-indexer: scripts/test-expertise-indexer.sh missing or not executable; required check skipped"
fi

# --- 9b-0-ter. expertise-fanout-gate test suite (#613, ADR-0095) ------------
info "Running expertise-fanout-gate test suite"
if [ -x scripts/test-expertise-fanout-gate.sh ]; then
  if efg_output="$(scripts/test-expertise-fanout-gate.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$efg_output"
    fi
    ok "expertise-fanout-gate: tests passed"
  else
    efg_status=$?
    printf '%s\n' "$efg_output" >&2
    if [ "$efg_status" -eq 2 ]; then
      err "expertise-fanout-gate: test environment unavailable (node/npx); required check skipped"
    else
      err "expertise-fanout-gate: test suite failed (exit $efg_status)"
    fi
  fi
else
  err "expertise-fanout-gate: scripts/test-expertise-fanout-gate.sh missing or not executable; required check skipped"
fi

# --- 9b-bis. gh-identity-guard test suite (ADR-0022) -----------------------
info "Running gh-identity-guard test suite"
if [ -x scripts/test-gh-identity-guard.sh ]; then
  if gig_output="$(scripts/test-gh-identity-guard.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$gig_output"
    fi
    ok "gh-identity-guard: tests passed"
  else
    gig_status=$?
    printf '%s\n' "$gig_output" >&2
    if [ "$gig_status" -eq 2 ]; then
      err "gh-identity-guard: test environment unavailable (node/npx); required check skipped"
    else
      err "gh-identity-guard: test suite failed (exit $gig_status)"
    fi
  fi
else
  err "gh-identity-guard: scripts/test-gh-identity-guard.sh missing or not executable; required check skipped"
fi

# --- 9b-ter. gh-identity-guard pre-push hook tests (#257) ------------------
info "Running gh-identity-guard pre-push hook tests"
if [ -x scripts/test-gh-identity-hook.sh ]; then
  if gih_output="$(scripts/test-gh-identity-hook.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$gih_output"
    fi
    ok "gh-identity-guard hook: tests passed"
  else
    gih_status=$?
    printf '%s\n' "$gih_output" >&2
    err "gh-identity-guard hook: test suite failed (exit $gih_status)"
  fi
else
  err "gh-identity-guard hook: scripts/test-gh-identity-hook.sh missing or not executable; required check skipped"
fi

# --- 9b-quater. secrets-guard test suite (#258) ----------------------------
info "Running secrets-guard test suite"
if [ -x scripts/test-secrets-guard.sh ]; then
  if sg_output="$(scripts/test-secrets-guard.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$sg_output"
    fi
    ok "secrets-guard: tests passed"
  else
    sg_status=$?
    printf '%s\n' "$sg_output" >&2
    if [ "$sg_status" -eq 2 ]; then
      err "secrets-guard: test environment unavailable (node/npx); required check skipped"
    else
      err "secrets-guard: test suite failed (exit $sg_status)"
    fi
  fi
else
  err "secrets-guard: scripts/test-secrets-guard.sh missing or not executable; required check skipped"
fi

# --- 9b-quinquies. secrets-guard pre-commit hook tests (#922) --------------
info "Running secrets-guard pre-commit hook tests"
if [ -x scripts/test-secrets-guard-hook.sh ]; then
  if sgh_output="$(scripts/test-secrets-guard-hook.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$sgh_output"
    fi
    ok "secrets-guard hook: tests passed"
  else
    sgh_status=$?
    printf '%s\n' "$sgh_output" >&2
    if [ "$sgh_status" -eq 2 ]; then
      err "secrets-guard hook: test environment unavailable; required check skipped"
    else
      err "secrets-guard hook: test suite failed (exit $sgh_status)"
    fi
  fi
else
  err "secrets-guard hook: scripts/test-secrets-guard-hook.sh missing or not executable; required check skipped"
fi

# --- 9b-sexies. bash-destructive-guard test suite (#258) -------------------
info "Running bash-destructive-guard test suite"
if [ -x scripts/test-bash-destructive-guard.sh ]; then
  if bdg_output="$(scripts/test-bash-destructive-guard.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$bdg_output"
    fi
    ok "bash-destructive-guard: tests passed"
  else
    bdg_status=$?
    printf '%s\n' "$bdg_output" >&2
    if [ "$bdg_status" -eq 2 ]; then
      err "bash-destructive-guard: test environment unavailable (node/npx); required check skipped"
    else
      err "bash-destructive-guard: test suite failed (exit $bdg_status)"
    fi
  fi
else
  err "bash-destructive-guard: scripts/test-bash-destructive-guard.sh missing or not executable; required check skipped"
fi

# --- 9b-septies. package-agent-broker test suite (#916, ADR-0128) ----------
info "Running package-agent-broker test suite"
if [ -x scripts/test-package-agent-broker.sh ]; then
  if pab_output="$(scripts/test-package-agent-broker.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$pab_output"
    fi
    ok "package-agent-broker: tests passed"
  else
    pab_status=$?
    printf '%s\n' "$pab_output" >&2
    if [ "$pab_status" -eq 2 ]; then
      err "package-agent-broker: test environment unavailable (node/npx); required check skipped"
    else
      err "package-agent-broker: test suite failed (exit $pab_status)"
    fi
  fi
else
  err "package-agent-broker: scripts/test-package-agent-broker.sh missing or not executable; required check skipped"
fi

# --- 9b-septies-bis. commit-trailer-guard hook tests (#1028, ADR-0143) -----
# The commit-msg hook's match set is test-pinned: the suite proves each
# attribution class strips, each exclusion (Signed-off-by, prose) survives,
# and the end-to-end path (real repo, real commit) lands clean.
info "Running commit-trailer-guard hook tests"
if [ -x tests/commit-trailer-guard/run-tests.sh ]; then
  if ctg_output="$(tests/commit-trailer-guard/run-tests.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$ctg_output"
    fi
    ok "commit-trailer-guard: hook tests passed"
  else
    ctg_status=$?
    printf '%s\n' "$ctg_output" >&2
    if [ "$ctg_status" -eq 2 ]; then
      err "commit-trailer-guard: test environment unavailable; required check skipped"
    else
      err "commit-trailer-guard: hook tests failed (exit $ctg_status)"
    fi
  fi
else
  err "commit-trailer-guard: tests/commit-trailer-guard/run-tests.sh missing or not executable; required check skipped"
fi

# --- 9b-octies. guard-mutation verification (#931, ADR-0132) ---------------
# Proves the security-guard regression tests actually fail when their guard is
# removed. A guard that still passes on buggy code certifies the gap (#916), so
# a green suite is evidence only once it has been seen to go red. The harness
# mutates tracked source in place and restores it, and refuses outright if the
# target already carries uncommitted work.
info "Running guard-mutation harness self-tests"
if [ -x tests/guard-mutations/run-tests.sh ]; then
  if gmh_output="$(tests/guard-mutations/run-tests.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$gmh_output"
    fi
    ok "guard-mutations: harness fail-closed self-tests passed"
  else
    gmh_status=$?
    printf '%s\n' "$gmh_output" >&2
    if [ "$gmh_status" -eq 2 ]; then
      err "guard-mutations: self-test environment unavailable; required check skipped"
    else
      err "guard-mutations: harness self-tests failed (exit $gmh_status)"
    fi
  fi
else
  err "guard-mutations: tests/guard-mutations/run-tests.sh missing or not executable; required check skipped"
fi

info "Running guard-mutation verification"
if [ -x scripts/verify-guard-mutations.sh ]; then
  if gm_output="$(scripts/verify-guard-mutations.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$gm_output"
    fi
    ok "guard-mutations: every registered guard is covered by a failing test"
  else
    gm_status=$?
    printf '%s\n' "$gm_output" >&2
    if [ "$gm_status" -eq 2 ]; then
      err "guard-mutations: verification environment unavailable; required check skipped"
    else
      err "guard-mutations: a registered guard went undetected (exit $gm_status)"
    fi
  fi
else
  err "guard-mutations: scripts/verify-guard-mutations.sh missing or not executable; required check skipped"
fi

# --- 9c. extension type-check (ADR-0021) -----------------------------------
info "Running typecheck-extensions"
if [ -x scripts/typecheck-extensions.sh ]; then
  if tc_output="$(scripts/typecheck-extensions.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$tc_output"
    fi
    ok "typecheck-extensions: all extensions clean"
  else
    tc_status=$?
    printf '%s\n' "$tc_output" >&2
    if [ "$tc_status" -eq 2 ]; then
      err "typecheck-extensions: environment unavailable; required check skipped"
    else
      err "typecheck-extensions: failed (exit $tc_status)"
    fi
  fi
else
  err "typecheck-extensions: scripts/typecheck-extensions.sh missing or not executable; required check skipped"
fi

# --- 9d. extension lint (ADR-0021) -----------------------------------------
info "Running lint-extensions"
if [ -x scripts/lint-extensions.sh ]; then
  if le_output="$(scripts/lint-extensions.sh 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$le_output"
    fi
    ok "lint-extensions: no errors ($(printf '%s' "$le_output" | tail -1))"
  else
    le_status=$?
    printf '%s\n' "$le_output" >&2
    if [ "$le_status" -eq 2 ]; then
      err "lint-extensions: environment unavailable; required check skipped"
    else
      err "lint-extensions: failed (exit $le_status)"
    fi
  fi
else
  err "lint-extensions: scripts/lint-extensions.sh missing or not executable; required check skipped"
fi

# --- 9e. shellcheck gate over the repo's own shell scripts (#425, ADR-0060) -
# The shellcheck binary is vendored + sha256-pinned (ADR-0011) but was never run
# against the repo's own scripts/ + hooks/ — only its pin was structurally
# validated (see validate-shellcheck-vendor.sh). This closes the shell analysis
# gap that mirror-side CodeQL (JavaScript/TypeScript only) cannot cover, the
# free defense-in-depth gate decided in ADR-0060. Floor is `warning`: it gates
# real bugs (SC2xxx) and ignores style/info noise. `--external-sources` follows
# sourced lib/ files. The CI validate workflow installs the pinned shellcheck
# (mirroring the gitleaks step); a local run without it is a required-check
# error, consistent with the markdownlint/lint-extensions treatment below/above.
info "Running shellcheck over scripts/, hooks/, install.sh, update.sh, install-expertise.sh, setup.sh"
if ! command -v shellcheck >/dev/null 2>&1; then
  err "shellcheck: binary not on PATH (vendored pin agent/vendor/shellcheck/, ADR-0011); shell lint gate cannot run"
else
  sc_targets="$(find scripts hooks -name '*.sh' -type f; ls install.sh update.sh install-expertise.sh setup.sh 2>/dev/null)"
  sc_count="$(printf '%s\n' "$sc_targets" | grep -c .)"
  if sc_output="$(printf '%s\n' "$sc_targets" | xargs shellcheck --external-sources --severity=warning 2>&1)"; then
    ok "shellcheck: clean (severity>=warning) across $sc_count shell script(s)"
  else
    printf '%s\n' "$sc_output" >&2
    err "shellcheck: findings at/above warning severity (see output above)"
  fi
fi

# --- 9f. Section-label uniqueness in this script (#996) --------------------
# This script's own `# --- <label>.` section labels are the citation handle for
# its gates: ADR-0088, ADR-0137, and ADR-0139 all reference them by ordinal
# ("validate.sh §6b-quater", "§6b-quinquies"). A label used twice makes every
# such citation ambiguous, and the collision produces no signal at all — the
# script runs identically, so it is found only by a reader who follows a
# reference and lands on the wrong gate. That is exactly what #993 was: the
# cross-extension gate cited "the 6b-ter gate" for a block-scalar parse style
# belonging to the mirror-target gate, while a search for that label reached the
# vault gate first.
#
# Hand-fixing the instance does not fix the class. Choosing an ordinal means
# eyeballing 60+ headers, and #993's implementation turned up a SECOND,
# long-unnoticed duplicate (`6f`, used by both the install-helpers and
# sync-mirror sections). Two independent collisions in one file is why this is a
# gate and not a code-review habit — the ADR-0139 argument that a rule failing
# silently is a rule that eventually gets broken.
#
# Uniqueness only, deliberately NOT positional ordering: `6b-quater-pre`
# precedes `6b-quater` and the `9a-*` suites interleave among the `9b-*` ones,
# both harmless and not worth churning.
info "Section-label uniqueness in validate.sh (#996)"
sl_bad=0
# Absolute, not ${BASH_SOURCE[0]}: the script cds to REPO_DIR at startup, so a
# relative invocation from another cwd would leave that path dangling here.
sl_self="$REPO_DIR/scripts/validate.sh"
# Labels only — the un-numbered prose dividers ("Output helpers", "Summary")
# carry no period and are skipped by the pattern rather than by a name list.
sl_labels="$(sed -nE 's/^# --- ([^.]+)\..*/\1/p' "$sl_self")"
sl_count="$(printf '%s\n' "$sl_labels" | grep -c . || true)"
if [ "${sl_count:-0}" -eq 0 ]; then
  err "section-labels: extracted no '# --- <label>.' headers from $sl_self — the header convention changed and this gate is blind; fix the pattern rather than deleting the check"
  sl_bad=1
else
  while IFS= read -r sl_dupe; do
    [ -n "$sl_dupe" ] || continue
    sl_lines="$(grep -nE "^# --- ${sl_dupe}\." "$sl_self" | cut -d: -f1 | tr '\n' ' ')"
    err "section-labels: '$sl_dupe' is used by more than one section (lines: ${sl_lines% }) — ordinal citations to it are ambiguous (#996)"
    sl_bad=1
  done < <(printf '%s\n' "$sl_labels" | sort | uniq -d)
fi
if [ "$sl_bad" -eq 0 ]; then
  ok "section-labels: all $sl_count section ordinals in validate.sh are unique"
fi

# --- 9f-bis. stdin detachment in this script (#1154) ------------------------
# The `exec </dev/null` at the top of this file is what keeps every stage's
# subprocess from inheriting a harness stdin that never reaches EOF. Deleting
# it produces no signal until the next harness-launched run hangs at whichever
# stage first reads stdin (#1152 took 70 minutes to diagnose). Two checks: the
# redirect line sits in the preamble above the first `# --- ` section header
# (a line moved below a stage would pass a position-blind grep), and fd 0
# really is /dev/null at this point in the run. The runtime leg is tautological
# when the caller already passes `</dev/null`, which is why the grep leg exists;
# the grep leg cannot see whether the line executes, which is why the runtime
# leg exists. If the redirect is legitimately reformatted, fix the pattern
# rather than deleting the check.
info "stdin detachment in validate.sh (#1154)"
sd_bad=0
sd_self="$REPO_DIR/scripts/validate.sh"
if ! awk '/^# --- /{exit} {print}' "$sd_self" | grep -qE '^[[:space:]]*exec[[:space:]]+0?<[[:space:]]*/dev/null'; then
  err "stdin-detach: no 'exec </dev/null' line in the preamble of $sd_self (above the first '# --- ' section header) — stages would inherit the caller's stdin (#1154)"
  sd_bad=1
fi
if [ ! -e /dev/stdin ]; then
  # /dev/stdin resolves through /proc (Linux) or /dev/fd (macOS); a host without
  # either cannot evaluate the runtime leg, and that is an environment gap, not
  # evidence the redirect failed.
  warn "stdin-detach: /dev/stdin is not resolvable on this host; runtime fd 0 check skipped (#1154)"
elif ! [ /dev/stdin -ef /dev/null ]; then
  err "stdin-detach: fd 0 is not /dev/null at §9f-bis — the startup redirect is not in effect (#1154)"
  sd_bad=1
fi
if [ "$sd_bad" -eq 0 ]; then
  ok "stdin-detach: exec line present in the preamble and fd 0 is /dev/null"
fi

# --- 10. markdownlint -------------------------------------------------------
# Runs markdownlint-cli2 across all authored markdown using the repo's
# .markdownlint-cli2.yaml configuration. Pinned to v0.22.1 for reproducibility
# (matches the version invoked by the `linter` subagent).
info "Running markdownlint-cli2"
if [ ! -f .markdownlint-cli2.yaml ]; then
  err "markdownlint: .markdownlint-cli2.yaml missing at repo root"
elif ! command -v npx >/dev/null 2>&1; then
  err "markdownlint: npx not found; markdownlint is a required check (install Node.js to enable)"
else
  if ml_output="$(npx --yes markdownlint-cli2@0.22.1 2>&1)"; then
    if [ "$VERBOSE" = "1" ]; then
      printf '%s\n' "$ml_output"
    fi
    ok "markdownlint: clean"
  else
    printf '%s\n' "$ml_output" >&2
    err "markdownlint: violations found (see output above)"
  fi
fi

# --- Summary ---------------------------------------------------------------
echo
if [ "$errors" -gt 0 ]; then
  echo "${RED}FAIL${RST} — $errors error(s), $warnings warning(s), $checks check(s) ok"
  exit 1
fi
echo "${GRN}PASS${RST} — $errors error(s), $warnings warning(s), $checks check(s) ok"
exit 0
