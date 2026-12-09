# Umbra Host on macOS

Umbra Host runs on a Mac as a LaunchDaemon, from boot, whoever is logged in. It streams whichever
session is on the screen, so you can sign in at the login window remotely, and it follows logins,
logouts and fast user switching. Built for Apple silicon on macOS 26 (Tahoe) or newer.

## Install or update

From the unpacked `UmbraHost-…-macOS-arm64.zip`:

```sh
sudo ./install.sh --pairing-token xxxx-xxxx-xxxx-xxxx-xxxx --web-user admin --web-password '…'
```

Both options are optional, and only needed the first time:

- **`--pairing-token`** sets the same token as your other hosts, so Umbra pairs without a PIN.
- **`--web-user` and `--web-password`** set the sign-in for the web UI at https://localhost:47990
  on the Mac.

Download the zip from the newest release at https://github.com/Totaie/umbra/releases.

**Updates are automatic.** `install.sh` also installs `update.sh` and a LaunchDaemon that runs it
at boot and every six hours: it takes the newest release's `UmbraHost-…-macOS-arm64.zip`, checks it
against the SHA-256 GitHub publishes, and installs it with the same script, keeping pairings,
settings and permissions. It never restarts a host someone is streaming from; it tries again on
its next run. To update right away: `sudo "/Library/Application Support/Umbra Host/update.sh"`
(`--check` only says what it would do). It logs to `/Library/Logs/Umbra Host/update.log`.

**Once, on the Mac itself**, allow **Umbra Host** in two places, then restart the host with
`sudo launchctl kickstart -k system/dev.totaie.umbra.host`:

- System Settings › Privacy & Security › **Screen & System Audio Recording**
- System Settings › Privacy & Security › **Accessibility**

Both settings apply to every account and to the login window. If the app isn't in the list, use
**+** and choose `/Applications/Umbra Host.app`.

## How it works

`/Library/LaunchDaemons/dev.totaie.umbra.host.plist` runs the app with
`--macos-session-supervisor`, as root. The supervisor never captures anything itself. macOS only
lets a process inside a login session see that session's screen and send it input, so:

- **At the login window**, a LaunchAgent,
  `/Library/LaunchAgents/dev.totaie.umbra.host.loginwindow.plist` (`LimitLoadToSessionType
  LoginWindow`), runs the host. macOS starts it in each login window session, so the host has
  that session's window server connection. A host started there from outside (`launchctl
  bsexec`) had none on macOS 27 and couldn't capture or send input.
- **When someone is logged in**, it starts the host inside that user's session
  (`launchctl asuser`).
- **When the console changes hands**, it stops the old host and starts one in the new session.
  This happens at login, logout and fast user switching. A streaming client is disconnected and
  reconnects by itself a few seconds later.

The host always runs as root, so it has one set of pairings and settings in
`/Library/Application Support/Umbra Host`, readable by root alone. The supervisor keeps the Mac
from sleeping while it waits for connections. Pass `--allow-sleep` in the plist to turn that off.
A stream wakes the display and keeps it on.

**Signing.** `install.sh` signs the app with a certificate it creates on this Mac, kept in a
root-only keychain in `/Library/Application Support/Umbra Host/signing`. macOS keys its privacy
permissions to that identity. Every update signed with it counts as the same app, so you grant
permission only once.

## Connecting from your PC

Through a VPN the Mac isn't discovered automatically: add it in Umbra by its IP address. These
ports must be reachable from your PC; a VPN that routes the Mac's subnet already allows them:

- TCP 47984, 47989, 47990 and 48010
- UDP 47998–48000 and 48010

Over a slow or TCP-based VPN (SonicWall NetExtender in TLS mode):

- choose **H.265 (HEVC)**
- set a bitrate around **15–25 Mbit/s**
- leave **adaptive bitrate** on

## When something's wrong

| Look at | For |
|---|---|
| `/Library/Logs/Umbra Host/supervisor.log` | which session the host is in, restarts |
| `/Library/Application Support/Umbra Host/sunshine.log` | the host: capture, encoder, clients |
| `/Library/Logs/Umbra Host/host-output.log` | anything the host printed before its log opened |
| `sudo launchctl print system/dev.totaie.umbra.host` | whether launchd is running it |

**Limits:**

- With **FileVault** on, the Mac's first unlock after a restart happens before macOS starts, and
  no remote tool can reach it. Unlock it once at the Mac, or use `sudo fdesetup authrestart` when
  restarting remotely.
- **Typing at the login window** (after a logout, or "Switch User") may not work. Reports say
  macOS 26.6.2 and later drop synthetic keystrokes there. The lock screen is unaffected, and it
  is what you see after the Mac sleeps or you lock it. When you are logged out, sign in once with
  Screen Sharing (Vesper), or at the Mac.
- **The screen-recording reminder.** Every month or so macOS asks on the Mac's own screen whether
  Umbra Host may keep recording; approve it through the stream. A Mac enrolled in MDM can suppress
  it with `forceBypassScreenCaptureAlert`; that is a question for IT.
- **With no monitor at all** (unplugged, or switched off at the wall), the host creates a virtual
  display at the client's resolution. If that misbehaves, set `UMBRA_NO_VIRTUAL_DISPLAY=1` in the
  plist's `EnvironmentVariables` and use an HDMI dummy plug instead.
- **If the host can't see the screen in a user's session** (`sunshine.log` says it has no window
  server session), add `--user-session-via-bsexec` after `--macos-session-supervisor` in the
  plist, then `sudo launchctl bootout system/dev.totaie.umbra.host` and
  `sudo launchctl bootstrap system /Library/LaunchDaemons/dev.totaie.umbra.host.plist`.
- **Gamepads** aren't supported on macOS.

## Uninstall

```sh
sudo ./uninstall.sh            # keeps pairings and settings
sudo ./uninstall.sh --purge    # removes everything, permissions included
```
