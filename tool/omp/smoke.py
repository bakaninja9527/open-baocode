"""Run the installed desktop bridge with an empty profile and a loopback-only model."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import queue
import shutil
import subprocess
import tempfile
import threading
import time

from runtime import AGENT, BUN, binaries, check, verify


def environment(home):
    whitelist = {"SYSTEMROOT", "WINDIR", "COMSPEC", "PATHEXT", "SYSTEMDRIVE",
                 "PROCESSOR_ARCHITECTURE", "PROGRAMFILES", "PROGRAMFILES(X86)"}
    env = {k: v for k, v in os.environ.items() if k.upper() in whitelist}
    search = str(home / "empty-path")
    if os.name == "nt":
        windows = Path(os.environ["SYSTEMROOT"])
        search = os.pathsep.join([str(windows / "System32"), str(windows)])
    for tool in ("omp", "bun", "node", "npm"):
        check(not shutil.which(tool, path=search), f"Non-empty test PATH contains {tool}")
    for name in ("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "XDG_CONFIG_HOME",
                 "XDG_DATA_HOME", "XDG_CACHE_HOME", "TEMP", "TMP", "TMPDIR"):
        env[name] = str(home)
    env.update(PATH=search, PI_CODING_AGENT_DIR=str(home / "agent"), PI_CONFIG_DIR=".probe",
               OMP_SKIP_VERSION_CHECK="1", DO_NOT_TRACK="1", BUN_CONFIG_NO_LOAD_ENV="1",
               BUN_INSTALL_CACHE_DIR=str(home / "empty-cache"), OMP_DAEMON_IDLE_GRACE_MS="350",
               OMP_DAEMON_DIR=str(home / "daemon"), NO_PROXY="127.0.0.1,localhost")
    return env


class Loopback(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        valid = (self.path == "/fixture/v1/chat" and
                 self.headers.get("authorization") == "Bearer fixture-main" and
                 self.headers.get("x-claude-code-request-class") == "main" and
                 payload.get("model") == "fixture-main" and
                 "clean-install-probe" in json.dumps(payload["messages"]))
        self.server.observed.append(valid)
        if not valid:
            self.send_error(400)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta, finish in [({"role": "assistant", "content": "desktop-reply-ok"}, None), ({}, "stop")]:
            item = {"id": "local-only", "object": "chat.completion.chunk", "created": 1,
                    "model": "fixture-main", "choices": [
                        {"index": 0, "delta": delta, "finish_reason": finish}]}
            self.wfile.write(b"data: " + json.dumps(item).encode() + b"\n\n")
        self.wfile.write(b"data: [DONE]\n\n")


def probe(bun, root, assets, home, server):
    (home / "agent").mkdir()
    (home / "project").mkdir()
    for module in (assets / "assets/omp").glob("*.mjs"):
        shutil.copyfile(module, home / module.name)
    env = environment(home)
    version = subprocess.check_output([bun, "--version"], env=env, cwd=home, timeout=15)
    check(version.decode().strip() == BUN, "Wrong private Bun version")
    roles = ("main", "task", "review")
    init = dict(type="open_bao_init", gate="desktop-probe", root=str(root / "node_modules" / AGENT),
                cwd=str(home / "project"), restricted=True, terminal=False, delegated=False, skills=[],
                url=f"http://127.0.0.1:{server.server_port}/fixture", grants=[
                    dict(role=r, id="fixture-" + r, token="fixture-" + r, window=100000,
                         api="openai-completions", deepSeek=False, preserveThinking=False)
                    for r in roles])
    proc = subprocess.Popen([bun, "--no-install", "--no-env-file", home / "bridge.mjs",
                             "--mode", "rpc", "--no-session"], cwd=home, env=env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def send(msg):
        proc.stdin.write(json.dumps(msg).encode() + b"\n")
        proc.stdin.flush()

    events = queue.Queue()

    def read_events():
        for line in proc.stdout:
            events.put(line)
        events.put(None)

    reader = threading.Thread(target=read_events, daemon=True)
    reader.start()
    try:
        send(init)
        deadline = time.monotonic() + 70
        ready = models = replied = False
        while True:
            line = events.get(timeout=max(.1, deadline - time.monotonic()))
            check(line, "OMP closed before completing the probe")
            obj = json.loads(line)
            kind = obj.get("type")
            if kind == "ready":
                ready = True
                send({"type": "get_available_models", "id": "roles"})
            if kind == "response" and obj.get("id") == "roles":
                allowed = {m["id"] for m in obj["data"]["models"]}
                check(allowed == {"fixture-" + r for r in roles}, "Incorrect role bindings")
                models = True
                send({"type": "prompt", "id": "turn", "message": "clean-install-probe"})
            if b"desktop-reply-ok" in line and kind in ("message_update", "message_end", "agent_end"):
                replied = True
            if kind == "session_settled":
                break
            check(obj.get("success") is not False, f"Failed RPC command {kind}")
        check(ready and models and replied and server.observed == [True],
              f"Unexpected SDK response ({ready}, {models}, {replied}, {server.observed})")
    finally:
        proc.stdin.close()
        try:
            proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise
        reader.join(timeout=2)
    check(proc.returncode == 0, "Bun did not shut down normally")
    # On Windows a private daemon may finish closing its files after the RPC stream.
    deadline = time.monotonic() + 10
    while (home / "daemon/daemon.sock").exists() and time.monotonic() < deadline:
        time.sleep(.1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target")
    parser.add_argument("resources", type=Path)
    parser.add_argument("assets", type=Path)
    args = parser.parse_args()
    root = args.resources.resolve() / "omp"
    verify(root, args.target)
    bun, _ = binaries(root, args.target)
    with ThreadingHTTPServer(("127.0.0.1", 0), Loopback) as server:
        server.observed = []
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory(prefix="ob-") as folder:
                probe(bun, root, args.assets.resolve(), Path(folder), server)
        finally:
            server.shutdown()
            thread.join(timeout=5)
    print(f"{args.target} installed bridge passed. Clean home, no external Bun, OMP, npm or Node. "
          "Three private roles, one loopback request, one completed response.")


if __name__ == "__main__":
    main()
