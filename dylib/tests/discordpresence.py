#!/usr/bin/env python3
"""Integration checks for the discord-presence helper daemon.

Usage: python3 dylib/tests/discordpresence.py <path-to-discord-presence>
The helper talks to a fake Discord IPC socket in a temp TMPDIR and a fake Windows bridge.
"""
import json
import os
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from typing import Optional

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
        self.reject_activities = False
        self.reject_clears = False
        self.drop_clears = False
        self.delay_clear_reply: Optional[float] = None
        self.clear_reply_gate: Optional[threading.Event] = None
        self.clear_reply_gate_nonce: Optional[str] = None
        self.clear_reply_gate_after: Optional[int] = None
        self.nonce_less_clear_count = 0
        self.delay_nonce_less_clear: Optional[float] = None
        self.lock = threading.Lock()
        self.conns = []
        self._clear_nonces = []
        self._delayed_clears = 0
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
                        nonce = obj.get("nonce")
                        gate = None
                        if nonce is None:
                            with self.lock:
                                self._clear_nonces.append(nonce)
                                self.nonce_less_clear_count += 1
                                count = self.nonce_less_clear_count
                            if self.clear_reply_gate is not None and (
                                    self.clear_reply_gate_after is None
                                    or count == self.clear_reply_gate_after):
                                gate = self.clear_reply_gate
                        else:
                            with self.lock:
                                self._clear_nonces.append(nonce)
                            if (self.clear_reply_gate is not None
                                    and nonce == self.clear_reply_gate_nonce):
                                gate = self.clear_reply_gate
                        if self.drop_clears:
                            pass
                        else:
                            if self.reject_clears:
                                data = {"code": 4000, "message": "rejected"}
                                evt = "ERROR"
                            else:
                                data = None
                                evt = None
                            reply = frame(1, {"cmd": "SET_ACTIVITY", "data": data,
                                              "evt": evt, "nonce": nonce})
                            delay = self.delay_clear_reply
                            if delay is None and nonce is None:
                                delay = self.delay_nonce_less_clear
                            def answer(_data=reply):
                                if gate is not None:
                                    gate.wait(timeout=5)
                                try:
                                    c.sendall(_data)
                                    with self.lock:
                                        self._delayed_clears += 1
                                except OSError:
                                    pass
                            if delay is not None:
                                delay_seconds = float(delay)
                                def send_late(_data=reply):
                                    time.sleep(delay_seconds)
                                    answer(_data)
                                threading.Thread(target=send_late, daemon=True).start()
                            elif gate is not None:
                                threading.Thread(target=answer, daemon=True).start()
                            else:
                                c.sendall(reply)
                    else:
                        data = dict(act)
                        data["name"] = "Fake Game"
                        ack = {"cmd": "SET_ACTIVITY", "data": data,
                               "evt": None, "nonce": obj.get("nonce")}
                        if self.activity_mode == "error" or self.reject_activities:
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

    def clear_nonces(self):
        with self.lock:
            return list(self._clear_nonces)

    def delayed_clear_count(self):
        with self.lock:
            return self._delayed_clears

    def close_client(self, client_id):
        with self.lock:
            targets = [r["sock"] for r in self.conns if r["client_id"] == client_id and not r["closed"]]
        for c in targets:
            try:
                c.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                c.close()
            except OSError:
                pass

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

