#!/usr/bin/env python3
"""Desk model switcher: one OpenAI-compatible endpoint for every desk model.

opencode's `desk` provider points here (127.0.0.1:8080). A request names its model; when that model is not the one
serving, the switcher runs `llm <target>` (stop whatever runs, start the named model, wait for /health) and then
forwards the request. Picking a model in opencode's model list is therefore all it takes to switch. Stdlib only, like
the arbiter.

Safety, because a switch costs the running model its warm KV and, while it lasts, the GPU:
  - A switch is refused (HTTP 409, with the reason) while the serving desk model is answering a request, through this
    switcher or directly on its port: its log was written in the last BUSY_SECONDS.
  - One switch at a time; requests for the model being loaded wait for it.
  - The assistant's server (:8090) is stopped by a switch, as by `llm q4` typed by hand: the desk always wins.

Run by agent/systemd/llm-desk-switch.service (`make agent-setup`). Settings: DESK_SWITCH_PORT (8080), BUSY_SECONDS (20).
"""
from __future__ import annotations

import http.client
import json
import os
import pathlib
import re
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = pathlib.Path(__file__).resolve().parent
LLM = os.environ.get("DESK_SWITCH_LLM", str(HERE / "llm.sh"))
PORT = int(os.environ.get("DESK_SWITCH_PORT", "8080"))
BUSY_SECONDS = float(os.environ.get("BUSY_SECONDS", "20"))
SWITCH_TIMEOUT = float(os.environ.get("SWITCH_TIMEOUT", "600"))


@dataclass(frozen=True)
class DeskModel:
    id: str        # the --alias the run script serves it under; opencode's model id
    target: str    # the `llm` target that loads it
    port: int
    name: str


MODELS = {m.id: m for m in (
    DeskModel("qwen4-35b-a3b", "q4", 8083, "Qwen4-35B-A3B"),
    DeskModel("qwen3.8-27b", "38", 8082, "Qwen3.8-27B"),
    DeskModel("qwen3.6-35b-a3b", "code", 8081, "Qwen3.6-35B-A3B"),
)}

HOP_BY_HOP = {"connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade",
              "proxy-authorization", "proxy-authenticate", "host", "content-length"}


