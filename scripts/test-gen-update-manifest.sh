#!/usr/bin/env bash
set -euo pipefail

root=$(mktemp -d)
empty=$(mktemp -d)
saved=$(mktemp)
trap 'rm -rf "$root" "$empty"; rm -f "$saved"' EXIT

printf 'appimage bytes' >"$root/Kitsune-9.9.9-x86_64.AppImage"
printf 'windows bytes' >"$root/Kitsune_9.9.9_x64-setup.exe"
printf 'ignored' >"$root/ignored.sha256"

hash() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

expected=$(printf '%s  Kitsune-9.9.9-x86_64.AppImage\n%s  Kitsune_9.9.9_x64-setup.exe\n' \
  "$(hash "$root/Kitsune-9.9.9-x86_64.AppImage")" \
  "$(hash "$root/Kitsune_9.9.9_x64-setup.exe")")

./scripts/gen-update-manifest.sh "$root" "$root/SHA256SUMS" >/dev/null
actual=$(cat "$root/SHA256SUMS")
if [ "$actual" != "$expected" ]; then
  printf 'unexpected manifest:\n%s\n' "$actual" >&2
  exit 1
fi

cp "$root/SHA256SUMS" "$saved"
./scripts/gen-update-manifest.sh "$root" "$root/SHA256SUMS" >/dev/null
cmp "$saved" "$root/SHA256SUMS"

custom="$root/custom-manifest"
./scripts/gen-update-manifest.sh "$root" "$custom" >/dev/null
if grep -q 'custom-manifest' "$custom"; then
  echo "the output file was included in the manifest" >&2
  exit 1
fi

if ./scripts/gen-update-manifest.sh "$empty" "$empty/SHA256SUMS" >/dev/null 2>&1; then
  echo "expected an empty directory to fail" >&2
  exit 1
fi
