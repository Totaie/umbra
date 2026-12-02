#!/usr/bin/env python3
"""Umbra MCP server: lets an AI assistant see and use a computer running Umbra Host.

It speaks the Model Context Protocol over stdio and talks to Umbra Host's automation
API (actions/automation on the host's HTTPS port): screenshots of a display, and
mouse and keyboard input that the host injects exactly as it would for a streaming
client. No video stream is involved.

It uses the identity of the Umbra app on this machine: the app's client certificate,
and the hosts it is paired with, each checked against the certificate the app pinned
when it paired. Pair a host in Umbra first; then it is available here by name.

Standard library only. Register it with Claude Code:

    claude mcp add umbra -- python3 /path/to/umbra_mcp.py

Environment overrides (for a machine without the Umbra app, or to pick another one):
    UMBRA_MCP_CONFIG   path to the app's Umbra.conf (or its macOS .plist)
"""

import base64
import json
import os
import platform
import plistlib
import re
import socket
import ssl
import sys
import tempfile
import urllib.parse
import http.client
import xml.etree.ElementTree as ET

PROTOCOL_VERSION = "2025-06-18"
DEFAULT_MAX_DIM = 1568


# --- The Umbra app's settings ----------------------------------------------------------

def _config_path():
    override = os.environ.get("UMBRA_MCP_CONFIG")
    if override:
        return override
    home = os.path.expanduser("~")
    if platform.system() == "Darwin":
        return os.path.join(home, "Library", "Preferences", "io.github.totaie.Umbra.plist")
    if platform.system() == "Windows":
        return None  # the registry; set UMBRA_MCP_CONFIG to an exported Umbra.conf
    base = os.environ.get("XDG_CONFIG_HOME") or os.path.join(home, ".config")
    return os.path.join(base, "Umbra Project", "Umbra.conf")


def _qt_bytearray(value):
    """@ByteArray(...) as QSettings writes it to INI files."""
    m = re.fullmatch(r'"?@ByteArray\((.*)\)"?', value, re.S)
    if not m:
        return value.encode()
    raw = m.group(1)
    out = bytearray()
    i = 0
    while i < len(raw):
        c = raw[i]
        if c == "\\" and i + 1 < len(raw):
            n = raw[i + 1]
            simple = {"n": 10, "r": 13, "t": 9, "0": 0, "\\": 92, '"': 34}
            if n in simple:
                out.append(simple[n])
                i += 2
                continue
            if n == "x":
                j = i + 2
                while j < len(raw) and raw[j] in "0123456789abcdefABCDEF" and j - (i + 2) < 2:
                    j += 1
                out.append(int(raw[i + 2:j], 16))
                i = j
                continue
            out.append(ord(n))
            i += 2
            continue
        out.extend(c.encode())
        i += 1
    return bytes(out)


def _read_ini(path):
    flat = {}
    section = ""
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.rstrip("\n")
            if line.startswith("[") and line.endswith("]"):
                section = line[1:-1]
                continue
            if "=" not in line:
                continue
            key, value = line.split("=", 1)
            key = key.replace("\\", "/")
            full = key if section in ("", "General") else f"{section}/{key}"
            flat[full] = value
    return flat


def _read_plist(path):
    with open(path, "rb") as f:
        data = plistlib.load(f)
    flat = {}

    def walk(prefix, value):
        if isinstance(value, dict):
            for k, v in value.items():
                walk(f"{prefix}/{k}" if prefix else k, v)
        else:
            flat[prefix.replace(".", "/")] = value

    walk("", data)
    return flat


