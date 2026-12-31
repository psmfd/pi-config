#!/bin/sh
# A2/P5 installed strict bash wrapper. It has no rollout mode, PATH lookup,
# launcher override, or bypass. Its generation-local launcher is authoritative.
set -eu

refuse() {
  printf 'landlock-run: refused - %s\n' "$*" >&2
  exit 125
}

[ "$#" -eq 6 ] || refuse "invalid strict-wrapper arguments"
[ "$1" = "--workspace" ] || refuse "missing workspace argument"
workspace=$2
[ "$3" = "--scratch" ] || refuse "missing scratch argument"
scratch=$4
[ "$5" = "-c" ] || refuse "missing command argument"
command=$6

case "$workspace:$scratch" in
  /*:/*) ;;
  *) refuse "grants must be absolute" ;;
esac
[ -d "$workspace" ] || refuse "workspace grant is missing"
[ -d "$scratch" ] || refuse "scratch grant is missing"

case "$0" in
  /*/*) self_parent=${0%/*} ;;
  *) refuse "wrapper path must be absolute" ;;
esac
self_dir=$(CDPATH='' cd -- "$self_parent" && pwd -P) || refuse "cannot resolve wrapper directory"
launcher="$self_dir/landlock-run"
[ -f "$launcher" ] && [ -x "$launcher" ] && [ ! -L "$launcher" ] || refuse "generation-local launcher is unavailable"
probe=$("$launcher" --probe 2>/dev/null) || refuse "Landlock probe failed"
case "$probe" in
  *fully\ enforced*) ;;
  *) refuse "Landlock probe is not full" ;;
esac

exec "$launcher" --ro / --rw "$workspace" --rw "$scratch" -- /bin/bash -c "$command"
