#!/bin/bash
# Keeps Umbra Host on this Mac current. install.sh puts this in
# /Library/Application Support/Umbra Host/ and a LaunchDaemon (dev.totaie.umbra.host-update)
# runs it as root at boot and every six hours; run it by hand with sudo to update now.
#
# It looks at the GitHub releases of Totaie/umbra for the newest one carrying an
# UmbraHost-<version>-<commit>-macOS-arm64.zip, and if that is newer than what is installed:
#   - waits for nobody to be streaming (the host's own serverinfo says so; a busy host
#     is left alone and tried again on the next run),
#   - downloads it and checks it against the SHA-256 GitHub publishes for it,
#   - runs that package's install.sh --update, which keeps pairings, settings and the
#     Screen Recording and Accessibility permissions.
#
#   --check   only say what would happen
set -uo pipefail

REPO="Totaie/umbra"
DATA="/Library/Application Support/Umbra Host"
LOGS="/Library/Logs/Umbra Host"
INSTALLED="$DATA/installed-version"
LOCK="$DATA/update.lock"

check_only=0
[[ "${1:-}" == "--check" ]] && check_only=1

mkdir -p "$LOGS"
log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOGS/update.log"; }

[[ $EUID -eq 0 ]] || { echo "run this with sudo" >&2; exit 1; }

# One at a time: a slow download must not overlap the next scheduled run.
if ! mkdir "$LOCK" 2>/dev/null; then
  # A lock older than an hour is from a run that died.
  if [[ -n "$(find "$LOCK" -maxdepth 0 -mmin +60 2>/dev/null)" ]]; then
    rmdir "$LOCK" 2>/dev/null; mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"; rmdir "$LOCK" 2>/dev/null' EXIT

installed="$(cut -d' ' -f1 "$INSTALLED" 2>/dev/null || echo 0)"

if ! curl -fsSL --max-time 60 -H 'Accept: application/vnd.github+json' -H 'User-Agent: UmbraHost-updater' \
    -o "$tmp/releases.json" "https://api.github.com/repos/$REPO/releases?per_page=30"; then
  log "couldn't reach GitHub; trying again later"
  exit 0
fi

# The newest release with a macOS host package, newer than what is installed:
# "<tag>\t<url>\t<sha256>", or nothing. JavaScript for Automation, because macOS has no
# Python or jq by default.
pick="$(osascript -l JavaScript - "$tmp/releases.json" "$installed" <<'EOF'
function run(argv) {
  ObjC.import('Foundation');
  const text = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null).js;
  const releases = JSON.parse(text);
  const parse = v => (v || '').replace(/^v/, '').split(/[.-]/).slice(0, 3).map(n => parseInt(n, 10) || 0);
  const newer = (a, b) => { for (let i = 0; i < 3; i++) { if (a[i] !== b[i]) return a[i] > b[i]; } return false; };
  let best = null;
  for (const r of releases) {
    if (r.draft) continue;
    const asset = (r.assets || []).find(a => /^UmbraHost-.*-macOS-arm64\.zip$/.test(a.name));
    if (!asset || !asset.digest || !asset.digest.startsWith('sha256:')) continue;
    if (!best || newer(parse(r.tag_name), parse(best.tag))) {
      best = {tag: r.tag_name, url: asset.browser_download_url, sha: asset.digest.slice(7)};
    }
  }
  if (!best || !newer(parse(best.tag), parse(argv[1]))) return '';
  return [best.tag, best.url, best.sha].join('\t');
}
EOF
)"

if [[ -z "$pick" ]]; then
  [[ $check_only == 1 ]] && echo "Umbra Host $installed is the newest."
  exit 0
fi
IFS=$'\t' read -r tag url sha <<<"$pick"

if [[ $check_only == 1 ]]; then
  echo "Umbra Host $installed installed; $tag available: $url"
  exit 0
fi

# The host opens the stream's UDP ports for a session and closes them after. /serverinfo can't
# tell: over plain HTTP it says SUNSHINE_SERVER_FREE even mid-stream.
if lsof -nP -a -c UmbraHost -iUDP:47998-48000 >/dev/null 2>&1; then
  log "$tag is available, but someone is streaming; trying again later"
  exit 0
fi

log "updating $installed -> $tag"
case "$url" in
  https://github.com/"$REPO"/releases/download/*) ;;
  *) log "refusing a download from outside $REPO's releases: $url"; exit 1 ;;
esac
if ! curl -fsSL --max-time 900 -o "$tmp/host.zip" "$url"; then
  log "download failed; trying again later"
  exit 0
fi
got="$(shasum -a 256 "$tmp/host.zip" | cut -d' ' -f1)"
if [[ "$got" != "$sha" ]]; then
  log "checksum mismatch (expected $sha, got $got); not installing"
  exit 1
fi

ditto -x -k "$tmp/host.zip" "$tmp/pkg"
installer="$(find "$tmp/pkg" -maxdepth 2 -name install.sh -type f | head -1)"
if [[ -z "$installer" ]]; then
  log "the package has no install.sh; not installing"
  exit 1
fi

if bash "$installer" --update >>"$LOGS/update.log" 2>&1; then
  log "installed $tag"
else
  log "install.sh failed for $tag (see above); the previous host may need reinstalling by hand"
  exit 1
fi