class Identity:
    def __init__(self):
        path = _config_path()
        if not path or not os.path.exists(path):
            raise RuntimeError(
                "Couldn't find the Umbra app's settings"
                + (f" at {path}" if path else "")
                + ". Install Umbra and pair a host in it, or set UMBRA_MCP_CONFIG."
            )
        flat = _read_plist(path) if path.endswith(".plist") else _read_ini(path)

        def get(key):
            v = flat.get(key)
            if isinstance(v, str):
                return _qt_bytearray(v) if "@ByteArray" in v else v
            return v

        cert = get("certificate")
        key = get("key")
        if not cert or not key:
            raise RuntimeError("The Umbra app hasn't made its client certificate yet; open it once.")
        self.cert = cert if isinstance(cert, bytes) else cert.encode()
        self.key = key if isinstance(key, bytes) else key.encode()

        self.hosts = []
        count = int(flat.get("hosts/size", 0) or 0)
        for i in range(1, count + 1):
            def h(k):
                return get(f"hosts/{i}/{k}")
            srvcert = h("srvcert")
            if not srvcert:
                continue  # not paired
            addresses = []
            for addr_key, port_key in (("manualaddress", "manualport"), ("localaddress", "localport"),
                                       ("remoteaddress", "remoteport"), ("ipv6address", "ipv6port")):
                addr = h(addr_key)
                if addr:
                    port = int(h(port_key) or 0) or 47989
                    addresses.append((str(addr), port))
            self.hosts.append({
                "name": str(h("hostname") or f"host {i}"),
                "uuid": str(h("uuid") or ""),
                "addresses": addresses,
                "srvcert": srvcert if isinstance(srvcert, bytes) else srvcert.encode(),
            })

        # The TLS stack wants files.
        self._tmp = tempfile.TemporaryDirectory(prefix="umbra-mcp-")
        self.cert_file = os.path.join(self._tmp.name, "client.pem")
        self.key_file = os.path.join(self._tmp.name, "client.key")
        with open(self.cert_file, "wb") as f:
            f.write(self.cert)
        fd = os.open(self.key_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(self.key)

    def find(self, wanted):
        if not self.hosts:
            raise RuntimeError("Umbra isn't paired with any host. Pair one in the Umbra app first.")
        if not wanted:
            if len(self.hosts) == 1:
                return self.hosts[0]
            names = ", ".join(h["name"] for h in self.hosts)
            raise RuntimeError(f"Several hosts are paired ({names}); say which.")
        w = wanted.lower()
        for h in self.hosts:
            if w in (h["name"].lower(), h["uuid"].lower()) or any(w == a.lower() for a, _ in h["addresses"]):
                return h
        for h in self.hosts:
            if w in h["name"].lower():
                return h
        raise RuntimeError(f"No paired host called '{wanted}'. Paired: " + ", ".join(h["name"] for h in self.hosts))


# --- Talking to a host -------------------------------------------------------------------

def _pem_to_der(pem):
    body = b"".join(line for line in pem.strip().splitlines() if not line.startswith(b"-----"))
    return base64.b64decode(body)


class Host:
    def __init__(self, identity, host):
        self.identity = identity
        self.host = host
        self.pinned = _pem_to_der(host["srvcert"])
        self.address, self.https_port = self._reach()

    def _reach(self):
        errors = []
        for addr, port in self.host["addresses"]:
            try:
                conn = http.client.HTTPConnection(addr, port, timeout=4)
                conn.request("GET", "/serverinfo?uniqueid=0123456789ABCDEF")
                body = conn.getresponse().read().decode("utf-8", "replace")
                conn.close()
                root = ET.fromstring(body)
                https = int(root.findtext("HttpsPort") or 47984)
                return addr, https
            except (OSError, ET.ParseError, ValueError) as e:
                errors.append(f"{addr}:{port}: {e}")
        raise RuntimeError(f"Can't reach {self.host['name']}: " + "; ".join(errors))

    def request(self, method, path, body=None, timeout=30):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE  # checked below against the certificate pinned at pairing
        ctx.load_cert_chain(self.identity.cert_file, self.identity.key_file)
        conn = http.client.HTTPSConnection(self.address, self.https_port, timeout=timeout, context=ctx)
        try:
            conn.connect()
            if conn.sock.getpeercert(binary_form=True) != self.pinned:
                raise RuntimeError(f"{self.host['name']} presented a different certificate than when it was paired; refusing.")
            headers = {"Content-Type": "application/json"} if body is not None else {}
            conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=headers)
            resp = conn.getresponse()
            data = resp.read()
            return resp.status, dict(resp.getheaders()), data
        finally:
            conn.close()


_identity = None
_hosts = {}


def _host(name):
    global _identity
    if _identity is None:
        _identity = Identity()
    entry = _identity.find(name)
    key = entry["uuid"] or entry["name"]
    if key not in _hosts:
        _hosts[key] = Host(_identity, entry)
    return _hosts[key]


