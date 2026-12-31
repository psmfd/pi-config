import { createHash } from "node:crypto";
import { spawn, spawnSync } from "node:child_process";
import { lstatSync, readFileSync, readdirSync, realpathSync } from "node:fs";
import { lstat, mkdir, mkdtemp, readFile, readdir, realpath, rm, stat } from "node:fs/promises";
import { userInfo } from "node:os";
import { dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const GENERATION_RE = /^v2-linux-arm64-expertise-runtime-[0-9a-f]{12}$/;
const SHA256_RE = /^[0-9a-f]{64}$/;
const ALLOWED_ROLES = new Set(["native-library", "worker", "signal-helper", "wrapper", "launcher", "extension", "data"]);
const POLICY = Object.freeze({
  pi: "v0.85.1-psmfd.1",
  bun: "1.3.10",
  sqlite: "3.51.2",
  piExecutableRelativePath: ".cache/pi_config/pi-v0.85.1-psmfd.1/pi/pi",
  piExecutableSha256: "71fdf7c8aacb6c7e30f8fbee720df89e3a4d8e64a05eb01dd3192ef22cadd901",
});
const MAX_DIAGNOSTIC_BYTES = 64 * 1024;
const MAX_TIMEOUT_SECONDS = 2_147_483_647 / 1000;

export type P5Runtime = {
  root: string;
  generation: string;
  generationPath: string;
  workerPath: string;
  signalHelperPath: string;
  wrapperPath: string;
  launcherPath: string;
};

type ManifestFile = {
  path: string;
  archivePath: string;
  sha256: string;
  size: number;
  mode: "0600" | "0700";
  role: string;
  version: string;
};

type Manifest = {
  schemaVersion: 2;
  generation: string;
  platform: { os: "linux"; arch: "arm64" };
  compatibility: { pi: string; bun: string; sqlite: string };
  source: { kind: "repository"; path: string; sha256: string };
  files: ManifestFile[];
};

type ProcessResult = { stdout: string; stderr: string; exitCode: number | null; cancelled: boolean };
type ProcessOptions = {
  signal?: AbortSignal;
  timeoutSeconds?: number;
  env?: NodeJS.ProcessEnv;
  onData?: (data: Buffer) => void;
  collect?: boolean;
  commitWinsCancellation?: boolean;
  forceKill?: boolean;
  signalHelperPath?: string;
};

function accountHome(): string {
  return userInfo().homedir;
}

function dataRoot(): string {
  return join(accountHome(), ".local", "share", "agent-expertise");
}

function runtimeRoot(): string {
  return join(dataRoot(), "runtime");
}

function activationMarker(): string {
  return join(dataRoot(), "mutation-boundary-required");
}

/** Once v2 is selected, edit never falls back merely because state is damaged. */
export function p5BoundaryRequired(): boolean {
  // Hermetic Node-only unit seam; the production pi/Bun process cannot take it.
  if (process.versions.bun === undefined && process.env.PI_P5_TEST_PREACTIVATION === "1") return false;
  try {
    lstatSync(activationMarker());
    return true;
  } catch (error: unknown) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") return true;
  }
  const root = runtimeRoot();
  try {
    const selector = JSON.parse(readFileSync(join(root, "current-generation"), "utf8")) as { schemaVersion?: unknown };
    if (selector.schemaVersion === 2) return true;
    return readdirSync(join(root, "generations")).some((name) => GENERATION_RE.test(name));
  } catch (_error: unknown) {
    try {
      lstatSync(root);
      return true;
    } catch (rootError: unknown) {
      return (rootError as NodeJS.ErrnoException).code !== "ENOENT";
    }
  }
}

function fail(code: string, detail?: string): never {
  throw new Error(`[P5_${code}]${detail ? ` ${detail}` : ""}`);
}

