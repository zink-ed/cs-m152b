#!/usr/bin/env python3
"""Software stand-in for the board, for working on the client without hardware.

  ./fake_board.py --udp 5005          then: ./powclient.py --udp 127.0.0.1 ...
  ./fake_board.py --pty               then: ./powclient.py --port <printed path> ...

It follows the same protocol rules as rtl/frame_ctrl.v and firmware/protocol.c,
hashes with hashlib, and reports cycle counts as an 8-core, 100 MHz board would
(67 cycles per batch). Use --drop to throw away a fraction of UDP replies and
exercise the client's retry logic.
"""
import argparse
import os
import random
import select
import socket
import struct
import sys
import threading

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import powlib as P  # noqa: E402

CYCLES_PER_BATCH = 67


class FakeBoard:
    def __init__(self, num_cores=8, flags=0x02):
        self.num_cores = num_cores
        self.flags = flags
        self.host_cores = 0
        self.lock = threading.Lock()
        self.busy = False
        self.cur_job = 0
        self.result = None          # (job, status, nonce, hashes, cycles)
        self.abort = threading.Event()
        self.out = []               # frames to send

    def active(self):
        n = self.host_cores
        return self.num_cores if n == 0 or n > self.num_cores else n

    def _emit(self, ftype, payload):
        self.out.append(P.frame(ftype, payload, P.SYNC_BOARD))

    def _result_frame(self):
        job, st, nonce, hashes, cycles = self.result
        self._emit(P.T_RESULT, struct.pack(">IBIQQ", job, st, nonce, hashes, cycles))

    def _run(self, job, ch, diff, start, end, m):
        base, hashes, batches = start, 0, 0
        status, nonce = P.RES_EXHAUSTED, 0
        while not self.abort.is_set():
            batches += 1
            valid = [base + i for i in range(m) if base + i <= end]
            hashes += len(valid)
            hit = next((n for n in valid if P.meets(ch, n, diff)), None)
            if hit is not None:
                status, nonce = P.RES_FOUND, hit
                break
            if base + m > end:
                break
            base += m
        else:
            status = P.RES_ABORTED
        with self.lock:
            self.result = (job, status, nonce, hashes, batches * CYCLES_PER_BATCH)
            self.busy = False
            self._result_frame()

    def handle(self, ftype, payload):
        with self.lock:
            if ftype == P.T_SUBMIT:
                if len(payload) != 64:
                    return self._emit(P.T_ERROR, bytes([P.ERR_LENGTH]))
                job, diff, start, end = struct.unpack(">IBII", payload[:13])
                ch = payload[13:]
                if job == self.cur_job and (self.busy or self.result):
                    self._emit(P.T_ACK, struct.pack(">IB", job, P.ACK_DUPLICATE))
                    if not self.busy:
                        self._result_frame()
                elif self.busy:
                    self._emit(P.T_ACK, struct.pack(">IB", job, P.ACK_BUSY))
                else:
                    self.cur_job, self.result, self.busy = job, None, True
                    self.abort.clear()
                    self._emit(P.T_ACK, struct.pack(">IB", job, P.ACK_ACCEPTED))
                    threading.Thread(target=self._run, daemon=True,
                                     args=(job, ch, diff, start, end, self.active())).start()
            elif ftype == P.T_CANCEL:
                if self.busy:
                    self.abort.set()
                else:
                    self._emit(P.T_STATUS, struct.pack(">IB", self.cur_job, 0))
            elif ftype in (P.T_INFO, P.T_SET_CORES):
                if ftype == P.T_SET_CORES:
                    if len(payload) != 1:
                        return self._emit(P.T_ERROR, bytes([P.ERR_LENGTH]))
                    self.host_cores = payload[0]
                self._emit(P.T_INFO_RESP, bytes([1, self.num_cores, self.active(), 100,
                                                 self.flags, P.MAX_DIFFICULTY]))
            elif ftype == P.T_GET_RESULT:
                if not self.busy and self.result:
                    self._result_frame()
                else:
                    self._emit(P.T_STATUS, struct.pack(">IB", self.cur_job, int(self.busy)))
            else:
                self._emit(P.T_ERROR, bytes([P.ERR_TYPE]))

    def take(self):
        with self.lock:
            out, self.out = self.out, []
        return out


def parse_host_frames(buf):
    """Pull complete host frames out of buf (bytearray). Returns (type, payload) list."""
    out = []
    while True:
        i = buf.find(bytes([P.SYNC_HOST]))
        if i < 0:
            buf.clear()
            return out
        del buf[:i]
        if len(buf) < 3 or len(buf) < 4 + buf[2]:
            return out
        ln = buf[2]
        body = bytes(buf[1:3 + ln])
        if P.checksum(body) == buf[3 + ln]:
            out.append((body[0], body[2:]))
            del buf[:4 + ln]
        else:
            out.append((None, None))
            del buf[:1]


def serve(board, read, write, drop=0.0):
    buf = bytearray()
    while True:
        data = read(0.02)
        if data:
            buf += data
            for t, p in parse_host_frames(buf):
                if t is None:
                    board.out.append(P.frame(P.T_ERROR, bytes([P.ERR_CHECKSUM]), P.SYNC_BOARD))
                else:
                    board.handle(t, p)
        for f in board.take():
            if random.random() >= drop:
                write(f)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--udp", type=int, metavar="PORT")
    ap.add_argument("--pty", action="store_true")
    ap.add_argument("--cores", type=int, default=8)
    ap.add_argument("--drop", type=float, default=0.0, help="fraction of UDP replies to drop")
    args = ap.parse_args()
    board = FakeBoard(args.cores)

    if args.udp:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind(("0.0.0.0", args.udp))
        peer = [None]

        def read(t):
            r, _, _ = select.select([sock], [], [], t)
            if not r:
                return b""
            data, peer[0] = sock.recvfrom(2048)
            return data

        def write(f):
            if peer[0]:
                sock.sendto(f, peer[0])
        print(f"fake board listening on UDP port {args.udp}", flush=True)
        serve(board, read, write, args.drop)
    elif args.pty:
        import tty
        master, slave = os.openpty()
        tty.setraw(slave)
        print(f"fake board on {os.ttyname(slave)}", flush=True)

        def read(t):
            r, _, _ = select.select([master], [], [], t)
            return os.read(master, 4096) if r else b""
        serve(board, read, lambda f: os.write(master, f))
    else:
        ap.error("give --udp PORT or --pty")


if __name__ == "__main__":
    main()
