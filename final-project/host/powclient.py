#!/usr/bin/env python3
"""Linux client for the Basys 3 SHA-256 proof-of-work accelerator.

Examples
  ./powclient.py --port /dev/ttyUSB1 info
  ./powclient.py --port /dev/ttyUSB1 solve -d 24 --text "hello basys"
  ./powclient.py discover                  # find boards on the local network
  ./powclient.py --port /dev/ttyUSB1 monitor   # firmware log (Wi-Fi status, IP address)
  ./powclient.py --udp 192.168.4.50 solve -d 24 --random
  ./powclient.py --bt 00:06:66:AB:CD:EF solve -d 24 --random   # Pmod BT2 (Bluetooth build)
  ./powclient.py --udp 192.168.4.50 bench -d 20 -n 10 --cores 1,2,4,8 --csv bench.csv --plot bench.png
  ./powclient.py cpu -d 20 -n 5            # CPU baseline, no board needed

Every answer the board returns is re-hashed with hashlib before it is shown.
"""
import argparse
import hashlib
import os
import random
import select
import socket
import struct
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import powlib as P  # noqa: E402


# --------------------------------------------------------------------- links

class SerialLink:
    """Raw 8N1 serial port. Uses pyserial if installed, otherwise termios."""

    def __init__(self, path, baud):
        self.ser = None
        try:
            import serial  # type: ignore
            self.ser = serial.Serial(path, baud, timeout=0)
            return
        except ImportError:
            pass
        import termios
        import tty
        self.fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        tty.setraw(self.fd)
        attrs = termios.tcgetattr(self.fd)
        speed = getattr(termios, "B%d" % baud, None)
        if speed is None:
            raise SystemExit(f"baud rate {baud} not supported without pyserial")
        attrs[4] = attrs[5] = speed
        attrs[2] |= termios.CLOCAL | termios.CREAD
        attrs[2] &= ~(termios.PARENB | termios.CSTOPB)
        termios.tcsetattr(self.fd, termios.TCSANOW, attrs)
        termios.tcflush(self.fd, termios.TCIOFLUSH)

    def send(self, data):
        if self.ser:
            self.ser.write(data)
        else:
            os.write(self.fd, data)

    def recv(self, timeout):
        if self.ser:
            end = time.monotonic() + timeout
            while True:
                n = self.ser.in_waiting
                if n:
                    return self.ser.read(n)
                if time.monotonic() >= end:
                    return b""
                time.sleep(0.002)
        r, _, _ = select.select([self.fd], [], [], timeout)
        return os.read(self.fd, 4096) if r else b""


class UdpLink:
    def __init__(self, host, port):
        self.addr = (host, port)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("0.0.0.0", 0))

    def send(self, data):
        self.sock.sendto(data, self.addr)

    def recv(self, timeout):
        r, _, _ = select.select([self.sock], [], [], timeout)
        if not r:
            return b""
        data, src = self.sock.recvfrom(2048)
        return data if src[0] == self.addr[0] else b""


class BtLink:
    """Bluetooth serial (RFCOMM/SPP) straight to the Pmod BT2's RN-42, using
    Python's built-in Bluetooth sockets: no rfcomm tool or root needed. Pair
    the module once with bluetoothctl first."""

    def __init__(self, addr, channel=1):
        if not hasattr(socket, "AF_BLUETOOTH"):
            raise SystemExit("this Python has no Bluetooth socket support; bind /dev/rfcomm0 "
                             "with the rfcomm tool and use --port instead")
        self.sock = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_STREAM, socket.BTPROTO_RFCOMM)
        try:
            self.sock.connect((addr, channel))
        except OSError as e:
            raise SystemExit(f"could not connect to {addr} channel {channel}: {e}\n"
                             "is the Pmod BT2 powered, paired (bluetoothctl pair) and not "
                             "connected to another device?")

    def send(self, data):
        self.sock.sendall(data)

    def recv(self, timeout):
        r, _, _ = select.select([self.sock], [], [], timeout)
        return self.sock.recv(4096) if r else b""


# --------------------------------------------------------------------- client

class BoardError(Exception):
    pass


