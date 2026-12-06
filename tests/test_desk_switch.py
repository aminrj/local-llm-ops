"""Tests for scripts/desk-switch.py: python3 tests/test_desk_switch.py (or pytest).

No GPU, no llama-server: a fake upstream stands in for the model, and a stub replaces `llm`.
"""
import http.client
import importlib.util
import json
import os
import pathlib
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

spec = importlib.util.spec_from_file_location("desk_switch", pathlib.Path(__file__).resolve().parents[1] / "scripts/desk-switch.py")
ds = importlib.util.module_from_spec(spec)
sys.modules["desk_switch"] = ds
spec.loader.exec_module(ds)


class Upstream(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):  # noqa: N802
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for i in range(3):
                data = f"data: {i}\n\n".encode()
                self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
            self.wfile.write(b"0\r\n\r\n")
        else:
            data = json.dumps({"echo": body["model"]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    def log_message(self, *a):
        pass


def serve(handler):
    s = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s


UP = serve(Upstream)
UP_PORT = UP.server_address[1]
# Two fake models, both "on" the fake upstream's port.
A = ds.DeskModel("model-a", "a", UP_PORT, "Model A")
B = ds.DeskModel("model-b", "b", UP_PORT, "Model B")
ds.MODELS = {A.id: A, B.id: B}
ds.healthy = lambda port: True
STATE = {"serving": A, "log_age": 999.0}
ds.llama_servers = lambda: [(1, "x")]
ds.serving = lambda servers: (STATE["serving"], 1)
ds.log_age = lambda pid: STATE["log_age"]

CALLS = pathlib.Path(tempfile.mkdtemp()) / "calls"
STUB = CALLS.parent / "llm.sh"
STUB.write_text(f'echo "$1" >> {CALLS}\n')
ds.LLM = str(STUB)

SW = serve(ds.Handler)
SW_PORT = SW.server_address[1]


def post(body):
    c = http.client.HTTPConnection("127.0.0.1", SW_PORT, timeout=10)
    c.request("POST", "/v1/chat/completions", body=json.dumps(body), headers={"Content-Type": "application/json"})
    r = c.getresponse()
    return r.status, r.read()


def reset(serving=A, log_age=999.0):
    STATE.update(serving=serving, log_age=log_age)
    CALLS.unlink(missing_ok=True)
    ds.SWITCH = ds.Switcher()


def test_same_model_forwards_without_switching():
    reset()
    status, data = post({"model": "model-a"})
    assert status == 200 and json.loads(data) == {"echo": "model-a"}
    assert not CALLS.exists()


def test_stream_passes_through():
    reset()
    status, data = post({"model": "model-a", "stream": True})
    assert status == 200 and data == b"data: 0\n\ndata: 1\n\ndata: 2\n\n"


def test_other_model_switches_when_idle():
    reset()
    status, _ = post({"model": "model-b"})
    assert status == 200
    assert CALLS.read_text().split() == ["b"]


def test_refuses_switch_while_serving_model_is_busy():
    reset(log_age=3.0)
    status, data = post({"model": "model-b"})
    assert status == 409 and b"Model A is working" in data
    assert not CALLS.exists()


def test_refuses_switch_with_request_in_flight():
    reset()
    ds.SWITCH.enter(A.port)
    status, data = post({"model": "model-b"})
    assert status == 409 and b"through the switcher" in data
    assert not CALLS.exists()


def test_switches_from_nothing():
    reset(serving=None)
    status, _ = post({"model": "model-a"})
    assert status == 200 and CALLS.read_text().split() == ["a"]


def test_unknown_model():
    reset()
    status, data = post({"model": "gpt-9"})
    assert status == 404 and b"model-a" in data


def test_models_list():
    reset()
    c = http.client.HTTPConnection("127.0.0.1", SW_PORT, timeout=5)
    c.request("GET", "/v1/models")
    d = json.loads(c.getresponse().read())
    assert [(m["id"], m["serving"]) for m in d["data"]] == [("model-a", True), ("model-b", False)]


if __name__ == "__main__":
    fails = 0
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                print("ok  ", name)
            except AssertionError as e:
                fails += 1
                print("FAIL", name, e)
    sys.exit(1 if fails else 0)
