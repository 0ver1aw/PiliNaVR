#!/usr/bin/env python3
"""AI-friendly headless controller for a running PiliNaVR Flutter debug session.

Uses only the Python standard library to talk JSON-RPC over the Dart VM Service
WebSocket exposed by `flutter run --vmservice-out-file=.dev/vmservice.json`.

Hot reload needs the flutter_tools process to compile changed Dart sources and
reassemble the widget tree, so `reload` calls the external `reloadSources`
service registered by flutter_tools (discovered via the VM Service stream as
`sN.reloadSources`), not the VM's built-in `reloadSources` RPC.

Subcommands:
  status      Show VM connection status, Dart version, and active isolates.
  reload      Hot reload Dart sources + reassemble the widget tree (<1s).
  reassemble  Force Flutter widget tree rebuild without reloading sources.
  tree        Print the root widget summary from Flutter Widget Inspector.
  logs        Tail `.dev/flutter.log` (supports --lines and --grep).
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import pathlib
import select
import socket
import struct
import sys
import time
import urllib.parse

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
DEV_DIR = REPO_ROOT / ".dev"
VMSERVICE_FILE = DEV_DIR / "vmservice.json"
LOG_FILE = DEV_DIR / "flutter.log"
ERR_LOG_FILE = DEV_DIR / "flutter.err.log"


def load_vm_uri() -> str:
    if not VMSERVICE_FILE.is_file():
        raise FileNotFoundError(
            f"No active session found ({VMSERVICE_FILE}). "
            "Start one with: .\\tool\\dev_harness.ps1 run -Target windows"
        )
    raw = VMSERVICE_FILE.read_text(encoding="utf-8", errors="replace").strip()
    if not raw:
        raise ValueError(f"Empty VM service file: {VMSERVICE_FILE}")
    if raw.startswith("{"):
        data = json.loads(raw)
        uri = data.get("uri") or data.get("wsUri") or ""
        if not uri:
            raise ValueError(f"Missing 'uri' in {VMSERVICE_FILE}: {data}")
        return uri
    # `flutter run --vmservice-out-file` writes the raw ws://... URI (or a quoted JSON string).
    return raw.splitlines()[0].strip().strip('"')


class JsonRpcError(RuntimeError):
    def __init__(self, error: dict):
        self.error = error
        super().__init__(f"{error.get('code')}: {error.get('message')} {error.get('data', '')}".strip())


class VmServiceClient:
    """Minimal RFC6455 WebSocket client for JSON-RPC 2.0 over the Dart VM Service."""

    def __init__(self, uri: str, timeout: float = 30.0):
        parsed = urllib.parse.urlparse(uri)
        if parsed.scheme not in ("ws", "wss"):
            raise ValueError(f"Expected ws:// URI, got: {uri}")
        self.timeout = timeout
        self.host = parsed.hostname or "127.0.0.1"
        self.port = parsed.port or (443 if parsed.scheme == "wss" else 80)
        self.path = parsed.path or "/"
        if parsed.query:
            self.path += "?" + parsed.query
        self.sock = socket.create_connection((self.host, self.port), timeout=timeout)
        self.sock.settimeout(timeout)
        self._buf = b""
        self._next_id = 1
        self._events: list[dict] = []
        self._connect_ws(parsed.scheme == "wss")

    def _connect_ws(self, use_tls: bool) -> None:
        if use_tls:
            import ssl

            ctx = ssl.create_default_context()
            self.sock = ctx.wrap_socket(self.sock, server_hostname=self.host)
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        request = (
            f"GET {self.path} HTTP/1.1\r\n"
            f"Host: {self.host}:{self.port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(request.encode("ascii"))
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("VM service closed connection during WebSocket handshake")
            head += chunk
        header_bytes, self._buf = head.split(b"\r\n\r\n", 1)
        status_line = header_bytes.split(b"\r\n", 1)[0].decode("latin-1")
        if " 101 " not in status_line:
            raise ConnectionError(f"WebSocket handshake failed: {status_line}")

    def close(self) -> None:
        try:
            self._send_frame(0x8, b"")
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass

    def __enter__(self) -> "VmServiceClient":
        return self

    def __exit__(self, *_exc) -> None:
        self.close()

    def _recv_exact(self, size: int) -> bytes:
        while len(self._buf) < size:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("VM service WebSocket closed")
            self._buf += chunk
        data, self._buf = self._buf[:size], self._buf[size:]
        return data

    def _send_frame(self, opcode: int, payload: bytes) -> None:
        header = bytes([0x80 | opcode])
        length = len(payload)
        if length < 126:
            header += bytes([0x80 | length])
        elif length < 65536:
            header += bytes([0x80 | 126]) + struct.pack(">H", length)
        else:
            header += bytes([0x80 | 127]) + struct.pack(">Q", length)
        mask = os.urandom(4)
        masked = bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))
        self.sock.sendall(header + mask + masked)

    def _recv_message(self) -> str | None:
        fragments: list[bytes] = []
        message_opcode = None
        while True:
            b1, b2 = self._recv_exact(2)
            fin = bool(b1 & 0x80)
            opcode = b1 & 0x0F
            masked = bool(b2 & 0x80)
            length = b2 & 0x7F
            if length == 126:
                length = struct.unpack(">H", self._recv_exact(2))[0]
            elif length == 127:
                length = struct.unpack(">Q", self._recv_exact(8))[0]
            mask = self._recv_exact(4) if masked else b""
            payload = self._recv_exact(length)
            if mask:
                payload = bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))

            if opcode == 0x8:  # close
                return None
            if opcode == 0x9:  # ping -> pong
                self._send_frame(0xA, payload)
                continue
            if opcode == 0xA:  # pong
                continue
            if opcode in (0x1, 0x2):
                message_opcode = opcode
                fragments = [payload]
            elif opcode == 0x0 and message_opcode is not None:
                fragments.append(payload)
            else:
                continue
            if fin:
                data = b"".join(fragments)
                return data.decode("utf-8", errors="replace")

    def _read_message(self, deadline: float | None = None) -> dict | None:
        if deadline is not None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None
            if not self._buf:
                readable, _, _ = select.select([self.sock], [], [], remaining)
                if not readable:
                    return None
        self.sock.settimeout(self.timeout)
        text = self._recv_message()
        if text is None:
            return None
        try:
            return json.loads(text)
        except json.JSONDecodeError:
            return None

    def request(self, method: str, params: dict | None = None, timeout: float | None = None) -> dict:
        request_id = str(self._next_id)
        self._next_id += 1
        payload = {"jsonrpc": "2.0", "id": request_id, "method": method, "params": params or {}}
        self._send_frame(0x1, json.dumps(payload).encode("utf-8"))
        deadline = time.monotonic() + (timeout or self.timeout)
        while True:
            message = self._read_message(deadline)
            if message is None:
                raise TimeoutError(f"Timed out waiting for RPC response: {method}")
            if message.get("id") == request_id:
                if "error" in message:
                    raise JsonRpcError(message["error"])
                return message
            if message.get("method") == "streamNotify":
                event = (message.get("params") or {}).get("event")
                if isinstance(event, dict):
                    self._events.append(event)

    def stream_listen(self, stream_id: str) -> None:
        try:
            self.request("streamListen", {"streamId": stream_id}, timeout=5.0)
        except JsonRpcError as exc:
            # Already subscribed on this connection is fine.
            if "already" not in str(exc).lower():
                raise

    def discover_tool_services(self, wait: float = 2.0) -> dict[str, str]:
        """Return {'reloadSources': 's1.reloadSources', 'hotRestart': 's2.hotRestart'}."""
        self.stream_listen("Service")
        found: dict[str, str] = {}
        for event in self._events:
            self._record_service(event, found)
        deadline = time.monotonic() + wait
        while "reloadSources" not in found and time.monotonic() < deadline:
            message = self._read_message(deadline)
            if message is None:
                break
            if message.get("method") == "streamNotify":
                event = (message.get("params") or {}).get("event")
                if isinstance(event, dict):
                    self._record_service(event, found)
        return found

    @staticmethod
    def _record_service(event: dict, found: dict[str, str]) -> None:
        if event.get("kind") != "ServiceRegistered":
            return
        service = event.get("service")
        method = event.get("method")
        if service and method:
            found[service] = method

    def get_main_isolate_id(self) -> tuple[str, dict]:
        result = self.request("getVM").get("result", {})
        isolates = result.get("isolates", [])
        if not isolates:
            raise RuntimeError("VM is running but no active isolates were found.")
        for iso in isolates:
            if iso.get("name", "").lower() == "main":
                return iso["id"], result
        return isolates[0]["id"], result


def cmd_status(_args: argparse.Namespace) -> int:
    try:
        with VmServiceClient(load_vm_uri()) as client:
            iso_id, vm = client.get_main_isolate_id()
            services = client.discover_tool_services(wait=1.0)
            out = {
                "ok": True,
                "dartVersion": vm.get("version"),
                "pid": vm.get("pid"),
                "mainIsolateId": iso_id,
                "isolateCount": len(vm.get("isolates", [])),
                "reloadService": services.get("reloadSources"),
                "hotRestartService": services.get("hotRestart"),
            }
            print(json.dumps(out, ensure_ascii=False, indent=2))
            return 0
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False, indent=2))
        return 1


def cmd_reload(_args: argparse.Namespace) -> int:
    t0 = time.perf_counter()
    try:
        with VmServiceClient(load_vm_uri()) as client:
            iso_id, _ = client.get_main_isolate_id()
            services = client.discover_tool_services()
            reload_method = services.get("reloadSources")
            if not reload_method:
                raise RuntimeError(
                    "flutter_tools reloadSources service not registered; "
                    "restart the session with tool\\dev_harness.ps1 run"
                )
            resp = client.request(
                reload_method,
                {"isolateId": iso_id, "force": False, "pause": False},
                timeout=60.0,
            )
            elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
            result = resp.get("result", {})
            ok = result.get("type") == "Success"
            out = {
                "ok": ok,
                "elapsedMs": elapsed_ms,
                "service": reload_method,
                "result": result,
            }
            print(json.dumps(out, ensure_ascii=False, indent=2))
            return 0 if ok else 1
    except JsonRpcError as exc:
        elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
        print(json.dumps({"ok": False, "elapsedMs": elapsed_ms, "error": str(exc), "rpcError": exc.error}, ensure_ascii=False, indent=2))
        return 1
    except Exception as exc:
        elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
        print(json.dumps({"ok": False, "elapsedMs": elapsed_ms, "error": str(exc)}, ensure_ascii=False, indent=2))
        return 1


def cmd_reassemble(_args: argparse.Namespace) -> int:
    t0 = time.perf_counter()
    try:
        with VmServiceClient(load_vm_uri()) as client:
            iso_id, _ = client.get_main_isolate_id()
            resp = client.request("ext.flutter.reassemble", {"isolateId": iso_id}, timeout=15.0)
            elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
            print(json.dumps({"ok": True, "elapsedMs": elapsed_ms, "response": resp}, ensure_ascii=False, indent=2))
            return 0
    except Exception as exc:
        elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
        print(json.dumps({"ok": False, "elapsedMs": elapsed_ms, "error": str(exc)}, ensure_ascii=False, indent=2))
        return 1


def cmd_tree(args: argparse.Namespace) -> int:
    try:
        with VmServiceClient(load_vm_uri()) as client:
            iso_id, _ = client.get_main_isolate_id()
            resp = client.request(
                "ext.flutter.inspector.getRootWidgetSummaryTree",
                {"isolateId": iso_id, "objectGroup": "ai-dev-harness"},
                timeout=15.0,
            )
            if args.raw or "result" not in resp:
                print(json.dumps(resp, ensure_ascii=False, indent=2))
                return 0

            def flatten(node: dict, depth: int = 0, out: list[str] | None = None) -> list[str]:
                if out is None:
                    out = []
                if depth > args.max_depth or len(out) >= args.max_nodes:
                    return out
                desc = node.get("description") or node.get("widgetRuntimeType") or "?"
                loc = node.get("creationLocation") or {}
                file_str = ""
                if isinstance(loc, dict) and loc.get("file"):
                    file_str = f"  ({pathlib.Path(loc['file']).name}:{loc.get('line', '?')})"
                out.append("  " * depth + f"- {desc}{file_str}")
                for child in node.get("children") or []:
                    if isinstance(child, dict):
                        flatten(child, depth + 1, out)
                return out

            lines = flatten(resp["result"].get("result", resp["result"]))
            print("\n".join(lines))
            return 0
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False, indent=2))
        return 1


def cmd_logs(args: argparse.Namespace) -> int:
    log_file = LOG_FILE if LOG_FILE.is_file() else ERR_LOG_FILE
    if not log_file.is_file():
        print(f"Log file not found: {LOG_FILE}", file=sys.stderr)
        return 1
    lines = log_file.read_text(encoding="utf-8", errors="replace").splitlines()
    if args.grep:
        needle = args.grep.lower()
        lines = [line for line in lines if needle in line.lower()]
    tail = lines[-args.lines :]
    print("\n".join(tail))
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="PiliNaVR headless Flutter VM Service controller")
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("status", help="Check active Dart VM Service session")
    sub.add_parser("reload", help="Hot reload Dart sources + reassemble Flutter UI")
    sub.add_parser("reassemble", help="Rebuild Flutter widget tree without reloading sources")

    p_tree = sub.add_parser("tree", help="Inspect Flutter root widget summary tree")
    p_tree.add_argument("--max-depth", type=int, default=6)
    p_tree.add_argument("--max-nodes", type=int, default=120)
    p_tree.add_argument("--raw", action="store_true")

    p_logs = sub.add_parser("logs", help="Tail .dev/flutter.log")
    p_logs.add_argument("--lines", type=int, default=80)
    p_logs.add_argument("--grep", type=str, default="")

    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    handlers = {
        "status": cmd_status,
        "reload": cmd_reload,
        "reassemble": cmd_reassemble,
        "tree": cmd_tree,
        "logs": cmd_logs,
    }
    return handlers[args.command](args)


if __name__ == "__main__":
    raise SystemExit(main())
