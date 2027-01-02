#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""End-to-end test of wadamesh-node on the simulated radio, over the companion protocol.

  python3 web/node/test/test_node.py BUILD_DIR/wadamesh-node [--work DIR]

Starts two nodes on one sim "ether" and checks: APP_START -> SELF_INFO, DEVICE_QUERY,
GET_CONTACTS, set name, a Public-channel post from one node arriving at the other,
identity and name kept across a restart, and a client reconnecting. Exits non-zero on
the first failure. Data goes under --work (default: next to the binary).
"""
import argparse
import os
import random
import shutil
import socket
import struct
import subprocess
import sys
import time

CMD_APP_START = 1
CMD_SEND_CHANNEL_TXT_MSG = 3
CMD_SEND_SELF_ADVERT = 7
CMD_GET_CONTACTS = 4
CMD_SET_ADVERT_NAME = 8
CMD_SYNC_NEXT_MESSAGE = 10
CMD_DEVICE_QUERY = 22
CMD_GET_CHANNEL = 31

RESP_OK = 0
RESP_CONTACTS_START = 2
RESP_CONTACT = 3
RESP_END_OF_CONTACTS = 4
RESP_SELF_INFO = 5
RESP_SENT = 6
RESP_CHANNEL_MSG_RECV_V3 = 17
RESP_NO_MORE_MESSAGES = 10
RESP_DEVICE_INFO = 13
RESP_CHANNEL_INFO = 18
PUSH_ADVERT = 0x80
PUSH_MSG_WAITING = 0x83
PUSH_NEW_ADVERT = 0x8A


def free_tcp_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Client:
    def __init__(self, port, timeout=10.0):
        deadline = time.time() + timeout
        while True:
            try:
                self.sock = socket.create_connection(("127.0.0.1", port), timeout=1)
                break
            except OSError:
                if time.time() > deadline:
                    raise
                time.sleep(0.1)
        self.sock.settimeout(0.2)
        self.buf = b""

    def close(self):
        self.sock.close()

    def send(self, payload):
        self.sock.sendall(b"<" + struct.pack("<H", len(payload)) + payload)

    def _frames(self):
        while True:
            start = self.buf.find(b">")
            if start < 0:
                self.buf = b""
                return
            self.buf = self.buf[start:]
            if len(self.buf) < 3:
                return
            n = struct.unpack("<H", self.buf[1:3])[0]
            if len(self.buf) < 3 + n:
                return
            frame, self.buf = self.buf[3:3 + n], self.buf[3 + n:]
            yield frame

    def recv(self, want, timeout=5.0):
        """Next frame whose code is in `want`; frames with other codes are skipped."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            for f in self._frames():
                if os.environ.get("NODE_TEST_TRACE"):
                    print("   frame", f[:40].hex())
                if f and f[0] in want:
                    return f
            try:
                data = self.sock.recv(65536)
                if not data:
                    raise AssertionError("node closed the connection")
                self.buf += data
            except socket.timeout:
                pass
        raise AssertionError(f"no frame with code in {sorted(want)} within {timeout}s")

    def request(self, payload, want, timeout=5.0):
        self.send(payload)
        return self.recv(want, timeout)

    def handshake(self):
        info = self.request(bytes([CMD_DEVICE_QUERY, 3]), {RESP_DEVICE_INFO})
        self_info = self.request(bytes([CMD_APP_START, 3]) + b"\0" * 6 + b"node-test",
                                 {RESP_SELF_INFO})
        return info, self_info


def self_info_pubkey(f):
    return f[4:36]


def self_info_name(f):
    return f[58:].split(b"\0")[0].decode()


class Node:
    def __init__(self, binary, data, sim_port):
        self.binary, self.data, self.sim_port = binary, data, sim_port
        self.port = free_tcp_port()
        self.proc = None

    def start(self):
        self.log = open(self.data + ".log", "ab")
        self.proc = subprocess.Popen(
            [self.binary, "--data", self.data, "--listen", f"127.0.0.1:{self.port}",
             "--radio", "sim", "--sim-port", str(self.sim_port), "--sim-debug"],
            stdout=self.log, stderr=subprocess.STDOUT)

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
            if self.proc.returncode not in (0, -15):
                raise AssertionError(f"node exited with {self.proc.returncode}")
        self.proc = None
        self.log.close()