function canonical(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (value && typeof value === "object") {
    return `{${Object.entries(value as Record<string, unknown>)
      .sort(([left], [right]) => left.localeCompare(right))
      .map(([key, item]) => `${JSON.stringify(key)}:${canonical(item)}`)
      .join(",")}}`;
  }
  return JSON.stringify(value);
}

function digestBytes(bytes: Uint8Array): string {
  return createHash("sha256").update(bytes).digest("hex");
}

function assertExactKeys(value: unknown, keys: readonly string[], code: string): asserts value is Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) fail(code);
  const actual = Object.keys(value as Record<string, unknown>).sort();
  const expected = [...keys].sort();
  if (actual.length !== expected.length || actual.some((key, index) => key !== expected[index])) fail(code);
}

function safeRelative(value: unknown, code: string): string {
  if (typeof value !== "string" || !value || value.includes("\\") || value.includes("\0") || isAbsolute(value)) fail(code);
  const parts = value.split("/");
  if (parts.some((part) => !part || part === "." || part === "..")) fail(code);
  return value;
}

function parseManifest(raw: string): Manifest {
  let parsed: unknown;
  try { parsed = JSON.parse(raw); } catch { return fail("MANIFEST_JSON"); }
  assertExactKeys(parsed, ["schemaVersion", "generation", "platform", "compatibility", "source", "files"], "MANIFEST_KEYS");
  const manifest = parsed as unknown as Manifest;
  if (manifest.schemaVersion !== 2 || !GENERATION_RE.test(manifest.generation)) fail("MANIFEST_VERSION");
  assertExactKeys(manifest.platform, ["os", "arch"], "MANIFEST_PLATFORM");
  if (manifest.platform.os !== "linux" || manifest.platform.arch !== "arm64") fail("MANIFEST_PLATFORM");
  assertExactKeys(manifest.compatibility, ["pi", "bun", "sqlite"], "MANIFEST_COMPATIBILITY");
  if (manifest.compatibility.pi !== POLICY.pi || manifest.compatibility.bun !== POLICY.bun || manifest.compatibility.sqlite !== POLICY.sqlite) {
    fail("MANIFEST_COMPATIBILITY");
  }
  assertExactKeys(manifest.source, ["kind", "path", "sha256"], "MANIFEST_SOURCE");
  if (manifest.source.kind !== "repository" || !SHA256_RE.test(manifest.source.sha256)) fail("MANIFEST_SOURCE");
  safeRelative(manifest.source.path, "MANIFEST_SOURCE");
  if (!Array.isArray(manifest.files) || manifest.files.length === 0) fail("MANIFEST_FILES");
  const paths = new Set<string>();
  const archivePaths = new Set<string>();
  for (const file of manifest.files) {
    assertExactKeys(file, ["path", "archivePath", "sha256", "size", "mode", "role", "version"], "MANIFEST_FILE_KEYS");
    const path = safeRelative(file.path, "MANIFEST_FILE_PATH");
    const archivePath = safeRelative(file.archivePath, "MANIFEST_ARCHIVE_PATH");
    if (paths.has(path) || archivePaths.has(archivePath)) fail("MANIFEST_FILE_DUPLICATE");
    paths.add(path);
    archivePaths.add(archivePath);
    const nonExecutable = file.role === "native-library" || file.role === "extension" || file.role === "data";
    if (!SHA256_RE.test(file.sha256) || !Number.isSafeInteger(file.size) || file.size <= 0 ||
        !ALLOWED_ROLES.has(file.role) || !file.version || (nonExecutable ? file.mode !== "0600" : file.mode !== "0700")) {
      fail("MANIFEST_FILE_VALUE");
    }
  }
  const identityValue = { ...manifest, generation: undefined };
  delete (identityValue as { generation?: unknown }).generation;
  const identity = digestBytes(Buffer.from(`${canonical(identityValue)}\n`));
  if (!manifest.generation.endsWith(identity.slice(0, 12))) fail("GENERATION_IDENTITY");
  return manifest;
}

