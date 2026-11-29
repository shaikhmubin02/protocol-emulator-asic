# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
"""The simulated chip's pins, for the same host code that runs on the demo board.

`pemu_sim board` (sim/) runs the chip's RTL, or the signed-off gate-level netlist, under
Verilator and serves its pins over TCP, as the demo board's processor sees them. The chip's
clock keeps running: every pin access takes simulated time, one microsecond by default, and
sleep_us lets that much simulated time pass. Works in MicroPython (unix port) and in Python.
"""
import socket


class SimBoard:
    clock_hz = 50000000

    def __init__(self, host="127.0.0.1", port=3336, cycles_per_access=50):
        s = socket.socket()
        s.connect(socket.getaddrinfo(host, port)[0][-1])
        self.sock = s
        self.f = s.makefile("rwb", 0)
        self.state = None
        self.fresh = False
        self.ui_value = 0b010  # CSn high, as the server starts
        self.ui_oe = 0xFF
        self.cmd("k %d" % cycles_per_access)

    def cmd(self, line):
        self.f.write((line + "\n").encode())
        reply = self.f.readline().decode().split()
        if not reply or reply[0] == "error:":
            raise ValueError("pemu_sim board: %s -> %s" % (line, " ".join(reply)))
        self.state = reply
        self.fresh = True
        return reply

    def _get(self, k):
        # the state that came back with the last command, once; after that, ask again
        if not self.fresh:
            self.cmd("s")
        self.fresh = False
        return int(self.state[k], 16)

    # ---- the interface pemu.py needs

    def ui(self, set_mask, clr_mask):
        self.ui_value = (self.ui_value | set_mask) & ~clr_mask & 0xFF
        self.cmd("u %02x" % self.ui_value)

    def uo(self):
        return self._get(0)

    def uio(self):
        return self._get(3)

    def uio_drive(self, value, mask):
        self.cmd("b %02x %02x" % (value & 0xFF, mask & 0xFF))

    def reset(self, low):
        self.cmd("r %d" % (0 if low else 1))

    def sleep_us(self, us):
        self.cmd("w %d" % (us * self.clock_hz // 1000000))

    def ticks_us(self):
        if not self.fresh:
            self.cmd("s")
        self.fresh = False
        return int(self.state[5]) * 1000000 // self.clock_hz

    def ticks_diff(self, a, b):
        return a - b

    # ---- the board around the chip

    def release_ui(self, mask):
        """Stop driving these ui pins (a jumper drives them)."""
        self.ui_oe &= ~mask & 0xFF
        self.cmd("U %02x" % self.ui_oe)

    def jumper(self, src, dst):
        """A wire from a chip output to an input, e.g. jumper("uo0", "ui3"). On the real board
        this is a wire on the Pmod headers, and the processor must let go of the input pin."""
        if dst.startswith("ui") and not dst.startswith("uio"):
            self.release_ui(1 << int(dst[2:]))
        self.cmd("j %s %s" % (src, dst))

    def contention(self):
        """Cycles in which the chip and the board both drove a uio pad."""
        self.cmd("s")
        return int(self.state[6])

    def close(self):
        try:
            self.f.write(b"q\n")
        except OSError:
            pass
        self.sock.close()
