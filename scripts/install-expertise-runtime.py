#!/usr/bin/env python3
"""Install a digest-attested local-expertise runtime generation (A2/P3/P5).

Schema v1 retains the P3 sqlite-vec-only generation. Schema v2 installs the
P5 closed executable/extension generation and migrates the selector atomically.

Exit codes: 0 installed, selected, or revalidated; 1 a classified refusal
(digest, inventory, mode, owner, link, path, or selector check failed);
2 configuration or environment failure (manifest, host, prerequisites);
3 an unexpected filesystem error, never to be read as a refusal.
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import platform
import pwd
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path, PurePosixPath
from typing import Any, NoReturn

SCHEMA_VERSIONS = {1, 2}
SELECTOR_SCHEMA_VERSIONS = {1, 2}
GENERATION_V1_RE = re.compile(r"^v1-linux-arm64-sqlite-vec-v[0-9]+\.[0-9]+\.[0-9]+-[0-9a-f]{12}$")
GENERATION_V2_RE = re.compile(r"^v2-linux-arm64-expertise-runtime-[0-9a-f]{12}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
MODE_RE = re.compile(r"^0[67]00$")
TOP_KEYS = {"schemaVersion", "generation", "platform", "compatibility", "source", "files"}
PLATFORM_KEYS = {"os", "arch"}
COMPAT_KEYS = {"pi", "bun", "sqlite"}
SOURCE_V1_KEYS = {"url", "asset", "sha256"}
SOURCE_V2_KEYS = {"kind", "path", "sha256"}
FILE_KEYS = {"path", "archivePath", "sha256", "size", "mode", "role", "version"}
V2_ROLES = {"native-library", "worker", "signal-helper", "wrapper", "launcher", "extension", "data"}


class InstallFailure(Exception):
    def __init__(self, message: str, code: int = 1) -> None:
        super().__init__(message)
        self.code = code


def info(message: str) -> None:
    print(f"INFO  {message}")


def ok(message: str) -> None:
    print(f"OK    {message}")


def skip(message: str) -> None:
    print(f"SKIP  {message}")


def fail(message: str, code: int = 1) -> NoReturn:
    raise InstallFailure(message, code)


def duplicate_rejecting_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            fail(f"manifest contains duplicate key: {key}", 2)
        result[key] = value
    return result


def exact_keys(value: Any, expected: set[str], label: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        fail(f"{label} must be an object", 2)
    actual = set(value)
    if actual != expected:
        missing = sorted(expected - actual)
        unknown = sorted(actual - expected)
        fail(f"{label} keys mismatch (missing={missing}, unknown={unknown})", 2)
    return value


def safe_relative_path(raw: Any, label: str) -> str:
    if not isinstance(raw, str) or not raw or "\\" in raw or "\x00" in raw:
        fail(f"{label} is not a safe POSIX relative path", 2)
    path = PurePosixPath(raw)
    if path.is_absolute() or raw != path.as_posix() or any(part in ("", ".", "..") for part in path.parts):
        fail(f"{label} is not a normalized relative path", 2)
    return raw


def canonical_manifest_bytes(manifest: dict[str, Any]) -> bytes:
    return (json.dumps(manifest, sort_keys=True, separators=(",", ":")) + "\n").encode()


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def load_manifest(path: Path) -> tuple[dict[str, Any], bytes]:
    try:
        raw = path.read_text(encoding="utf-8")
        manifest = json.loads(raw, object_pairs_hook=duplicate_rejecting_object)
    except InstallFailure:
        raise
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"cannot read a valid UTF-8 JSON runtime manifest: {exc}", 2)

    manifest = exact_keys(manifest, TOP_KEYS, "manifest")
    schema_version = manifest["schemaVersion"]
    if schema_version not in SCHEMA_VERSIONS:
        fail("unsupported runtime manifest schemaVersion", 2)
    generation = manifest["generation"]
    generation_pattern = GENERATION_V1_RE if schema_version == 1 else GENERATION_V2_RE
    if not isinstance(generation, str) or not generation_pattern.fullmatch(generation):
        fail("manifest generation is malformed", 2)

    target = exact_keys(manifest["platform"], PLATFORM_KEYS, "manifest.platform")
    if target != {"os": "linux", "arch": "arm64"}:
        fail("manifest platform must be exactly linux-arm64", 2)

    compatibility = exact_keys(manifest["compatibility"], COMPAT_KEYS, "manifest.compatibility")
    if not all(isinstance(compatibility[key], str) and compatibility[key] for key in COMPAT_KEYS):
        fail("manifest compatibility values must be non-empty strings", 2)

    if schema_version == 1:
        source = exact_keys(manifest["source"], SOURCE_V1_KEYS, "manifest.source")
        if not isinstance(source["url"], str) or not source["url"].startswith("https://github.com/asg017/sqlite-vec/releases/download/"):
            fail("manifest source URL is outside the pinned sqlite-vec release origin", 2)
        asset = safe_relative_path(source["asset"], "manifest.source.asset")
        if "/" in asset or not asset.endswith(".tar.gz"):
            fail("manifest source asset must be one tar.gz basename", 2)
    else:
        source = exact_keys(manifest["source"], SOURCE_V2_KEYS, "manifest.source")
        if source["kind"] != "repository":
            fail("schema-v2 manifest source kind must be repository", 2)
        repository_path = safe_relative_path(source["path"], "manifest.source.path")
        if not repository_path.endswith(".tar.gz"):
            fail("schema-v2 repository source must be a tar.gz path", 2)
    if not isinstance(source["sha256"], str) or not SHA256_RE.fullmatch(source["sha256"]):
        fail("manifest source digest is malformed", 2)

    files = manifest["files"]
    if not isinstance(files, list) or not files:
        fail("manifest files must be a non-empty array", 2)
    installed: set[str] = set()
    archived: set[str] = set()
    role_counts: dict[str, int] = {}
    for index, raw_file in enumerate(files):
        entry = exact_keys(raw_file, FILE_KEYS, f"manifest.files[{index}]")
        installed_path = safe_relative_path(entry["path"], f"manifest.files[{index}].path")
        archive_path = safe_relative_path(entry["archivePath"], f"manifest.files[{index}].archivePath")
        if installed_path in installed or archive_path in archived:
            fail("manifest file paths must be unique", 2)
        installed.add(installed_path)
        archived.add(archive_path)
        if not isinstance(entry["sha256"], str) or not SHA256_RE.fullmatch(entry["sha256"]):
            fail(f"manifest.files[{index}].sha256 is malformed", 2)
        if not isinstance(entry["size"], int) or isinstance(entry["size"], bool) or entry["size"] <= 0:
            fail(f"manifest.files[{index}].size must be a positive integer", 2)
        if not isinstance(entry["mode"], str) or not MODE_RE.fullmatch(entry["mode"]):
            fail(f"manifest.files[{index}].mode must be 0600 or 0700", 2)
        allowed_roles = ("native-library", "executable", "data") if schema_version == 1 else V2_ROLES
        if entry["role"] not in allowed_roles:
            fail(f"manifest.files[{index}].role is unsupported", 2)
        executable_role = entry["role"] == "executable" if schema_version == 1 else entry["role"] in {"worker", "signal-helper", "wrapper", "launcher"}
        if executable_role and entry["mode"] != "0700":
            fail("executable manifest entries require mode 0700", 2)
        if not executable_role and entry["mode"] != "0600":
            fail("non-executable manifest entries require mode 0600", 2)
        if not isinstance(entry["version"], str) or not entry["version"]:
            fail(f"manifest.files[{index}].version must be a non-empty string", 2)
        role_counts[entry["role"]] = role_counts.get(entry["role"], 0) + 1

    if schema_version == 1:
        expected_suffix = manifest["files"][0]["sha256"][:12]
        if not generation.endswith(f"-{expected_suffix}"):
            fail("manifest generation does not bind the first installed-file digest", 2)
    else:
        for required_role in ("native-library", "worker", "signal-helper", "wrapper", "launcher"):
            if role_counts.get(required_role) != 1:
                fail(f"schema-v2 manifest requires exactly one {required_role} role", 2)
        identity_manifest = dict(manifest)
        del identity_manifest["generation"]
        expected_suffix = sha256_bytes(canonical_manifest_bytes(identity_manifest))[:12]
        if not generation.endswith(f"-{expected_suffix}"):
            fail("manifest generation does not bind the full manifest", 2)
    return manifest, canonical_manifest_bytes(manifest)


def generation_version(generation: str) -> int:
    match = re.match(r"^v([0-9]+)-", generation)
    if match is None:
        fail("generation name has no leading version", 2)
    return int(match.group(1))


def mode_of(metadata: os.stat_result) -> int:
    return stat.S_IMODE(metadata.st_mode)


def inspect_entry(path: Path, expected_type: str, expected_mode: int, uid: int, label: str) -> os.stat_result:
    try:
        metadata = path.lstat()
    except OSError as exc:
        fail(f"{label} cannot be inspected: {exc}")
    if stat.S_ISLNK(metadata.st_mode):
        fail(f"{label} must not be a symlink")
    if expected_type == "directory" and not stat.S_ISDIR(metadata.st_mode):
        fail(f"{label} must be a directory")
    if expected_type == "file" and not stat.S_ISREG(metadata.st_mode):
        fail(f"{label} must be a regular file")
    if metadata.st_uid != uid:
        fail(f"{label} has an unexpected owner")
    if mode_of(metadata) != expected_mode:
        fail(f"{label} mode must be exactly {expected_mode:04o}")
    if expected_type == "file" and metadata.st_nlink != 1:
        fail(f"{label} must have exactly one hard link")
    return metadata


def validate_existing_ancestors(path: Path, uid: int, stop: Path | None) -> None:
    current = path
    while not current.exists() and not current.is_symlink():
        if current == current.parent:
            break
        current = current.parent
    while True:
        metadata = current.lstat()
        if stat.S_ISLNK(metadata.st_mode):
            fail("installation path contains a symlink")
        if not stat.S_ISDIR(metadata.st_mode):
            fail("installation path contains a non-directory component")
        if current != Path(current.anchor) and metadata.st_uid not in (0, uid):
            fail("installation path contains an untrusted owner")
        if mode_of(metadata) & 0o022:
            fail("installation path contains a group/world-writable ancestor")
        if stop is not None and current == stop:
            break
        if current == current.parent:
            break
        current = current.parent


def ensure_private_directory(path: Path, uid: int, stop: Path | None) -> None:
    validate_existing_ancestors(path, uid, stop)
    missing: list[Path] = []
    current = path
    while not current.exists():
        missing.append(current)
        current = current.parent
    for directory in reversed(missing):
        try:
            directory.mkdir(mode=0o700)
        except FileExistsError:
            # A concurrent installer may create the same private component.
            # Accept only after the same exact owner/type/mode inspection.
            pass
        except OSError as exc:
            fail(f"cannot create private installation directory: {exc}")
        inspect_entry(directory, "directory", 0o700, uid, "new installation directory")
    inspect_entry(path, "directory", 0o700, uid, "installation directory")


def expected_directories(manifest: dict[str, Any]) -> set[str]:
    result: set[str] = set()
    for entry in manifest["files"]:
        parent = PurePosixPath(entry["path"]).parent
        while parent != PurePosixPath("."):
            result.add(parent.as_posix())
            parent = parent.parent
    return result


def validate_generation(path: Path, manifest: dict[str, Any], manifest_bytes: bytes, uid: int) -> None:
    inspect_entry(path, "directory", 0o700, uid, "runtime generation")
    expected_files = {entry["path"] for entry in manifest["files"]} | {"manifest.json"}
    expected_dirs = expected_directories(manifest)
    actual_files: set[str] = set()
    actual_dirs: set[str] = set()

    for parent, directories, files in os.walk(path, topdown=True, followlinks=False):
        parent_path = Path(parent)
        for name in directories:
            candidate = parent_path / name
            relative = candidate.relative_to(path).as_posix()
            inspect_entry(candidate, "directory", 0o700, uid, f"generation directory {relative}")
            actual_dirs.add(relative)
        for name in files:
            candidate = parent_path / name
            relative = candidate.relative_to(path).as_posix()
            actual_files.add(relative)

    if actual_dirs != expected_dirs or actual_files != expected_files:
        fail("runtime generation inventory does not exactly match its manifest")

    installed_manifest = path / "manifest.json"
    inspect_entry(installed_manifest, "file", 0o600, uid, "installed runtime manifest")
    try:
        actual_manifest = installed_manifest.read_bytes()
    except OSError as exc:
        fail(f"installed runtime manifest cannot be read: {exc}")
    if actual_manifest != manifest_bytes:
        fail("installed runtime manifest does not match the trusted source manifest (a manifest edit requires a new generation string; remove the stale generation directory to reinstall)")

    for entry in manifest["files"]:
        candidate = path / entry["path"]
        metadata = inspect_entry(candidate, "file", int(entry["mode"], 8), uid, f"installed file {entry['path']}")
        if metadata.st_size != entry["size"]:
            fail(f"installed file size mismatch: {entry['path']}")
        if sha256_file(candidate) != entry["sha256"]:
            fail(f"installed file digest mismatch: {entry['path']}")


def fsync_directory(path: Path) -> None:
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def write_exclusive(path: Path, data: bytes, mode: int) -> None:
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    descriptor = os.open(path, flags, mode)
    try:
        view = memoryview(data)
        while view:
            written = os.write(descriptor, view)
            view = view[written:]
        os.fchmod(descriptor, mode)
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def acquire_archive(manifest: dict[str, Any], archive_override: Path | None, cache_root: Path, uid: int, stop: Path | None, repository_root: Path | None) -> Path:
    source = manifest["source"]
    if archive_override is not None:
        archive = archive_override
        inspect_entry(archive, "file", 0o600, uid, "test archive")
    elif manifest["schemaVersion"] == 2:
        if repository_root is None:
            fail("schema-v2 repository source requires a trusted repository root", 2)
        archive = repository_root / source["path"]
        try:
            archive.relative_to(repository_root)
        except ValueError:
            fail("schema-v2 repository source escapes its trusted root", 2)
        metadata = archive.lstat()
        if not stat.S_ISREG(metadata.st_mode) or stat.S_ISLNK(metadata.st_mode):
            fail("schema-v2 repository source must be a regular non-symlink file")
        if metadata.st_uid != uid or metadata.st_nlink != 1 or mode_of(metadata) & 0o022:
            fail("schema-v2 repository source metadata is unsafe")
    else:
        ensure_private_directory(cache_root, uid, stop)
        archive = cache_root / f"{source['sha256']}-{source['asset']}"
        if not archive.exists() and not archive.is_symlink():
            temporary = cache_root / f".{source['asset']}.part-{os.getpid()}"
            if temporary.exists() or temporary.is_symlink():
                fail("download staging path already exists")
            info("downloading pinned sqlite-vec Linux ARM64 archive")
            command = [
                "curl", "--proto", "=https", "--proto-redir", "=https", "--tlsv1.2",
                "--fail", "--location", "--connect-timeout", "10", "--max-time", "300",
                "--silent", "--show-error", "--output", str(temporary), source["url"],
            ]
            try:
                try:
                    completed = subprocess.run(command, check=False)
                except OSError as exc:
                    fail(f"cannot execute curl: {exc}", 2)
                if completed.returncode != 0:
                    fail("pinned runtime archive download failed")
                os.chmod(temporary, 0o600)
                with temporary.open("rb") as stream:
                    os.fsync(stream.fileno())
                if sha256_file(temporary) != source["sha256"]:
                    fail("downloaded runtime archive digest mismatch")
                os.replace(temporary, archive)
                fsync_directory(cache_root)
            finally:
                temporary.unlink(missing_ok=True)
        inspect_entry(archive, "file", 0o600, uid, "cached runtime archive")
        if sha256_file(archive) != source["sha256"]:
            archive.unlink(missing_ok=True)
            info("removed a cached runtime archive whose digest did not match")
    if sha256_file(archive) != source["sha256"]:
        fail("runtime archive digest mismatch")
    return archive


def populate_staging(staging: Path, archive: Path, manifest: dict[str, Any], manifest_bytes: bytes, uid: int) -> None:
    expected_members = {entry["archivePath"]: entry for entry in manifest["files"]}
    try:
        with tarfile.open(archive, "r:gz") as bundle:
            members = bundle.getmembers()
            by_name: dict[str, tarfile.TarInfo] = {}
            for member in members:
                # GNU tar emits "./name" by default; accept exactly one such
                # prefix, then require a normalized relative path.
                raw_name = member.name[2:] if member.name.startswith("./") else member.name
                normalized = safe_relative_path(raw_name, "archive member")
                if normalized in by_name:
                    fail("runtime archive contains a duplicate member")
                by_name[normalized] = member
                if not member.isfile():
                    fail("runtime archive contains a non-regular member")
            if set(by_name) != set(expected_members):
                fail("runtime archive inventory does not exactly match the manifest")

            for entry in manifest["files"]:
                member = by_name[entry["archivePath"]]
                if member.size != entry["size"]:
                    fail("runtime archive member size does not match the manifest")
                destination = staging / entry["path"]
                destination.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                for parent in destination.parents:
                    if parent == staging:
                        break
                    os.chmod(parent, 0o700)
                source = bundle.extractfile(member)
                if source is None:
                    fail("runtime archive member cannot be read")
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
                if hasattr(os, "O_NOFOLLOW"):
                    flags |= os.O_NOFOLLOW
                descriptor = os.open(destination, flags, int(entry["mode"], 8))
                try:
                    remaining = entry["size"]
                    with source:
                        while remaining:
                            chunk = source.read(min(1024 * 1024, remaining))
                            if not chunk:
                                fail("runtime archive member ended before its declared size")
                            view = memoryview(chunk)
                            while view:
                                written = os.write(descriptor, view)
                                view = view[written:]
                            remaining -= len(chunk)
                        if source.read(1):
                            fail("runtime archive member exceeds its declared size")
                    os.fchmod(descriptor, int(entry["mode"], 8))
                    os.fsync(descriptor)
                finally:
                    os.close(descriptor)
    except InstallFailure:
        raise
    except (OSError, tarfile.TarError) as exc:
        fail(f"runtime archive extraction failed: {exc}")

    write_exclusive(staging / "manifest.json", manifest_bytes, 0o600)
    for directory in sorted(expected_directories(manifest), key=lambda item: item.count("/"), reverse=True):
        fsync_directory(staging / directory)
    fsync_directory(staging)
    validate_generation(staging, manifest, manifest_bytes, uid)


def selector_bytes(generation: str, manifest_digest: str, schema_version: int) -> bytes:
    value = {
        "schemaVersion": schema_version,
        "generation": generation,
        "manifestSha256": manifest_digest,
    }
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def validate_selector(selector: Path, generations: Path, trusted: dict[str, tuple[dict[str, Any], bytes]], uid: int) -> str | None:
    if not selector.exists() and not selector.is_symlink():
        return None
    inspect_entry(selector, "file", 0o600, uid, "runtime selector")
    try:
        value = json.loads(selector.read_text(encoding="utf-8"), object_pairs_hook=duplicate_rejecting_object)
    except InstallFailure:
        raise
    except (OSError, UnicodeError, json.JSONDecodeError):
        fail("runtime selector is malformed")
    value = exact_keys(value, {"schemaVersion", "generation", "manifestSha256"}, "runtime selector")
    if value["schemaVersion"] not in SELECTOR_SCHEMA_VERSIONS:
        fail("runtime selector schema is unsupported")
    generation = value["generation"]
    digest = value["manifestSha256"]
    if generation not in trusted or not isinstance(digest, str) or not SHA256_RE.fullmatch(digest):
        fail("runtime selector references an untrusted generation")
    manifest, manifest_bytes = trusted[generation]
    if value["schemaVersion"] != manifest["schemaVersion"]:
        fail("runtime selector schema does not match its generation")
    if digest != sha256_bytes(manifest_bytes):
        fail("runtime selector manifest digest mismatch")
    validate_generation(generations / generation, manifest, manifest_bytes, uid)
    return generation


def atomic_select(root: Path, selector: Path, generation: str, manifest_digest: str, schema_version: int, uid: int) -> None:
    temporary = root / f".current-generation-{os.getpid()}"
    if temporary.exists() or temporary.is_symlink():
        fail("selector staging path already exists")
    try:
        write_exclusive(temporary, selector_bytes(generation, manifest_digest, schema_version), 0o600)
        os.replace(temporary, selector)
        fsync_directory(root)
        inspect_entry(selector, "file", 0o600, uid, "runtime selector")
    finally:
        temporary.unlink(missing_ok=True)


def activate_mutation_boundary(root: Path, generation: str, uid: int) -> None:
    marker = root.parent / "mutation-boundary-required"
    desired = f"{generation}\n".encode()
    if marker.exists() or marker.is_symlink():
        inspect_entry(marker, "file", 0o600, uid, "mutation-boundary activation marker")
        if marker.read_bytes() == desired:
            return
    temporary = root.parent / f".mutation-boundary-required-{os.getpid()}"
    if temporary.exists() or temporary.is_symlink():
        fail("mutation-boundary activation staging path already exists")
    try:
        write_exclusive(temporary, desired, 0o600)
        os.replace(temporary, marker)
        fsync_directory(root.parent)
        inspect_entry(marker, "file", 0o600, uid, "mutation-boundary activation marker")
    finally:
        temporary.unlink(missing_ok=True)


def load_trusted_manifests(paths: list[Path]) -> dict[str, tuple[dict[str, Any], bytes]]:
    trusted: dict[str, tuple[dict[str, Any], bytes]] = {}
    for path in paths:
        manifest, manifest_bytes = load_manifest(path)
        generation = manifest["generation"]
        if generation in trusted:
            fail("trusted manifests contain a duplicate generation", 2)
        trusted[generation] = (manifest, manifest_bytes)
    if not trusted:
        fail("no trusted runtime manifests are installed", 2)
    return trusted


def install_runtime(
    *,
    manifest_path: Path,
    trusted_manifest_paths: list[Path],
    root: Path,
    cache_root: Path,
    observed_platform: str,
    trusted_anchor: Path,
    prohibited_roots: list[Path],
    archive_override: Path | None = None,
    failpoint: str | None = None,
    expected_uid: int | None = None,
    repository_root: Path | None = None,
 ) -> int:
    """Install one target manifest using an explicit trusted-manifest set.

    Production passes only checked-in manifests, a passwd-derived home, and the
    observed host tuple. The fixture driver supplies isolated test values.
    """
    manifest, manifest_bytes = load_manifest(manifest_path)
    trusted = load_trusted_manifests(trusted_manifest_paths)
    if manifest["generation"] not in trusted or trusted[manifest["generation"]][1] != manifest_bytes:
        fail("target runtime manifest is absent from the trusted manifest set", 2)
    if observed_platform not in ("linux-aarch64", "linux-arm64"):
        fail(f"unsupported host for expertise runtime installation: {observed_platform}", 2)

    uid = os.geteuid() if expected_uid is None else expected_uid
    root = root.absolute()
    cache_root = cache_root.absolute()
    trusted_anchor = trusted_anchor.resolve(strict=False)
    if not root.is_absolute() or not cache_root.is_absolute():
        fail("runtime installation and cache roots must be absolute", 2)
    root_canonical = root.resolve(strict=False)
    cache_canonical = cache_root.resolve(strict=False)
    try:
        root_canonical.parent.relative_to(trusted_anchor)
    except ValueError:
        fail("runtime installation root must remain under the trusted user home", 2)
    for prohibited in prohibited_roots:
        prohibited_canonical = prohibited.resolve(strict=False)
        try:
            root_canonical.relative_to(prohibited_canonical)
            fail("runtime installation root is inside a prohibited repository or cache", 2)
        except ValueError:
            pass
    try:
        root_canonical.relative_to(cache_canonical)
        fail("runtime installation root must not be inside its acquisition cache", 2)
    except ValueError:
        pass

    # An absent runtime is the preactivation signal. For a first P5 install,
    # keep the entire tree private until a validated selector is in place.
    # Never treat a damaged existing root as an unactivated installation.
    def install_at(path: Path) -> int:
        return install_generation(
            path, root, trusted_anchor, uid, trusted, manifest, manifest_bytes,
            archive_override, cache_root, repository_root, failpoint,
        )

    if manifest["schemaVersion"] == 2 and not root.exists() and not root.is_symlink():
        ensure_private_directory(root.parent, uid, trusted_anchor)
        # Until publication there is no shared install.lock. Serialize
        # initial publishers on the private parent and recheck under lock.
        parent_fd = os.open(root.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            fcntl.flock(parent_fd, fcntl.LOCK_EX)
            if not root.exists() and not root.is_symlink():
                with tempfile.TemporaryDirectory(prefix=".initial-", dir=root.parent) as temporary:
                    return install_at(Path(temporary) / "runtime")
        finally:
            os.close(parent_fd)
    return install_at(root)


def install_generation(
    root: Path, destination: Path, trusted_anchor: Path, uid: int,
    trusted: dict[str, tuple[dict[str, Any], bytes]], manifest: dict[str, Any],
    manifest_bytes: bytes, archive_override: Path | None, cache_root: Path,
    repository_root: Path | None, failpoint: str | None,
) -> int:
    ensure_private_directory(root, uid, trusted_anchor)
    generations = root / "generations"
    ensure_private_directory(generations, uid, root)

    lock_path = root / "install.lock"
    if not lock_path.exists() and not lock_path.is_symlink():
        try:
            write_exclusive(lock_path, b"", 0o600)
            fsync_directory(root)
        except FileExistsError:
            # A concurrent installer won lock creation; exact inspection below
            # determines whether the resulting entry is acceptable.
            pass
    inspect_entry(lock_path, "file", 0o600, uid, "runtime installer lock")

    with lock_path.open("r+b") as lock_stream:
        fcntl.flock(lock_stream.fileno(), fcntl.LOCK_EX)
        # A run killed between mkdtemp and rename leaves a staging tree that
        # no inventory covers; sweep it under the lock so it cannot linger
        # beside validated generations.
        for stale in sorted(generations.glob(".staging-*")):
            if stale.is_dir() and not stale.is_symlink():
                info(f"removing stale staging directory {stale.name}")
                shutil.rmtree(stale)
        selector = root / "current-generation"
        selected_before = validate_selector(selector, generations, trusted, uid)
        if selected_before is not None and generation_version(selected_before) > generation_version(manifest["generation"]):
            fail("refusing to select an older generation than the currently selected one")
        generation_path = generations / manifest["generation"]

        if generation_path.exists() or generation_path.is_symlink():
            validate_generation(generation_path, manifest, manifest_bytes, uid)
            reused = True
        else:
            archive = acquire_archive(manifest, archive_override, cache_root, uid, trusted_anchor, repository_root)
            staging = Path(tempfile.mkdtemp(prefix=f".staging-{manifest['generation']}-", dir=generations))
            os.chmod(staging, 0o700)
            try:
                populate_staging(staging, archive, manifest, manifest_bytes, uid)
                if failpoint == "after-stage":
                    fail("test failpoint after staged-generation validation")
                if generation_path.exists() or generation_path.is_symlink():
                    fail("runtime generation appeared concurrently")
                os.rename(staging, generation_path)
                fsync_directory(generations)
                if failpoint == "after-publish":
                    fail("test failpoint after generation publication")
                staging = Path()
            finally:
                if staging != Path() and staging.exists():
                    shutil.rmtree(staging)
            validate_generation(generation_path, manifest, manifest_bytes, uid)
            reused = False

        manifest_digest = sha256_bytes(manifest_bytes)
        desired_selector = selector_bytes(manifest["generation"], manifest_digest, manifest["schemaVersion"])
        if selected_before == manifest["generation"] and selector.read_bytes() == desired_selector:
            skip("digest-attested expertise runtime generation already selected")
        else:
            atomic_select(root, selector, manifest["generation"], manifest_digest, manifest["schemaVersion"], uid)
        validate_selector(selector, generations, trusted, uid)
        if root != destination:
            # The lock travels with the published directory. A concurrent
            # winner has a nonempty root and cannot be replaced by rename.
            os.rename(root, destination)
            root = destination
            fsync_directory(root.parent)
            generations = root / "generations"
            generation_path = generations / manifest["generation"]
        if manifest["schemaVersion"] == 2:
            activate_mutation_boundary(root, manifest["generation"], uid)
            for superseded in sorted(generations.iterdir()):
                if superseded.name == manifest["generation"]:
                    continue
                if not superseded.is_dir() or superseded.is_symlink() or superseded.name not in trusted:
                    fail("runtime generations inventory contains an untrusted entry")
                info(f"pruning superseded runtime generation {superseded.name}")
                shutil.rmtree(superseded)
            fsync_directory(generations)
        validate_generation(generation_path, manifest, manifest_bytes, uid)
        if reused:
            ok("validated existing digest-attested expertise runtime generation")
        else:
            ok("installed and selected digest-attested expertise runtime generation")
    return 0


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-manifest", action="store_true", help="validate every checked-in runtime manifest without installing")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    repo_root = Path(__file__).resolve().parent.parent
    manifest_dir = repo_root / "agent/vendor/expertise-runtime"
    trusted_manifest_paths = sorted(manifest_dir.glob("linux-arm64-v*.json"))
    load_trusted_manifests(trusted_manifest_paths)
    # The production target is always the highest checked-in generation, so a
    # host that already selected a newer generation is never reverted.
    versioned = {}
    for path in trusted_manifest_paths:
        match = re.fullmatch(r"linux-arm64-v([0-9]+)\.json", path.name)
        if match is None:
            fail(f"unexpected runtime manifest name: {path.name}", 2)
        versioned[int(match.group(1))] = path
    if not versioned:
        fail("target Linux ARM64 runtime manifest is missing", 2)
    target_manifest = versioned[max(versioned)]
    if args.check_manifest:
        ok("expertise runtime manifests are structurally valid")
        return 0

    uid = os.geteuid()
    try:
        trusted_home = Path(pwd.getpwuid(uid).pw_dir).absolute()
    except KeyError:
        fail("current user has no passwd home directory", 2)
    observed = f"{platform.system().lower()}-{platform.machine().lower()}"
    return install_runtime(
        manifest_path=target_manifest,
        trusted_manifest_paths=trusted_manifest_paths,
        root=trusted_home / ".local/share/agent-expertise/runtime",
        cache_root=trusted_home / ".cache/agent-expertise/runtime-downloads",
        observed_platform=observed,
        trusted_anchor=trusted_home,
        prohibited_roots=[repo_root, trusted_home / ".cache"],
        repository_root=repo_root,
    )


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except InstallFailure as exc:
        print(f"ERROR {exc}", file=sys.stderr)
        raise SystemExit(exc.code)
    except OSError as exc:
        # Fail closed, but never spell a crash as a refusal (exit 1).
        print(f"ERROR unexpected filesystem error: {exc}", file=sys.stderr)
        raise SystemExit(3)
