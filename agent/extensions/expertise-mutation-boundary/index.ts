/**
 * A2/P5 final write and bash owners. After v2 activation, invalid installed
 * state keeps refusing owners registered so it cannot expose built-in fallback.
 */
import {
  createBashToolDefinition,
  createWriteToolDefinition,
  type ExtensionAPI,
} from "@earendil-works/pi-coding-agent";
import {
  loadP5Runtime,
  p5BoundaryRequired,
  runWithP5Bash,
  writeWithP5Worker,
} from "../shared/expertise-mutation-boundary.ts";

export default function expertiseMutationBoundary(pi: ExtensionAPI): void {
  if (!p5BoundaryRequired()) return;

  let lifecycleGeneration = 0;
  let readyGeneration = 0;

  const requireFreshReadiness = async (): Promise<void> => {
    if (readyGeneration === 0 || readyGeneration !== lifecycleGeneration) {
      throw new Error("[P5_READINESS_STALE] mutation-boundary readiness is stale");
    }
    await loadP5Runtime();
  };

  pi.on("session_start", async () => {
    lifecycleGeneration += 1;
    readyGeneration = 0;
    await loadP5Runtime();
    readyGeneration = lifecycleGeneration;
  });
  pi.on("session_shutdown", () => {
    readyGeneration = 0;
  });

  const writeTemplate = createWriteToolDefinition(process.cwd());
  const writeDefinition: typeof writeTemplate = {
    ...writeTemplate,
    async execute(toolCallId, params, signal, onUpdate, ctx) {
      if (signal?.aborted === true) throw new Error("aborted");
      await requireFreshReadiness();
      const writeTool = createWriteToolDefinition(ctx.cwd, {
        operations: {
          async mkdir(_path: string): Promise<void> {
            // The bounded worker owns recursive target-directory creation.
          },
          async writeFile(path: string, content: string): Promise<void> {
            await writeWithP5Worker(path, content, ctx.cwd, signal);
          },
        },
      });
      return writeTool.execute(toolCallId, params, signal, onUpdate, ctx);
    },
  };
  pi.registerTool(writeDefinition);

  const bashTemplate = createBashToolDefinition(process.cwd());
  const bashDefinition: typeof bashTemplate = {
    ...bashTemplate,
    async execute(toolCallId, params, signal, onUpdate, ctx) {
      if (signal?.aborted === true) throw new Error("aborted");
      await requireFreshReadiness();
      const bashTool = createBashToolDefinition(ctx.cwd, {
        operations: {
          async exec(command, executionCwd, options) {
            return runWithP5Bash(command, executionCwd, options);
          },
        },
      });
      return bashTool.execute(toolCallId, params, signal, onUpdate, ctx);
    },
  };
  pi.registerTool(bashDefinition);

  if (process.env.PI_P5_TEST_PROBE === "1") {
    const testGlobal = globalThis as typeof globalThis & {
      __piP5Definitions?: { write: typeof writeDefinition; bash: typeof bashDefinition };
    };
    testGlobal.__piP5Definitions = { write: writeDefinition, bash: bashDefinition };
  }
}
