# Umbra MCP server

Lets an AI assistant (Claude Code, or anything that speaks MCP) see and use a computer
running Umbra Host: take screenshots, click, drag, scroll, type and press shortcuts. It
talks to the host's automation API directly; no video stream is opened.

## Set up

1. On the machine the assistant runs on, install Umbra and **pair it with the host** you
   want it to use (the Mac, say), as for streaming.
2. Register the server:

   ```sh
   claude mcp add --scope user umbra -- python3 /path/to/umbra_mcp.py
   ```

   It needs Python 3.9+ and nothing else.

It uses the Umbra app's own identity: its client certificate, and each host's
certificate as pinned when it paired. Any host the app is paired with is available by
name; with only one paired, it is used without naming it.

## Tools

| Tool | What it does |
|---|---|
| `umbra_hosts` | The paired hosts |
| `umbra_displays` | A host's displays |
| `umbra_screenshot` | A PNG of a display (longest side 1568 px by default) |
| `umbra_click` | Click at a point of the screenshot (`button`, `count` for double clicks) |
| `umbra_move` | Move the pointer (hover) |
| `umbra_drag` | Press, move, release |
| `umbra_scroll` | Wheel notches; `dy > 0` is down |
| `umbra_type` | Type text into whatever has focus |
| `umbra_key` | A key or shortcut: `enter`, `ctrl+c`, `cmd+space`, `alt+tab`, `f5` |

Coordinates are pixels of the latest screenshot of that display, at the same
`max_dim`. Actions return a fresh screenshot unless `screenshot_after` is false.

## Permissions

The host checks the same per-client permissions as for streaming: screenshots need
"view", clicks and scrolling need mouse input, typing and keys need keyboard input.
Restrict a client in Umbra Host's web UI to limit what an assistant can do.

On a Mac, Umbra Host needs Screen Recording and Accessibility, as for streaming.

## Host API

`GET /actions/automation/displays`, `GET /actions/automation/screenshot?display=N&max_dim=PX`
(PNG; size in `X-Umbra-Width`/`X-Umbra-Height`) and `POST /actions/automation/input`
with `{"action": "click", "x": .., "y": .., ...}` on the host's HTTPS port, with a paired
client certificate. See `host/src/automation.h`.