async function inspectFile(path: string, file: ManifestFile, uid: number): Promise<void> {
  const metadata = await lstat(path).catch(() => fail("GENERATION_FILE_MISSING", file.path));
  const expectedMode = Number.parseInt(file.mode, 8);
  if (!metadata.isFile() || metadata.isSymbolicLink()) fail("GENERATION_FILE_TYPE", file.path);
  if (metadata.uid !== uid || (metadata.mode & 0o7777) !== expectedMode || metadata.nlink !== 1 || metadata.size !== file.size) {
    fail("GENERATION_FILE_METADATA", file.path);
  }
  if (digestBytes(await readFile(path)) !== file.sha256) fail("GENERATION_FILE_DIGEST", file.path);
}

async function inspectDirectory(path: string, uid: number, label: string): Promise<void> {
  const metadata = await lstat(path).catch(() => fail("GENERATION_DIRECTORY", label));
  if (!metadata.isDirectory() || metadata.isSymbolicLink() || metadata.uid !== uid || (metadata.mode & 0o7777) !== 0o700) {
    fail("GENERATION_DIRECTORY", label);
  }
}

async function inspectTrustedFile(path: string, uid: number, mode: number, label: string): Promise<void> {
  const metadata = await lstat(path).catch(() => fail(label));
  if (!metadata.isFile() || metadata.isSymbolicLink() || metadata.uid !== uid ||
      (metadata.mode & 0o7777) !== mode || metadata.nlink !== 1) fail(label);
}

async function assertGenerationInventory(generationPath: string, manifest: Manifest, uid: number): Promise<void> {
  const expectedFiles = new Set(["manifest.json", ...manifest.files.map((file) => file.path)]);
  const expectedDirectories = new Set<string>();
  for (const path of expectedFiles) {
    const parts = path.split("/");
    parts.pop();
    while (parts.length > 0) {
      expectedDirectories.add(parts.join("/"));
      parts.pop();
    }
  }
  const walk = async (directory: string, prefix: string): Promise<void> => {
    for (const entry of await readdir(directory, { withFileTypes: true })) {
      const relativePath = prefix ? `${prefix}/${entry.name}` : entry.name;
      const absolutePath = join(directory, entry.name);
      if (entry.isDirectory() && expectedDirectories.has(relativePath)) {
        await inspectDirectory(absolutePath, uid, relativePath);
        await walk(absolutePath, relativePath);
      } else if (!(entry.isFile() && expectedFiles.has(relativePath))) {
        fail("GENERATION_INVENTORY", relativePath);
      }
    }
  };
  await walk(generationPath, "");
}

async function assertProjectionClosure(generationPath: string, manifest: Manifest, uid: number): Promise<void> {
  const extensionRoot = dirname(dirname(fileURLToPath(import.meta.url)));
  const projections = manifest.files.filter((file) => file.role === "extension");
  if (projections.length === 0) fail("PROJECTION_EMPTY");
  for (const projection of projections) {
    if (!projection.path.startsWith("extensions/")) fail("PROJECTION_PATH", projection.path);
    const livePath = join(extensionRoot, projection.path.slice("extensions/".length));
    const metadata = await lstat(livePath).catch(() => fail("PROJECTION_MISSING", projection.path));
    if (!metadata.isFile() || metadata.isSymbolicLink() || metadata.uid !== uid || metadata.nlink !== 1 || metadata.size !== projection.size) {
      fail("PROJECTION_METADATA", projection.path);
    }
    if (digestBytes(await readFile(livePath)) !== projection.sha256) fail("PROJECTION_DIGEST", projection.path);
    if (digestBytes(await readFile(join(generationPath, projection.path))) !== projection.sha256) fail("PROJECTION_INSTALLED", projection.path);
  }
}

function killProcessGroup(pid: number | undefined, signal: NodeJS.Signals): void {
  if (pid === undefined) return;
  try { process.kill(-pid, signal); } catch { try { process.kill(pid, signal); } catch { /* already gone */ } }
}