class Board:
    def __init__(self, link, verbose=False):
        self.link = link
        self.parser = P.FrameParser()
        self.verbose = verbose
        self.queue = []

    def _send(self, data):
        if self.verbose:
            print("  >>", data.hex(), file=sys.stderr)
        self.link.send(data)

    def _next(self, timeout):
        end = time.monotonic() + timeout
        while not self.queue:
            left = end - time.monotonic()
            if left <= 0:
                return None
            data = self.link.recv(min(left, 0.05))
            if data:
                frames = self.parser.feed(data)
                if self.verbose:
                    for f in frames:
                        print("  <<", f, file=sys.stderr)
                self.queue += frames
        return self.queue.pop(0)

    def _wait_for(self, pred, timeout):
        end = time.monotonic() + timeout
        while True:
            f = self._next(max(0.0, end - time.monotonic()))
            if f is None:
                return None
            if f["type"] == "error":
                raise BoardError(f"board reported error code {f['code']}")
            if pred(f):
                return f

    def request(self, data, pred, timeout=0.5, retries=5):
        for _ in range(retries):
            self._send(data)
            f = self._wait_for(pred, timeout)
            if f is not None:
                return f
        raise BoardError("no response from board")

    def info(self):
        return self.request(P.info_frame(), lambda f: f["type"] == "info")

    def set_cores(self, n):
        return self.request(P.set_cores_frame(n), lambda f: f["type"] == "info")

    def cancel(self):
        self._send(P.cancel_frame())
        return self._wait_for(lambda f: f["type"] in ("result", "status"), 1.0)

    def solve(self, challenge, difficulty, nonce_start=0, nonce_end=0xFFFFFFFF,
              timeout=None, poll=1.0, job_id=None):
        job = job_id if job_id is not None else random.getrandbits(32)
        sub = P.submit_frame(job, challenge, difficulty, nonce_start, nonce_end)
        ack = self.request(sub, lambda f: f["type"] in ("ack", "result") and f["job_id"] == job)
        if ack["type"] == "ack" and ack["code"] == P.ACK_BUSY:
            raise BoardError("board is busy with another job (use 'cancel' first)")
        if ack["type"] == "result":
            return ack
        t0 = time.monotonic()
        while True:
            f = self._wait_for(lambda f: (f["type"] == "result" and f["job_id"] == job) or
                               (f["type"] == "status"), poll)
            if f is not None and f["type"] == "result":
                return f
            if f is not None and f["type"] == "status" and not f["busy"] and f["job_id"] != job:
                # the board lost our job (reset?): submit again
                self._send(sub)
            if timeout is not None and time.monotonic() - t0 > timeout:
                self.cancel()
                raise BoardError("timed out waiting for result")
            self._send(P.get_result_frame())      # recovers a lost RESULT datagram


def make_challenge(args):
    if args.challenge:
        c = bytes.fromhex(args.challenge)
    elif args.text is not None:
        c = args.text.encode()
    else:
        c = os.urandom(P.CHALLENGE_LEN)
    if len(c) > P.CHALLENGE_LEN:
        raise SystemExit(f"challenge is {len(c)} bytes; the maximum is {P.CHALLENGE_LEN}")
    return c.ljust(P.CHALLENGE_LEN, b"\x00")


def open_board(args):
    if args.udp:
        host, _, port = args.udp.partition(":")
        link = UdpLink(host, int(port or 5005))
    elif args.bt:
        link = BtLink(args.bt)
    elif args.port:
        link = SerialLink(args.port, args.baud)
    else:
        raise SystemExit("give --port /dev/ttyUSBx, --bt <bluetooth address> or --udp <board-ip>")
    return Board(link, args.verbose)


def report(res, challenge, difficulty, clk_mhz, wall):
    st = P.RESULT_NAMES.get(res["status"], str(res["status"]))
    hw_s = res["cycles"] / (clk_mhz * 1e6) if clk_mhz else 0
    rate = res["hashes"] / hw_s / 1e6 if hw_s else 0
    print(f"status     {st}")
    if res["status"] == P.RES_FOUND:
        dig = P.pow_digest(challenge, res["nonce"])
        ok = P.leading_zero_bits(dig) >= min(difficulty, P.MAX_DIFFICULTY)
        print(f"nonce      {res['nonce']} (0x{res['nonce']:08x})")
        print(f"sha256     {dig.hex()}")
        print(f"verified   {'yes' if ok else 'NO - hardware answer is wrong'} "
              f"({P.leading_zero_bits(dig)} leading zero bits, needed {difficulty})")
    print(f"hashes     {res['hashes']:,}")
    print(f"fpga time  {hw_s * 1e3:.2f} ms  ({rate:.2f} MH/s)")
    print(f"wall time  {wall * 1e3:.2f} ms  (includes the link)")
    return res["status"] != P.RES_FOUND or P.meets(challenge, res["nonce"], difficulty)


# --------------------------------------------------------------------- commands