def _error_text(status, data):
    try:
        return json.loads(data).get("error") or f"HTTP {status}"
    except ValueError:
        if status == 401:
            return "the host refused: this client lacks permission (check the client's permissions in Umbra Host's web UI)"
        if status == 404:
            return "this Umbra Host is too old for automation; update it"
        return f"HTTP {status}"


# --- Tools ---------------------------------------------------------------------------------

def _text(s):
    return {"content": [{"type": "text", "text": s}]}


def t_hosts(args):
    global _identity
    if _identity is None:
        _identity = Identity()
    lines = []
    for h in _identity.hosts:
        addrs = ", ".join(f"{a}:{p}" for a, p in h["addresses"]) or "no address"
        lines.append(f"- {h['name']} ({addrs})")
    return _text("Paired hosts:\n" + "\n".join(lines) if lines else "No paired hosts. Pair one in the Umbra app.")


def t_displays(args):
    host = _host(args.get("host"))
    status, _, data = host.request("GET", "/actions/automation/displays")
    if status != 200:
        raise RuntimeError(_error_text(status, data))
    displays = json.loads(data).get("displays", [])
    return _text(f"Displays on {host.host['name']}:\n" + "\n".join(f"- {d['index']}: {d['name']}" for d in displays))


def _screenshot(host, display, max_dim):
    q = urllib.parse.urlencode({"display": display, "max_dim": max_dim})
    status, headers, data = host.request("GET", f"/actions/automation/screenshot?{q}")
    if status != 200:
        raise RuntimeError(_error_text(status, data))
    h = {k.lower(): v for k, v in headers.items()}
    w, hh = h.get("x-umbra-width", "?"), h.get("x-umbra-height", "?")
    return [
        {"type": "image", "data": base64.b64encode(data).decode(), "mimeType": "image/png"},
        {"type": "text", "text": f"{host.host['name']}, display {display}: {w}x{hh} pixels. "
                                 f"Coordinates for click/move/drag/scroll are pixels of this image."},
    ]


def t_screenshot(args):
    host = _host(args.get("host"))
    return {"content": _screenshot(host, int(args.get("display", 0)), int(args.get("max_dim", DEFAULT_MAX_DIM)))}


def _act(args, body):
    host = _host(args.get("host"))
    body.setdefault("display", int(args.get("display", 0)))
    body.setdefault("max_dim", int(args.get("max_dim", DEFAULT_MAX_DIM)))
    status, _, data = host.request("POST", "/actions/automation/input", body)
    if status != 200:
        raise RuntimeError(_error_text(status, data))
    if args.get("screenshot_after", True):
        import time
        time.sleep(float(args.get("wait", 0.5)))
        return {"content": [{"type": "text", "text": "Done. The screen now:"}] + _screenshot(host, body["display"], body["max_dim"])}
    return _text("Done.")


def t_click(args):
    return _act(args, {"action": "click", "x": int(args["x"]), "y": int(args["y"]),
                       "button": args.get("button", "left"), "count": int(args.get("count", 1))})


def t_move(args):
    return _act(args, {"action": "move", "x": int(args["x"]), "y": int(args["y"])})


def t_drag(args):
    return _act(args, {"action": "drag", "x": int(args["x"]), "y": int(args["y"]),
                       "to_x": int(args["to_x"]), "to_y": int(args["to_y"]), "button": args.get("button", "left")})


def t_scroll(args):
    body = {"action": "scroll", "dy": int(args.get("dy", 0)), "dx": int(args.get("dx", 0))}
    if "x" in args and "y" in args:
        body.update(x=int(args["x"]), y=int(args["y"]))
    return _act(args, body)


def t_type(args):
    return _act(args, {"action": "type", "text": str(args["text"])})


def t_key(args):
    return _act(args, {"action": "key", "keys": str(args["keys"])})


_HOST = {"host": {"type": "string", "description": "Which paired host (its name). Optional when only one is paired."}}
_DISPLAY = {
    "display": {"type": "integer", "description": "Display index (see umbra_displays). Default 0."},
    "max_dim": {"type": "integer", "description": f"Longest side of screenshots, in pixels. Default {DEFAULT_MAX_DIM}. Coordinates refer to screenshots of this size."},
}
_AFTER = {
    "screenshot_after": {"type": "boolean", "description": "Return a screenshot after acting. Default true."},
    "wait": {"type": "number", "description": "Seconds to wait before that screenshot. Default 0.5."},
}
_XY = {"x": {"type": "integer", "description": "Pixels from the left of the screenshot."},
       "y": {"type": "integer", "description": "Pixels from the top of the screenshot."}}


