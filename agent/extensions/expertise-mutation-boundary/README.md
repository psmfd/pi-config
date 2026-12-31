# Expertise mutation boundary

First-party A2/P5 extension implementing the final `write` and `bash` owners required by ADR-0157 and ADR-0160.

Before P5 activation the extension is inert. Once the persistent activation marker
or v2 state exists, it keeps the final owners registered even when readiness is
invalid, so damaged state cannot expose built-in fallback. Session start and every
execution validate the pi/Bun/manifest tuple, full Landlock probe, exact installed
inventory and digests, and active boundary/hashline source projections. `write`
delegates final replacement to the generation-local bounded worker behind the
generation-local launcher. `bash` uses isolated system Python 3
(`/usr/bin/python3 -I -S`) to start the strict generation-local wrapper and
reap detached children. Background jobs extend the command lifetime.

Hashline `edit` retains its established model contract and delegates its final
replacement through the same worker. After activation, its own off-switch retains
the refusing P5-backed `edit` owner rather than exposing built-in edit. Session
start establishes a lifecycle-scoped readiness epoch; shutdown and replacement
invalidate it. Definitions are recreated per current `ctx.cwd`, with signal, bash
timeout, streamed bounded output, and pi session environment preserved.
Shell TERM-to-KILL escalation is delegated to the manifest-attested static pidfd
helper, which opens a stable descriptor before start-time verification and signaling.
The file worker is never force-killed after entering its atomic commit protocol.

Diagnostic switches `PI_EXPERTISE_MUTATION_BOUNDARY=0`, `PI_HASHLINE_EDIT=0`,
and `SKIP_BASH_CONFINEMENT=1` invalidate readiness after activation; they do not
remove the refusing owners. P6 retains production discovery, protected-root alias,
reload, collision, and race canaries.