def cmd_info(args):
    b = open_board(args)
    i = b.info()
    flags = []
    if i["flags"] & 1: flags.append("hardware UART controller")
    if i["flags"] & 2: flags.append("PicoRV32 firmware")
    if i["flags"] & 4: flags.append("Wi-Fi linked")
    print(f"protocol v{i['version']}, {i['num_cores']} cores ({i['active_cores']} active), "
          f"{i['clk_mhz']} MHz, max difficulty {i['max_difficulty']}")
    if "ip" in i:
        print(f"address: {i['ip'] if i['ip'] != '0.0.0.0' else 'none yet'}")
    print("features: " + (", ".join(flags) or "none"))


def cmd_solve(args):
    b = open_board(args)
    info = b.info()
    if args.cores is not None:
        info = b.set_cores(args.cores)
    ch = make_challenge(args)
    print(f"challenge  {ch.hex()}")
    print(f"difficulty {args.difficulty} bits on {info['active_cores']} cores")
    t0 = time.monotonic()
    res = b.solve(ch, args.difficulty, args.start, args.end, timeout=args.timeout)
    ok = report(res, ch, args.difficulty, info["clk_mhz"], time.monotonic() - t0)
    sys.exit(0 if ok else 2)


def cmd_discover(args):
    """Broadcast INFO on UDP port 5005 and list every board that answers."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.bind(("0.0.0.0", 0))
    found = {}
    for _ in range(3):
        sock.sendto(P.info_frame(), (args.broadcast, 5005))
        end = time.monotonic() + 0.7
        while (left := end - time.monotonic()) > 0:
            r, _, _ = select.select([sock], [], [], left)
            if not r:
                break
            data, src = sock.recvfrom(2048)
            for f in P.FrameParser().feed(data):
                if f["type"] == "info":
                    found[src[0]] = f
    if not found:
        print("no boards answered (is the board on this network? try 'monitor' over USB)")
    for ip, f in sorted(found.items()):
        print(f"{ip}: {f['num_cores']} cores ({f['active_cores']} active), {f['clk_mhz']} MHz")


def cmd_monitor(args):
    """Print the firmware's log and any other frames until Ctrl-C."""
    if not args.port:
        raise SystemExit("monitor needs --port (the log is sent over the USB-UART)")
    b = open_board(args)
    try:
        b.info()
    except BoardError:
        print("(board did not answer INFO; listening anyway)")
    print("listening, Ctrl-C to stop")
    try:
        while True:
            f = b._next(1.0)
            if f is None:
                continue
            if f["type"] == "log":
                print(time.strftime("%H:%M:%S"), f["text"])
            elif f["type"] == "info":
                ip = f.get("ip", "-")
                wifi = "linked" if f["flags"] & 4 else "not linked"
                print(time.strftime("%H:%M:%S"), f"INFO: Wi-Fi {wifi}, address {ip}")
            else:
                print(time.strftime("%H:%M:%S"), f)
    except KeyboardInterrupt:
        pass


def cmd_cancel(args):
    print(open_board(args).cancel())


def cmd_bench(args):
    b = open_board(args)
    info = b.info()
    cores = [int(c) for c in args.cores.split(",")] if args.cores else [info["num_cores"]]
    rows = []
    rnd = random.Random(args.seed)
    for n in cores:
        got = b.set_cores(n)["active_cores"]
        if got != n:
            print(f"warning: asked for {n} cores, board reports {got} (switches SW3-0 must be 0)")
        tot_h = tot_c = 0
        tot_wall = 0.0
        for j in range(args.jobs):
            ch = bytes(rnd.getrandbits(8) for _ in range(P.CHALLENGE_LEN))
            t0 = time.monotonic()
            res = b.solve(ch, args.difficulty)
            wall = time.monotonic() - t0
            if res["status"] == P.RES_FOUND and not P.meets(ch, res["nonce"], args.difficulty):
                raise SystemExit(f"WRONG ANSWER from board: nonce {res['nonce']}")
            tot_h += res["hashes"]; tot_c += res["cycles"]; tot_wall += wall
        rate = tot_h / (tot_c / (info["clk_mhz"] * 1e6)) / 1e6
        wall_rate = tot_h / tot_wall / 1e6
        print(f"{got} cores: {rate:7.2f} MH/s on chip, {wall_rate:7.2f} MH/s end to end, "
              f"{tot_wall / args.jobs * 1e3:8.1f} ms/job (all {args.jobs} answers verified)")
        rows.append((got, rate, wall_rate, tot_wall / args.jobs))
    b.set_cores(0)
    if args.csv:
        with open(args.csv, "w") as f:
            f.write("cores,mhs_chip,mhs_end_to_end,ms_per_job\n")
            for r in rows:
                f.write(f"{r[0]},{r[1]:.4f},{r[2]:.4f},{r[3] * 1e3:.2f}\n")
        print(f"wrote {args.csv}")
    if args.plot:
        plot(rows, args.plot, args.difficulty)