function processTreePids(rootPid: number | undefined): number[] {
  if (rootPid === undefined) return [];
  const parents = new Map<number, number>();
  try {
    for (const name of readdirSync("/proc")) {
      if (!/^[0-9]+$/.test(name)) continue;
      try {
        const value = readFileSync(`/proc/${name}/stat`, "utf8");
        const suffix = value.slice(value.lastIndexOf(")") + 2).split(" ");
        const parent = Number(suffix[1]);
        if (Number.isSafeInteger(parent)) parents.set(Number(name), parent);
      } catch { /* process exited during snapshot */ }
    }
  } catch { return [rootPid]; }
  const result = [rootPid];
  for (let index = 0; index < result.length; index += 1) {
    const parent = result[index];
    for (const [pid, ppid] of parents) if (ppid === parent && !result.includes(pid)) result.push(pid);
  }
  return result;
}

function processStartTime(pid: number): string | null {
  try {
    const value = readFileSync(`/proc/${pid}/stat`, "utf8");
    const suffix = value.slice(value.lastIndexOf(")") + 2).split(" ");
    return suffix[19] ?? null;
  } catch { return null; }
}

function signalProcesses(pids: readonly number[], signal: NodeJS.Signals): void {
  for (const pid of pids) { try { process.kill(pid, signal); } catch { /* already gone */ } }
}

// Linux P5 bash only. Keep detached grandchildren under the process-tree
// root until they exit, even if their shell exits before cancellation.
// A caught TERM resets on exec in the wrapper. The reaper must stay alive
// for the adapter's pidfd escalation, including for TERM-resistant children.
const BASH_REAPER = `
import ctypes, os, signal, subprocess, sys
if ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) != 0:  # PR_SET_CHILD_SUBREAPER
    sys.exit(125)
# Bound the wait even if the pidfd helper fails. The alarm is not
# inherited across fork, and the wrapper receives default TERM on exec.
signal.signal(signal.SIGALRM, signal.SIG_DFL)
signal.signal(signal.SIGTERM, lambda *_: signal.alarm(2))
shell = subprocess.Popen(sys.argv[1:])
status = shell.wait()
while True:
    try:
        os.wait()
    except ChildProcessError:
        break
sys.exit(status if status >= 0 else 128 - status)
`;