def llama_servers() -> list[tuple[int, str]]:
    """(pid, command line) of every llama-server, read from /proc: no request touches a live server."""
    out = []
    for p in pathlib.Path("/proc").iterdir():
        if not p.name.isdigit():
            continue
        try:
            if (p / "comm").read_text().strip() != "llama-server":
                continue
            out.append((int(p.name), (p / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace")))
        except OSError:
            continue
    return out


def serving(servers: list[tuple[int, str]]) -> tuple[DeskModel | None, int | None]:
    """The desk model whose server is running (loading or ready), and its pid."""
    for pid, cmd in servers:
        alias = re.search(r"--alias\s+(\S+)", cmd)
        port = re.search(r"--port\s+(\d+)", cmd)
        m = MODELS.get(alias.group(1)) if alias else None
        if m and port and int(port.group(1)) == m.port:
            return m, pid
    return None, None


def log_age(pid: int) -> float | None:
    """Seconds since the server last wrote its log (stderr), as desk-free.sh reads it."""
    try:
        return time.time() - os.stat(os.readlink(f"/proc/{pid}/fd/2")).st_mtime
    except OSError:
        return None


def healthy(port: int) -> bool:
    try:
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
        c.request("GET", "/health")
        ok = c.getresponse().status == 200
        c.close()
        return ok
    except OSError:
        return False


class Switcher:
    def __init__(self) -> None:
        self.lock = threading.Lock()      # one switch at a time
        self.state = threading.Lock()
        self.inflight: dict[int, int] = {}

    def busy_reason(self, current: DeskModel, pid: int) -> str | None:
        with self.state:
            n = self.inflight.get(current.port, 0)
        if n:
            return f"{current.name} is answering {n} request(s) through the switcher"
        age = log_age(pid)
        if age is not None and age < BUSY_SECONDS:
            return f"{current.name} is working (its log was written {age:.0f} s ago)"
        return None

    def ensure(self, want: DeskModel) -> str | None:
        """Make `want` the serving desk model. Returns an error message, or None when it is ready."""
        with self.lock:
            current, pid = serving(llama_servers())
            if current == want:
                for _ in range(int(SWITCH_TIMEOUT)):   # loading, perhaps started by hand
                    if healthy(want.port):
                        return None
                    if serving(llama_servers())[0] != want:
                        return f"{want.name} exited while loading; see ~/.local/share/llama-logs"
                    time.sleep(1)
                return f"{want.name} did not become ready in {SWITCH_TIMEOUT:.0f} s"
            if current is not None:
                reason = self.busy_reason(current, pid)
                if reason:
                    return f"not switching to {want.name}: {reason}. Try again when it is idle, or run `llm {want.target}`."
            log(f"switching: {current.name if current else 'nothing'} -> {want.name} (llm {want.target})")
            try:
                r = subprocess.run(["bash", LLM, want.target], capture_output=True, text=True, timeout=SWITCH_TIMEOUT,
                                   stdin=subprocess.DEVNULL)
            except subprocess.TimeoutExpired:
                return f"`llm {want.target}` did not finish in {SWITCH_TIMEOUT:.0f} s"
            if r.returncode != 0 or not healthy(want.port):
                tail = "\n".join((r.stdout + r.stderr).strip().splitlines()[-8:])
                log(f"switch failed: {tail}")
                return f"`llm {want.target}` failed: {tail}"
            log(f"ready: {want.name}")
            return None

    def enter(self, port: int) -> None:
        with self.state:
            self.inflight[port] = self.inflight.get(port, 0) + 1

    def leave(self, port: int) -> None:
        with self.state:
            self.inflight[port] -= 1


SWITCH = Switcher()


def log(msg: str) -> None:
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _json(self, code: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _error(self, code: int, msg: str) -> None:
        self._json(code, {"error": {"code": code, "message": msg, "type": "desk_switch_error"}})

    def do_GET(self):  # noqa: N802
        if self.path in ("/v1/models", "/models"):
            current, _ = serving(llama_servers())
            self._json(200, {"object": "list", "data": [
                {"id": m.id, "object": "model", "owned_by": "local", "name": m.name, "serving": m == current}
                for m in MODELS.values()]})
        elif self.path == "/health":
            self._json(200, {"status": "ok"})
        else:
            self._error(404, "not found")

    def do_POST(self):  # noqa: N802
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        try:
            model_id = json.loads(body or b"{}").get("model", "")
        except (ValueError, AttributeError):
            return self._error(400, "request body is not JSON")
        want = MODELS.get(model_id)
        if want is None:
            return self._error(404, f"unknown desk model '{model_id}'; known: {', '.join(MODELS)}")
        err = SWITCH.ensure(want)
        if err:
            return self._error(409 if err.startswith("not switching") else 503, err)
        self._forward(want.port, body)

    def _forward(self, port: int, body: bytes) -> None:
        SWITCH.enter(port)
        up = http.client.HTTPConnection("127.0.0.1", port, timeout=3600)
        try:
            headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP}
            headers["Content-Length"] = str(len(body))
            up.request("POST", self.path, body=body, headers=headers)
            resp = up.getresponse()
            self.send_response(resp.status)
            length = resp.getheader("Content-Length")
            for k, v in resp.getheaders():
                if k.lower() not in HOP_BY_HOP:
                    self.send_header(k, v)
            if length is not None:
                self.send_header("Content-Length", length)
                self.end_headers()
                self.wfile.write(resp.read())
                return
            # Streaming (SSE): pass each piece on as it arrives.
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            while chunk := resp.read1(65536):
                self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
        except (BrokenPipeError, ConnectionResetError):
            pass   # the client went away; closing upstream makes llama-server stop generating
        except OSError as e:
            try:
                self._error(502, f"model server on :{port}: {e}")
            except OSError:
                pass
        finally:
            up.close()
            SWITCH.leave(port)

    def log_message(self, *args):  # quiet: switches are logged instead
        pass


def main() -> None:
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    srv.daemon_threads = True
    log(f"desk-switch on 127.0.0.1:{PORT}; models: {', '.join(MODELS)}")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        sys.exit(0)


if __name__ == "__main__":
    main()
