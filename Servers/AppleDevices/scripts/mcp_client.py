"""A tiny MCP stdio client for the end-to-end scripts."""
import json
import subprocess
import sys
import time


class Client:
    def __init__(self, argv, env=None):
        self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=sys.stderr,
                                     text=True, bufsize=1, env=env)
        self.next_id = 0
        self.failures = []
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "e2e", "version": "1"}})
        self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        self.proc.stdin.flush()

    def rpc(self, method, params=None):
        self.next_id += 1
        self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params or {}}) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        assert line, "server closed stdout"
        msg = json.loads(line)
        assert msg["id"] == self.next_id, msg
        return msg

    def call(self, name, /, **args):
        # Positional-only, so a tool argument may itself be called "name".
        t = time.time()
        r = self.rpc("tools/call", {"name": name, "arguments": args})
        if "error" in r:
            print(f"--> {name} {json.dumps(args)} RPC ERROR {r['error']}", flush=True)
            return {"isError": True, "content": []}, [json.dumps(r["error"])], []
        r = r["result"]
        texts = [c["text"] for c in r["content"] if c["type"] == "text"]
        images = [c for c in r["content"] if c["type"] == "image"]
        print(f"--> {name} {json.dumps(args)} ({time.time() - t:.1f}s) {'ERROR ' if r['isError'] else ''}"
              f"{' | '.join(texts)[:500]}{' [+image]' if images else ''}", flush=True)
        return r, texts, images

    def check(self, cond, what):
        print(("PASS " if cond else "FAIL ") + what, flush=True)
        if not cond:
            self.failures.append(what)

    def finish(self):
        self.proc.stdin.close()
        self.proc.wait(timeout=60)
        if self.failures:
            print("FAILED:", self.failures)
            sys.exit(1)
        print("all passed")