async function runProcess(executable: string, args: string[], cwd: string, input: string | undefined, options: ProcessOptions = {}): Promise<ProcessResult> {
  if (options.timeoutSeconds !== undefined &&
      (!Number.isFinite(options.timeoutSeconds) || options.timeoutSeconds <= 0 || options.timeoutSeconds > MAX_TIMEOUT_SECONDS)) {
    throw new Error("Invalid timeout: must be a finite number of seconds within the supported timer range");
  }
  if (options.signal?.aborted === true) throw new Error("aborted");
  return new Promise((resolvePromise, reject) => {
    const child = spawn(executable, args, {
      cwd,
      detached: true,
      env: options.env ?? {},
      stdio: ["pipe", "pipe", "pipe"],
      windowsHide: true,
    });
    const stdout: Buffer[] = [];
    const stderr: Buffer[] = [];
    let collected = 0;
    let cancelled = false;
    let timedOut = false;
    let overflow = false;
    let settled = false;
    let escalation: NodeJS.Timeout | undefined;
    const terminationPids = new Map<number, string>();
    const snapshotTree = (): void => {
      for (const pid of processTreePids(child.pid)) {
        const startTime = processStartTime(pid);
        if (startTime !== null) terminationPids.set(pid, startTime);
      }
    };
    const terminate = (): void => {
      // The direct child may have exited while a descendant still holds
      // the pipes. Do not signal a recycled PID or wait for inherited EOF.
      const running = child.exitCode === null && child.signalCode === null;
      if (!options.commitWinsCancellation) {
        child.stdout.destroy();
        child.stderr.destroy();
        child.stdin.destroy();
      }
      if (!running) return;
      snapshotTree();
      killProcessGroup(child.pid, "SIGTERM");
      signalProcesses([...terminationPids.keys()], "SIGTERM");
      if (options.forceKill !== false && escalation === undefined) {
        escalation = setTimeout(() => {
          const helper = options.signalHelperPath;
          if (helper === undefined || child.exitCode !== null || child.signalCode !== null) return;
          // Include descendants started by TERM handlers during the grace
          // period. Refresh only while the original subreaper is alive.
          if (child.pid === undefined || processStartTime(child.pid) !== terminationPids.get(child.pid)) return;
          terminationPids.clear();
          snapshotTree();
          // Let the subreaper collect the killed children before returning.
          terminationPids.delete(child.pid);
          for (const [pid, startTime] of [...terminationPids].reverse()) {
            spawnSync(helper, [String(pid), startTime, String(9)], { env: {}, stdio: "ignore", timeout: 1000 });
          }
        }, 250);
        escalation.unref();
      }
    };
    const abort = (): void => { cancelled = true; terminate(); };
    const timer = options.timeoutSeconds === undefined ? undefined : setTimeout(() => {
      timedOut = true;
      terminate();
    }, options.timeoutSeconds * 1000);
    options.signal?.addEventListener("abort", abort, { once: true });
    child.once("error", (error) => { if (!settled) { settled = true; reject(error); } });
    const consume = (destination: Buffer[], chunk: Buffer): void => {
      options.onData?.(chunk);
      if (options.collect !== true) return;
      collected += chunk.length;
      if (collected > MAX_DIAGNOSTIC_BYTES) {
        overflow = true;
        terminate();
        return;
      }
      destination.push(chunk);
    };
    child.stdout.on("data", (chunk: Buffer) => consume(stdout, chunk));
    child.stderr.on("data", (chunk: Buffer) => consume(stderr, chunk));
    child.stdin.on("error", (error: NodeJS.ErrnoException) => {
      if (error.code !== "EPIPE" && !settled) { settled = true; reject(error); }
    });
    child.once("close", (code) => {
      if (timer !== undefined) clearTimeout(timer);
      if (options.forceKill === false && escalation !== undefined) clearTimeout(escalation);
      options.signal?.removeEventListener("abort", abort);
      if (settled) return;
      settled = true;
      if (overflow) return reject(new Error("P5 child diagnostic output exceeded 64 KiB"));
      if (timedOut) return reject(new Error(`timeout:${options.timeoutSeconds}`));
      if ((cancelled || options.signal?.aborted === true) && options.commitWinsCancellation === true && code === 0) {
        return resolvePromise({ stdout: Buffer.concat(stdout).toString("utf8"), stderr: Buffer.concat(stderr).toString("utf8"), exitCode: code, cancelled });
      }
      if (cancelled || options.signal?.aborted === true) return reject(new Error("aborted"));
      resolvePromise({ stdout: Buffer.concat(stdout).toString("utf8"), stderr: Buffer.concat(stderr).toString("utf8"), exitCode: code, cancelled });
    });
    if (input === undefined) child.stdin.end(); else child.stdin.end(input, "utf8");
  });
}

async function fullProbe(launcherPath: string): Promise<void> {
  const output = await runProcess(launcherPath, ["--probe"], "/", undefined, { collect: true, timeoutSeconds: 5, forceKill: false });
  if (output.exitCode !== 0 || !/fully enforced/i.test(output.stdout)) fail("LANDLOCK_PROBE");
}

