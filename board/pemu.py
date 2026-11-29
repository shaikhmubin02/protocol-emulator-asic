# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
"""The chip's host port, for MicroPython on the demo board and for Python on a PC.

The host port is SPI mode 0 on ui[0] (SCK), ui[1] (CSn) and ui[2] (MOSI), with MISO on uo[7].
A frame is a command byte (0x02 write, 0x03 read), a 16-bit address, then 16-bit words, MSB
first; a read has one dummy byte before its words. Address bits [15:14] pick the engine and
[13:12] the region (docs/info.md has the map).

This module only needs a board object with these methods (tt_board.py for the demo board,
sim_board.py for the simulated chip):
    ui(set_mask, clr_mask)   raise and lower ui_in pins
    uo()                     the uo_out pins as a byte
    uio()                    the uio pads as a byte
    uio_drive(value, mask)   drive the uio pins in mask (the others are left to the chip)
    reset(low)               hold rst_n low (True) or let it go (False)
    sleep_us(us), ticks_us(), ticks_diff(a, b)   wait, read and subtract a microsecond timer
"""

SCK = 1
CSN = 2
MOSI = 4

PROGRAM = 0
CONFIG = 1
ENGINE = 2
CHIP = 3

CHIP_ID = 0x5045


def addr(engine, region, offset):
    return (engine << 14) | (region << 12) | offset


def read_hex(path):
    """A program as hw/_build/default/bin/asm.exe prints it: one hex word a line."""
    with open(path) as f:
        return [int(w, 16) for w in f.read().split()]


class Status:
    """An engine's status word (region 2, offset 0)."""

    def __init__(self, w):
        self.word = w
        self.pc = w & 0xFF
        self.halted = (w >> 8) & 1
        self.running = (w >> 9) & 1
        self.inbox = (w >> 10) & 3
        self.outbox = (w >> 12) & 3
        self.bit_engine = (w >> 14) & 1
        self.stopped = (w >> 15) & 1


