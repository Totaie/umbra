#!/bin/bash
# Installs or updates Umbra Host on a Mac, to run from boot in whichever session is on the screen:
# the login window, or whoever is logged in, following logins, logouts and fast user switching.
#
#   sudo ./install.sh [--pairing-token TOKEN] [--web-user NAME --web-password PASSWORD]
#
# Run it from the folder holding UmbraHost.app (the CI artifact, unpacked). Running it again with a
# newer UmbraHost.app updates the host and keeps its pairings, settings and permissions.
#
#   --pairing-token TOKEN   Use the same pairing token as your other hosts, so Umbra can pair
#                           without a PIN. Otherwise the host makes one; it's in the web UI.
#   --web-user, --web-password
#                           Sign-in for the host's web UI (https://localhost:47990 on the Mac).
#                           Otherwise the web UI asks you to choose one the first time.
#   --app PATH              Install this UmbraHost.app instead of the one beside this script.
#   --update                What update.sh passes: no prompts, and leave the update
#                           LaunchDaemon (which is running this) alone but for its files.
#
# It also installs update.sh and a LaunchDaemon that runs it at boot and every six hours, so
# after the first install the host keeps itself current from GitHub releases.
set -euo pipefail

LABEL="dev.totaie.umbra.host"
UPDATE_LABEL="dev.totaie.umbra.host-update"
UPDATE_PLIST="/Library/LaunchDaemons/$UPDATE_LABEL.plist"
BUNDLE_ID="dev.totaie.umbra.host"
APP_DEST="/Applications/Umbra Host.app"
EXE="$APP_DEST/Contents/MacOS/UmbraHost"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
AGENT_LABEL="dev.totaie.umbra.host.loginwindow"
AGENT_PLIST="/Library/LaunchAgents/$AGENT_LABEL.plist"
DATA="/Library/Application Support/Umbra Host"
LOGS="/Library/Logs/Umbra Host"
SIGNING="$DATA/signing"
KEYCHAIN="$SIGNING/umbra-signing.keychain-db"
IDENTITY="Umbra Host Local Signing"

here="$(cd "$(dirname "$0")" && pwd)"
app_src="$here/UmbraHost.app"
pairing_token=""
web_user=""
web_password=""
updating=0

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pairing-token) pairing_token="${2:?}"; shift 2 ;;
    --web-user) web_user="${2:?}"; shift 2 ;;
    --web-password) web_password="${2:?}"; shift 2 ;;
    --app) app_src="${2:?}"; shift 2 ;;
    --update) updating=1; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "run this with sudo: it installs a LaunchDaemon"
[[ -d "$app_src/Contents/MacOS" ]] || die "no UmbraHost.app at $app_src (use --app PATH)"
major="$(sw_vers -productVersion | cut -d. -f1)"
[[ "$major" -ge 26 ]] || die "Umbra Host needs macOS 26 or newer (this is $(sw_vers -productVersion))"
if [[ -n "$web_user" && -z "$web_password" ]] || [[ -z "$web_user" && -n "$web_password" ]]; then
  die "--web-user and --web-password go together"
fi

# --- Stop the running host --------------------------------------------------------------------
if launchctl print "system/$LABEL" >/dev/null 2>&1; then
  say "Stopping the running host"
  launchctl bootout "system/$LABEL" 2>/dev/null || true
  for _ in $(seq 1 50); do
    launchctl print "system/$LABEL" >/dev/null 2>&1 || break
    sleep 0.2
  done
fi
# The login window's agent restarts the host as soon as it exits; unload it while the app changes.
if [[ "$(stat -f %Su /dev/console)" == root && -f "$AGENT_PLIST" ]]; then
  lw="$(pgrep -x -U 0 loginwindow | tail -1)"
  [[ -n "$lw" ]] && launchctl bsexec "$lw" launchctl unload -S LoginWindow "$AGENT_PLIST" 2>/dev/null || true