export async function loadP5Runtime(): Promise<P5Runtime> {
  if (process.platform !== "linux" || process.arch !== "arm64") fail("PLATFORM");
  if (process.env.PI_EXPERTISE_MUTATION_BOUNDARY === "0") fail("BOUNDARY_DISABLED");
  if (process.env.SKIP_BASH_CONFINEMENT === "1") fail("CONFINEMENT_BYPASSED");
  if (process.env.PI_HASHLINE_EDIT === "0" || process.env.PI_HASHLINE_EDIT === "false") fail("HASHLINE_DISABLED");
  if (process.versions.bun !== POLICY.bun) fail("RUNTIME_BUN");
  const home = accountHome();
  const expectedExecutable = join(home, POLICY.piExecutableRelativePath);
  const executable = await realpath(process.execPath).catch(() => fail("RUNTIME_PI_PATH"));
  if (executable !== expectedExecutable || digestBytes(await readFile(executable)) !== POLICY.piExecutableSha256) fail("RUNTIME_PI_IDENTITY");

  const root = runtimeRoot();
  const selectorPath = join(root, "current-generation");
  const selectorRaw = await readFile(selectorPath, "utf8").catch(() => fail("SELECTOR_MISSING"));
  let selector: unknown;
  try { selector = JSON.parse(selectorRaw); } catch { return fail("SELECTOR_JSON"); }
  assertExactKeys(selector, ["schemaVersion", "generation", "manifestSha256"], "SELECTOR_KEYS");
  const selected = selector as { schemaVersion: unknown; generation: unknown; manifestSha256: unknown };
  if (selected.schemaVersion !== 2 || typeof selected.generation !== "string" || !GENERATION_RE.test(selected.generation) ||
      typeof selected.manifestSha256 !== "string" || !SHA256_RE.test(selected.manifestSha256)) fail("SELECTOR_VALUE");
  const generation = selected.generation;
  const generationPath = join(root, "generations", generation);
  const uid = process.geteuid?.() ?? fail("UID");
  await inspectDirectory(root, uid, "root");
  const rootEntries = (await readdir(root)).sort();
  if (rootEntries.join(",") !== "current-generation,generations,install.lock") fail("ROOT_INVENTORY");
  await inspectTrustedFile(join(root, "install.lock"), uid, 0o600, "INSTALL_LOCK");
  await inspectTrustedFile(selectorPath, uid, 0o600, "SELECTOR_METADATA");
  await inspectTrustedFile(activationMarker(), uid, 0o600, "ACTIVATION_MARKER");
  const marker = await readFile(activationMarker(), "utf8");
  if (marker !== `${generation}\n`) fail("ACTIVATION_MARKER_VALUE");
  await inspectDirectory(join(root, "generations"), uid, "generations");
  const generationEntries = await readdir(join(root, "generations"));
  if (generationEntries.length !== 1 || generationEntries[0] !== generation) fail("GENERATIONS_INVENTORY");
  await inspectDirectory(generationPath, uid, "generation");
  const manifestPath = join(generationPath, "manifest.json");
  await inspectTrustedFile(manifestPath, uid, 0o600, "MANIFEST_METADATA");
  const manifestRaw = await readFile(manifestPath, "utf8").catch(() => fail("MANIFEST_MISSING"));
  if (digestBytes(Buffer.from(manifestRaw)) !== selected.manifestSha256) fail("SELECTOR_DIGEST");
  const manifest = parseManifest(manifestRaw);
  if (manifest.generation !== generation) fail("SELECTOR_GENERATION");
  await assertGenerationInventory(generationPath, manifest, uid);
  for (const file of manifest.files) await inspectFile(join(generationPath, file.path), file, uid);
  await assertProjectionClosure(generationPath, manifest, uid);
  const rolePath = (role: string): string => {
    const matches = manifest.files.filter((file) => file.role === role);
    const match = matches[0];
    if (matches.length !== 1 || !match) return fail("ROLE_CARDINALITY", role);
    return join(generationPath, match.path);
  };
  const runtime = {
    root,
    generation,
    generationPath,
    workerPath: rolePath("worker"),
    signalHelperPath: rolePath("signal-helper"),
    wrapperPath: rolePath("wrapper"),
    launcherPath: rolePath("launcher"),
  };
  await fullProbe(runtime.launcherPath);
  return runtime;
}

