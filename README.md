# Umbra

Remote desktop for your own computers: **Umbra** is the app you connect from, **Umbra Host**
runs on the machine you connect to. Built on [Moonlight](https://github.com/moonlight-stream/moonlight-qt)
and [Sunshine](https://github.com/LizardByte/Sunshine), it streams a desktop with the latency
of game streaming, and adds what working on a remote desktop needs: your own pointer, a shared
clipboard, desktops to switch between, and updates that look after themselves.

## Features

- **Low latency** H.265, AV1 or H.264 video, up to 4K at 144 fps, over a LAN, Tailscale or a VPN.
- **Pair once** with the host's pairing token. Nobody has to be at the host to type a PIN.
- **Your own pointer**: the client draws it, in the host's real shapes, so it never lags behind your hand.
- **Adaptive bitrate** on the host: it backs off when the connection loses packets or starts to queue,
  and comes back when it clears, for any Moonlight-based client.
- **Clipboard both ways**, text, images and files: Ctrl+Shift+C and Ctrl+Shift+V.
- **Displays and desktops**: Ctrl+Shift+D or the stream menu switches between the host's
  monitors, and on Plasma between its virtual desktops. "Stream to all screens" gives each of
  your monitors one of the host's.
- **AI assistants** can see and use a host through Umbra: screenshots, clicks and typing over
  the host's automation API, with an MCP server for Claude Code and others
  ([tools/umbra-mcp](tools/umbra-mcp)).
- **Updates itself**, the app and the host, on every platform.

## Platforms

| | Umbra (client) | Umbra Host |
|---|---|---|
| **Windows** | Installer | Installer |
| **macOS** (Apple silicon) | DMG | LaunchDaemon, runs at the login window too |
| **Linux** | Arch package | User service; captures through KWin on Plasma |

## Install

Everything is on the [releases page](https://github.com/Totaie/umbra/releases).

**Umbra**
- **Windows**: run `UmbraSetup-x64-<version>.exe`.
- **macOS**: open `Umbra-<version>-arm64.dmg` and drag Umbra into Applications. The app isn't
  notarized yet, so the first time, right-click it and choose Open.
- **Arch Linux**: `sudo pacman -U umbra-<version>-1-x86_64.pkg.tar.zst`, or build it with
  `makepkg -si` in [packaging/arch](packaging/arch).

**Umbra Host**
- **Windows**: run `UmbraHostSetup-x64-<version>.exe`.
- **macOS**: see [packaging/macos-host](packaging/macos-host/README.md).
- **Linux**: see [packaging/linux-host](packaging/linux-host/README.md).

## Connect

1. On the host, open its web UI at https://localhost:47990 and copy the pairing token under **Pair**.
2. In Umbra, add the host by its address (a Tailscale address works) and paste the token.
3. Choose **Desktop**.

## Updates

Umbra checks for updates by itself and installs one with a click (on Arch, after your password).
Umbra Host updates itself: on Windows from the app, on macOS every six hours, on Linux every
hour, and never while someone is streaming from it.

## Build

| | |
|---|---|
| Umbra | Qt 6: `qmake6 umbra.pro && make release`. Windows: `scripts\build-arch.bat`. macOS: `scripts/generate-dmg.sh Release`. Arch: `makepkg` in `packaging/arch`. |
| Umbra Host | CMake in [host](host). Linux: `scripts/linux-host-update.sh update`. Windows: `scripts\publish-release.bat` builds both. |
| Mac releases | `scripts/publish-mac-builds.sh <tag>` builds and attaches them (through [umbra-builds](https://github.com/Totaie/umbra-builds)). |

Fetch submodules with `scripts/fetch-submodules.sh` rather than `git submodule update --recursive`;
the script explains why.

## Layout

| Path | |
|---|---|
| [app](app) | Umbra, the client (Qt, QML) |
| [host](host) | Umbra Host (C++) |
| [moonlight-common-c](moonlight-common-c) | The streaming protocol, shared with Moonlight |
| [tools/umbra-mcp](tools/umbra-mcp) | MCP server for AI assistants |
| [packaging](packaging) | Arch package, Linux and macOS host setup |
| [scripts](scripts) | Build, release and update scripts |

## Credits and license

Umbra is free software under the [GNU GPL v3](LICENSE). It stands on
[Moonlight](https://github.com/moonlight-stream/moonlight-qt),
[Sunshine](https://github.com/LizardByte/Sunshine), [Apollo](https://github.com/ClassicOldSong/Apollo),
[Vibepollo](https://github.com/Nonary/Vibepollo) and
[qiin2333's Moonlight fork](https://github.com/qiin2333/moonlight-qt), and owes them most of what it is.
