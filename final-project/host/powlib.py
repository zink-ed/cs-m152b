"""Shared definitions for the Basys 3 proof-of-work accelerator.

Used by the Linux client, the testbench vector generators and the checkers,
so the hardware, firmware and host all agree on one reference.

Puzzle: find a 32-bit nonce such that
    SHA-256(challenge || nonce_be32)
has at least `difficulty` leading zero bits. The challenge is exactly 51
bytes, so the message is 55 bytes and fits in one 512-bit SHA-256 block.

Search order (what the hardware returns): the smallest nonce >= nonce_start
that satisfies the difficulty, as long as it is <= nonce_end.
"""

import hashlib
import struct

CHALLENGE_LEN = 51
MAX_DIFFICULTY = 64          # the comparator checks the top 64 digest bits

SYNC_HOST = 0xA5             # host -> board
SYNC_BOARD = 0x5A            # board -> host

# host -> board
T_SUBMIT = 0x01
T_CANCEL = 0x02
T_INFO = 0x03
T_GET_RESULT = 0x04
T_SET_CORES = 0x05          # payload: 1 byte, 0 = all; answered with INFO
# board -> host
T_ACK = 0x81
T_RESULT = 0x82
T_INFO_RESP = 0x83
T_STATUS = 0x84
T_LOG = 0x85                # firmware text log (UART only)
T_ERROR = 0x8F

ACK_ACCEPTED, ACK_DUPLICATE, ACK_BUSY, ACK_BAD_LEN = 0, 1, 2, 3
RES_FOUND, RES_EXHAUSTED, RES_ABORTED = 1, 2, 3
ERR_CHECKSUM, ERR_TYPE, ERR_LENGTH = 1, 2, 3

RESULT_NAMES = {RES_FOUND: "found", RES_EXHAUSTED: "exhausted", RES_ABORTED: "aborted"}
ACK_NAMES = {ACK_ACCEPTED: "accepted", ACK_DUPLICATE: "duplicate",
             ACK_BUSY: "busy", ACK_BAD_LEN: "bad length"}


# ---------------------------------------------------------------- hashing

def pow_message(challenge: bytes, nonce: int) -> bytes:
    assert len(challenge) == CHALLENGE_LEN
    return challenge + struct.pack(">I", nonce & 0xFFFFFFFF)


def pow_digest(challenge: bytes, nonce: int) -> bytes:
    return hashlib.sha256(pow_message(challenge, nonce)).digest()


def leading_zero_bits(digest: bytes) -> int:
    n = int.from_bytes(digest, "big")
    return 256 - n.bit_length()


def meets(challenge: bytes, nonce: int, difficulty: int) -> bool:
    d = min(difficulty, MAX_DIFFICULTY)
    return leading_zero_bits(pow_digest(challenge, nonce)) >= d


def reference_search(challenge, difficulty, nonce_start, nonce_end, active_cores=1):
    """What the hardware should return: (status, nonce, hashes_tried).

    The engine tests nonces in batches of `active_cores`; a batch is only
    partially valid at the end of the range. hashes_tried counts every valid
    nonce in every batch run, including the batch that found the answer.
    """
    m = active_cores
    base = nonce_start
    hashes = 0
    while True:
        valid = [base + i for i in range(m) if base + i <= nonce_end]
        hashes += len(valid)
        for n in valid:
            if meets(challenge, n, difficulty):
                return RES_FOUND, n, hashes
        if base + m > nonce_end:
            return RES_EXHAUSTED, 0, hashes
        base += m


def sha256_pad(msg: bytes) -> bytes:
    ml = len(msg) * 8
    msg = msg + b"\x80"
    while len(msg) % 64 != 56:
        msg += b"\x00"
    return msg + struct.pack(">Q", ml)


# ---------------------------------------------------------------- framing

def checksum(body: bytes) -> int:
    c = 0
    for b in body:
        c ^= b
    return c


def frame(ftype: int, payload: bytes = b"", sync: int = SYNC_HOST) -> bytes:
    body = bytes([ftype, len(payload)]) + payload
    return bytes([sync]) + body + bytes([checksum(body)])


def submit_frame(job_id, challenge, difficulty, nonce_start=0, nonce_end=0xFFFFFFFF):
    payload = struct.pack(">IBII", job_id, difficulty, nonce_start, nonce_end) + challenge
    assert len(payload) == 64
    return frame(T_SUBMIT, payload)


def cancel_frame():
    return frame(T_CANCEL)


def info_frame():
    return frame(T_INFO)


def get_result_frame():
    return frame(T_GET_RESULT)


def set_cores_frame(n):
    return frame(T_SET_CORES, bytes([n & 0xFF]))


class FrameParser:
    """Incremental parser for board -> host frames."""

    def __init__(self, sync=SYNC_BOARD):
        self.sync = sync
        self.buf = bytearray()

    def feed(self, data: bytes):
        self.buf += data
        out = []
        while True:
            i = self.buf.find(bytes([self.sync]))
            if i < 0:
                self.buf.clear()
                return out
            del self.buf[:i]
            if len(self.buf) < 3:
                return out
            ln = self.buf[2]
            if len(self.buf) < 4 + ln:
                return out
            body = bytes(self.buf[1:3 + ln])
            chk = self.buf[3 + ln]
            if checksum(body) == chk:
                out.append(decode(body[0], body[2:]))
                del self.buf[:4 + ln]
            else:
                del self.buf[:1]      # bad frame: resync on the next sync byte


def decode(ftype, p):
    if ftype == T_ACK and len(p) == 5:
        job, code = struct.unpack(">IB", p)
        return {"type": "ack", "job_id": job, "code": code}
    if ftype == T_RESULT and len(p) == 25:
        job, st, nonce, hashes, cycles = struct.unpack(">IBIQQ", p)
        return {"type": "result", "job_id": job, "status": st, "nonce": nonce,
                "hashes": hashes, "cycles": cycles}
    if ftype == T_INFO_RESP and len(p) >= 6:
        ver, cores, active, mhz, flags, maxd = p[:6]
        info = {"type": "info", "version": ver, "num_cores": cores,
                "active_cores": active, "clk_mhz": mhz, "flags": flags,
                "max_difficulty": maxd}
        if len(p) >= 10:                     # firmware builds also report their IP
            info["ip"] = ".".join(str(b) for b in p[6:10])
        return info
    if ftype == T_LOG:
        return {"type": "log", "text": p.decode("utf-8", "replace")}
    if ftype == T_STATUS and len(p) == 5:
        job, st = struct.unpack(">IB", p)
        return {"type": "status", "job_id": job, "busy": bool(st)}
    if ftype == T_ERROR and len(p) == 1:
        return {"type": "error", "code": p[0]}
    return {"type": "unknown", "ftype": ftype, "payload": p.hex()}