fi
pkill -x UmbraHost 2>/dev/null || true

# --- Install the app --------------------------------------------------------------------------
say "Installing $APP_DEST"
rm -rf "$APP_DEST"
ditto "$app_src" "$APP_DEST"
xattr -cr "$APP_DEST"
chown -R root:wheel "$APP_DEST"
chmod -R go-w "$APP_DEST"

mkdir -p "$DATA" "$LOGS"
chmod 700 "$DATA"
chmod 755 "$LOGS"

# --- Sign it with this Mac's own identity -----------------------------------------------------
# macOS remembers Screen Recording and Accessibility permission for a signed app by its signing
# identity. A build signed ad hoc is a new app to macOS after every update, and would lose both.
# One self-signed certificate, made here once and kept in a root-only keychain, makes every
# update the same app, so permission is granted once.
ensure_identity() {
  mkdir -p "$SIGNING"
  chmod 700 "$SIGNING"
  local password_file="$SIGNING/keychain-password"
  if [[ ! -f "$password_file" ]]; then
    umask 077
    /usr/bin/openssl rand -hex 24 > "$password_file"
  fi
  local password
  password="$(cat "$password_file")"

  if [[ ! -f "$KEYCHAIN" ]]; then
    security create-keychain -p "$password" "$KEYCHAIN"
  fi
  security unlock-keychain -p "$password" "$KEYCHAIN"
  security set-keychain-settings "$KEYCHAIN"  # no automatic locking

  if ! security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "$IDENTITY"; then
    say "Creating this Mac's signing identity ($IDENTITY)"
    local tmp
    tmp="$(mktemp -d)"
    cat > "$tmp/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 \
      -config "$tmp/cert.cnf" -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null
    local p12_password
    p12_password="$(/usr/bin/openssl rand -hex 16)"
    /usr/bin/openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
      -name "$IDENTITY" -out "$tmp/identity.p12" -passout "pass:$p12_password"
    security import "$tmp/identity.p12" -k "$KEYCHAIN" -P "$p12_password" -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$KEYCHAIN" >/dev/null
    rm -rf "$tmp"
  fi
}

ensure_identity
say "Signing the app"
# Libraries first, then the bundle, all with the one identity.
while IFS= read -r -d '' library; do
  codesign --force --sign "$IDENTITY" --keychain "$KEYCHAIN" --timestamp=none "$library"
done < <(find "$APP_DEST/Contents" \( -name '*.dylib' -o -name '*.so' \) -type f -print0)
codesign --force --sign "$IDENTITY" --keychain "$KEYCHAIN" --timestamp=none \
  --identifier "$BUNDLE_ID" "$APP_DEST"
codesign --verify --deep "$APP_DEST" 2>/dev/null || warn "codesign --verify reported a problem (permissions may not stick)"
codesign -d -r- "$APP_DEST" 2>&1 | sed -n 's/^designated => /    designated requirement: /p'

# --- Settings ---------------------------------------------------------------------------------
conf="$DATA/sunshine.conf"
if [[ ! -f "$conf" ]]; then
  say "Writing first settings to $conf"
  cat > "$conf" <<EOF
sunshine_name = $(scutil --get LocalHostName 2>/dev/null || hostname -s)
min_log_level = info
EOF
fi
if [[ -n "$pairing_token" ]]; then
  say "Setting the pairing token"
  grep -v '^pairing_passphrase[[:space:]]*=' "$conf" > "$conf.new" || true
  printf 'pairing_passphrase = %s\n' "$pairing_token" >> "$conf.new"
  mv "$conf.new" "$conf"
fi
chmod 600 "$conf"

if [[ -n "$web_user" ]]; then
  say "Setting the web UI sign-in"
  (cd "$DATA" && "$EXE" --creds "$web_user" "$web_password" >/dev/null) || warn "couldn't set the web UI sign-in"
fi

