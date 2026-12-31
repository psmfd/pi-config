#!/usr/bin/env bash
# Both P5 rebuild paths use the same target compiler and packaged static libc.
set -eu
compiler=$1
refuse() { printf 'ERROR P5 toolchain mismatch: %s\n' "$1" >&2; exit 2; }
[ "$("$compiler" -dumpmachine)" = aarch64-linux-gnu ] || refuse "expected aarch64-linux-gnu"
case "$(LC_ALL=C "$compiler" --version)" in
  *"(Debian 14.2.0-19"*") 14.2.0"*) ;;
  *) refuse "expected Debian GCC 14.2.0-19" ;;
esac
archive="$("$compiler" -print-file-name=libc.a)" || refuse "cannot locate libc.a"
case "$archive" in
  /*) [ -f "$archive" ] || refuse "static libc.a unavailable" ;;
  *) refuse "compiler did not resolve libc.a" ;;
esac
# GCC and the glibc series alone cannot distinguish deb13u3 from deb13u5.
expected=d0b697da286f14e2555717d566590b3c90ec6a3c4e8263b0660b3cd8655f3f57
digest="$(sha256sum < "$archive")" || refuse "cannot hash compiler-selected libc.a"
[ "${digest%% *}" = "$expected" ] || refuse "expected libc.a from Debian arm64 libc6-dev 2.41-12+deb13u3"