def _schema(props, required=()):
    return {"type": "object", "properties": props, "required": list(required)}


TOOLS = {
    "umbra_hosts": (t_hosts, "List the computers the Umbra app on this machine is paired with.", _schema({})),
    "umbra_displays": (t_displays, "List a host's displays.", _schema({**_HOST})),
    "umbra_screenshot": (t_screenshot, "See a host's screen. Take one before acting: click coordinates are pixels of this image.",
                         _schema({**_HOST, **_DISPLAY})),
    "umbra_click": (t_click, "Click on a host's screen at a point of its screenshot.",
                    _schema({**_HOST, **_DISPLAY, **_AFTER, **_XY,
                             "button": {"type": "string", "enum": ["left", "right", "middle"]},
                             "count": {"type": "integer", "description": "2 for a double click."}}, ("x", "y"))),
    "umbra_move": (t_move, "Move the pointer to a point of the screenshot (hover).",
                   _schema({**_HOST, **_DISPLAY, **_AFTER, **_XY}, ("x", "y"))),
    "umbra_drag": (t_drag, "Press at (x, y), move to (to_x, to_y), release.",
                   _schema({**_HOST, **_DISPLAY, **_AFTER, **_XY,
                            "to_x": {"type": "integer"}, "to_y": {"type": "integer"},
                            "button": {"type": "string", "enum": ["left", "right", "middle"]}}, ("x", "y", "to_x", "to_y"))),
    "umbra_scroll": (t_scroll, "Scroll, optionally over a point. dy > 0 scrolls down, dx > 0 right; units are wheel notches.",
                     _schema({**_HOST, **_DISPLAY, **_AFTER, **_XY,
                              "dy": {"type": "integer"}, "dx": {"type": "integer"}})),
    "umbra_type": (t_type, "Type text on the host, as if from a keyboard, into whatever has focus.",
                   _schema({**_HOST, **_DISPLAY, **_AFTER, "text": {"type": "string"}}, ("text",))),
    "umbra_key": (t_key, "Press a key or shortcut, e.g. 'enter', 'ctrl+c', 'cmd+space', 'alt+tab', 'ctrl+shift+t', 'f5'. "
                         "On a Mac host 'cmd' is Command.",
                  _schema({**_HOST, **_DISPLAY, **_AFTER, "keys": {"type": "string"}}, ("keys",))),
}


# --- MCP over stdio ---------------------------------------------------------------------------

def _send(msg):
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()


def _handle(msg):
    method = msg.get("method")
    mid = msg.get("id")
    if method == "initialize":
        requested = (msg.get("params") or {}).get("protocolVersion") or PROTOCOL_VERSION
        return {"jsonrpc": "2.0", "id": mid, "result": {
            "protocolVersion": requested,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "umbra", "version": "1.0.0"},
            "instructions": "Operate computers running Umbra Host: umbra_screenshot to look, then umbra_click, "
                            "umbra_type, umbra_key, umbra_scroll, umbra_drag to act. Coordinates are pixels of the "
                            "latest screenshot of that display.",
        }}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": mid, "result": {"tools": [
            {"name": n, "description": d, "inputSchema": s} for n, (_, d, s) in TOOLS.items()]}}
    if method == "tools/call":
        params = msg.get("params") or {}
        name = params.get("name")
        args = params.get("arguments") or {}
        if name not in TOOLS:
            return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": f"unknown tool {name}"}}
        try:
            result = TOOLS[name][0](args)
        except (RuntimeError, OSError, ssl.SSLError, KeyError, ValueError, socket.timeout) as e:
            result = {"content": [{"type": "text", "text": f"Error: {e}"}], "isError": True}
        return {"jsonrpc": "2.0", "id": mid, "result": result}
    if method == "ping":
        return {"jsonrpc": "2.0", "id": mid, "result": {}}
    if mid is None:
        return None  # a notification
    return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"unknown method {method}"}}


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        reply = _handle(msg)
        if reply is not None:
            _send(reply)


if __name__ == "__main__":
    main()