# --- Firewall ---------------------------------------------------------------------------------
fw=/usr/libexec/ApplicationFirewall/socketfilterfw
if [[ -x "$fw" ]] && "$fw" --getglobalstate 2>/dev/null | grep -q -i "enabled"; then
  say "Allowing Umbra Host through the macOS firewall"
  "$fw" --add "$EXE" >/dev/null 2>&1 || true
  "$fw" --unblockapp "$EXE" >/dev/null 2>&1 || true
fi

# --- Start it ---------------------------------------------------------------------------------
say "Installing the LaunchDaemon"
install -m 644 -o root -g wheel "$here/$LABEL.plist" "$PLIST"
launchctl enable "system/$LABEL"
launchctl bootstrap system "$PLIST"

# The login window's own agent: macOS starts it in each new login window session. When the login
# window is on the screen right now, load it into that session too, rather than wait for the next.
if [[ -f "$here/$AGENT_LABEL.plist" ]]; then
  say "Installing the login window agent"
  install -m 644 -o root -g wheel "$here/$AGENT_LABEL.plist" "$AGENT_PLIST"
  if [[ "$(stat -f %Su /dev/console)" == root ]]; then
    lw="$(pgrep -x -U 0 loginwindow | tail -1)"
    if [[ -n "$lw" ]]; then
      launchctl bsexec "$lw" launchctl unload -S LoginWindow "$AGENT_PLIST" 2>/dev/null || true
      launchctl bsexec "$lw" launchctl load -S LoginWindow "$AGENT_PLIST" 2>/dev/null ||
        warn "the login window agent starts at the next login window"
    fi
  fi
fi

# --- Updates ----------------------------------------------------------------------------------
# What is installed, for update.sh to compare releases against.
if [[ -f "$here/VERSION" ]]; then
  install -m 644 -o root -g wheel "$here/VERSION" "$DATA/installed-version"
fi
if [[ -f "$here/update.sh" ]]; then
  say "Installing the updater (checks GitHub at boot and every six hours)"
  install -m 755 -o root -g wheel "$here/update.sh" "$DATA/update.sh"
  install -m 644 -o root -g wheel "$here/$UPDATE_LABEL.plist" "$UPDATE_PLIST"
  # Run by update.sh, this is that LaunchDaemon's own job: booting it out would end the
  # install half way. The new files are used from its next run.
  if [[ $updating -eq 0 ]]; then
    launchctl bootout "system/$UPDATE_LABEL" 2>/dev/null || true
    launchctl enable "system/$UPDATE_LABEL"
    launchctl bootstrap system "$UPDATE_PLIST" || warn "couldn't start the updater; run: sudo launchctl bootstrap system $UPDATE_PLIST"
  fi
fi

if [[ $updating -eq 1 ]]; then
  say "Updated to $(cat "$here/VERSION" 2>/dev/null || echo 'the new build')"
  exit 0
fi

# --- Permissions ------------------------------------------------------------------------------
console_user="$(stat -f %Su /dev/console)"
cat <<EOF

Umbra Host is installed and starts at boot.

One-time, on the Mac itself: allow "Umbra Host" in
  System Settings > Privacy & Security > Screen & System Audio Recording
  System Settings > Privacy & Security > Accessibility
(use + and choose /Applications/Umbra Host.app if it isn't listed). Both apply to every account
and to the login window, and survive updates installed with this script. Then:
  sudo launchctl kickstart -k system/$LABEL

Logs:     $LOGS/supervisor.log  (which session the host is in)
          $DATA/sunshine.log    (the host itself)
Web UI:   https://localhost:47990 on the Mac
Uninstall: sudo "$here/uninstall.sh"
EOF
if [[ "$console_user" != "root" && "$console_user" != "loginwindow" ]]; then
  console_uid="$(id -u "$console_user")"
  launchctl asuser "$console_uid" sudo -u "$console_user" \
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture" 2>/dev/null || true
fi
