#!/usr/bin/env bash
# Maintainer-only deterministic Linux ARM64 P5 bundle builder (ADR-0160).
#
# Usage: build-bundle.sh <N>
#   Builds scripts/fixtures/p5-final-mutation-boundary/expertise-runtime-linux-arm64-v<N>.tar.gz
#   and agent/vendor/expertise-runtime/linux-arm64-v<N>.json. A released manifest is
#   never edited in place (ADR-0160): the build refuses a v<N> that git already
#   tracks; an untracked v<N> still under construction may be rebuilt.
#   The compatibility tuple is read from agent/vendor/pi/VERSION plus the Bun and
#   SQLite versions embedded in that pi, which must be passed explicitly as
#   P5_BUNDLE_BUN and P5_BUNDLE_SQLITE (measure them with the P4 probe first;
#   there is no default, so a bump cannot bake a stale tuple silently).
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
fixture="$repo_root/scripts/fixtures/p5-final-mutation-boundary"
bundle_version="${1:-}"
case "$bundle_version" in
  ''|*[!0-9]*|0*) printf 'usage: build-bundle.sh <N>   (manifest/bundle version number, no leading zero)\n' >&2; exit 2 ;;
esac
archive="$fixture/expertise-runtime-linux-arm64-v${bundle_version}.tar.gz"
manifest="$repo_root/agent/vendor/expertise-runtime/linux-arm64-v${bundle_version}.json"
for released in "$manifest" "$archive"; do
  if git -C "$repo_root" ls-files --error-unmatch -- "${released#"$repo_root/"}" >/dev/null 2>&1; then
    printf 'ERROR %s is tracked by git; released manifests and bundles are never edited (ADR-0160). Build the next number.\n' "${released#"$repo_root/"}" >&2
    exit 1
  fi
done
pi_version="$(head -n 1 "$repo_root/agent/vendor/pi/VERSION" | tr -d '[:space:]')"
bun_version="${P5_BUNDLE_BUN:-}"
sqlite_version="${P5_BUNDLE_SQLITE:-}"
case "$bun_version:$sqlite_version" in
  *:|:*) printf 'ERROR P5_BUNDLE_BUN and P5_BUNDLE_SQLITE must name the Bun and SQLite versions embedded in pi %s (see scripts/test-p4-native-preflight.sh)\n' "$pi_version" >&2; exit 2 ;;
esac
launcher="${P5_LANDLOCK_RUN:-$HOME/.local/bin/landlock-run}"
compiler="${CC:-aarch64-linux-gnu-gcc}"
expected_launcher_sha="f6ae2ad5893e3123f45329ade5518b33c3ac3b102978001ff1c6a6a8ebe2ad9b"
bash "$fixture/check-toolchain.sh" "$compiler"
[ -x "$launcher" ] || { printf 'ERROR pinned landlock-run unavailable: %s\n' "$launcher" >&2; exit 2; }
actual_launcher_sha="$(sha256sum "$launcher" | awk '{print $1}')"
[ "$actual_launcher_sha" = "$expected_launcher_sha" ] || { printf 'ERROR landlock-run extracted binary digest mismatch\n' >&2; exit 1; }
work="$(mktemp -d "${TMPDIR:-/tmp}/pi-p5-bundle.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/bin" "$work/native/sqlite-vec" "$work/extensions/expertise-mutation-boundary" "$work/extensions/shared" "$work/extensions/hashline-edit"
"$compiler" -std=c17 -Os -static -s -Wall -Wextra -Werror -o "$work/bin/mutation-worker" "$fixture/mutation-worker.c"
"$compiler" -std=c17 -Os -static -s -Wall -Wextra -Werror -o "$work/bin/pidfd-signal" "$fixture/pidfd-signal.c"
cp -L "$launcher" "$work/bin/landlock-run"
cp "$fixture/strict-bash.sh" "$work/bin/strict-bash"
tar -xOf "$repo_root/scripts/fixtures/p3-expertise-runtime/sqlite-vec-0.1.9-loadable-linux-aarch64.tar.gz" vec0.so >"$work/native/sqlite-vec/vec0.so"
cp "$repo_root/agent/extensions/expertise-mutation-boundary/index.ts" "$work/extensions/expertise-mutation-boundary/index.ts"
cp "$repo_root/agent/extensions/shared/expertise-mutation-boundary.ts" "$work/extensions/shared/expertise-mutation-boundary.ts"
(
  cd "$repo_root/agent/extensions/hashline-edit"
  find index.ts src prompts vendor -type f -print0 \
    | tar --no-recursion --null -T - -cf -
) | (cd "$work/extensions/hashline-edit" && tar -xf -)
chmod 700 "$work/bin"/*
find "$work/extensions" -type d -exec chmod 700 {} +
find "$work/extensions" -type f -exec chmod 600 {} +
chmod 600 "$work/native/sqlite-vec/vec0.so"
(cd "$work" && find . -type f -print0 | sort -z | tar --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner --no-recursion --null -T - -cf -) | gzip -n -9 >"$archive"
chmod 600 "$archive"
python3 - "$repo_root" "$work" "$archive" "$manifest" "$bundle_version" "$pi_version" "$bun_version" "$sqlite_version" <<'PY'
import hashlib,json,pathlib,sys
root,bundle,archive,out=map(pathlib.Path,sys.argv[1:5])
bundle_version,pi_version,bun_version,sqlite_version=sys.argv[5:9]
special={'bin/landlock-run':('launcher','0.1.1','0700'),'bin/mutation-worker':('worker','1','0700'),'bin/pidfd-signal':('signal-helper','1','0700'),'bin/strict-bash':('wrapper','1','0700'),'native/sqlite-vec/vec0.so':('native-library','v0.1.9','0600')}
files=[]
for item in sorted(path for path in bundle.rglob('*') if path.is_file()):
    path=item.relative_to(bundle).as_posix()
    role,version,mode=special.get(path,('extension','1','0600'))
    data=item.read_bytes()
    files.append({'path':path,'archivePath':path,'sha256':hashlib.sha256(data).hexdigest(),'size':len(data),'mode':mode,'role':role,'version':version})
value={'schemaVersion':2,'generation':'PLACEHOLDER','platform':{'os':'linux','arch':'arm64'},'compatibility':{'pi':pi_version,'bun':bun_version,'sqlite':sqlite_version},'source':{'kind':'repository','path':f'scripts/fixtures/p5-final-mutation-boundary/expertise-runtime-linux-arm64-v{bundle_version}.tar.gz','sha256':hashlib.sha256(archive.read_bytes()).hexdigest()},'files':files}
canonical=lambda item:(json.dumps(item,sort_keys=True,separators=(',',':'))+'\n').encode()
identity=dict(value); del identity['generation']
value['generation']='v2-linux-arm64-expertise-runtime-'+hashlib.sha256(canonical(identity)).hexdigest()[:12]
out.write_text(json.dumps(value,indent=2)+'\n')
print(f"OK    P5 bundle built: {value['generation']}")
PY
python3 "$repo_root/scripts/install-expertise-runtime.py" --check-manifest
