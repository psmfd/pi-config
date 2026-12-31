// P5 controlled installed-pi integration fixture. P6 owns protected-root canaries.
import { readFileSync, writeFileSync } from "node:fs";
import { testP5CommitWindow } from "../../../agent/extensions/shared/expertise-mutation-boundary.ts";

export default function p5Probe(pi) {
  pi.registerCommand("p5-probe", {
    description: "Run controlled P5 final-owner workspace operations",
    handler: async (_args, ctx) => {
      const output = process.env.P5_PROBE_OUT;
      if (!output) throw new Error("P5_PROBE_OUT is required");
      const selected = new Map(pi.getAllTools().map((tool) => [tool.name, tool]));
      const owners = {};
      for (const name of ["write", "edit", "bash"]) {
        const tool = selected.get(name);
        if (!tool) throw new Error(`missing tool: ${name}`);
        owners[name] = tool.sourceInfo;
      }
      if (process.env.P5_PROBE_MODE === "snapshot") {
        writeFileSync(output, `${JSON.stringify({ owners })}\n`, { mode: 0o600 });
        return;
      }
      const definitions = globalThis.__piP5Definitions;
      if (!definitions) throw new Error("P5 registered definitions were not exposed to the controlled probe");
      const editDefinition = globalThis.__piP5EditDefinition;
      if (!editDefinition) throw new Error("P5 hashline definition was not exposed to the controlled probe");
      const signal = new AbortController().signal;
      const update = () => {};
      if (process.env.P5_PROBE_MODE === "refusal") {
        writeFileSync("refuse-edit.txt", "seed\n", { mode: 0o600 });
        const refused = async (operation) => {
          try { await operation(); return false; } catch { return true; }
        };
        const refusals = {
          write: await refused(() => definitions.write.execute(
            "refuse-write", { path: "refuse-write.txt", content: "changed\n" }, signal, update, ctx,
          )),
          edit: await refused(() => editDefinition.execute(
            "refuse-edit",
            { path: "refuse-edit.txt", edits: [{ op: "replace_text", oldText: "seed", newText: "changed" }] },
            signal, update, ctx,
          )),
          bash: await refused(() => definitions.bash.execute(
            "refuse-bash", { command: "printf changed > refuse-bash.txt" }, signal, update, ctx,
          )),
        };
        writeFileSync(output, `${JSON.stringify({ owners, refusals })}\n`, { mode: 0o600 });
        return;
      }
      const preAborted = new AbortController();
      preAborted.abort();
      let preAbortedWriteRefused = false;
      let preAbortedBashRefused = false;
      try {
        await definitions.write.execute(
          "pre-aborted-write", { path: "pre-aborted-write.txt", content: "changed\n" },
          preAborted.signal, update, ctx,
        );
      } catch (error) { preAbortedWriteRefused = error instanceof Error && error.message === "aborted"; }
      try {
        await definitions.bash.execute(
          "pre-aborted-bash", { command: "printf changed > pre-aborted-bash.txt" },
          preAborted.signal, update, ctx,
        );
      } catch (error) { preAbortedBashRefused = error instanceof Error && error.message === "aborted"; }
      const overlapCwd = process.env.P5_OVERLAP_CWD;
      if (!overlapCwd) throw new Error("P5_OVERLAP_CWD is required");
      const overlapContext = new Proxy(ctx, {
        get(target, property, receiver) {
          return property === "cwd" ? overlapCwd : Reflect.get(target, property, receiver);
        },
      });
      let overlapRefused = false;
      try {
        await definitions.write.execute(
          "overlap-write", { path: "should-not-write.txt", content: "changed\n" },
          signal, update, overlapContext,
        );
      } catch (error) { overlapRefused = error instanceof Error && error.message.includes("P5_GRANT_OVERLAP"); }
      const writeResult = await definitions.write.execute(
        "p5-write",
        { path: "write.txt", content: "seed\n" },
        signal,
        update,
        ctx,
      );
      const editResult = await editDefinition.execute(
        "p5-edit",
        { path: "write.txt", edits: [{ op: "replace_text", oldText: "seed", newText: "edited" }] },
        signal,
        update,
        ctx,
      );
      const bashResult = await definitions.bash.execute(
        "p5-bash",
        { command: "test -n \"$PI_SESSION_ID\" && printf shell > bash.txt" },
        signal,
        update,
        ctx,
      );
      let timeoutRefused = false;
      try {
        await definitions.bash.execute(
          "p5-bash-timeout",
          { command: "trap '' TERM; (trap '' TERM; while :; do sleep 1; done) & wait", timeout: 0.05 },
          signal,
          update,
          ctx,
        );
      } catch (error) {
        timeoutRefused = error instanceof Error && error.message.includes("timed out after 0.05 seconds");
      }
      // A finite background child keeps both pipes after its wrapper exits.
      // Waiting for EOF instead of the timeout would take five seconds.
      let inheritedPipeTimeout = false;
      const started = performance.now();
      try {
        await definitions.bash.execute(
          "p5-inherited-output",
          {
            command: `(trap 'trap "" TERM; /usr/bin/setsid /bin/sleep 5 & echo $! > late.pid; exit' TERM; /bin/sleep 5 & wait) &
/usr/bin/setsid /bin/bash -c 'echo $$ > detached.pid; exec /bin/sleep 5' &`,
            timeout: 0.5,
          },
          signal,
          update,
          ctx,
        );
      } catch (error) {
        inheritedPipeTimeout = error instanceof Error &&
          error.message.includes("timed out after 0.5 seconds") && performance.now() - started < 4000;
        for (const marker of ["detached.pid", "late.pid"]) {
          const pid = Number(readFileSync(`${ctx.cwd}/${marker}`, "utf8"));
          if (!Number.isSafeInteger(pid) || pid <= 1) throw new Error("Invalid detached child PID");
          try {
            process.kill(pid, 0);
            inheritedPipeTimeout = false;
          } catch (probeError) {
            if (probeError.code !== "ESRCH") throw probeError;
          }
        }
      }
      const commitWindowAcknowledged = await testP5CommitWindow("commit-adapter.txt", ctx.cwd);
      writeFileSync(output, `${JSON.stringify({
        owners, writeResult, editResult, bashResult, timeoutRefused, inheritedPipeTimeout,
        preAbortedWriteRefused, preAbortedBashRefused, overlapRefused, commitWindowAcknowledged,
      })}\n`, { mode: 0o600 });
    },
  });
}