def check(cond, what):
    if not cond:
        raise AssertionError(what)
    print(f"ok  {what}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("binary")
    ap.add_argument("--work")
    args = ap.parse_args()
    binary = os.path.abspath(args.binary)
    work = os.path.abspath(args.work or os.path.join(os.path.dirname(binary), "node-test"))
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)
    sim_port = random.randrange(20000, 60000, 32)

    a = Node(binary, os.path.join(work, "a"), sim_port)
    b = Node(binary, os.path.join(work, "b"), sim_port)
    nodes = [a, b]
    try:
        a.start()
        b.start()
        ca, cb = Client(a.port), Client(b.port)

        info, sa = ca.handshake()
        check(info[0] == RESP_DEVICE_INFO and info[1] >= 3, f"DEVICE_QUERY -> DEVICE_INFO (fw ver {info[1]})")
        check(sa[0] == RESP_SELF_INFO and len(sa) > 58, f"APP_START -> SELF_INFO ({self_info_name(sa)})")
        _, sb = cb.handshake()
        check(self_info_pubkey(sa) != self_info_pubkey(sb), "the two nodes have different identities")

        ca.send(bytes([CMD_GET_CONTACTS]))
        ca.recv({RESP_CONTACTS_START})
        ca.recv({RESP_END_OF_CONTACTS})
        check(True, "GET_CONTACTS -> CONTACTS_START .. END_OF_CONTACTS")

        f = ca.request(bytes([CMD_SET_ADVERT_NAME]) + b"node-a", {RESP_OK, 1})
        check(f[0] == RESP_OK, "SET_ADVERT_NAME -> OK")
        cb.request(bytes([CMD_SET_ADVERT_NAME]) + b"node-b", {RESP_OK})

        ch = ca.request(bytes([CMD_GET_CHANNEL, 0]), {RESP_CHANNEL_INFO, 1})
        ch_name = ch[2:34].split(b"\0")[0].decode()
        check(ch[0] == RESP_CHANNEL_INFO, f"channel 0 is {ch_name!r}")

        text = f"hello from a {random.randrange(1 << 30)}".encode()
        f = ca.request(bytes([CMD_SEND_CHANNEL_TXT_MSG, 0, 0]) + struct.pack("<I", int(time.time())) + text,
                       {RESP_OK, RESP_SENT, 1})
        check(f[0] in (RESP_OK, RESP_SENT), "SEND_CHANNEL_TXT_MSG accepted")
        # Live clients get the post pushed as it arrives; others are told to sync for it.
        got = cb.recv({RESP_CHANNEL_MSG_RECV_V3, PUSH_MSG_WAITING}, timeout=15)
        if got[0] == PUSH_MSG_WAITING:
            got = cb.request(bytes([CMD_SYNC_NEXT_MESSAGE]), {RESP_CHANNEL_MSG_RECV_V3, RESP_NO_MORE_MESSAGES})
        check(got[0] == RESP_CHANNEL_MSG_RECV_V3 and (b"node-a: " + text) in got,
              "node b received node a's channel post over the sim radio")
        while True:
            f = cb.request(bytes([CMD_SYNC_NEXT_MESSAGE]), {RESP_CHANNEL_MSG_RECV_V3, RESP_NO_MORE_MESSAGES})
            if f[0] == RESP_NO_MORE_MESSAGES:
                break
            check((b"node-a: " + text) not in f, "post is not delivered twice")

        check(cb.request(bytes([CMD_SEND_SELF_ADVERT, 1]), {RESP_OK, 1})[0] == RESP_OK, "SEND_SELF_ADVERT -> OK")
        f = ca.recv({PUSH_ADVERT, PUSH_NEW_ADVERT}, timeout=15)
        check(self_info_pubkey(sb) in f, "node a heard node b's advert")
        ca.send(bytes([CMD_GET_CONTACTS]))
        contacts = []
        while True:
            f = ca.recv({RESP_CONTACT, RESP_END_OF_CONTACTS})
            if f[0] == RESP_END_OF_CONTACTS:
                break
            contacts.append(f)
        check(any(c[1:33] == self_info_pubkey(sb) and b"node-b" in c for c in contacts),
              "node b is in node a's contacts")

        cb.close()
        cb = Client(b.port)
        _, sb2 = cb.handshake()
        check(self_info_pubkey(sb2) == self_info_pubkey(sb), "client reconnects to the running node")

        ca.close()
        a.stop()
        a.start()
        ca = Client(a.port)
        _, sa2 = ca.handshake()
        check(self_info_pubkey(sa2) == self_info_pubkey(sa), "identity kept across a restart")
        check(self_info_name(sa2) == "node-a", "name kept across a restart")
        ca.close()
        cb.close()
    finally:
        for n in nodes:
            if n.proc:
                n.stop()
    print("PASS")


if __name__ == "__main__":
    try:
        main()
    except AssertionError as e:
        print(f"FAIL: {e}")
        sys.exit(1)
