#!/usr/bin/env bash
# Write the SHA256SUMS asset consumed by the in-app updater.
#
# Usage:
#   scripts/gen-update-manifest.sh <artifact-dir> [output-file]
#
# The manifest holds one `hash  basename` line per artifact, sorted by name so
# re-running it on the same set of files produces byte-identical output. The
# updater matches entries by file name, so only the base name is written.

set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "usage: $0 <artifact-dir> [output-file]" >&2
  exit 2
fi

dir=$1
output=${2:-SHA256SUMS}

if [ ! -d "$dir" ]; then
  echo "error: $dir is not a directory" >&2
  exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
  hash() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
  hash() { shasum -a 256 "$1" | awk '{print $1}'; }
else
  echo "error: neither sha256sum nor shasum is available" >&2
  exit 1
fi

# Only regular files at the top level: the release jobs upload artifacts into a
# flat directory, and nested files would collide on their base names.
mapfile -t files < <(
  find "$dir" -maxdepth 1 -type f \
    ! -name "${output##*/}" \
    ! -name '*.sha256' \
    -printf '%f\n' | LC_ALL=C sort
)

if [ "${#files[@]}" -eq 0 ]; then
  echo "error: no artifacts found in $dir" >&2
  exit 1
fi

tmp=$(mktemp "${output}.XXXXXX")
trap 'rm -f "$tmp"' EXIT

for name in "${files[@]}"; do
  printf '%s  %s\n' "$(hash "$dir/$name")" "$name"
done >"$tmp"

mv "$tmp" "$output"
trap - EXIT
echo "wrote $output (${#files[@]} artifacts)"
