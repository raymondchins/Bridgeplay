#!/usr/bin/env python3
"""Integration checks for the discord-presence helper daemon.

Usage: python3 dylib/tests/discordpresence.py <path-to-discord-presence>
The helper talks to a fake Discord IPC socket in a temp TMPDIR and a fake Windows bridge.
"""
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

HELPER: str = ""
fails = 0

def ok(name):
    print(f"  ok    {name}")

def bad(name, detail):
    global fails
    fails += 1
    print(f"  FAIL  {name}\n         {detail}")

def check(name, condition, detail=""):
    if condition:
        ok(name)
    else:
        bad(name, detail)

def frame(opcode, obj):
    payload = json.dumps(obj, separators=(",", ":")).encode()
    return struct.pack("<II", opcode, len(payload)) + payload

def read_exact(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            return None
        data += chunk
    return data

def read_frame(sock):
    header = read_exact(sock, 8)
    if not header:
        return None
    op, ln = struct.unpack("<II", header)
    payload = read_exact(sock, ln) if ln else b""
    if payload is None:
        return None
    try:
        return op, json.loads(payload.decode())
    except Exception:
        return op, payload

class FakeDiscord:
    """One fake Discord IPC socket (discord-ipc-<index>)."""
    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.conns = []
        self.next_id = 1
        if os.path.exists(path):
            os.unlink(path)
        self.srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.srv.bind(path)
        self.srv.listen(16)
        self.running = True
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while self.running:
            try:
                c, _ = self.srv.accept()
            except OSError:
                return
            rec = {"client_id": None, "activities": [], "closed": False, "sock": c}
            with self.lock:
                rec["id"] = self.next_id
                self.next_id += 1
                self.conns.append(rec)
            threading.Thread(target=self._serve, args=(rec,), daemon=True).start()

    def _serve(self, rec):
        c = rec["sock"]
        try:
            while True:
                fr = read_frame(c)
                if not fr:
                    break
                op, obj = fr
                if op == 0 and isinstance(obj, dict):
                    rec["client_id"] = obj.get("client_id")
                    ready = {"cmd": "DISPATCH", "evt": "READY",
                             "data": {"v": 1, "config": {}, "user": {"id": "1"}}}
                    c.sendall(frame(1, ready))
                elif op == 1 and isinstance(obj, dict) and obj.get("cmd") == "SET_ACTIVITY":
                    act = (obj.get("args") or {}).get("activity")
                    with self.lock:
                        rec["activities"].append(act)
                    if act is None:
                        c.sendall(frame(1, {"cmd": "SET_ACTIVITY", "data": None,
                                            "evt": None, "nonce": obj.get("nonce")}))
                    else:
                        data = dict(act)
                        data["name"] = "Fake Game"
                        c.sendall(frame(1, {"cmd": "SET_ACTIVITY", "data": data,
                                            "evt": None, "nonce": obj.get("nonce")}))
        except OSError:
            pass
        finally:
            with self.lock:
                rec["closed"] = True
            try:
                c.close()
            except OSError:
                pass

    def snapshot(self):
        with self.lock:
            return [(r["id"], r["client_id"], list(r["activities"]), r["closed"])
                    for r in self.conns]

    def close(self):
        self.running = False
        try:
            self.srv.close()
        except OSError:
            pass

def wait_for(predicate, timeout=5.0, interval=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        result = predicate()
        if result:
            return result
        time.sleep(interval)
    return None

def register(support, pid, appid, name):
    out = subprocess.run(
        [HELPER, "--support-dir", support, "register", "--pid", str(pid),
         "--appid", str(appid), "--name", name],
        capture_output=True, text=True, timeout=10)
    if out.returncode != 0:
        raise RuntimeError(f"register failed rc={out.returncode} stderr={out.stderr}")
    parts = out.stdout.strip().split()
    if len(parts) != 2 or len(parts[1]) != 32:
        raise RuntimeError(f"register printed unexpected output: {out.stdout!r}")
    return int(parts[0]), parts[1]

def unregister(support, pid):
    subprocess.run([HELPER, "--support-dir", support, "unregister", "--pid", str(pid)],
                   capture_output=True, timeout=5)

def main():
    global HELPER
    if len(sys.argv) < 2 or not os.path.exists(sys.argv[1]):
        print("==> discordpresencecheck: helper not built, skipped")
        return 0
    HELPER = os.path.abspath(sys.argv[1])
    root = tempfile.mkdtemp(prefix="dpc-", dir="/tmp")
    support = os.path.join(root, "support")
    tmp = os.path.join(root, "tmp")
    os.makedirs(support)
    os.makedirs(tmp)
    now = int(time.time())
    with open(os.path.join(support, "discord-games.json"), "w") as f:
        json.dump({"updated": now, "steam": {
            "1111": {"id": "900001", "name": "Game One"},
            "2222": {"id": "900002", "name": "Game Two"},
        }}, f)

    d0 = FakeDiscord(os.path.join(tmp, "discord-ipc-0"))
    d1 = FakeDiscord(os.path.join(tmp, "discord-ipc-1"))

    env = dict(os.environ)
    for key in ("XDG_RUNTIME_DIR", "TMP", "TEMP"):
        env.pop(key, None)
    env["TMPDIR"] = tmp
    # Never reach the live detectable list during the test.
    env["BRIDGEPLAY_DISCORD_GAMES_URL"] = "http://127.0.0.1:1/detectable"
    log_path = os.path.join(support, "discord-presence.log")
    daemon = subprocess.Popen([HELPER, "--support-dir", support, "--daemon"],
                              env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    sleepers = []
    try:
        # Wait for the daemon socket.
        sock_path = os.path.join(support, "discord-presence.sock")
        if not wait_for(lambda: os.path.exists(sock_path), 5):
            bad("daemon socket appears", f"missing {sock_path}")
            return 1

        # A second daemon exits and leaves the running one alone.
        second = subprocess.Popen([HELPER, "--support-dir", support, "--daemon"],
                                  env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            rc = second.wait(timeout=5)
            check("a second daemon exits", rc == 0, f"rc={rc}")
        except subprocess.TimeoutExpired:
            second.kill()
            bad("a second daemon exits", "still running after 5s")

        # Synthetic presence for a game without its own RPC.
        s1 = subprocess.Popen(["sleep", "60"])
        sleepers.append(s1)
        before_ms = int(time.time() * 1000)
        port, token = register(support, s1.pid, "1111", "Game One")
        after_ms = int(time.time() * 1000)
        check("register returns a relay port", 1024 < port < 65536, f"port={port}")
        rec = wait_for(lambda: next((r for r in d0.snapshot()
                                     if r[1] == "900001" and r[2]), None), 5)
        check("synthetic handshake uses the mapped Discord app id",
              rec is not None, f"discord-ipc-0 connections: {d0.snapshot()}")
        if rec:
            act = rec[2][0]
            start = (act or {}).get("timestamps", {}).get("start") if isinstance(act, dict) else None
            check("synthetic activity carries a millisecond start timestamp",
                  isinstance(start, int) and before_ms - 5000 <= start <= after_ms + 5000,
                  f"activity={act}, expected around {before_ms}-{after_ms}")

        # Relay: pipe index byte 0 -> discord-ipc-0.
        client = socket.create_connection(("127.0.0.1", port), timeout=3)
        client.sendall(token.encode() + b"\x00" + frame(0, {"v": 1, "client_id": "555"}))
        reply = read_frame(client)
        check("relay index 0 reaches discord-ipc-0",
              reply is not None and isinstance(reply[1], dict) and reply[1].get("evt") == "READY",
              f"reply={reply}")
        rec2 = wait_for(lambda: next((r for r in d0.snapshot()
                                      if r[1] == "555"), None), 3)
        check("relay connection appears on fake Discord", rec2 is not None,
              f"connections: {d0.snapshot()}")

        # A wrong token is rejected before reaching Discord.
        bad_client = socket.create_connection(("127.0.0.1", port), timeout=3)
        bad_client.settimeout(2)
        bad_client.sendall(b"0" * 32 + b"\x00" + frame(0, {"v": 1, "client_id": "777"}))
        try:
            bad_reply = read_frame(bad_client)
        except OSError:
            bad_reply = None
        bad_client.close()
        check("relay rejects a wrong token", bad_reply is None, f"reply={bad_reply}")
        time.sleep(0.2)
        check("a rejected relay client never reaches Discord",
              not any(r[1] == "777" for r in d0.snapshot()), f"connections: {d0.snapshot()}")

        # The game's own SET_ACTIVITY marks rpc-live and clears the synthetic activity.
        client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                 "args": {"pid": 1, "activity": {"details": "in a run"}},
                                 "nonce": "x"}))
        read_frame(client)
        cleared = wait_for(lambda: all(r[3] for r in d0.snapshot()
                                       if r[1] == "900001"), 5)
        check("synthetic connection clears when the game sets its own activity",
              cleared is not None, f"connections: {d0.snapshot()}")
        client.close()
        resumed = wait_for(lambda: next((r for r in d0.snapshot()
                                         if r[1] == "900001" and r[2] and not r[3]), None), 6)
        check("synthetic presence returns when the game's RPC disconnects",
              resumed is not None, f"connections: {d0.snapshot()}")

        # A second game becomes the fallback selection, and pipe index 1 maps to socket 1.
        s2 = subprocess.Popen(["sleep", "60"])
        sleepers.append(s2)
        port2, token2 = register(support, s2.pid, "2222", "Game Two")
        rec_b = wait_for(lambda: next((r for r in d0.snapshot()
                                       if r[1] == "900002" and r[2] and not r[3]), None), 5)
        check("later game takes the synthetic presence",
              rec_b is not None, f"connections: {d0.snapshot()}")
        client1 = socket.create_connection(("127.0.0.1", port2), timeout=3)
        client1.sendall(token2.encode() + b"\x01" + frame(0, {"v": 1, "client_id": "556"}))
        reply1 = read_frame(client1)
        check("relay index 1 reaches discord-ipc-1",
              reply1 is not None and isinstance(reply1[1], dict) and reply1[1].get("evt") == "READY",
              f"reply={reply1}, d1={d1.snapshot()}")
        check("relay index 1 connection appears on fake Discord 1",
              wait_for(lambda: next((r for r in d1.snapshot() if r[1] == "556"), None), 3) is not None,
              f"d1 connections: {d1.snapshot()}")
        client1.close()

        # Killing the newer game's run script PID falls back to the first game.
        s2.terminate()
        s2.wait(timeout=5)
        rec_a = wait_for(lambda: next((r for r in d0.snapshot()
                                       if r[1] == "900001" and r[2] and not r[3]), None), 6)
        check("pruning a dead game falls back to the older running game",
              rec_a is not None, f"connections: {d0.snapshot()}")

        # Unregister clears the synthetic presence because no game remains.
        s1.terminate()
        s1.wait(timeout=5)
        sleepers.remove(s1)
        cleared_all = wait_for(lambda: all(r[3] for r in d0.snapshot()
                                           if r[1] in ("900001", "900002")), 5)
        check("no running game clears the synthetic presence",
              cleared_all is not None, f"connections: {d0.snapshot()}")
        unregister(support, s2.pid)

        # Unregistering closes the relay listener, not just the connections.
        s3 = subprocess.Popen(["sleep", "60"])
        sleepers.append(s3)
        port3, _ = register(support, s3.pid, "1111", "Game One")
        probe = socket.create_connection(("127.0.0.1", port3), timeout=2)
        probe.close()
        unregister(support, s3.pid)
        def port_refused(port):
            try:
                c = socket.create_connection(("127.0.0.1", port), timeout=0.2)
                c.close()
                return False
            except OSError:
                return True
        check("unregister closes the relay listener",
              wait_for(lambda: port_refused(port3), 3) is not None,
              f"port {port3} still accepts")

        # A failed map fetch leaves the daemon up and the relay usable.
        map_root = tempfile.mkdtemp(prefix="dpc-map-", dir="/tmp")
        try:
            map_support = os.path.join(map_root, "support")
            map_tmp = os.path.join(map_root, "tmp")
            os.makedirs(map_support)
            os.makedirs(map_tmp)
            map_discord = FakeDiscord(os.path.join(map_tmp, "discord-ipc-0"))
            map_env = dict(env)
            map_env["TMPDIR"] = map_tmp
            map_daemon = subprocess.Popen([HELPER, "--support-dir", map_support, "--daemon"],
                                          env=map_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            map_sleeper = subprocess.Popen(["sleep", "60"])
            sleepers.append(map_sleeper)
            try:
                map_sock = os.path.join(map_support, "discord-presence.sock")
                if not wait_for(lambda: os.path.exists(map_sock), 5):
                    bad("map test daemon socket appears", f"missing {map_sock}")
                else:
                    map_port, _ = register(map_support, map_sleeper.pid, "1111", "Game One")
                    check("a failed map fetch still registers the game", 1024 < map_port < 65536,
                          f"port={map_port}")
                    map_log = os.path.join(map_support, "discord-presence.log")
                    failed = wait_for(lambda: os.path.exists(map_log)
                                      and "map refresh failed" in open(map_log).read(), 5)
                    check("a failed map fetch is logged", failed is not None,
                          f"log={open(map_log).read() if os.path.exists(map_log) else 'missing'}")
            finally:
                try:
                    map_daemon.terminate()
                    map_daemon.wait(timeout=3)
                except Exception:
                    map_daemon.kill()
                map_discord.close()
        finally:
            shutil.rmtree(map_root, ignore_errors=True)

        # Focus selection: bundle id and launcher bundle path forms, then a decoy path.
        def focus_pass(extra_args, expected, label):
            nonlocal daemon
            try:
                daemon.terminate()
                daemon.wait(timeout=3)
            except Exception:
                daemon.kill()
            wait_for(lambda: all(r[3] for r in d0.snapshot() if r[2]), 3)
            start_id = max([r[0] for r in d0.snapshot()] + [0]) + 1
            daemon = subprocess.Popen([HELPER, "--support-dir", support, "--daemon"] + extra_args,
                                      env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            for appid, name in [("1111", "Game One"), ("2222", "Game Two")]:
                p = subprocess.Popen(["sleep", "60"])
                sleepers.append(p)
                register(support, p.pid, appid, name)
                time.sleep(0.3)
            def active():
                return {r[1] for r in d0.snapshot()
                        if r[0] >= start_id and r[2] and not r[3] and r[1].startswith("9000")}
            wait_for(lambda: expected in active(), 5)
            time.sleep(0.4)
            got = active()
            check(label, got == {expected}, f"active={got}, want={expected}")

        focus_pass(["--frontmost-bundle-id", "com.notproton.launcher.1111"], "900001",
                   "focused game by bundle id beats a later registration")
        focus_pass(["--frontmost-bundle-path",
                    "/Users/x/Library/Application Support/bridgeplay/launchers/1111/Game One.app"],
                   "900001", "focused game by launcher bundle path beats a later registration")
        focus_pass(["--frontmost-bundle-path", "/tmp/launchers/hero/Game.app"], "900002",
                   "a non-numeric launcher path falls back to the later registration")
    finally:
        for proc in sleepers:
            try:
                proc.terminate()
                proc.wait(timeout=3)
            except Exception:
                pass
        try:
            daemon.terminate()
            daemon.wait(timeout=3)
        except Exception:
            daemon.kill()
        d0.close()
        d1.close()
        if fails:
            print("==> helper log:")
            try:
                print(open(log_path).read())
            except OSError:
                pass
        shutil.rmtree(root, ignore_errors=True)
    if fails:
        print(f"==> discordpresencecheck: {fails} failure(s)")
        return 1
    print("==> discordpresencecheck: helper daemon checks passed")
    return 0

if __name__ == "__main__":
    sys.exit(main())
