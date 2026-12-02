#!/usr/bin/env bash
# Refresh dependency hashes (vendorHash/cargoHash) in pkgs/vendorhash.json.
#
# nvfetcher bumps a package's source but cannot know the hash of its Go/Rust
# dependencies, so each package in vendorhash.json is built here; a stale hash
# fails as a fixed-output mismatch, and the "got:" hash replaces it.
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
hash_file="$repo_dir/pkgs/vendorhash.json"
cd "$repo_dir"

for pkg in $(jq -r 'keys[]' "$hash_file"); do
  echo "::group::$pkg"
  if log=$(nix build --no-link --print-build-logs ".#$pkg" 2>&1); then
    echo "$pkg: vendor hash is current"
  else
    got=$(grep -oE 'got: +sha256-[A-Za-z0-9+/=]+' <<<"$log" | head -n1 | awk '{print $2}')
    if [[ -z "$got" ]]; then
      echo "$log"
      echo "$pkg: build failed for a reason other than a hash mismatch" >&2
      exit 1
    fi
    echo "$pkg: vendor hash -> $got"
    jq --arg pkg "$pkg" --arg hash "$got" '.[$pkg] = $hash' "$hash_file" >"$hash_file.tmp"
    mv "$hash_file.tmp" "$hash_file"
    # Rebuild with the new hash so a second failure (a real build error) surfaces here.
    nix build --no-link --print-build-logs ".#$pkg"
  fi
  echo "::endgroup::"
done
