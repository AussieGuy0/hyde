#!/usr/bin/env bash
# Compare hyde's output for a site with a reference build (e.g. Jekyll's).
#
#   tools/compare.sh SOURCE REFERENCE [CONFIG...]
#
# Builds SOURCE with hyde into a temporary directory and diffs it against
# REFERENCE. Extra config files (e.g. one fixing `time:`) are passed to hyde
# after _config.yml. The only differences tolerated are the generator names
# (Jekyll vs hyde), and whitespace with IGNORE_WHITESPACE=1. Exits non-zero
# if anything else differs.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
src="$1"; ref="$2"; shift 2
configs="_config.yml"
for c in "$@"; do configs="$configs,$c"; done
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
(cd "$here" && zig build -Doptimize=ReleaseSafe)
"$here/zig-out/bin/hyde" build -s "$src" -d "$out/site" --config "$configs"

normalize() {
  # Generator names differ by design.
  sed -E \
    -e 's#<meta name="generator" content="[^"]*" />#<meta name="generator" content="GENERATOR" />#' \
    -e 's#<generator uri="[^"]*" version="[^"]*">[^<]*</generator>#<generator>GENERATOR</generator>#' \
    "$1" | if [ -n "${IGNORE_WHITESPACE:-}" ]; then tr -d ' \t\r\n'; else cat; fi
}

status=0
while IFS= read -r -d '' f; do
  rel="${f#"$ref"/}"
  if [ ! -e "$out/site/$rel" ]; then echo "missing: $rel"; status=1; continue; fi
  if ! cmp -s "$f" "$out/site/$rel"; then
    if ! diff -q <(normalize "$f") <(normalize "$out/site/$rel") >/dev/null; then
      echo "differs: $rel"; status=1
      if [ -n "${VERBOSE:-}" ]; then diff <(normalize "$f") <(normalize "$out/site/$rel") | head -${VERBOSE} || true; fi
    fi
  fi
done < <(find "$ref" -type f -print0 | sort -z)
while IFS= read -r -d '' f; do
  rel="${f#"$out/site"/}"
  [ -e "$ref/$rel" ] || { echo "extra: $rel"; status=1; }
done < <(find "$out/site" -type f -print0 | sort -z)
[ $status -eq 0 ] && echo "identical"
exit $status
