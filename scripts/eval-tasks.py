#!/usr/bin/env python3
"""Small, deterministic coding eval against one llama-server.

bench-ctx.py measures speed. This measures whether the answers are right and
what they cost in tokens and seconds, so two models can be compared on the
same tasks. Each task asks for one Python function; the reply's last
```python block is run against hidden asserts in a subprocess with a timeout.

  python3 scripts/eval-tasks.py --port 8084 --label qwen4
  python3 scripts/eval-tasks.py --port 8082 --label qwen38

Generated code is executed in a throwaway temp dir. Run it only against models
you are comfortable executing code from.
"""

import argparse
import ast
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import urllib.request

REPO = pathlib.Path(__file__).resolve().parent.parent

TASKS = [
    ("lru_cache",
     "Write a Python class `LRU` with `__init__(self, capacity)`, `get(self, k)` returning -1 when missing, and `put(self, k, v)`. Both operations must be O(1). Evict the least recently used key; `get` counts as a use.",
     """
c = LRU(2); c.put(1,1); c.put(2,2); assert c.get(1)==1; c.put(3,3)
assert c.get(2)==-1; c.put(4,4); assert c.get(1)==-1 and c.get(3)==3 and c.get(4)==4
c = LRU(1); c.put(1,1); c.put(1,5); assert c.get(1)==5
"""),
    ("interval_merge",
     "Write `merge(intervals)` taking a list of [start, end] lists and returning merged overlapping intervals sorted by start. Touching intervals ([1,2],[2,3]) must merge. The input must not be mutated.",
     """
a=[[8,10],[1,3],[2,6],[15,18]]; b=[list(x) for x in a]
assert merge(a)==[[1,6],[8,10],[15,18]]; assert a==b
assert merge([[1,2],[2,3]])==[[1,3]]; assert merge([])==[]; assert merge([[5,5]])==[[5,5]]
"""),
    ("tokenize_expr",
     "Write `evaluate(s)` that evaluates an arithmetic expression string with integers, + - * / (true division), unary minus, and parentheses, with usual precedence. Do not use eval/exec/ast. Raise ZeroDivisionError on division by zero.",
     """
assert evaluate("1+2*3")==7; assert evaluate("(1+2)*3")==9; assert evaluate("-(2+3)*2")==-10
assert evaluate("10/4")==2.5; assert evaluate(" 2 * (3 + 4) - 5 ")==9; assert evaluate("--3")==3
try: evaluate("1/0"); assert False
except ZeroDivisionError: pass
"""),
    ("topo_sort",
     "Write `toposort(graph)` where graph is a dict node->list of nodes it depends on (dependencies come first in the output). Return a list of all nodes (including ones only appearing as dependencies). Ties broken alphabetically (smallest ready node first). Raise ValueError if there is a cycle.",
     """
assert toposort({"a":["b","c"],"b":["c"],"c":[]})==["c","b","a"]
assert toposort({"x":[],"y":[]})==["x","y"]; assert toposort({"a":["z"]})==["z","a"]
try: toposort({"a":["b"],"b":["a"]}); assert False
except ValueError: pass
"""),
    ("wrap_text",
     "Write `wrap(text, width)` that greedily wraps text on spaces into lines of at most `width` characters, returning a list of lines. Collapse runs of whitespace. A word longer than width is split into chunks of `width`. Empty text gives [].",
     """
assert wrap("the quick brown fox", 10)==["the quick","brown fox"]
assert wrap("a  b   c", 3)==["a b","c"]; assert wrap("abcdefgh", 3)==["abc","def","gh"]; assert wrap("   ", 5)==[]
"""),
    ("bugfix_binary_search",
     "This function should return the index of the FIRST occurrence of target in sorted list a, or -1. It is buggy. Return the corrected `first_index(a, target)`.\n```python\ndef first_index(a, target):\n    lo, hi = 0, len(a)\n    while lo < hi:\n        mid = (lo + hi) // 2\n        if a[mid] <= target:\n            lo = mid + 1\n        else:\n            hi = mid\n    return lo if lo < len(a) and a[lo] == target else -1\n```",
     """
assert first_index([1,2,2,2,3],2)==1; assert first_index([1,2,3],4)==-1; assert first_index([],1)==-1
assert first_index([2,2,2],2)==0; assert first_index([1,3,5],3)==1; assert first_index([1,1,1,2],2)==3
"""),
    ("rate_limiter",
     "Write class `Limiter` with `__init__(self, max_calls, period, clock)` where `clock()` returns the current time in seconds, and `allow(self)` -> bool implementing a sliding-window limit: at most max_calls allowed in any window of `period` seconds (a call at time t counts against calls in (t-period, t]). Rejected calls must not count.",
     """
t=[0.0]; L=Limiter(2,10,lambda:t[0])
assert L.allow() and L.allow() and not L.allow()
t[0]=9.9; assert not L.allow(); t[0]=10.0; assert L.allow(); assert L.allow(); assert not L.allow()
t[0]=20.0; assert L.allow()
"""),
    ("csv_parse",
     "Write `parse_csv(s)` returning a list of rows (lists of strings) for RFC-4180 style CSV: comma separated, fields may be double-quoted and contain commas, newlines and doubled quotes (\"\" -> \"). Rows end with \\n or \\r\\n. A trailing newline does not create an empty row.",
     """
assert parse_csv('a,b\\n1,2\\n')==[['a','b'],['1','2']]
assert parse_csv('"x,y",z\\r\\n')==[['x,y','z']]
assert parse_csv('"a ""q"" b","l1\\nl2"')==[['a "q" b','l1\\nl2']]
assert parse_csv('a,,c')==[['a','','c']]; assert parse_csv('')==[]
"""),
]