function protectedRoots(): string[] {
  const home = accountHome();
  const roots = [
    dataRoot(),
    join(home, ".cache", "agent-expertise"),
    join(home, ".config", "agent-expertise"),
    join(home, ".cache", "pi_config", "extension-deps"),
    join(home, ".cache", "pi_config", `pi-${POLICY.pi}`),
  ].map((path) => resolve(path));
  const configuredCache = process.env.XDG_CACHE_HOME;
  if (configuredCache && isAbsolute(configuredCache)) roots.push(resolve(configuredCache, "pi_config", "extension-deps"));
  const extensionRoot = dirname(dirname(fileURLToPath(import.meta.url)));
  roots.push(extensionRoot);
  try { roots.push(realpathSync(join(extensionRoot, "..", "..", "node_modules"))); } catch { /* missing dependencies fail elsewhere */ }
  return [...new Set(roots)];
}

function overlaps(left: string, right: string): boolean {
  const relation = relative(left, right);
  const reverse = relative(right, left);
  return relation === "" || reverse === "" || (!relation.startsWith(`..${sep}`) && relation !== "..") ||
    (!reverse.startsWith(`..${sep}`) && reverse !== "..");
}

function decodeMountPath(value: string): string {
  return value.replace(/\\([0-7]{3})/g, (_match, octal: string) => String.fromCharCode(Number.parseInt(octal, 8)));
}

async function assertGrant(grantPath: string, label: string): Promise<string> {
  const canonicalGrant = await realpath(grantPath).catch(() => fail(`${label}_CANONICAL`));
  if (canonicalGrant !== resolve(grantPath)) fail(`${label}_SYMLINK`);
  const metadata = await lstat(canonicalGrant).catch(() => fail(`${label}_METADATA`));
  const uid = process.geteuid?.() ?? fail("UID");
  if (!metadata.isDirectory() || metadata.isSymbolicLink() || metadata.uid !== uid || (metadata.mode & 0o022) !== 0) fail(`${label}_METADATA`);
  for (const protectedRoot of protectedRoots()) {
    if (overlaps(canonicalGrant, protectedRoot)) fail("GRANT_OVERLAP", label);
    try {
      const protectedMetadata = await stat(protectedRoot);
      if (protectedMetadata.dev === metadata.dev && protectedMetadata.ino === metadata.ino) fail("GRANT_INODE_ALIAS", label);
    } catch (error: unknown) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") fail("PROTECTED_ROOT_METADATA");
    }
  }
  const mountInfo = await readFile("/proc/self/mountinfo", "utf8").catch(() => fail("MOUNTINFO"));
  for (const line of mountInfo.split("\n")) {
    if (!line) continue;
    const fields = line.split(" ");
    if (fields.length < 5) fail("MOUNTINFO");
    const mountPoint = decodeMountPath(fields[4] ?? "");
    if (mountPoint === canonicalGrant || mountPoint.startsWith(`${canonicalGrant}${sep}`)) fail("GRANT_MOUNT", label);
    if (mountPoint !== "/" && canonicalGrant.startsWith(`${mountPoint}${sep}`)) {
      fail("GRANT_ANCESTOR_MOUNT", label);
    }
  }
  return canonicalGrant;
}

export async function writeWithP5Worker(targetPath: string, content: string, cwd: string, signal?: AbortSignal): Promise<void> {
  if (signal?.aborted === true) throw new Error("aborted");
  const runtime = await loadP5Runtime();
  const workspace = await assertGrant(cwd, "WORKSPACE");
  const absoluteTarget = resolve(workspace, targetPath);
  const targetRelative = relative(workspace, absoluteTarget);
  if (!targetRelative || targetRelative === ".." || targetRelative.startsWith(`..${sep}`) || isAbsolute(targetRelative)) fail("TARGET_OUTSIDE_WORKSPACE");
  const result = await runProcess(runtime.launcherPath, ["--ro", "/", "--rw", workspace, "--", runtime.workerPath, "atomic-write", targetRelative.split(sep).join("/")], workspace, content, { signal, collect: true, commitWinsCancellation: true, forceKill: false });
  if (result.exitCode !== 0) fail("WORKER_FAILED", result.stderr.trim());
}

