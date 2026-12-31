import { randomUUID } from "crypto";
import {
 lstat,
 mkdir,
 open,
 readlink,
 rename,
 stat,
} from "fs/promises";
import { dirname, join, parse, resolve, sep } from "path";
import {
 p5BoundaryRequired,
 writeWithP5Worker,
} from "../../shared/expertise-mutation-boundary";

export async function resolveMutationTargetPath(path: string): Promise<string> {
	const absolutePath = resolve(path);
	const { root } = parse(absolutePath);
	const parts = absolutePath
		.slice(root.length)
		.split(sep)
		.filter((part) => part.length > 0);
	const visitedSymlinks = new Set<string>();

	async function resolveFromParts(
		currentPath: string,
		remainingParts: string[],
	): Promise<string> {
		if (remainingParts.length === 0) {
			return currentPath;
		}

		const [nextPart, ...tail] = remainingParts;
		const candidatePath = join(currentPath, nextPart!);

		try {
			const candidateStats = await lstat(candidatePath);
			if (!candidateStats.isSymbolicLink()) {
				return resolveFromParts(candidatePath, tail);
			}

			if (visitedSymlinks.has(candidatePath)) {
				const error = new Error(
					`Too many symbolic links while resolving ${path}`,
				) as NodeJS.ErrnoException;
				error.code = "ELOOP";
				throw error;
			}
			visitedSymlinks.add(candidatePath);

			const linkTargetPath = resolve(
				dirname(candidatePath),
				await readlink(candidatePath),
			);
			const targetParts = linkTargetPath
				.slice(parse(linkTargetPath).root.length)
				.split(sep)
				.filter((part) => part.length > 0);
			return resolveFromParts(parse(linkTargetPath).root, [
				...targetParts,
				...tail,
			]);
		} catch (error: unknown) {
			if ((error as NodeJS.ErrnoException)?.code === "ENOENT") {
				return join(candidatePath, ...tail);
			}
			throw error;
		}
	}

	return resolveFromParts(root, parts);
}

export async function writeFileAtomically(
	path: string,
	content: string,
	options?: { alreadyResolved?: true; cwd?: string; signal?: AbortSignal },
): Promise<void> {
	const targetPath = options?.alreadyResolved
		? path
		: await resolveMutationTargetPath(path);

	if (p5BoundaryRequired()) {
		if (!options?.cwd) {
			throw new Error("[P5_WORKSPACE] hashline edit did not supply its trusted workspace");
		}
		await writeWithP5Worker(targetPath, content, options.cwd, options.signal);
		return;
	}

	let existingStats: Awaited<ReturnType<typeof stat>> | null = null;
	try {
		existingStats = await stat(targetPath);
	} catch (error: unknown) {
		if ((error as NodeJS.ErrnoException)?.code !== "ENOENT") {
			throw error;
		}
	}

	if (existingStats && existingStats.nlink > 1) {
		throw new Error(
			"[P5_LINKS] Refusing to replace a file with multiple hard links.",
		);
	}

	const dir = dirname(targetPath);
	const tempPath = join(dir, `.tmp-${randomUUID()}`);
	await mkdir(dir, { recursive: true });
	const tempHandle = await open(tempPath, "wx", 0o600);
	try {
		await tempHandle.writeFile(content, "utf-8");
		if (existingStats) {
			await tempHandle.chmod(existingStats.mode & 0o7777);
		}
	} finally {
		await tempHandle.close();
	}

	await rename(tempPath, targetPath);
}