def ask(port, prompt, max_tokens, timeout, extra):
    payload = {"messages": [{"role": "user", "content": prompt}],
               "max_tokens": max_tokens, "stream": False, **extra}
    req = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions",
                                 data=json.dumps(payload).encode(),
                                 headers={"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=timeout) as r:
        d = json.loads(r.read())
    return d, time.time() - t0


def extract(text):
    blocks = re.findall(r"```(?:python|py)?\n(.*?)```", text or "", re.S)
    # Prefer the last block that compiles and defines something; a trailing
    # usage snippet or test block is not the solution.
    for b in reversed(blocks):
        try:
            tree = ast.parse(b)
        except SyntaxError:
            continue
        if any(isinstance(n, (ast.FunctionDef, ast.ClassDef)) for n in tree.body):
            return b
    return blocks[-1] if blocks else ""


def run_tests(code, tests):
    with tempfile.TemporaryDirectory() as d:
        # Import the solution as a module so the model's own __main__ demo or
        # self-tests never run and cannot fail the check.
        (pathlib.Path(d) / "sol.py").write_text(code)
        p = pathlib.Path(d) / "t.py"
        p.write_text("import sys; sys.path.insert(0, " + repr(d) + ")\nfrom sol import *\n" + tests)
        try:
            r = subprocess.run([sys.executable, "-I", str(p)], cwd=d, capture_output=True,
                               text=True, timeout=10)
            return r.returncode == 0, r.stderr.strip().splitlines()[-1:] or []
        except subprocess.TimeoutExpired:
            return False, ["timeout"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--label", required=True)
    ap.add_argument("--max-tokens", type=int, default=24000)
    ap.add_argument("--repeats", type=int, default=2)
    ap.add_argument("--extra", default="{}", help="JSON merged into the request body")
    a = ap.parse_args()
    extra = json.loads(a.extra)
    rows = []
    for name, prompt, tests in TASKS:
        for rep in range(a.repeats):
            try:
                d, secs = ask(a.port, prompt + "\n\nReply with the complete code in one ```python block.",
                              a.max_tokens, 1800, extra)
            except Exception as e:  # noqa: BLE001
                rows.append({"task": name, "rep": rep, "ok": False, "err": str(e)})
                print(f"{name}#{rep}: ERROR {e}")
                continue
            msg = d["choices"][0]["message"]
            u = d.get("usage", {})
            ok, err = run_tests(extract(msg.get("content")), tests)
            rows.append({"task": name, "rep": rep, "ok": ok, "err": err,
                         "completion_tokens": u.get("completion_tokens"),
                         "seconds": round(secs, 1),
                         "finish": d["choices"][0].get("finish_reason"),
                         "reply": msg.get("content")})
            print(f"{name}#{rep}: {'PASS' if ok else 'FAIL'} tok={u.get('completion_tokens')} {secs:.0f}s {err if not ok else ''}")
    n = len(rows)
    passed = sum(r["ok"] for r in rows)
    toks = [r["completion_tokens"] for r in rows if r.get("completion_tokens")]
    secs = [r["seconds"] for r in rows if "seconds" in r]
    summary = {"label": a.label, "port": a.port, "passed": passed, "total": n,
               "mean_tokens": round(sum(toks) / max(len(toks), 1)),
               "mean_seconds": round(sum(secs) / max(len(secs), 1), 1), "rows": rows}
    out = REPO / "results" / f"eval-{a.label}-{time.strftime('%Y%m%d-%H%M%S')}.json"
    out.write_text(json.dumps(summary, indent=1))
    print(f"\n{a.label}: {passed}/{n} passed, mean {summary['mean_tokens']} tok, {summary['mean_seconds']}s -> {out}")


if __name__ == "__main__":
    main()
