#!/usr/bin/env bash
# publish-mac-builds.sh <tag> - build Umbra and Umbra Host for Mac and attach them to that release.
#
# The Mac builds normally run here, in Totaie/umbra, when a release is published
# (client-macos.yml, host-macos.yml). When Actions won't run in this repository, the same
# two workflows run in Totaie/umbra-builds instead, called from its mac.yml with the tag
# to build; this script starts that, waits for it, and copies the DMG and the host zip
# onto this repository's release, where Umbra and Umbra Host on a Mac look for updates.
#
# Needs gh, signed in with access to both repositories.
set -euo pipefail

tag=${1:?usage: publish-mac-builds.sh <tag>, e.g. v0.2.35}
repo=${UMBRA_REPO:-Totaie/umbra}
builds=${UMBRA_BUILDS_REPO:-Totaie/umbra-builds}

gh release view "$tag" -R "$repo" >/dev/null || { echo "No release $tag in $repo; publish it first." >&2; exit 1; }

before=$(gh run list -R "$builds" -w mac.yml -L 1 --json databaseId -q '.[0].databaseId // 0')
echo "Starting the Mac builds of $tag in $builds..."
gh workflow run mac.yml -R "$builds" -f ref="$tag"

run=""
for _ in $(seq 1 60); do
  run=$(gh run list -R "$builds" -w mac.yml -L 1 --json databaseId -q '.[0].databaseId // 0')
  [ "$run" != "$before" ] && break
  sleep 5
done
[ -n "$run" ] && [ "$run" != "$before" ] || { echo "The build didn't start in $builds." >&2; exit 1; }

echo "Building (run $run, about 25 minutes)..."
gh run watch "$run" -R "$builds" --exit-status --interval 60 >/dev/null || {
  echo "The build failed: https://github.com/$builds/actions/runs/$run" >&2
  exit 1
}

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
gh run download "$run" -R "$builds" -D "$dir"
mapfile -t files < <(find "$dir" -type f \( -name 'Umbra-*-arm64.dmg' -o -name 'UmbraHost-*-macOS-arm64.zip' \))
[ "${#files[@]}" -eq 2 ] || { echo "Expected a DMG and a host zip, found: ${files[*]}" >&2; exit 1; }

gh release upload "$tag" -R "$repo" "${files[@]}" --clobber
echo "Attached to $tag:"
printf '  %s\n' "${files[@]##*/}"
