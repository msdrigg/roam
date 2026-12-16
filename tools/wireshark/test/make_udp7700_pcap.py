#!/usr/bin/env python3
"""Write a synthetic UDP 7700 Wi-Fi remote capture for testing roku_wifi_remote.lua.

No real capture of this link exists. This rebuilds the session sequence
recorded live in the reverse-engineering repo's roku/notes/wifi-remote-udp-7700.md
(Session section), using the header layout of its live test client, plus a
few malformed datagrams to exercise the expert info.

Usage: python3 -I make_udp7700_pcap.py out.pcap
"""
import math
import struct
import sys

REMOTE_IP = "10.168.11.50"
TV_LAN_IP = "10.168.9.214"
TV_P2P_IP = "172.29.243.225"
REMOTE_MAC = bytes.fromhex("02aabbccddee")
TV_MAC = bytes.fromhex("b0eee1123456")
TV_EPHEMERAL = 41234


def ip(s):
    return bytes(int(x) for x in s.split("."))


def csum(b):
    if len(b) % 2:
        b += b"\0"
    s = sum(struct.unpack("!%dH" % (len(b) // 2), b))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return ~s & 0xFFFF


def frame(src, sport, dst, dport, payload):
    udp = struct.pack("!HHHH", sport, dport, 8 + len(payload), 0) + payload
    iph = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(udp), 0, 0x4000, 64, 17, 0, ip(src), ip(dst))
    iph = iph[:10] + struct.pack("!H", csum(iph)) + iph[12:]
    eth = b"\x02\x00\x00\x00\x00\x02" + b"\x02\x00\x00\x00\x00\x01" + b"\x08\x00"
    return eth + iph + udp


def pkt(mac, mtype, payload=b"", seq=1, b14=0, b15=0, b16=0, b17=0, length=None):
    n = 18 + len(payload) if length is None else length
    return struct.pack(">H6sHIBBBB", n, mac, mtype, seq, b14, b15, b16, b17) + payload


def version_payload(fw=b"rtn.4052", serial=b"FAKE0001", feat=0x4, v2=False):
    p = bytearray(0x68)
    p[0:len(fw)] = fw
    p[0x20:0x20 + len(serial)] = serial
    struct.pack_into(">I", p, 0x30, 0x12345678)
    p[0x38:0x3E] = REMOTE_MAC
    struct.pack_into(">I", p, 0x48, feat)
    if v2:
        p += b"hwrev-A".ljust(16, b"\0") + b"bt-1.2".ljust(16, b"\0") + b"abc\0" + b"\x03" + b"\0" * 3
    return bytes(p)


def pcm(ms, freq=440):
    n = 16 * ms
    return b"".join(struct.pack("<h", int(8000 * math.sin(2 * math.pi * freq * i / 16000))) for i in range(n))


def main(out):
    t = [1796160000.0]
    records = []
    rseq = [0]
    dseq = [0]

    def up(mtype, payload=b"", **k):
        rseq[0] += 1
        records.append((t[0], frame(REMOTE_IP, 7700, TV_P2P_IP, 7700, pkt(REMOTE_MAC, mtype, payload, seq=k.pop("seq", rseq[0]), **k))))
        t[0] += 0.002
        return rseq[0]

    def down(mtype, payload=b"", seq=None):
        if seq is None:
            dseq[0] += 1
            seq = dseq[0]
        records.append((t[0], frame(TV_LAN_IP, TV_EPHEMERAL, REMOTE_IP, 7700, pkt(b"\0" * 6, mtype, payload, seq=seq, b14=1))))
        t[0] += 0.002

    def ack(seq):
        down(0x1000, seq=seq)

    # Registration (live sequence).
    s = up(0x0003, struct.pack(">i", -40)); ack(s)
    down(0x1015, b"JWH.04E00853A".ljust(32, b"\0"))
    down(0x1001, struct.pack(">H", 6))
    down(0x1001, struct.pack(">H", 1))
    s = up(0x0006, struct.pack(">HHH", 2, 0, 3100)); ack(s)
    s = up(0x0001, version_payload()); ack(s)
    down(0x1001, struct.pack(">H", 1))
    s = up(0x0001, version_payload(v2=True)); ack(s)
    down(0x1005, TV_MAC + b"\x01")
    down(0x100C, bytes.fromhex("1e000000"))
    down(0x100B, struct.pack(">QI", int(t[0] * 1000), 0))
    down(0x1001, struct.pack(">H", 12))
    s = up(0x000C, struct.pack(">Q", int(t[0] * 1000))); ack(s)

    # Voice: Search held, mic start, audio, release, mic stop.
    t[0] += 1
    s = up(0x0004, bytes([0, 0x40, 0, 0])); ack(s)
    t[0] += 0.04
    down(0x1006, bytes([1, 1, 0, 0]))
    for _ in range(5):
        up(0x3001, pcm(20))
        t[0] += 0.018
    s = up(0x0004, bytes([0, 0x00, 0, 0])); ack(s)
    t[0] += 0.1
    down(0x1006, bytes([0, 0, 0, 0]))

    # Other remote messages.
    s = up(0x0004, bytes([0, 0x21, 0, 0])); ack(s)
    s = up(0x0004, bytes([0x80, 0x18, 0, 0])); ack(s)
    s = up(0x0007, struct.pack(">HB", 5000, 0)); ack(s)
    s = up(0x0002, struct.pack(">I", 3)); ack(s)
    up(0x000D, bytes([2, 0, 0, 0]) + b"\x01boot ok\0" + b"\x03mic open\0")
    up(0x000A)

    # Malformed / audit cases.
    s = up(0x0003); ack(s)                                     # header-only signal
    up(0x0004, bytes([0, 0x16, 0, 0]), length=200)            # length > datagram
    up(0x3001, pcm(10), b16=2)                                 # unsupported cipher selector
    up(0x0001, version_payload(fw=b"x" * 32))                  # firmware not NUL-terminated
    records.append((t[0], frame(REMOTE_IP, 7700, TV_P2P_IP, 7700, b"\0" * 8)))  # 8-byte probe

    with open(out, "wb") as fh:
        fh.write(struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 65535, 1))
        for ts, data in records:
            sec = int(ts)
            usec = int((ts - sec) * 1e6)
            fh.write(struct.pack("<IIII", sec, usec, len(data), len(data)))
            fh.write(data)


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "udp7700-synthetic.pcap")
