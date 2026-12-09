#!/bin/bash
# Removes Umbra Host from this Mac.
#
#   sudo ./uninstall.sh            keeps pairings and settings, for a later reinstall
#   sudo ./uninstall.sh --purge    removes those too, with the signing identity and permissions
set -euo pipefail

LABEL="dev.totaie.umbra.host"
BUNDLE_ID="dev.totaie.umbra.host"
APP="/Applications/Umbra Host.app"
DATA="/Library/Application Support/Umbra Host"
LOGS="/Library/Logs/Umbra Host"

[[ $EUID -eq 0 ]] || { echo "run this with sudo" >&2; exit 1; }

launchctl bootout "system/$LABEL-update" 2>/dev/null || true
launchctl bootout "system/$LABEL" 2>/dev/null || true
pkill -x UmbraHost 2>/dev/null || true
rm -f "/Library/LaunchDaemons/$LABEL.plist" "/Library/LaunchDaemons/$LABEL-update.plist"
rm -f "/Library/LaunchAgents/$LABEL.loginwindow.plist"
rm -f "$DATA/update.sh" "$DATA/installed-version"

fw=/usr/libexec/ApplicationFirewall/socketfilterfw
[[ -x "$fw" ]] && "$fw" --remove "$APP/Contents/MacOS/UmbraHost" >/dev/null 2>&1 || true
rm -rf "$APP"

if [[ "${1:-}" == "--purge" ]]; then
  rm -rf "$DATA" "$LOGS"
  tccutil reset ScreenCapture "$BUNDLE_ID" >/dev/null 2>&1 || true
  tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
  echo "Umbra Host, its pairings, settings and permissions are removed."
else
  echo "Umbra Host is removed. Pairings and settings are kept in $DATA (--purge removes them)."
fi
