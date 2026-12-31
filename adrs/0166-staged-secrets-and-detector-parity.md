---
status: Accepted
date: 2026-12-30
---

# ADR-0166: Scan staged secrets and align detector coverage

- **Status:** Accepted
- **Supersedes:** [ADR-0071](0071-secret-pattern-lockstep-reconciliation.md)
- **Related:** [ADR-0088](0088-cross-extension-import-boundary.md), [ADR-0111](0111-secrets-guard-pattern-reconciliation.md)

## Context and problem statement

Reading the working copy after staging let later edits hide a finding or block
a clean commit. A rename could move content to a sensitive path without a
content change. Whole-directory exemptions also left test code unchecked.

ADR-0071 capped JWT segments at 4,000 characters to limit repeated V8
backtracking. The limit also missed signed shapes inside the scan window.
The Git hook needed a separate awk pass to implement that bound on macOS.

## Considered options

- Keep the cap and the extra pass. This preserves the known coverage gap.
- Copy the unanchored shell expression into JavaScript. Repeated header
  prefixes can cause repeated scans of the same long input.
- Keep standalone implementations and verify equivalent decisions with
  boundary tests. Use a matcher suited to each engine.

## Decision outcome

Adopt the third option. Keep the six content detectors in the Git hook,
the Pi extension and the shared scanner. Preserve independent mirror delivery
and validate the active patterns. JavaScript attempts the JWT check at the
start of each base64url run. A lookahead finds an embedded header without
restarting the full match at every prefix. Both engines require ten or more
characters after each header and payload prefix and in the signature.
There is no separate upper segment limit.

Git enumerates staged destinations with rename detection off and scans
stage-zero blobs. A clean scan returns 0, a finding returns 1 and an
inspection error returns 2. Only a clean result permits a normal commit.
A vault header still requires a content check. Key extensions are matched
case-insensitively. The vault path globs span directories.

Scan tests, specs and fixtures. Retain the template suffixes and Molecule
exclusion, explicit operator overrides and path allowlists. Prefer synthetic
placeholders or a narrow exception for a verified false positive.

## Consequences

Git scans the first 512 KiB of text. Binary content, deletions and submodule
pointers are excluded from content matching. Pi tool payloads retain their
524,288-code-unit sample. The shared scanner checks the supplied string.
A pattern match cannot establish credential validity. A directory containing
`vault` may cause an ordinary YAML file to require a header.

Run `scripts/test-secrets-guard-hook.sh`, the secrets-guard and expertise-client
detector tests, and the lockstep checks in `scripts/validate.sh` when changing
these rules. The Git hook remains usable without Node or a Pi installation.