def plot(rows, path, difficulty):
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        print("matplotlib not installed; skipping plot")
        return
    xs = [r[0] for r in rows]
    fig, ax = plt.subplots(figsize=(6, 4))
    ax.plot(xs, [r[1] for r in rows], "o-", label="on chip")
    ax.plot(xs, [r[2] for r in rows], "s--", label="end to end")
    ax.plot(xs, [rows[0][1] / rows[0][0] * x for x in xs], ":", color="gray", label="ideal linear")
    ax.set_xlabel("active SHA-256 cores")
    ax.set_ylabel("hash rate (MH/s)")
    ax.set_title(f"Basys 3 proof-of-work, difficulty {difficulty}")
    ax.set_xticks(xs)
    ax.grid(alpha=0.3)
    ax.legend()
    fig.tight_layout()
    fig.savefig(path, dpi=150)
    print(f"wrote {path}")


def cmd_cpu(args):
    """Single-thread CPU baseline using the same search as the hardware."""
    rnd = random.Random(args.seed)
    tot_h = 0
    t0 = time.perf_counter()
    for _ in range(args.jobs):
        ch = bytes(rnd.getrandbits(8) for _ in range(P.CHALLENGE_LEN))
        need = args.difficulty
        h = hashlib.sha256(ch)                  # midstate: hash the challenge once
        n = 0
        while True:
            hh = h.copy()
            hh.update(struct.pack(">I", n))
            if 256 - int.from_bytes(hh.digest(), "big").bit_length() >= need:
                break
            n += 1
        tot_h += n + 1
    dt = time.perf_counter() - t0
    print(f"Python hashlib, 1 thread: {tot_h / dt / 1e6:.3f} MH/s ({tot_h:,} hashes in {dt:.2f} s)")
    print("For an optimized baseline build host/cpu_pow.c (see README).")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", help="serial device, e.g. /dev/ttyUSB1")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--udp", help="board IP address[:port] (default port 5005)")
    ap.add_argument("--bt", metavar="ADDR",
                    help="Pmod BT2 Bluetooth address, e.g. 00:06:66:AB:CD:EF (Bluetooth build)")
    ap.add_argument("-v", "--verbose", action="store_true", help="print raw frames")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("info").set_defaults(fn=cmd_info)
    sub.add_parser("cancel").set_defaults(fn=cmd_cancel)
    sub.add_parser("monitor").set_defaults(fn=cmd_monitor)
    d = sub.add_parser("discover")
    d.add_argument("--broadcast", default="255.255.255.255")
    d.set_defaults(fn=cmd_discover)

    s = sub.add_parser("solve")
    s.add_argument("-d", "--difficulty", type=int, required=True)
    g = s.add_mutually_exclusive_group()
    g.add_argument("--text", help="challenge text (up to 51 bytes, zero padded)")
    g.add_argument("--challenge", help="challenge as hex")
    g.add_argument("--random", action="store_true", help="random challenge (default)")
    s.add_argument("--start", type=lambda x: int(x, 0), default=0)
    s.add_argument("--end", type=lambda x: int(x, 0), default=0xFFFFFFFF)
    s.add_argument("--cores", type=int, help="active cores (0 = all; switches override)")
    s.add_argument("--timeout", type=float, default=None)
    s.set_defaults(fn=cmd_solve)

    b = sub.add_parser("bench")
    b.add_argument("-d", "--difficulty", type=int, default=20)
    b.add_argument("-n", "--jobs", type=int, default=10)
    b.add_argument("--cores", help="comma-separated core counts, e.g. 1,2,4,8")
    b.add_argument("--seed", type=int, default=1)
    b.add_argument("--csv")
    b.add_argument("--plot")
    b.set_defaults(fn=cmd_bench)

    c = sub.add_parser("cpu")
    c.add_argument("-d", "--difficulty", type=int, default=20)
    c.add_argument("-n", "--jobs", type=int, default=5)
    c.add_argument("--seed", type=int, default=1)
    c.set_defaults(fn=cmd_cpu)

    args = ap.parse_args()
    try:
        args.fn(args)
    except BoardError as e:
        raise SystemExit(f"error: {e}")


if __name__ == "__main__":
    main()