def unregister(support, pid, env=None):
    return subprocess.run([HELPER, "--support-dir", support, "unregister", "--pid", str(pid)],
                          capture_output=True, timeout=10, env=env)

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
    env["BRIDGEPLAY_DISCORD_UPDATE_INTERVAL_MS"] = "0"
    env["BRIDGEPLAY_DISCORD_REPLY_TIMEOUT_MS"] = "700"
    env["BRIDGEPLAY_DISCORD_RETRY_MS"] = "400"
    env["BRIDGEPLAY_DISCORD_REQUEST_TIMEOUT_MS"] = "700"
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
        cleared = wait_for(lambda: all(r[2] and r[2][-1] is None for r in d0.snapshot()
                                       if r[1] == "900001"), 5)
        check("synthetic activity clears when the game sets its own activity",
              cleared is not None, f"connections: {d0.snapshot()}")
        client.close()
        resumed = wait_for(lambda: next((r for r in d0.snapshot()
                                         if r[1] == "900001" and r[2]
                                         and isinstance(r[2][-1], dict)), None), 6)
        check("synthetic presence returns when the game's RPC disconnects",
              resumed is not None, f"connections: {d0.snapshot()}")
        check("the synthetic connection is reused instead of reconnecting",
              len([r for r in d0.snapshot() if r[1] == "900001"]) == 1,
              f"connections: {d0.snapshot()}")

        # A second game becomes the fallback selection, and pipe index 1 maps to socket 1.
        s2 = subprocess.Popen(["sleep", "60"])
        sleepers.append(s2)
        port2, token2 = register(support, s2.pid, "2222", "Game Two")
        rec_b = wait_for(lambda: next((r for r in d0.snapshot()
                                       if r[1] == "900002" and r[2]
                                       and isinstance(r[2][-1], dict)), None), 5)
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
                                       if r[1] == "900001" and r[2]
                                       and isinstance(r[2][-1], dict)), None), 6)
        check("pruning a dead game falls back to the older running game",
              rec_a is not None, f"connections: {d0.snapshot()}")

        # Unregister clears the synthetic presence because no game remains.
        s1.terminate()
        s1.wait(timeout=5)
        sleepers.remove(s1)
        cleared_all = wait_for(lambda: all(r[2] and r[2][-1] is None for r in d0.snapshot()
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

        # Background RPC games lose their Discord activity while another game is selected.
        gate_root = tempfile.mkdtemp(prefix="dpc-gate-", dir="/tmp")
        gate_daemon = None
        gate_discord = None
        gate_sleepers = []
        gate_client = None
        try:
            gate_support = os.path.join(gate_root, "support")
            gate_tmp = os.path.join(gate_root, "tmp")
            os.makedirs(gate_support)
            os.makedirs(gate_tmp)
            with open(os.path.join(gate_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                    "2222": {"id": "900002", "name": "Game Two"},
                }}, f)
            gate_discord = FakeDiscord(os.path.join(gate_tmp, "discord-ipc-0"))
            gate_env = dict(env)
            gate_env["TMPDIR"] = gate_tmp
            gate_daemon = subprocess.Popen([HELPER, "--support-dir", gate_support, "--daemon"],
                                           env=gate_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            gate_sock = os.path.join(gate_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(gate_sock), 5):
                bad("gating daemon socket appears", f"missing {gate_sock}")
            else:
                g1 = subprocess.Popen(["sleep", "60"])
                gate_sleepers.append(g1)
                port1, token1 = register(gate_support, g1.pid, "1111", "Game One")
                wait_for(lambda: next((r for r in gate_discord.snapshot()
                                       if r[1] == "900001" and r[2] and not r[3]), None), 5)
                gate_client = socket.create_connection(("127.0.0.1", port1), timeout=3)
                gate_client.sendall(token1.encode() + b"\x00" + frame(0, {"v": 1, "client_id": "555"}))
                read_frame(gate_client)
                gate_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                              "args": {"pid": 1, "activity": {"details": "one"}},
                                              "nonce": "n1"}))
                read_frame(gate_client)
                selected = wait_for(lambda: next((r for r in gate_discord.snapshot()
                                                  if r[1] == "555" and any(a and a.get("details") == "one"
                                                                            for a in r[2] if isinstance(a, dict))), None), 5)
                check("the selected RPC game sends its activity", selected is not None,
                      f"conns={gate_discord.snapshot()}")
                g2 = subprocess.Popen(["sleep", "60"])
                gate_sleepers.append(g2)
                register(gate_support, g2.pid, "2222", "Game Two")
                cleared = wait_for(lambda: next((r for r in gate_discord.snapshot()
                                                 if r[1] == "555" and None in r[2]), None), 5)
                synthetic2 = wait_for(lambda: next((r for r in gate_discord.snapshot()
                                                    if r[1] == "900002" and r[2] and not r[3]), None), 5)
                check("a new selected game clears the background RPC activity",
                      cleared is not None and synthetic2 is not None,
                      f"conns={gate_discord.snapshot()}")
                quiet = not select.select([gate_client], [], [], 0.4)[0]
                check("the helper's clear reply does not reach the game", quiet,
                      "the relayed game received a frame")
                gate_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                              "args": {"pid": 1, "activity": {"details": "two"}},
                                              "nonce": "n2"}))
                time.sleep(0.4)
                hidden = not any(a and isinstance(a, dict) and a.get("details") == "two"
                                 for r in gate_discord.snapshot() if r[1] == "555" for a in r[2])
                check("background SET_ACTIVITY frames are withheld from Discord", hidden,
                      f"conns={gate_discord.snapshot()}")
                unregister(gate_support, g2.pid)
                g2.terminate()
                g2.wait(timeout=5)
                restored = wait_for(lambda: next((r for r in gate_discord.snapshot()
                                                  if r[1] == "555" and any(a and a.get("details") == "two"
                                                                            for a in r[2] if isinstance(a, dict))), None), 5)
                check("selecting the RPC game again restores its last activity", restored is not None,
                      f"conns={gate_discord.snapshot()}")
                gate_client.settimeout(2)
                reply = read_frame(gate_client)
                check("the restored activity reply reaches the game",
                      reply is not None and isinstance(reply[1], dict) and reply[1].get("nonce") == "n2",
                      f"reply={reply}")
                def read_gate_reply():
                    try:
                        return read_frame(gate_client)
                    except OSError:
                        return None
                gate_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                              "args": {"pid": 1, "activity": {"details": "literal"}},
                                              "nonce": "bridgeplay-clear-1"}))
                literal_reply = read_gate_reply()
                check("a game nonce matching the helper prefix reaches the game",
                      literal_reply is not None and isinstance(literal_reply[1], dict)
                      and literal_reply[1].get("nonce") == "bridgeplay-clear-1",
                      f"reply={literal_reply} conns={gate_discord.snapshot()}")
                gate_client.sendall(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": {"details": "three"}},
                              "nonce": "m1"})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": {"details": "four"}},
                                "nonce": "m2"}))
                batch_replies = [read_gate_reply(), read_gate_reply()]
                batch_nonces = [r[1].get("nonce") for r in batch_replies
                                if r and isinstance(r[1], dict)]
                check("every SET_ACTIVITY in one read gets a reply",
                      batch_nonces == ["m1", "m2"],
                      f"replies={batch_replies} conns={gate_discord.snapshot()}")
                g2b = subprocess.Popen(["sleep", "60"])
                gate_sleepers.append(g2b)
                register(gate_support, g2b.pid, "2222", "Game Two")
                wait_for(lambda: next((r for r in gate_discord.snapshot()
                                       if r[1] == "555" and r[2] and r[2][-1] is None), None), 5)
                gate_client.sendall(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": {"details": "five"}},
                              "nonce": "n3"})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": {"details": "six"}},
                                "nonce": "n4"}))
                time.sleep(0.4)
                hidden_batch = not any(a and isinstance(a, dict)
                                       and a.get("details") in ("five", "six")
                                       for r in gate_discord.snapshot()
                                       if r[1] == "555" for a in r[2])
                unregister(gate_support, g2b.pid)
                g2b.terminate()
                g2b.wait(timeout=5)
                arrived = wait_for(lambda: next((r for r in gate_discord.snapshot()
                                                 if r[1] == "555" and any(a and isinstance(a, dict)
                                                                        and a.get("details") == "six"
                                                                        for a in r[2])), None), 5)
                queued_replies = [read_gate_reply(), read_gate_reply()]
                queued_nonces = [r[1].get("nonce") for r in queued_replies
                                 if r and isinstance(r[1], dict)]
                check("background SET_ACTIVITY requests are queued and answered on restore",
                      hidden_batch and arrived is not None and queued_nonces == ["n3", "n4"],
                      f"replies={queued_replies} conns={gate_discord.snapshot()}")
                g2c = subprocess.Popen(["sleep", "60"])
                gate_sleepers.append(g2c)
                register(gate_support, g2c.pid, "2222", "Game Two")
                wait_for(lambda: next((r for r in gate_discord.snapshot()
                                       if r[1] == "555" and r[2] and r[2][-1] is None), None), 5)
                gate_client.sendall(b"".join(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": {"details": f"fresh{i}"}},
                              "nonce": f"f{i}"}) for i in range(8)))
                time.sleep(0.4)
                fresh_hidden = not any(a and isinstance(a, dict)
                                       and str(a.get("details", "")).startswith("fresh")
                                       for r in gate_discord.snapshot()
                                       if r[1] == "555" for a in r[2])
                unregister(gate_support, g2c.pid)
                g2c.terminate()
                g2c.wait(timeout=5)
                fresh_arrived = wait_for(lambda: next((r for r in gate_discord.snapshot()
                                                       if r[1] == "555" and any(a and isinstance(a, dict)
                                                                              and a.get("details") == "fresh7"
                                                                              for a in r[2])), None), 5)
                fresh_replies = [read_gate_reply() for _ in range(8)]
                fresh_nonces = [r[1].get("nonce") for r in fresh_replies
                                if r and isinstance(r[1], dict)]
                still_open = any(r[1] == "555" and not r[3]
                                 for r in gate_discord.snapshot())
                check("a drained queue accepts 8 fresh background requests",
                      fresh_hidden and fresh_arrived is not None and still_open
                      and fresh_nonces == [f"f{i}" for i in range(8)],
                      f"replies={fresh_replies} conns={gate_discord.snapshot()}")
                g2d = subprocess.Popen(["sleep", "60"])
                gate_sleepers.append(g2d)
                register(gate_support, g2d.pid, "2222", "Game Two")
                wait_for(lambda: next((r for r in gate_discord.snapshot()
                                       if r[1] == "555" and r[2] and r[2][-1] is None), None), 5)
                gate_client.sendall(b"".join(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": {"details": f"cap{i}"}},
                              "nonce": f"cap{i}"}) for i in range(9)))
                cap_closed = wait_for(lambda: next((r for r in gate_discord.snapshot()
                                                     if r[1] == "555" and r[3]), None), 5)
                cap_eof = read_gate_reply()
                check("an oversized background backlog closes the relay",
                      cap_closed is not None and cap_eof is None,
                      f"eof={cap_eof} conns={gate_discord.snapshot()}")
        finally:
            if gate_client is not None:
                gate_client.close()
            for proc in gate_sleepers:
                try:
                    proc.terminate()
                    proc.wait(timeout=3)
                except Exception:
                    pass
            if gate_daemon is not None:
                try:
                    gate_daemon.terminate()
                    gate_daemon.wait(timeout=3)
                except Exception:
                    gate_daemon.kill()
            if gate_discord is not None:
                gate_discord.close()
            shutil.rmtree(gate_root, ignore_errors=True)

        # Relay activity gating shares the update throttle and cancels a pending clear.
        relay_gate_root = tempfile.mkdtemp(prefix="dpc-relaygate-", dir="/tmp")
        relay_gate_daemon = None
        relay_gate_discord = None
        relay_gate_sleepers = []
        relay_gate_client = None
        try:
            rg_support = os.path.join(relay_gate_root, "support")
            rg_tmp = os.path.join(relay_gate_root, "tmp")
            os.makedirs(rg_support)
            os.makedirs(rg_tmp)
            with open(os.path.join(rg_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                    "2222": {"id": "900002", "name": "Game Two"},
                }}, f)
            relay_gate_discord = FakeDiscord(os.path.join(rg_tmp, "discord-ipc-0"))
            rg_env = dict(env)
            rg_env["TMPDIR"] = rg_tmp
            rg_env["BRIDGEPLAY_DISCORD_UPDATE_INTERVAL_MS"] = "1000"
            relay_gate_daemon = subprocess.Popen([HELPER, "--support-dir", rg_support, "--daemon"],
                                                 env=rg_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            rg_sock = os.path.join(rg_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(rg_sock), 5):
                bad("relay throttle daemon socket appears", f"missing {rg_sock}")
            else:
                rg1 = subprocess.Popen(["sleep", "60"])
                relay_gate_sleepers.append(rg1)
                rg_port, rg_token = register(rg_support, rg1.pid, "1111", "Game One")
                wait_for(lambda: next((r for r in relay_gate_discord.snapshot()
                                       if r[1] == "900001" and r[2]), None), 5)
                relay_gate_client = socket.create_connection(("127.0.0.1", rg_port), timeout=3)
                relay_gate_client.sendall(rg_token.encode() + b"\x00"
                                          + frame(0, {"v": 1, "client_id": "555"}))
                read_frame(relay_gate_client)
                relay_gate_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                                   "args": {"pid": 1, "activity": {"details": "one"}},
                                                   "nonce": "r1"}))
                read_frame(relay_gate_client)
                wait_for(lambda: next((r for r in relay_gate_discord.snapshot()
                                       if r[1] == "555" and r[2]
                                       and isinstance(r[2][-1], dict)), None), 5)
                rg2 = subprocess.Popen(["sleep", "60"])
                relay_gate_sleepers.append(rg2)
                register(rg_support, rg2.pid, "2222", "Game Two")
                time.sleep(0.2)
                held = next((r for r in relay_gate_discord.snapshot() if r[1] == "555"), None)
                check("a background RPC activity clears only after the interval",
                      held is not None and len(held[2]) == 1 and held[2][-1].get("details") == "one",
                      f"conns={relay_gate_discord.snapshot()}")
                unregister(rg_support, rg2.pid)
                rg2.terminate()
                rg2.wait(timeout=5)
                time.sleep(1.1)
                canceled = next((r for r in relay_gate_discord.snapshot() if r[1] == "555"), None)
                check("returning within the interval cancels the pending clear",
                      canceled is not None and len(canceled[2]) == 1
                      and canceled[2][-1].get("details") == "one",
                      f"conns={relay_gate_discord.snapshot()}")
                rg3 = subprocess.Popen(["sleep", "60"])
                relay_gate_sleepers.append(rg3)
                register(rg_support, rg3.pid, "2222", "Game Two")
                cleared = wait_for(lambda: next((r for r in relay_gate_discord.snapshot()
                                                 if r[1] == "555" and r[2]
                                                 and r[2][-1] is None), None), 5)
                check("a background RPC activity clear lands after the interval",
                      cleared is not None, f"conns={relay_gate_discord.snapshot()}")
                restore_started = time.monotonic()
                unregister(rg_support, rg3.pid)
                rg3.terminate()
                rg3.wait(timeout=5)
                restored = wait_for(lambda: next((r for r in relay_gate_discord.snapshot()
                                                  if r[1] == "555" and r[2]
                                                  and isinstance(r[2][-1], dict)), None), 5)
                restore_elapsed = time.monotonic() - restore_started
                check("re-enabling a cleared RPC activity waits for the interval",
                      restored is not None and restore_elapsed >= 0.75,
                      f"elapsed={restore_elapsed:.1f}s conns={relay_gate_discord.snapshot()}")
        finally:
            if relay_gate_client is not None:
                relay_gate_client.close()
            for proc in relay_gate_sleepers:
                try:
                    proc.terminate()
                    proc.wait(timeout=3)
                except Exception:
                    pass
            if relay_gate_daemon is not None:
                try:
                    relay_gate_daemon.terminate()
                    relay_gate_daemon.wait(timeout=3)
                except Exception:
                    relay_gate_daemon.kill()
            if relay_gate_discord is not None:
                relay_gate_discord.close()
            shutil.rmtree(relay_gate_root, ignore_errors=True)

        # Relay hides require a successful clear reply and retry after rejection or timeout.
        hide_root = tempfile.mkdtemp(prefix="dpc-hide-", dir="/tmp")
        hide_daemon = None
        hide_discord = None
        hide_sleepers = []
        hide_client = None
        try:
            hide_support = os.path.join(hide_root, "support")
            hide_tmp = os.path.join(hide_root, "tmp")
            os.makedirs(hide_support)
            os.makedirs(hide_tmp)
            with open(os.path.join(hide_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                    "2222": {"id": "900002", "name": "Game Two"},
                }}, f)
            hide_fake = FakeDiscord(os.path.join(hide_tmp, "discord-ipc-0"))
            hide_discord = hide_fake
            hide_env = dict(env)
            hide_env["TMPDIR"] = hide_tmp
            hide_env["BRIDGEPLAY_DISCORD_UPDATE_INTERVAL_MS"] = "300"
            hide_env["BRIDGEPLAY_DISCORD_REPLY_TIMEOUT_MS"] = "2000"
            hide_env["BRIDGEPLAY_DISCORD_REQUEST_TIMEOUT_MS"] = "4000"
            hide_daemon = subprocess.Popen([HELPER, "--support-dir", hide_support, "--daemon"],
                                           env=hide_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            hide_sock = os.path.join(hide_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(hide_sock), 5):
                bad("hide-clear daemon socket appears", f"missing {hide_sock}")
            else:
                h1 = subprocess.Popen(["sleep", "60"])
                hide_sleepers.append(h1)
                hide_port, hide_token = register(hide_support, h1.pid, "1111", "Game One")
                wait_for(lambda: next((r for r in hide_fake.snapshot()
                                       if r[1] == "900001" and r[2] and not r[3]), None), 5)
                hide_client = socket.create_connection(("127.0.0.1", hide_port), timeout=3)
                hide_client.sendall(hide_token.encode() + b"\x00"
                                    + frame(0, {"v": 1, "client_id": "555"}))
                read_frame(hide_client)
                hide_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                              "args": {"pid": 1, "activity": {"details": "bg"}},
                                              "nonce": "h1"}))
                read_frame(hide_client)
                def relay_record():
                    return next((r for r in hide_fake.snapshot() if r[1] == "555" and not r[3]), None)
                started_hidden = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                                    and isinstance(rec[2][-1], dict) else None)(relay_record()), 5)
                wait_for(lambda: next((r for r in hide_fake.snapshot()
                                       if r[1] == "900001" and not r[3] and r[2]
                                       and r[2][-1] is None), None), 5)
                hide_log = os.path.join(hide_support, "discord-presence.log")
                def hide_log_text():
                    return open(hide_log).read() if os.path.exists(hide_log) else ""
                h2 = subprocess.Popen(["sleep", "60"])
                hide_sleepers.append(h2)
                hide_fake.reject_clears = True
                register(hide_support, h2.pid, "2222", "Game Two")
                rejected_clear = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                                   and None in rec[2] else None)(relay_record()), 5)
                rejected_count = len(rejected_clear[2]) if rejected_clear else 0
                retried_reject = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                                   and len(rec[2]) >= rejected_count + 1
                                                   and rec[2][-1] is None else None)(relay_record()), 4)
                reject_nonces = [n for n in hide_fake.clear_nonces()
                                 if isinstance(n, str) and n.startswith("bridgeplay-clear-")]
                check("relay hide clear retries use distinct nonces",
                      len(reject_nonces) >= 2 and len(set(reject_nonces)) == len(reject_nonces),
                      f"nonces={reject_nonces}")
                check("a rejected relay clear is retried without hiding the activity",
                      started_hidden is not None and rejected_clear is not None
                      and retried_reject is not None
                      and "activity hidden" not in hide_log_text(),
                      f"conns={hide_fake.snapshot()} log={hide_log_text()}")
                previous_count = len(retried_reject[2]) if retried_reject else rejected_count
                hide_fake.reject_clears = False
                hide_fake.drop_clears = True
                dropped_clear = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                                  and len(rec[2]) >= previous_count + 1
                                                  and rec[2][-1] is None else None)(relay_record()), 4)
                drop_count = len(dropped_clear[2]) if dropped_clear else previous_count
                retried_drop = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                                 and len(rec[2]) >= drop_count + 1
                                                 and rec[2][-1] is None else None)(relay_record()), 6)
                check("a dropped relay clear reply is retried without hiding the activity",
                      dropped_clear is not None and retried_drop is not None
                      and "activity hidden" not in hide_log_text(),
                      f"conns={hide_fake.snapshot()} log={hide_log_text()}")
                hide_fake.drop_clears = False
                hidden = wait_for(lambda: "activity hidden" in hide_log_text(), 5)
                settled = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                            and rec[2][-1] is None else None)(relay_record()), 5)
                settled_count = len(settled[2]) if settled else 0
                time.sleep(0.8)
                after_idle = relay_record()
                check("a hidden background connection sends no repeated clear",
                      hidden is not None and after_idle is not None
                      and len(after_idle[2]) == settled_count,
                      f"hidden={hidden is not None} before={settled_count} after={len(after_idle[2]) if after_idle else None}")
                restore_before = hide_log_text().count("activity restored")
                unregister(hide_support, h2.pid, env=hide_env)
                h2.terminate()
                h2.wait(timeout=5)
                restored_bg = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                                and isinstance(rec[2][-1], dict)
                                                and rec[2][-1].get("details") == "bg" else None)(relay_record()), 5)
                first_restore = wait_for(lambda: hide_log_text().count("activity restored") > restore_before, 5)
                hide_client.settimeout(4)
                hide_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                              "args": {"pid": 1, "activity": {"details": "probe1"}},
                                              "nonce": "hp1"}))
                try:
                    hide_reply = read_frame(hide_client)
                except OSError:
                    hide_reply = None
                check("returning focus re-sends the same hidden activity",
                      restored_bg is not None and first_restore is not None
                      and hide_reply is not None and isinstance(hide_reply[1], dict)
                      and hide_reply[1].get("nonce") == "hp1",
                      f"reply={hide_reply} conns={hide_fake.snapshot()}")
                restore_count = hide_log_text().count("activity restored")
                relay_before = relay_record()
                count_before = len(relay_before[2]) if relay_before else 0
                hide_fake.drop_clears = True
                h3 = subprocess.Popen(["sleep", "60"])
                hide_sleepers.append(h3)
                register(hide_support, h3.pid, "2222", "Game Two")
                dropped_hide = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                                 and len(rec[2]) >= count_before + 1
                                                 and rec[2][-1] is None else None)(relay_record()), 5)
                unregister(hide_support, h3.pid, env=hide_env)
                h3.terminate()
                h3.wait(timeout=5)
                resent = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                           and len(rec[2]) >= count_before + 2
                                           and isinstance(rec[2][-1], dict)
                                           and rec[2][-1].get("details") == "probe1" else None)(relay_record()), 5)
                restored_log = wait_for(lambda: hide_log_text().count("activity restored") > restore_count, 5)
                hide_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                              "args": {"pid": 1, "activity": {"details": "probe2"}},
                                              "nonce": "hp2"}))
                try:
                    resend_reply = read_frame(hide_client)
                except OSError:
                    resend_reply = None
                check("returning focus after a dropped hide reply re-sends the activity",
                      dropped_hide is not None and resent is not None
                      and restored_log is not None
                      and resend_reply is not None and isinstance(resend_reply[1], dict)
                      and resend_reply[1].get("nonce") == "hp2",
                      f"reply={resend_reply} conns={hide_fake.snapshot()} log={hide_log_text()}")
                hide_fake.drop_clears = False
                hide_fake.delay_clear_reply = 2.5
                h4 = subprocess.Popen(["sleep", "60"])
                hide_sleepers.append(h4)
                late_before = relay_record()
                late_count = len(late_before[2]) if late_before else 0
                timeout_before = hide_log_text().count("activity clear timeout")
                delayed_before = hide_fake.delayed_clear_count()
                register(hide_support, h4.pid, "2222", "Game Two")
                delayed_clear = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                                  and len(rec[2]) >= late_count + 1
                                                  and rec[2][-1] is None else None)(relay_record()), 5)
                timed_out = wait_for(lambda: hide_log_text().count("activity clear timeout") > timeout_before, 4)
                late_sent = wait_for(lambda: hide_fake.delayed_clear_count() > delayed_before, 3)
                hide_fake.delay_clear_reply = None
                unregister(hide_support, h4.pid, env=hide_env)
                h4.terminate()
                h4.wait(timeout=5)
                hide_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                              "args": {"pid": 1, "activity": {"details": "probe"}},
                                              "nonce": "probe"}))
                hide_client.settimeout(6)
                try:
                    probe_reply = read_frame(hide_client)
                except OSError:
                    probe_reply = None
                check("a late hide reply is consumed instead of reaching the game",
                      delayed_clear is not None and timed_out is not None
                      and late_sent is not None
                      and probe_reply is not None and isinstance(probe_reply[1], dict)
                      and probe_reply[1].get("nonce") == "probe",
                      f"clear={delayed_clear is not None} timeout={timed_out is not None} "
                      f"sent={late_sent is not None} probe={probe_reply}")
        finally:
            if hide_client is not None:
                hide_client.close()
            for proc in hide_sleepers:
                try:
                    proc.terminate()
                    proc.wait(timeout=3)
                except Exception:
                    pass
            if hide_daemon is not None:
                try:
                    hide_daemon.terminate()
                    hide_daemon.wait(timeout=3)
                except Exception:
                    hide_daemon.kill()
            if hide_discord is not None:
                hide_discord.close()
            shutil.rmtree(hide_root, ignore_errors=True)

        # A hide timeout while background clears sentFrame for a later focus return.
        hto_root = tempfile.mkdtemp(prefix="dpc-hidetimeout-", dir="/tmp")
        hto_daemon = None
        hto_discord = None
        hto_sleepers = []
        hto_client = None
        try:
            hto_support = os.path.join(hto_root, "support")
            hto_tmp = os.path.join(hto_root, "tmp")
            os.makedirs(hto_support)
            os.makedirs(hto_tmp)
            with open(os.path.join(hto_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                    "2222": {"id": "900002", "name": "Game Two"},
                }}, f)
            hto_fake = FakeDiscord(os.path.join(hto_tmp, "discord-ipc-0"))
            hto_discord = hto_fake
            hto_env = dict(env)
            hto_env["TMPDIR"] = hto_tmp
            hto_env["BRIDGEPLAY_DISCORD_UPDATE_INTERVAL_MS"] = "2000"
            hto_env["BRIDGEPLAY_DISCORD_REPLY_TIMEOUT_MS"] = "500"
            hto_daemon = subprocess.Popen([HELPER, "--support-dir", hto_support, "--daemon"],
                                          env=hto_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            hto_sock = os.path.join(hto_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(hto_sock), 5):
                bad("hide-timeout daemon socket appears", f"missing {hto_sock}")
            else:
                ht1 = subprocess.Popen(["sleep", "60"])
                hto_sleepers.append(ht1)
                hto_port, hto_token = register(hto_support, ht1.pid, "1111", "Game One")
                hto_client = socket.create_connection(("127.0.0.1", hto_port), timeout=3)
                hto_client.sendall(hto_token.encode() + b"\x00"
                                   + frame(0, {"v": 1, "client_id": "555"}))
                read_frame(hto_client)
                hto_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                             "args": {"pid": 1, "activity": {"details": "bg"}},
                                             "nonce": "t1"}))
                read_frame(hto_client)
                def hto_relay():
                    return next((r for r in hto_fake.snapshot() if r[1] == "555" and not r[3]), None)
                wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                  and rec[2][-1] == {"details": "bg"} else None)(hto_relay()), 5)
                hto_fake.drop_clears = True
                ht2 = subprocess.Popen(["sleep", "60"])
                hto_sleepers.append(ht2)
                register(hto_support, ht2.pid, "2222", "Game Two")
                cleared_attempt = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                                   and rec[2][-1] is None else None)(hto_relay()), 5)
                hto_log = os.path.join(hto_support, "discord-presence.log")
                hto_timeout = wait_for(
                    lambda: "activity clear timeout" in (open(hto_log).read()
                                                        if os.path.exists(hto_log) else ""), 3)
                hto_fake.drop_clears = False
                unregister(hto_support, ht2.pid)
                ht2.terminate()
                ht2.wait(timeout=5)
                hto_restored = wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                                 and isinstance(rec[2][-1], dict)
                                                 and rec[2][-1].get("details") == "bg" else None)(hto_relay()), 5)
                hto_client.settimeout(6)
                hto_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                             "args": {"pid": 1, "activity": {"details": "fresh"}},
                                             "nonce": "t2"}))
                try:
                    hto_reply = read_frame(hto_client)
                except OSError:
                    hto_reply = None
                check("a hide timeout while hidden clears sent frame for focus return",
                      cleared_attempt is not None and hto_timeout is not None
                      and hto_restored is not None
                      and hto_reply is not None and isinstance(hto_reply[1], dict)
                      and hto_reply[1].get("nonce") == "t2",
                      f"reply={hto_reply} conns={hto_fake.snapshot()}")
        finally:
            if hto_client is not None:
                hto_client.close()
            for proc in hto_sleepers:
                try:
                    proc.terminate()
                    proc.wait(timeout=3)
                except Exception:
                    pass
            if hto_daemon is not None:
                try:
                    hto_daemon.terminate()
                    hto_daemon.wait(timeout=3)
                except Exception:
                    hto_daemon.kill()
            if hto_discord is not None:
                hto_discord.close()
            shutil.rmtree(hto_root, ignore_errors=True)

        # Selected game activity requests are paced by the interval and all get replies.
        pace_root = tempfile.mkdtemp(prefix="dpc-pace-", dir="/tmp")
        pace_daemon = None
        pace_discord = None
        pace_sleeper = None
        pace_client = None
        try:
            pace_support = os.path.join(pace_root, "support")
            pace_tmp = os.path.join(pace_root, "tmp")
            os.makedirs(pace_support)
            os.makedirs(pace_tmp)
            with open(os.path.join(pace_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                }}, f)
            pace_fake = FakeDiscord(os.path.join(pace_tmp, "discord-ipc-0"))
            pace_discord = pace_fake
            pace_env = dict(env)
            pace_env["TMPDIR"] = pace_tmp
            pace_env["BRIDGEPLAY_DISCORD_UPDATE_INTERVAL_MS"] = "600"
            pace_daemon = subprocess.Popen([HELPER, "--support-dir", pace_support, "--daemon"],
                                           env=pace_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            pace_sock = os.path.join(pace_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(pace_sock), 5):
                bad("pacing daemon socket appears", f"missing {pace_sock}")
            else:
                pace_sleeper = subprocess.Popen(["sleep", "60"])
                pace_port, pace_token = register(pace_support, pace_sleeper.pid, "1111", "Game One")
                wait_for(lambda: next((r for r in pace_fake.snapshot()
                                       if r[1] == "900001" and r[2]), None), 5)
                pace_client = socket.create_connection(("127.0.0.1", pace_port), timeout=3)
                pace_client.sendall(pace_token.encode() + b"\x00"
                                    + frame(0, {"v": 1, "client_id": "555"}))
                read_frame(pace_client)
                pace_client.sendall(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": {"details": "p1"}},
                              "nonce": "p1"})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": {"details": "p2"}},
                                "nonce": "p2"}))
                first_seen = wait_for(lambda: next((r for r in pace_fake.snapshot()
                                                    if r[1] == "555" and len(r[2]) >= 1), None), 4)
                first_time = time.monotonic()
                second_seen = wait_for(lambda: next((r for r in pace_fake.snapshot()
                                                     if r[1] == "555" and len(r[2]) >= 2), None), 4)
                second_time = time.monotonic()
                pace_client.settimeout(3)
                try:
                    pace_replies = [read_frame(pace_client), read_frame(pace_client)]
                except OSError:
                    pace_replies = [None, None]
                pace_nonces = [r[1].get("nonce") for r in pace_replies
                               if r and isinstance(r[1], dict)]
                check("selected game requests are paced by the interval and answered",
                      first_seen is not None and second_seen is not None
                      and second_time - first_time >= 0.45
                      and pace_nonces == ["p1", "p2"],
                      f"spacing={second_time - first_time:.2f}s replies={pace_replies} "
                      f"conns={pace_fake.snapshot()}")
        finally:
            if pace_client is not None:
                pace_client.close()
            if pace_sleeper is not None:
                try:
                    pace_sleeper.terminate()
                    pace_sleeper.wait(timeout=3)
                except Exception:
                    pass
            if pace_daemon is not None:
                try:
                    pace_daemon.terminate()
                    pace_daemon.wait(timeout=3)
                except Exception:
                    pace_daemon.kill()
            if pace_discord is not None:
                pace_discord.close()
            shutil.rmtree(pace_root, ignore_errors=True)

        # Clear then active queued across an interval keeps the relay open.
        cpipe_root = tempfile.mkdtemp(prefix="dpc-clearpace-", dir="/tmp")
        cpipe_daemon = None
        cpipe_discord = None
        cpipe_sleeper = None
        cpipe_client = None
        cpipe_gate = None
        try:
            cpipe_support = os.path.join(cpipe_root, "support")
            cpipe_tmp = os.path.join(cpipe_root, "tmp")
            os.makedirs(cpipe_support)
            os.makedirs(cpipe_tmp)
            with open(os.path.join(cpipe_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                }}, f)
            cpipe_fake = FakeDiscord(os.path.join(cpipe_tmp, "discord-ipc-0"))
            cpipe_discord = cpipe_fake
            cpipe_env = dict(env)
            cpipe_env["TMPDIR"] = cpipe_tmp
            cpipe_env["BRIDGEPLAY_DISCORD_UPDATE_INTERVAL_MS"] = "600"
            cpipe_env["BRIDGEPLAY_DISCORD_REPLY_TIMEOUT_MS"] = "350"
            cpipe_daemon = subprocess.Popen([HELPER, "--support-dir", cpipe_support, "--daemon"],
                                            env=cpipe_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            cpipe_sock = os.path.join(cpipe_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(cpipe_sock), 5):
                bad("clear-pace daemon socket appears", f"missing {cpipe_sock}")
            else:
                cpipe_sleeper = subprocess.Popen(["sleep", "60"])
                cpipe_port, cpipe_token = register(cpipe_support, cpipe_sleeper.pid, "1111", "Game One")
                wait_for(lambda: next((r for r in cpipe_fake.snapshot()
                                       if r[1] == "900001" and r[2]), None), 5)
                cpipe_client = socket.create_connection(("127.0.0.1", cpipe_port), timeout=3)
                cpipe_client.sendall(cpipe_token.encode() + b"\x00"
                                     + frame(0, {"v": 1, "client_id": "555"}))
                read_frame(cpipe_client)
                cpipe_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": {"details": "start"}},
                                               "nonce": "s1"}))
                read_frame(cpipe_client)
                def cpipe_relay():
                    return next((r for r in cpipe_fake.snapshot() if r[1] == "555" and not r[3]), None)
                wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                  and rec[2][-1] == {"details": "start"} else None)(cpipe_relay()), 5)
                cpipe_log = os.path.join(cpipe_support, "discord-presence.log")
                def cpipe_log_text():
                    return open(cpipe_log).read() if os.path.exists(cpipe_log) else ""
                def cpipe_synth_live():
                    return any(r[1] == "900001" and not r[3] and r[2]
                               and isinstance(r[2][-1], dict)
                               and "timestamps" in r[2][-1]
                               for r in cpipe_fake.snapshot())
                def cpipe_read_two():
                    out = []
                    for _ in range(2):
                        try:
                            out.append(read_frame(cpipe_client))
                        except OSError:
                            out.append(None)
                    return out
                cpipe_client.settimeout(4)
                off_before_nc = cpipe_log_text().count("activity=off")
                cpipe_client.sendall(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": None},
                              "nonce": "clearpace"})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": {"details": "next"}},
                                "nonce": "n1"}))
                nc_replies = cpipe_read_two()
                unregister(cpipe_support, 999999, env=cpipe_env)
                nc_relay = cpipe_relay()
                nc_tail = nc_relay[2] if nc_relay else []
                off_after_nc = cpipe_log_text().count("activity=off")
                check("nonced clear then active across the interval keeps the relay open",
                      len(nc_replies) == 2
                      and nc_replies[0] and isinstance(nc_replies[0][1], dict)
                      and nc_replies[0][1].get("evt") is None
                      and nc_replies[0][1].get("nonce") == "clearpace"
                      and nc_replies[1] and isinstance(nc_replies[1][1], dict)
                      and nc_replies[1][1].get("evt") is None
                      and nc_replies[1][1].get("nonce") == "n1"
                      and nc_relay is not None and not nc_relay[3]
                      and any(a and isinstance(a, dict) and a.get("details") == "next"
                              for a in nc_tail)
                      and off_after_nc == off_before_nc
                      and not cpipe_synth_live(),
                      f"replies={nc_replies} relay={nc_relay} off={off_after_nc}/{off_before_nc} "
                      f"synth={cpipe_synth_live()}")
                cpipe_client.sendall(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": None}})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": {"details": "last"}},
                                "nonce": "n2"}))
                cpipe_replies = cpipe_read_two()
                unregister(cpipe_support, 999999, env=cpipe_env)
                cpipe_relay_rec = cpipe_relay()
                cpipe_tail = cpipe_relay_rec[2] if cpipe_relay_rec else []
                check("nonce-less clear then active across the interval keeps the relay open",
                      len(cpipe_replies) == 2
                      and cpipe_replies[0] and isinstance(cpipe_replies[0][1], dict)
                      and cpipe_replies[0][1].get("evt") is None
                      and cpipe_replies[0][1].get("nonce") is None
                      and cpipe_replies[1] and isinstance(cpipe_replies[1][1], dict)
                      and cpipe_replies[1][1].get("evt") is None
                      and cpipe_replies[1][1].get("nonce") == "n2"
                      and cpipe_relay_rec is not None and not cpipe_relay_rec[3]
                      and any(a and isinstance(a, dict) and a.get("details") == "last"
                              for a in cpipe_tail)
                      and not cpipe_synth_live(),
                      f"replies={cpipe_replies} relay={cpipe_relay_rec} "
                      f"synth={cpipe_synth_live()}")
                cpipe_fake.nonce_less_clear_count = 0
                cpipe_gate = threading.Event()
                cpipe_fake.clear_reply_gate = cpipe_gate
                cpipe_fake.clear_reply_gate_nonce = None
                cpipe_fake.clear_reply_gate_after = None
                cpipe_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": None}}))
                clear_seen = wait_for(lambda: cpipe_fake.nonce_less_clear_count == 1, 4)
                cpipe_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": {"details": "lateA"}},
                                               "nonce": "n3"}))
                cpipe_client.settimeout(4)
                try:
                    active_reply = read_frame(cpipe_client)
                except OSError:
                    active_reply = None
                cpipe_gate.set()
                cpipe_gate = None
                cpipe_fake.clear_reply_gate = None
                try:
                    clear_reply = read_frame(cpipe_client)
                except OSError:
                    clear_reply = None
                unregister(cpipe_support, 999999, env=cpipe_env)
                cpipe_relay3 = cpipe_relay()
                check("an active request arriving during a pending clear keeps the relay open",
                      clear_seen is not None
                      and active_reply is not None and isinstance(active_reply[1], dict)
                      and active_reply[1].get("evt") is None
                      and active_reply[1].get("nonce") == "n3"
                      and clear_reply is not None and isinstance(clear_reply[1], dict)
                      and clear_reply[1].get("evt") is None
                      and clear_reply[1].get("nonce") is None
                      and cpipe_relay3 is not None and not cpipe_relay3[3],
                      f"active={active_reply} clear={clear_reply} relay={cpipe_relay3}")
        finally:
            if cpipe_gate is not None:
                cpipe_gate.set()
            if cpipe_client is not None:
                cpipe_client.close()
            if cpipe_sleeper is not None:
                try:
                    cpipe_sleeper.terminate()
                    cpipe_sleeper.wait(timeout=3)
                except Exception:
                    pass
            if cpipe_daemon is not None:
                try:
                    cpipe_daemon.terminate()
                    cpipe_daemon.wait(timeout=3)
                except Exception:
                    cpipe_daemon.kill()
            if cpipe_discord is not None:
                cpipe_discord.close()
            shutil.rmtree(cpipe_root, ignore_errors=True)

        # Clear -> active -> clear bursts complete only on the trailing clear.
        burst_root = tempfile.mkdtemp(prefix="dpc-burst-", dir="/tmp")
        burst_daemon = None
        burst_discord = None
        burst_sleeper = None
        burst_client = None
        burst_gate = None
        try:
            burst_support = os.path.join(burst_root, "support")
            burst_tmp = os.path.join(burst_root, "tmp")
            os.makedirs(burst_support)
            os.makedirs(burst_tmp)
            with open(os.path.join(burst_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                }}, f)
            burst_fake = FakeDiscord(os.path.join(burst_tmp, "discord-ipc-0"))
            burst_discord = burst_fake
            burst_env = dict(env)
            burst_env["TMPDIR"] = burst_tmp
            burst_env["BRIDGEPLAY_DISCORD_UPDATE_INTERVAL_MS"] = "300"
            burst_env["BRIDGEPLAY_DISCORD_REPLY_TIMEOUT_MS"] = "1000"
            burst_daemon = subprocess.Popen([HELPER, "--support-dir", burst_support, "--daemon"],
                                            env=burst_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            burst_sock = os.path.join(burst_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(burst_sock), 5):
                bad("burst daemon socket appears", f"missing {burst_sock}")
            else:
                burst_sleeper = subprocess.Popen(["sleep", "60"])
                burst_port, burst_token = register(burst_support, burst_sleeper.pid, "1111", "Game One")
                wait_for(lambda: next((r for r in burst_fake.snapshot()
                                       if r[1] == "900001" and r[2]), None), 5)
                burst_client = socket.create_connection(("127.0.0.1", burst_port), timeout=3)
                burst_client.sendall(burst_token.encode() + b"\x00"
                                     + frame(0, {"v": 1, "client_id": "555"}))
                read_frame(burst_client)
                burst_log = os.path.join(burst_support, "discord-presence.log")
                def burst_log_text():
                    return open(burst_log).read() if os.path.exists(burst_log) else ""
                def burst_synth_live():
                    return any(r[1] == "900001" and not r[3] and r[2]
                               and isinstance(r[2][-1], dict)
                               and "timestamps" in r[2][-1]
                               for r in burst_fake.snapshot())
                def burst_relay():
                    return next((r for r in burst_fake.snapshot() if r[1] == "555" and not r[3]), None)
                def burst_read_reply():
                    try:
                        return read_frame(burst_client)
                    except OSError:
                        return None
                burst_client.settimeout(4)
                burst_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": {"details": "start"}},
                                               "nonce": "s1"}))
                burst_read_reply()
                wait_for(lambda: (lambda rec: rec if rec and rec[2]
                                  and rec[2][-1] == {"details": "start"} else None)(burst_relay()), 5)
                burst_gate = threading.Event()
                burst_fake.clear_reply_gate = burst_gate
                burst_fake.clear_reply_gate_nonce = "bc2"
                off_before = burst_log_text().count("activity=off")
                burst_client.sendall(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": None},
                              "nonce": "bc1"})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": {"details": "midA"}},
                                "nonce": "ba1"})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": None},
                                "nonce": "bc2"}))
                nonced_trailing_sent = wait_for(lambda: "bc2" in burst_fake.clear_nonces(), 4)
                nonced_first = [burst_read_reply(), burst_read_reply()]
                unregister(burst_support, 999999, env=burst_env)
                nonced_nonces = [r[1].get("nonce") for r in nonced_first
                                 if r and isinstance(r[1], dict)]
                check("a nonced clear burst waits for the trailing clear",
                      nonced_trailing_sent is not None
                      and nonced_nonces == ["bc1", "ba1"]
                      and burst_log_text().count("activity=off") == off_before
                      and not burst_synth_live(),
                      f"replies={nonced_first} off={burst_log_text().count('activity=off')}/{off_before} "
                      f"synth={burst_synth_live()}")
                burst_gate.set()
                burst_gate = None
                burst_fake.clear_reply_gate = None
                nonced_last = burst_read_reply()
                unregister(burst_support, 999999, env=burst_env)
                resumed = wait_for(lambda: burst_synth_live(), 3)
                check("the trailing nonced clear resumes synthetic presence",
                      nonced_last is not None and isinstance(nonced_last[1], dict)
                      and nonced_last[1].get("nonce") == "bc2"
                      and resumed is not None,
                      f"last={nonced_last} synth={resumed}")
                burst_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": {"details": "prep"}},
                                               "nonce": "prep"}))
                burst_read_reply()
                unregister(burst_support, 999999, env=burst_env)
                burst_fake.nonce_less_clear_count = 0
                burst_gate = threading.Event()
                burst_fake.clear_reply_gate = burst_gate
                burst_fake.clear_reply_gate_nonce = None
                burst_fake.clear_reply_gate_after = 2
                off_before2 = burst_log_text().count("activity=off")
                burst_client.sendall(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": None}})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": {"details": "midB"}},
                                "nonce": "na1"})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": None}}))
                nonceless_trailing_sent = wait_for(
                    lambda: burst_fake.nonce_less_clear_count == 2, 4)
                nonceless_first = [burst_read_reply(), burst_read_reply()]
                unregister(burst_support, 999999, env=burst_env)
                check("a nonce-less clear burst waits for the trailing clear",
                      nonceless_trailing_sent is not None
                      and nonceless_first[0] and isinstance(nonceless_first[0][1], dict)
                      and nonceless_first[0][1].get("nonce") is None
                      and nonceless_first[1] and isinstance(nonceless_first[1][1], dict)
                      and nonceless_first[1][1].get("nonce") == "na1"
                      and burst_log_text().count("activity=off") == off_before2
                      and not burst_synth_live(),
                      f"replies={nonceless_first} off={burst_log_text().count('activity=off')}/{off_before2} "
                      f"synth={burst_synth_live()}")
                burst_gate.set()
                burst_gate = None
                burst_fake.clear_reply_gate = None
                burst_fake.clear_reply_gate_after = None
                nonceless_last = burst_read_reply()
                unregister(burst_support, 999999, env=burst_env)
                resumed2 = wait_for(lambda: burst_synth_live(), 3)
                check("the trailing nonce-less clear resumes synthetic presence",
                      nonceless_last is not None and isinstance(nonceless_last[1], dict)
                      and nonceless_last[1].get("nonce") is None
                      and resumed2 is not None,
                      f"last={nonceless_last} synth={resumed2}")
        finally:
            if burst_gate is not None:
                burst_gate.set()
            if burst_client is not None:
                burst_client.close()
            if burst_sleeper is not None:
                try:
                    burst_sleeper.terminate()
                    burst_sleeper.wait(timeout=3)
                except Exception:
                    pass
            if burst_daemon is not None:
                try:
                    burst_daemon.terminate()
                    burst_daemon.wait(timeout=3)
                except Exception:
                    burst_daemon.kill()
            if burst_discord is not None:
                burst_discord.close()
            shutil.rmtree(burst_root, ignore_errors=True)

        # Focus leaving for a non-game app keeps the last focused Bridgeplay game.
        keep_root = tempfile.mkdtemp(prefix="dpc-keep-", dir="/tmp")
        keep_daemon = None
        keep_discord = None
        keep_sleepers = []
        try:
            keep_support = os.path.join(keep_root, "support")
            keep_tmp = os.path.join(keep_root, "tmp")
            os.makedirs(keep_support)
            os.makedirs(keep_tmp)
            with open(os.path.join(keep_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                    "2222": {"id": "900002", "name": "Game Two"},
                }}, f)
            focus_file = os.path.join(keep_root, "frontmost")
            one = "/tmp/launchers/1111/Game One.app"
            two = "/tmp/launchers/2222/Game Two.app"
            with open(focus_file, "w") as f:
                f.write(one + "\n")
            keep_fake = FakeDiscord(os.path.join(keep_tmp, "discord-ipc-0"))
            keep_discord = keep_fake
            keep_env = dict(env)
            keep_env["TMPDIR"] = keep_tmp
            keep_env["BRIDGEPLAY_DISCORD_FRONTMOST_FILE"] = focus_file
            keep_daemon = subprocess.Popen([HELPER, "--support-dir", keep_support, "--daemon"],
                                           env=keep_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            keep_sock = os.path.join(keep_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(keep_sock), 5):
                bad("keep-focus daemon socket appears", f"missing {keep_sock}")
            else:
                k1 = subprocess.Popen(["sleep", "60"])
                keep_sleepers.append(k1)
                register(keep_support, k1.pid, "1111", "Game One")
                k2 = subprocess.Popen(["sleep", "60"])
                keep_sleepers.append(k2)
                register(keep_support, k2.pid, "2222", "Game Two")
                def active_synths():
                    return {r[1] for r in keep_fake.snapshot()
                            if not r[3] and r[2] and isinstance(r[2][-1], dict)
                            and r[1].startswith("9000")}
                wait_for(lambda: active_synths() == {"900001"}, 5)
                check("the focused game is selected while another launches",
                      active_synths() == {"900001"}, f"active={active_synths()}")
                with open(focus_file, "w") as f:
                    f.write("/Applications/Steam.app\n")
                time.sleep(0.7)
                check("focus leaving for another app keeps the last game",
                      active_synths() == {"900001"}, f"active={active_synths()}")
                with open(focus_file, "w") as f:
                    f.write(two + "\n")
                wait_for(lambda: active_synths() == {"900002"}, 5)
                check("focusing another Bridgeplay game switches presence",
                      active_synths() == {"900002"}, f"active={active_synths()}")
                with open(focus_file, "w") as f:
                    f.write("/Applications/Steam.app\n")
                time.sleep(0.7)
                check("the newly focused game stays selected after focus leaves",
                      active_synths() == {"900002"}, f"active={active_synths()}")
                with open(focus_file, "w") as f:
                    f.write("\n")
                time.sleep(0.7)
                check("an empty focus file keeps the last focused game",
                      active_synths() == {"900002"}, f"active={active_synths()}")
                os.unlink(focus_file)
                time.sleep(0.7)
                check("a missing focus file keeps the last focused game",
                      active_synths() == {"900002"}, f"active={active_synths()}")
                keep_discord.close_client("900001")
                wait_for(lambda: all(r[3] for r in keep_fake.snapshot() if r[1] == "900001"), 5)
                time.sleep(0.2)
                keep_log = os.path.join(keep_support, "discord-presence.log")
                def keep_log_text():
                    return open(keep_log).read() if os.path.exists(keep_log) else ""
                check("closing an inactive synthetic connection does not schedule a retry",
                      active_synths() == {"900002"}
                      and "connection closed" not in keep_log_text(),
                      f"active={active_synths()} log={keep_log_text()}")
                keep_discord.close_client("900002")
                wait_for(lambda: all(r[3] for r in keep_fake.snapshot() if r[1] == "900002"), 5)
                close_started = time.monotonic()
                retried = wait_for(lambda: "connection closed" in keep_log_text(), 3)
                check("closing an active synthetic connection schedules a retry",
                      retried is not None and active_synths() == set(),
                      f"active={active_synths()} log={keep_log_text()}")
                reopened = wait_for(lambda: active_synths() == {"900002"}, 8)
                reopen_elapsed = time.monotonic() - close_started
                check("an active synthetic connection reopens after the retry delay",
                      reopened is not None and reopen_elapsed >= 0.2,
                      f"elapsed={reopen_elapsed:.1f}s active={active_synths()}")
                k2.terminate()
                k2.wait(timeout=5)
                wait_for(lambda: active_synths() == {"900001"}, 5)
                check("a dead last-focused game falls back to the remaining game",
                      active_synths() == {"900001"}, f"active={active_synths()}")
        finally:
            for proc in keep_sleepers:
                try:
                    proc.terminate()
                    proc.wait(timeout=3)
                except Exception:
                    pass
            if keep_daemon is not None:
                try:
                    keep_daemon.terminate()
                    keep_daemon.wait(timeout=3)
                except Exception:
                    keep_daemon.kill()
            if keep_discord is not None:
                keep_discord.close()
            shutil.rmtree(keep_root, ignore_errors=True)

        # SET_ACTIVITY updates are throttled and coalesced to the latest desired state.
        slow_root = tempfile.mkdtemp(prefix="dpc-slow-", dir="/tmp")
        slow_daemon = None
        slow_discord = None
        slow_sleepers = []
        try:
            slow_support = os.path.join(slow_root, "support")
            slow_tmp = os.path.join(slow_root, "tmp")
            os.makedirs(slow_support)
            os.makedirs(slow_tmp)
            with open(os.path.join(slow_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                    "2222": {"id": "900002", "name": "Game Two"},
                }}, f)
            slow_focus = os.path.join(slow_root, "frontmost")
            one = "/tmp/launchers/1111/Game One.app"
            two = "/tmp/launchers/2222/Game Two.app"
            with open(slow_focus, "w") as f:
                f.write(one + "\n")
            slow_fake = FakeDiscord(os.path.join(slow_tmp, "discord-ipc-0"))
            slow_discord = slow_fake
            slow_env = dict(env)
            slow_env["TMPDIR"] = slow_tmp
            slow_env["BRIDGEPLAY_DISCORD_FRONTMOST_FILE"] = slow_focus
            slow_env["BRIDGEPLAY_DISCORD_UPDATE_INTERVAL_MS"] = "1000"
            slow_daemon = subprocess.Popen([HELPER, "--support-dir", slow_support, "--daemon"],
                                           env=slow_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            slow_sock = os.path.join(slow_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(slow_sock), 5):
                bad("throttle daemon socket appears", f"missing {slow_sock}")
            else:
                t1 = subprocess.Popen(["sleep", "60"])
                slow_sleepers.append(t1)
                register(slow_support, t1.pid, "1111", "Game One")
                wait_for(lambda: next((r for r in slow_fake.snapshot()
                                       if r[1] == "900001" and r[2]
                                       and isinstance(r[2][-1], dict)), None), 5)
                t2 = subprocess.Popen(["sleep", "60"])
                slow_sleepers.append(t2)
                register(slow_support, t2.pid, "2222", "Game Two")
                with open(slow_focus, "w") as f:
                    f.write(two + "\n")
                wait_for(lambda: next((r for r in slow_fake.snapshot()
                                       if r[1] == "900002" and r[2]
                                       and isinstance(r[2][-1], dict)), None), 5)
                wait_for(lambda: next((r for r in slow_fake.snapshot()
                                       if r[1] == "900001" and r[2] and r[2][-1] is None), None), 5)
                time.sleep(1.2)
                def activity_counts():
                    return {r[1]: len(r[2]) for r in slow_fake.snapshot()
                            if r[1] in ("900001", "900002")}
                before = activity_counts()
                with open(slow_focus, "w") as f:
                    f.write(one + "\n")
                sent_switch = wait_for(lambda: (lambda now: now if now.get("900001", 0) > before.get("900001", 0)
                                                and now.get("900002", 0) > before.get("900002", 0) else None)(activity_counts()), 5)
                after_switch = activity_counts()
                check("a settled activity switch is sent promptly", sent_switch is not None,
                      f"before={before} after={after_switch}")
                with open(slow_focus, "w") as f:
                    f.write(two + "\n")
                time.sleep(0.5)
                check("an activity update inside the interval waits",
                      activity_counts() == after_switch,
                      f"counts={activity_counts()} after={after_switch}")
                with open(slow_focus, "w") as f:
                    f.write(one + "\n")
                time.sleep(1.2)
                check("rapid changes back to the sent state send nothing",
                      activity_counts() == after_switch,
                      f"counts={activity_counts()} after={after_switch}")
                with open(slow_focus, "w") as f:
                    f.write(two + "\n")
                final = wait_for(lambda: (lambda now: now if now.get("900001", 0) > after_switch.get("900001", 0)
                                          and now.get("900002", 0) > after_switch.get("900002", 0) else None)(activity_counts()), 5)
                active2 = any(r[1] == "900002" and r[2] and isinstance(r[2][-1], dict)
                              for r in slow_fake.snapshot())
                check("a pending update lands once the interval passes",
                      final is not None and active2,
                      f"final={activity_counts()} after={after_switch} conns={slow_fake.snapshot()}")
        finally:
            for proc in slow_sleepers:
                try:
                    proc.terminate()
                    proc.wait(timeout=3)
                except Exception:
                    pass
            if slow_daemon is not None:
                try:
                    slow_daemon.terminate()
                    slow_daemon.wait(timeout=3)
                except Exception:
                    slow_daemon.kill()
            if slow_discord is not None:
                slow_discord.close()
            shutil.rmtree(slow_root, ignore_errors=True)

        # A game's own clear is forwarded with its nonce, then synthetic presence resumes.
        clear_root = tempfile.mkdtemp(prefix="dpc-clear-", dir="/tmp")
        clear_daemon = None
        clear_fake: Optional[FakeDiscord] = None
        clear_sleeper = None
        clear_client = None
        clear_gate = None
        try:
            clear_support = os.path.join(clear_root, "support")
            clear_tmp = os.path.join(clear_root, "tmp")
            os.makedirs(clear_support)
            os.makedirs(clear_tmp)
            with open(os.path.join(clear_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                }}, f)
            clear_fake = FakeDiscord(os.path.join(clear_tmp, "discord-ipc-0"))
            assert clear_fake is not None
            def clear_conns():
                if clear_fake is None:
                    return []
                cf = clear_fake
                return cf.snapshot()
            clear_env = dict(env)
            clear_env["TMPDIR"] = clear_tmp
            clear_daemon = subprocess.Popen([HELPER, "--support-dir", clear_support, "--daemon"],
                                            env=clear_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            clear_sock = os.path.join(clear_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(clear_sock), 5):
                bad("clear test daemon socket appears", f"missing {clear_sock}")
            else:
                clear_sleeper = subprocess.Popen(["sleep", "60"])
                clear_port, clear_token = register(clear_support, clear_sleeper.pid, "1111", "Game One")
                synth = wait_for(lambda: next((r for r in clear_conns()
                                               if r[1] == "900001" and r[2]), None), 5)
                synth_id = synth[0] if synth else None
                clear_client = socket.create_connection(("127.0.0.1", clear_port), timeout=3)
                clear_client.sendall(clear_token.encode() + b"\x00"
                                     + frame(0, {"v": 1, "client_id": "900001"}))
                read_frame(clear_client)
                clear_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": {"details": "one"}},
                                               "nonce": "a1"}))
                read_frame(clear_client)
                wait_for(lambda: next((r for r in clear_conns()
                                       if r[0] == synth_id and r[2] and r[2][-1] is None), None), 5)
                clear_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": None},
                                               "nonce": "clear1"}))
                clear_reply = read_frame(clear_client)
                check("a game's own activity clear is answered",
                      clear_reply is not None and isinstance(clear_reply[1], dict)
                      and clear_reply[1].get("nonce") == "clear1",
                      f"reply={clear_reply}")
                resumed = wait_for(lambda: next((r for r in clear_conns()
                                                if r[0] == synth_id and r[2]
                                                and isinstance(r[2][-1], dict)), None), 5)
                time.sleep(0.2)
                still_active = next((r for r in clear_conns() if r[0] == synth_id), None)
                check("synthetic presence starts after the game's clear reply",
                      resumed is not None and still_active is not None
                      and isinstance(still_active[2][-1], dict),
                      f"conns={clear_conns()}")
                clear_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": {"details": "two"}},
                                               "nonce": "a2"}))
                read_frame(clear_client)
                wait_for(lambda: next((r for r in clear_conns()
                                       if r[0] == synth_id and r[2] and r[2][-1] is None), None), 5)
                clear_fake.reject_clears = True
                clear_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": None},
                                               "nonce": "clear2"}))
                error_reply = read_frame(clear_client)
                error_closed = wait_for(lambda: next((r for r in clear_conns()
                                                      if r[0] != synth_id and r[1] == "900001"
                                                      and r[3]), None), 5)
                resumed_error = wait_for(lambda: next((r for r in clear_conns()
                                                       if r[0] == synth_id and r[2]
                                                       and isinstance(r[2][-1], dict)), None), 5)
                check("a rejected game clear is forwarded and closes the relay",
                      error_reply is not None and isinstance(error_reply[1], dict)
                      and error_reply[1].get("evt") == "ERROR"
                      and error_reply[1].get("nonce") == "clear2"
                      and error_closed is not None and resumed_error is not None,
                      f"reply={error_reply} conns={clear_conns()}")
                clear_fake.reject_clears = False
                clear_client.close()
                before_ids = {r[0] for r in clear_conns()}
                clear_client = socket.create_connection(("127.0.0.1", clear_port), timeout=3)
                clear_client.sendall(clear_token.encode() + b"\x00"
                                     + frame(0, {"v": 1, "client_id": "900001"}))
                read_frame(clear_client)
                clear_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": {"details": "three"}},
                                               "nonce": "a3"}))
                read_frame(clear_client)
                wait_for(lambda: next((r for r in clear_conns()
                                       if r[0] == synth_id and r[2] and r[2][-1] is None), None), 5)
                clear_fake.drop_clears = True
                clear_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": None},
                                               "nonce": "clear3"}))
                drop_closed = wait_for(lambda: next((r for r in clear_conns()
                                                     if r[0] not in before_ids and r[3]), None), 6)
                resumed_drop = wait_for(lambda: next((r for r in clear_conns()
                                                      if r[0] == synth_id and r[2]
                                                      and isinstance(r[2][-1], dict)), None), 5)
                check("a dropped game clear reply times out and closes the relay",
                      drop_closed is not None and resumed_drop is not None,
                      f"conns={clear_conns()}")
                clear_fake.drop_clears = False
                clear_client.close()
                clear_client = socket.create_connection(("127.0.0.1", clear_port), timeout=3)
                clear_client.sendall(clear_token.encode() + b"\x00"
                                     + frame(0, {"v": 1, "client_id": "900001"}))
                read_frame(clear_client)
                clear_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": {"details": "four"}},
                                               "nonce": "a4"}))
                read_frame(clear_client)
                wait_for(lambda: next((r for r in clear_conns()
                                       if r[0] == synth_id and r[2] and r[2][-1] is None), None), 5)
                clear_client.sendall(frame(1, {"cmd": "SET_ACTIVITY",
                                               "args": {"pid": 1, "activity": None}}))
                no_nonce_reply = read_frame(clear_client)
                resumed_no_nonce = wait_for(lambda: next((r for r in clear_conns()
                                                          if r[0] == synth_id and r[2]
                                                          and isinstance(r[2][-1], dict)), None), 5)
                time.sleep(0.9)
                no_nonce_open = next((r for r in clear_conns()
                                      if r[1] == "900001" and not r[3]
                                      and any(a and isinstance(a, dict)
                                              and a.get("details") == "four"
                                              for a in r[2])), None)
                check("a game clear without a nonce is matched and answered",
                      no_nonce_reply is not None and isinstance(no_nonce_reply[1], dict)
                      and no_nonce_reply[1].get("cmd") == "SET_ACTIVITY"
                      and resumed_no_nonce is not None and no_nonce_open is not None,
                      f"reply={no_nonce_reply} conns={clear_conns()}")
                clear_log = os.path.join(clear_support, "discord-presence.log")
                def clear_log_text():
                    return open(clear_log).read() if os.path.exists(clear_log) else ""
                def synthetic_live():
                    return any(r[1] == "900001" and not r[3] and r[2]
                               and isinstance(r[2][-1], dict)
                               and "timestamps" in r[2][-1]
                               for r in clear_conns())
                clear_fake.reject_clears = True
                clear_gate = threading.Event()
                clear_fake.clear_reply_gate = clear_gate
                off_before = clear_log_text().count("activity=off")
                clear_client.sendall(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": {"details": "pipe"}}})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": None}}))
                try:
                    active_reply = read_frame(clear_client)
                except OSError:
                    active_reply = None
                unregister(clear_support, 999999, env=clear_env)
                off_after_active = clear_log_text().count("activity=off")
                synthetic_active = synthetic_live()
                check("a nonce-less active reply does not complete a pending clear",
                      active_reply is not None and isinstance(active_reply[1], dict)
                      and active_reply[1].get("evt") is None
                      and off_after_active == off_before and not synthetic_active,
                      f"reply={active_reply} off={off_after_active} before={off_before} "
                      f"active={synthetic_active} conns={clear_conns()}")
                clear_gate.set()
                clear_gate = None
                clear_fake.clear_reply_gate = None
                try:
                    clear_error = read_frame(clear_client)
                except OSError:
                    clear_error = None
                pipe_closed = wait_for(lambda: next((r for r in clear_conns()
                                                     if r[0] not in before_ids and r[3]
                                                     and any(a and isinstance(a, dict)
                                                             and a.get("details") == "pipe"
                                                             for a in r[2])), None), 5)
                resumed_pipe = wait_for(lambda: next((r for r in clear_conns()
                                                      if r[1] == "900001" and not r[3] and r[2]
                                                      and isinstance(r[2][-1], dict)), None), 5)
                check("a rejected nonce-less clear closes the relay after its active",
                      clear_error is not None and isinstance(clear_error[1], dict)
                      and clear_error[1].get("evt") == "ERROR"
                      and pipe_closed is not None and resumed_pipe is not None,
                      f"reply={clear_error} conns={clear_conns()}")
                clear_fake.reject_clears = False
                clear_client.close()
                clear_client = socket.create_connection(("127.0.0.1", clear_port), timeout=3)
                clear_client.sendall(clear_token.encode() + b"\x00"
                                     + frame(0, {"v": 1, "client_id": "900001"}))
                read_frame(clear_client)
                clear_fake.delay_nonce_less_clear = 0.5
                off_before_stale = clear_log_text().count("activity=off")
                clear_client.sendall(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": None}})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": {"details": "keep"}},
                                "nonce": "keep1"}))
                stale_replies = []
                for _ in range(2):
                    try:
                        stale_replies.append(read_frame(clear_client))
                    except OSError:
                        stale_replies.append(None)
                unregister(clear_support, 999999, env=clear_env)
                off_after_stale = clear_log_text().count("activity=off")
                stale_relay = next((r for r in clear_conns()
                                    if r[1] == "900001"
                                    and any(a and isinstance(a, dict)
                                            and a.get("details") == "keep"
                                            for a in r[2])), None)
                stale_relay_closed = stale_relay is None or stale_relay[3]
                stale_synth_active = synthetic_live()
                check("a stale clear reply does not clear a newer active request",
                      len(stale_replies) == 2
                      and stale_replies[0] and isinstance(stale_replies[0][1], dict)
                      and stale_replies[0][1].get("nonce") == "keep1"
                      and stale_replies[1] and isinstance(stale_replies[1][1], dict)
                      and stale_replies[1][1].get("nonce") is None
                      and off_after_stale == off_before_stale
                      and not stale_relay_closed and not stale_synth_active,
                      f"replies={stale_replies} off={off_after_stale} before={off_before_stale} "
                      f"closed={stale_relay_closed} synth={stale_synth_active} conns={clear_conns()}")
                clear_fake.delay_nonce_less_clear = None
                clear_fake.delay_clear_reply = 0.3
                off_before_nc = clear_log_text().count("activity=off")
                clear_client.sendall(
                    frame(1, {"cmd": "SET_ACTIVITY",
                              "args": {"pid": 1, "activity": None},
                              "nonce": "clearstale"})
                    + frame(1, {"cmd": "SET_ACTIVITY",
                                "args": {"pid": 1, "activity": {"details": "keep2"}},
                                "nonce": "keep2"}))
                nc_replies = []
                for _ in range(2):
                    try:
                        nc_replies.append(read_frame(clear_client))
                    except OSError:
                        nc_replies.append(None)
                unregister(clear_support, 999999, env=clear_env)
                off_after_nc = clear_log_text().count("activity=off")
                nc_relay = next((r for r in clear_conns()
                                 if r[1] == "900001"
                                 and any(a and isinstance(a, dict)
                                         and a.get("details") == "keep2"
                                         for a in r[2])), None)
                check("a stale nonced clear does not clear a newer active request",
                      len(nc_replies) == 2
                      and nc_replies[0] and isinstance(nc_replies[0][1], dict)
                      and nc_replies[0][1].get("nonce") == "keep2"
                      and nc_replies[1] and isinstance(nc_replies[1][1], dict)
                      and nc_replies[1][1].get("nonce") == "clearstale"
                      and off_after_nc == off_before_nc
                      and nc_relay is not None and not nc_relay[3]
                      and not synthetic_live(),
                      f"replies={nc_replies} off={off_after_nc} before={off_before_nc} "
                      f"relay={nc_relay} synth={synthetic_live()} conns={clear_conns()}")
                clear_fake.delay_clear_reply = None
        finally:
            if clear_gate is not None:
                clear_gate.set()
            if clear_client is not None:
                clear_client.close()
            if clear_sleeper is not None:
                try:
                    clear_sleeper.terminate()
                    clear_sleeper.wait(timeout=3)
                except Exception:
                    pass
            if clear_daemon is not None:
                try:
                    clear_daemon.terminate()
                    clear_daemon.wait(timeout=3)
                except Exception:
                    clear_daemon.kill()
            if clear_fake is not None:
                clear_fake.close()
            shutil.rmtree(clear_root, ignore_errors=True)

        # Reused synthetic updates require a successful reply; clear failures drop the connection.
        for failure in ("reject", "drop-clear"):
            fail_root = tempfile.mkdtemp(prefix="dpc-fail-", dir="/tmp")
            fail_daemon = None
            fail_discord = None
            fail_sleepers = []
            try:
                fail_support = os.path.join(fail_root, "support")
                fail_tmp = os.path.join(fail_root, "tmp")
                os.makedirs(fail_support)
                os.makedirs(fail_tmp)
                with open(os.path.join(fail_support, "discord-games.json"), "w") as f:
                    json.dump({"updated": int(time.time()), "steam": {
                        "1111": {"id": "900001", "name": "Game One"},
                        "2222": {"id": "900002", "name": "Game Two"},
                    }}, f)
                fail_fake = FakeDiscord(os.path.join(fail_tmp, "discord-ipc-0"))
                fail_discord = fail_fake
                fail_env = dict(env)
                fail_env["TMPDIR"] = fail_tmp
                fail_daemon = subprocess.Popen([HELPER, "--support-dir", fail_support, "--daemon"],
                                               env=fail_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                fail_sock = os.path.join(fail_support, "discord-presence.sock")
                if not wait_for(lambda: os.path.exists(fail_sock), 5):
                    bad(f"{failure} daemon socket appears", f"missing {fail_sock}")
                else:
                    f1 = subprocess.Popen(["sleep", "60"])
                    fail_sleepers.append(f1)
                    register(fail_support, f1.pid, "1111", "Game One")
                    wait_for(lambda: next((r for r in fail_fake.snapshot()
                                           if r[1] == "900001" and r[2]
                                           and isinstance(r[2][-1], dict)), None), 5)
                    if failure == "reject":
                        f2 = subprocess.Popen(["sleep", "60"])
                        fail_sleepers.append(f2)
                        register(fail_support, f2.pid, "2222", "Game Two")
                        wait_for(lambda: next((r for r in fail_fake.snapshot()
                                               if r[1] == "900001" and r[2] and r[2][-1] is None), None), 5)
                        fail_fake.reject_activities = True
                        unregister(fail_support, f2.pid)
                        f2.terminate()
                        f2.wait(timeout=5)
                        fail_log = os.path.join(fail_support, "discord-presence.log")
                        failed = wait_for(lambda: os.path.exists(fail_log)
                                          and "activity failed" in open(fail_log).read(), 5)
                        conn = next((r for r in fail_fake.snapshot() if r[1] == "900001"), None)
                        check("a rejected reused activity is not committed and retries",
                              failed is not None and conn is not None and conn[3],
                              f"conns={fail_fake.snapshot()}")
                    else:
                        fail_fake.drop_clears = True
                        f2 = subprocess.Popen(["sleep", "60"])
                        fail_sleepers.append(f2)
                        register(fail_support, f2.pid, "2222", "Game Two")
                        fail_log = os.path.join(fail_support, "discord-presence.log")
                        cleared = wait_for(lambda: os.path.exists(fail_log)
                                           and "synthetic presence cleared" in open(fail_log).read(), 5)
                        conn = next((r for r in fail_fake.snapshot() if r[1] == "900001"), None)
                        check("a failed synthetic clear drops the connection",
                              cleared is not None and conn is not None and conn[3],
                              f"conns={fail_fake.snapshot()}")
            finally:
                for proc in fail_sleepers:
                    try:
                        proc.terminate()
                        proc.wait(timeout=3)
                    except Exception:
                        pass
                if fail_daemon is not None:
                    try:
                        fail_daemon.terminate()
                        fail_daemon.wait(timeout=3)
                    except Exception:
                        fail_daemon.kill()
                if fail_discord is not None:
                    fail_discord.close()
                shutil.rmtree(fail_root, ignore_errors=True)

        # The default 4 s interval is in force when no override is set.
        default_root = tempfile.mkdtemp(prefix="dpc-default-", dir="/tmp")
        default_daemon = None
        default_discord = None
        default_sleepers = []
        try:
            default_support = os.path.join(default_root, "support")
            default_tmp = os.path.join(default_root, "tmp")
            os.makedirs(default_support)
            os.makedirs(default_tmp)
            with open(os.path.join(default_support, "discord-games.json"), "w") as f:
                json.dump({"updated": int(time.time()), "steam": {
                    "1111": {"id": "900001", "name": "Game One"},
                    "2222": {"id": "900002", "name": "Game Two"},
                }}, f)
            default_fake = FakeDiscord(os.path.join(default_tmp, "discord-ipc-0"))
            default_discord = default_fake
            default_env = dict(env)
            default_env.pop("BRIDGEPLAY_DISCORD_UPDATE_INTERVAL_MS", None)
            default_env["TMPDIR"] = default_tmp
            default_daemon = subprocess.Popen([HELPER, "--support-dir", default_support, "--daemon"],
                                              env=default_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            default_sock = os.path.join(default_support, "discord-presence.sock")
            if not wait_for(lambda: os.path.exists(default_sock), 5):
                bad("default-interval daemon socket appears", f"missing {default_sock}")
            else:
                def1 = subprocess.Popen(["sleep", "60"])
                default_sleepers.append(def1)
                register(default_support, def1.pid, "1111", "Game One")
                first = wait_for(lambda: next((r for r in default_fake.snapshot()
                                               if r[1] == "900001" and r[2]
                                               and isinstance(r[2][-1], dict)), None), 5)
                started = time.monotonic()
                def2 = subprocess.Popen(["sleep", "60"])
                default_sleepers.append(def2)
                register(default_support, def2.pid, "2222", "Game Two")
                wait_for(lambda: next((r for r in default_fake.snapshot()
                                       if r[1] == "900002" and r[2]), None), 5)
                time.sleep(1.0)
                early = next((r for r in default_fake.snapshot() if r[1] == "900001"), None)
                cleared = wait_for(lambda: next((r for r in default_fake.snapshot()
                                                 if r[1] == "900001" and r[2]
                                                 and r[2][-1] is None), None), 6)
                elapsed = time.monotonic() - started
                check("the default activity interval is 4 seconds",
                      first is not None and early is not None and early[2]
                      and isinstance(early[2][-1], dict) and cleared is not None
                      and 3.5 <= elapsed < 6.0,
                      f"elapsed={elapsed:.1f}s conns={default_fake.snapshot()}")
        finally:
            for proc in default_sleepers:
                try:
                    proc.terminate()
                    proc.wait(timeout=3)
                except Exception:
                    pass
            if default_daemon is not None:
                try:
                    default_daemon.terminate()
                    default_daemon.wait(timeout=3)
                except Exception:
                    default_daemon.kill()
            if default_discord is not None:
                default_discord.close()
            shutil.rmtree(default_root, ignore_errors=True)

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
        def request_with_peer(handler, args=None, request_timeout=None):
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
            call_env = dict(env)
            if request_timeout is not None:
                call_env["BRIDGEPLAY_DISCORD_REQUEST_TIMEOUT_MS"] = str(request_timeout)
            try:
                out = subprocess.run(cmd, capture_output=True, text=True, timeout=8, env=call_env)
                elapsed = time.monotonic() - started
            except (subprocess.TimeoutExpired, OSError):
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

        out, elapsed = request_with_peer(huge_peer, request_timeout=5000)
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
            ["register", "--pid", "1", "--appid", "1111", "--name", "x" * 100000])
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
            server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            stall_srv = server
            server.bind(stall_path)
            server.listen(1)
            stop_trickle = threading.Event()
            def trickle():
                try:
                    c, _ = server.accept()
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
                    capture_output=True, text=True, timeout=8, env=env)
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
            def active():
                return {r[1] for r in d0.snapshot()
                        if r[0] >= start_id and r[2] and isinstance(r[2][-1], dict)
                        and not r[3] and r[1].startswith("9000")}
            wait_for(lambda: expected in active(), 5)
            time.sleep(0.2)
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
