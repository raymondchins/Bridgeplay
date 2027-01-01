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
    def __init__(self, path, activity_mode="ok"):
        self.path = path
        self.activity_mode = activity_mode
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
            rec = {"client_id": None, "activities": [], "closed": False, "pongs": 0, "sock": c}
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
                elif op == 4:
                    with self.lock:
                        rec["pongs"] += 1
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
                        ack = {"cmd": "SET_ACTIVITY", "data": data,
                               "evt": None, "nonce": obj.get("nonce")}
                        if self.activity_mode == "error":
                            c.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                                "data": {"code": 4000, "message": "rejected"},
                                                "evt": "ERROR", "nonce": obj.get("nonce")}))
                        elif self.activity_mode == "silent":
                            pass
                        elif self.activity_mode == "decoy":
                            c.sendall(frame(1, {"cmd": "DISPATCH", "evt": "ERROR", "data": {},
                                                "nonce": "other"}))
                            c.sendall(frame(3, {}))
                        elif self.activity_mode == "ping":
                            threading.Thread(target=self._ping, args=(rec,), daemon=True).start()
                        else:
                            c.sendall(frame(1, ack))
        except OSError:
            pass
        finally:
            with self.lock:
                rec["closed"] = True
            try:
                c.close()
            except OSError:
                pass

    def _ping(self, rec):
        c = rec["sock"]
        while not rec["closed"]:
            try:
                c.sendall(frame(3, {}))
            except OSError:
                return
            time.sleep(0.2)

    def snapshot(self):
        with self.lock:
            return [(r["id"], r["client_id"], list(r["activities"]), r["closed"])
                    for r in self.conns]

    def pong_count(self):
        with self.lock:
            return sum(r["pongs"] for r in self.conns)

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

        # Synthetic activity acknowledgment: nonce matching, pings, rejection and timeout.
        for mode in ("decoy", "ping", "error", "silent"):
            case_root = tempfile.mkdtemp(prefix=f"dpc-{mode}-", dir="/tmp")
            case_daemon = None
            case_discord = None
            case_sleeper = None
            try:
                case_support = os.path.join(case_root, "support")
                case_tmp = os.path.join(case_root, "tmp")
                os.makedirs(case_support)
                os.makedirs(case_tmp)
                with open(os.path.join(case_support, "discord-games.json"), "w") as f:
                    json.dump({"updated": int(time.time()), "steam": {
                        "3333": {"id": "900003", "name": "Game Three"},
                    }}, f)
                fake = FakeDiscord(os.path.join(case_tmp, "discord-ipc-0"), mode)
                case_discord = fake
                case_env = dict(env)
                case_env["TMPDIR"] = case_tmp
                case_daemon = subprocess.Popen([HELPER, "--support-dir", case_support, "--daemon"],
                                               env=case_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                case_sleeper = subprocess.Popen(["sleep", "60"])
                sleepers.append(case_sleeper)
                case_sock = os.path.join(case_support, "discord-presence.sock")
                if not wait_for(lambda: os.path.exists(case_sock), 5):
                    bad(f"{mode} daemon socket appears", f"missing {case_sock}")
                else:
                    register(case_support, case_sleeper.pid, "3333", "Game Three")
                    case_log = os.path.join(case_support, "discord-presence.log")
                    def active_conns():
                        return [r for r in fake.snapshot()
                                if r[1] == "900003" and r[2]]
                    def closed_conns():
                        return [r for r in fake.snapshot()
                                if r[1] == "900003" and r[3]]
                    def log_text():
                        return open(case_log).read() if os.path.exists(case_log) else ""
                    if mode == "decoy":
                        closed = wait_for(lambda: closed_conns(), 5)
                        pong = wait_for(lambda: fake.pong_count() >= 1, 2)
                        failed = wait_for(lambda: "activity ack failed" in log_text(), 2)
                        check("non-matching frames and pings do not commit the activity",
                              closed is not None and pong is not None and failed is not None
                              and "synthetic presence game=" not in log_text(),
                              f"closed={closed is not None} pong={pong is not None} log={log_text()!r}")
                    elif mode == "ping":
                        closed = wait_for(lambda: closed_conns(), 5)
                        pongs = wait_for(lambda: fake.pong_count() >= 2, 2)
                        failed = wait_for(lambda: "activity ack failed" in log_text(), 2)
                        check("periodic pings cannot extend the activity deadline",
                              closed is not None and pongs is not None and failed is not None
                              and "synthetic presence game=" not in log_text(),
                              f"closed={closed is not None} pongs={fake.pong_count()} log={log_text()!r}")
                    elif mode == "error":
                        closed = wait_for(lambda: closed_conns(), 4)
                        rejected = wait_for(lambda: "activity rejected" in log_text(), 2)
                        retried = wait_for(lambda: len(active_conns()) >= 2, 7)
                        check("a rejected synthetic activity closes and retries",
                              closed is not None and rejected is not None and retried is not None,
                              f"closed={closed is not None} rejected={rejected is not None} conns={fake.snapshot()}")
                    else:
                        closed = wait_for(lambda: closed_conns(), 5)
                        failed = wait_for(lambda: "activity ack failed" in log_text(), 2)
                        check("a silent synthetic activity ack closes and retries",
                              closed is not None and failed is not None,
                              f"closed={closed is not None} conns={fake.snapshot()}")
            finally:
                if case_sleeper is not None:
                    try:
                        case_sleeper.terminate()
                        case_sleeper.wait(timeout=3)
                    except Exception:
                        pass
                if case_daemon is not None:
                    try:
                        case_daemon.terminate()
                        case_daemon.wait(timeout=3)
                    except Exception:
                        case_daemon.kill()
                if case_discord is not None:
                    case_discord.close()
                shutil.rmtree(case_root, ignore_errors=True)

        # Daemon request parsing: CRLF, EOF, oversized lines, and peer close.
        def request_with_peer(handler, args=None):
            peer_root = tempfile.mkdtemp(prefix="dpc-peer-", dir="/tmp")
            peer_support = os.path.join(peer_root, "support")
            os.makedirs(peer_support)
            peer_path = os.path.join(peer_support, "discord-presence.sock")
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(peer_path)
            srv.listen(1)
            def serve():
                try:
                    c, _ = srv.accept()
                    try:
                        handler(c)
                    finally:
                        c.close()
                except OSError:
                    pass
            threading.Thread(target=serve, daemon=True).start()
            started = time.monotonic()
            cmd = [HELPER, "--support-dir", peer_support] + (args or [
                "register", "--pid", "1", "--appid", "1111"])
            try:
                out = subprocess.run(cmd, capture_output=True, text=True, timeout=8)
                elapsed = time.monotonic() - started
            except subprocess.TimeoutExpired:
                out = None
                elapsed = time.monotonic() - started
            finally:
                srv.close()
                shutil.rmtree(peer_root, ignore_errors=True)
            return out, elapsed

        def read_line(c):
            data = b""
            while b"\n" not in data:
                chunk = c.recv(4096)
                if not chunk:
                    break
                data += chunk

        def crlf_peer(c):
            read_line(c)
            c.sendall(b'{"po\rrt":1234,"token":"0123456789abcdef0123456789abcdef"}\r\n')

        out, _ = request_with_peer(crlf_peer)
        check("CR bytes are stripped from a daemon reply",
              out is not None and out.returncode == 0
              and out.stdout.strip() == "1234 0123456789abcdef0123456789abcdef",
              f"out={out}")

        def eof_peer(c):
            read_line(c)
            c.sendall(b'{"port":1234,"token":"0123456789abcdef0123456789abcdef"}')

        out, _ = request_with_peer(eof_peer)
        check("a daemon EOF before the response line fails the request",
              out is not None and out.returncode != 0 and "failed or timed out" in out.stderr,
              f"out={out}")

        def huge_peer(c):
            read_line(c)
            c.sendall(b"x" * 70000)
            time.sleep(12)

        out, elapsed = request_with_peer(huge_peer)
        check("a daemon reply over the line limit fails quickly",
              out is not None and out.returncode != 0 and elapsed < 2,
              f"out={out} elapsed={elapsed:.1f}s")

        def closing_peer(c):
            pass

        out, _ = request_with_peer(closing_peer)
        check("a daemon that closes the connection fails the request",
              out is not None and out.returncode != 0 and "failed or timed out" in out.stderr,
              f"out={out}")

        def unreading_peer(c):
            time.sleep(12)

        out, elapsed = request_with_peer(
            unreading_peer,
            ["register", "--pid", "1", "--appid", "1111", "--name", "x" * 300000])
        check("a blocked daemon request write hits the deadline",
              out is not None and out.returncode != 0 and elapsed < 7
              and "failed or timed out" in out.stderr,
              f"out={out} elapsed={elapsed:.1f}s")

        # A daemon that accepts a request but never finishes its response cannot hang the CLI.
        stall_root = tempfile.mkdtemp(prefix="dpc-stall-", dir="/tmp")
        stall_srv = None
        try:
            stall_support = os.path.join(stall_root, "support")
            os.makedirs(stall_support)
            stall_path = os.path.join(stall_support, "discord-presence.sock")
            stall_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            stall_srv.bind(stall_path)
            stall_srv.listen(1)
            stop_trickle = threading.Event()
            def trickle():
                try:
                    c, _ = stall_srv.accept()
                    while not stop_trickle.is_set():
                        try:
                            c.sendall(b'{"port":0')
                        except OSError:
                            break
                        time.sleep(0.2)
                    c.close()
                except OSError:
                    pass
            threading.Thread(target=trickle, daemon=True).start()
            started = time.monotonic()
            try:
                out = subprocess.run(
                    [HELPER, "--support-dir", stall_support, "register", "--pid", "1", "--appid", "1111"],
                    capture_output=True, text=True, timeout=8)
                elapsed = time.monotonic() - started
                check("a stalled daemon request is bounded",
                      out.returncode != 0 and elapsed < 7,
                      f"rc={out.returncode} elapsed={elapsed:.1f}s stderr={out.stderr!r}")
            except subprocess.TimeoutExpired:
                bad("a stalled daemon request is bounded", "helper blocked longer than 8s")
            finally:
                stop_trickle.set()
        finally:
            if stall_srv is not None:
                stall_srv.close()
            shutil.rmtree(stall_root, ignore_errors=True)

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