class Pemu:
    def __init__(self, board):
        self.board = board
        board.ui(CSN, SCK | MOSI)

    def reset(self):
        """Hold rst_n low for a while with the host port idle, then let it go."""
        b = self.board
        b.ui(CSN, SCK | MOSI)
        b.reset(True)
        b.sleep_us(10)
        b.reset(False)
        b.sleep_us(10)

    # ---- frames

    def transfer(self, data):
        """One frame: CSn low, the bytes out on MOSI while the same number come in on MISO."""
        ui = self.board.ui
        uo = self.board.uo
        got = bytearray(len(data))
        ui(0, CSN)
        for i in range(len(data)):
            b = data[i]
            r = 0
            for k in range(7, -1, -1):
                # SCK low and the next bit on MOSI; the chip has shifted MISO on SCK falling
                if (b >> k) & 1:
                    ui(MOSI, SCK)
                else:
                    ui(0, SCK | MOSI)
                r = (r << 1) | (uo() >> 7)
                ui(SCK, 0)
            got[i] = r
        ui(0, SCK)
        ui(CSN, 0)
        return got

    def write(self, a, words):
        d = bytearray(3 + 2 * len(words))
        d[0] = 0x02
        d[1] = a >> 8
        d[2] = a & 0xFF
        for i in range(len(words)):
            d[3 + 2 * i] = (words[i] >> 8) & 0xFF
            d[4 + 2 * i] = words[i] & 0xFF
        self.transfer(d)

    def read(self, a, n=1):
        """n words from address a up. In the mailbox range a read takes the words out."""
        d = bytearray(4 + 2 * n)
        d[0] = 0x03
        d[1] = a >> 8
        d[2] = a & 0xFF
        g = self.transfer(d)
        return [(g[4 + 2 * i] << 8) | g[5 + 2 * i] for i in range(n)]

    # ---- the chip

    def chip_id(self):
        return self.read(addr(0, CHIP, 0x20))[0]

    def time(self):
        """The 32-bit cycle counter. Its halves are read one at a time, so read the high half
        on both sides of the low one and try again if it moved."""
        while True:
            hi = self.read(addr(0, CHIP, 0x13))[0]
            lo = self.read(addr(0, CHIP, 0x12))[0]
            if self.read(addr(0, CHIP, 0x13))[0] == hi:
                return (hi << 16) | lo

    def flags(self):
        return self.read(addr(0, CHIP, 0x11))[0]

    def own(self, pin, engine):
        """Give pin 0-14 (uio[0..7], then uo[0..6]) to an engine."""
        self.write(addr(0, CHIP, pin), [4 | engine])

    def release(self, pin):
        self.write(addr(0, CHIP, pin), [0])

    def owners(self):
        return self.read(addr(0, CHIP, 0), 15)

    def run(self, mask):
        """One write starts or stops engines together (one bit per engine). An engine whose bit
        is 0 sits in reset; its program and configuration are kept."""
        self.write(addr(0, CHIP, 0x10), [mask])

    def running(self):
        return self.read(addr(0, CHIP, 0x10))[0]

    # ---- one engine

    def load(self, engine, program):
        """Write program memory from address 0 (only while the engine's run bit is 0)."""
        self.write(addr(engine, PROGRAM, 0), program)

    def program(self, engine, n, start=0):
        return self.read(addr(engine, PROGRAM, start), n)

    def configure(self, engine, fabric=(), poly=None, init=None):
        """The fabric's 8 element words and the CRC polynomial and start value: 32-bit words,
        written low half then high half (write only). A program that uses the fabric or the CRC
        unit needs all 10 written before it starts."""
        words = list(enumerate(fabric))
        if poly is not None:
            words.append((16, poly))
        if init is not None:
            words.append((17, init))
        for k, w in words:
            self.write(addr(engine, CONFIG, 2 * k), [w & 0xFFFF, (w >> 16) & 0xFFFF])

    def status(self, engine):
        return Status(self.read(addr(engine, ENGINE, 0))[0])

    def _waited(self, t0, timeout_us):
        b = self.board
        return b.ticks_diff(b.ticks_us(), t0) > timeout_us

    def send(self, engine, word, timeout_us=20000):
        """Put a word in an engine's inbox once it has room (a write to a full inbox is dropped)."""
        t0 = self.board.ticks_us()
        while True:
            if self.status(engine).inbox < 2:
                self.write(addr(engine, ENGINE, 0x80), [word])
                return True
            if self._waited(t0, timeout_us):
                return False

    def receive(self, engine):
        """Whatever is waiting in an engine's outbox (reading an empty one means nothing)."""
        n = self.status(engine).outbox
        return self.read(addr(engine, ENGINE, 0x80), n) if n else []

    def receive_n(self, engine, n, timeout_us=20000):
        """n words from an engine, or what came before the timeout."""
        got = []
        t0 = self.board.ticks_us()
        while True:
            got += self.receive(engine)
            if len(got) >= n or self._waited(t0, timeout_us):
                return got

    # ---- debugging (docs/info.md, "Debugging on the chip")

    def stop(self, mask):
        self.write(addr(0, CHIP, 0x14), [mask & 0xF])

    def resume(self, mask):
        self.write(addr(0, CHIP, 0x14), [(mask & 0xF) << 4])

    def step(self, mask):
        self.write(addr(0, CHIP, 0x14), [(mask & 0xF) << 8])

    def stopped(self):
        """(engines stopped, engines stopped by a breakpoint), one bit per engine."""
        w = self.read(addr(0, CHIP, 0x14))[0]
        return w & 0xF, (w >> 4) & 0xF

    def breakpoint(self, engine, pc, on=True, join=False):
        """Stop the engine when it reaches pc; with join, a stop of any other engine by its
        breakpoint stops this one in the same cycle too."""
        self.write(addr(engine, ENGINE, 1), [(pc & 0xFF) | (on << 8) | (join << 9)])

    def set_pc(self, engine, pc):
        self.write(addr(engine, ENGINE, 0), [pc])

    def regs(self, engine):
        return self.read(addr(engine, ENGINE, 0x10), 8)

    def set_reg(self, engine, r, value):
        """Only while the engine is stopped."""
        self.write(addr(engine, ENGINE, 0x10 + r), [value])