/** Controlled P5 seam: synchronizes cancellation inside the worker's blocked
 * commit window and exercises the same launcher/process adapter as write/edit. */
export async function testP5CommitWindow(targetPath: string, cwd: string): Promise<boolean> {
  const runtime = await loadP5Runtime();
  const workspace = await assertGrant(cwd, "WORKSPACE");
  const targetRelative = relative(workspace, resolve(workspace, targetPath));
  if (!targetRelative || targetRelative.startsWith(`..${sep}`) || isAbsolute(targetRelative)) fail("TARGET_OUTSIDE_WORKSPACE");
  const controller = new AbortController();
  let diagnostic = "";
  let sawCommitWindow = false;
  const result = await runProcess(
    runtime.launcherPath,
    ["--ro", "/", "--rw", workspace, "--", runtime.workerPath, "atomic-write", targetRelative.split(sep).join("/")],
    workspace,
    "committed\n",
    {
      signal: controller.signal,
      collect: true,
      commitWinsCancellation: true,
      forceKill: false,
      env: { P5_WORKER_TEST_PAUSE_COMMIT: "1" },
      onData: (chunk) => {
        diagnostic += chunk.toString("utf8");
        if (!sawCommitWindow && diagnostic.includes("P5_TEST_COMMIT_WINDOW")) {
          sawCommitWindow = true;
          controller.abort();
        }
      },
    },
  );
  return sawCommitWindow && result.cancelled && result.exitCode === 0;
}

export async function runWithP5Bash(
  command: string,
  cwd: string,
  options: { onData: (data: Buffer) => void; signal?: AbortSignal; timeout?: number; env?: NodeJS.ProcessEnv },
): Promise<{ exitCode: number | null }> {
  if (options.signal?.aborted === true) throw new Error("aborted");
  const runtime = await loadP5Runtime();
  const workspace = await assertGrant(cwd, "WORKSPACE");
  const scratchParent = join(accountHome(), ".cache", "pi_config", "p5-bash");
  await mkdir(scratchParent, { recursive: true, mode: 0o700 });
  if (await realpath(scratchParent).catch(() => fail("SCRATCH_PARENT")) !== resolve(scratchParent)) fail("SCRATCH_PARENT_SYMLINK");
  const parentMetadata = await lstat(scratchParent).catch(() => fail("SCRATCH_PARENT"));
  if (!parentMetadata.isDirectory() || parentMetadata.isSymbolicLink() || parentMetadata.uid !== (process.geteuid?.() ?? -1) || (parentMetadata.mode & 0o7777) !== 0o700) fail("SCRATCH_PARENT");
  const scratch = await mkdtemp(join(scratchParent, "operation-"));
  try {
    const canonicalScratch = await assertGrant(scratch, "SCRATCH");
    const result = await runProcess(
      "/usr/bin/python3",
      ["-I", "-S", "-c", BASH_REAPER, runtime.wrapperPath, "--workspace", workspace, "--scratch", canonicalScratch, "-c", command],
      workspace,
      undefined,
      {
        signal: options.signal,
        timeoutSeconds: options.timeout,
        env: options.env,
        onData: options.onData,
        signalHelperPath: runtime.signalHelperPath,
      },
    );
    return { exitCode: result.exitCode };
  } finally {
    await rm(scratch, { recursive: true, force: true });
  }
}

export async function p5RuntimeAvailable(): Promise<boolean> {
  try { await loadP5Runtime(); return true; } catch { return false; }
}
