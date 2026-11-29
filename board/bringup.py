# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
"""Bring-up checks for a new chip: the host port, the clock, every engine's program memory,
mailbox, debugger and pins, a start and a stop of all four engines in one cycle, and a UART
through one wire.

On the demo board, with pemu.py, tt_board.py, bringup.py and build/fw/*.hex copied to it
(README.md in this directory):
    import bringup
    bringup.main()               # bringup.main(jumper=True) with a wire from uo[0] to ui[3]
Against the simulated chip: sim_test.sh.

Each check prints PASS or FAIL and what it saw. Only the last one needs a wire.
"""
from pemu import CHIP_ID, Pemu, read_hex

UO_PINS = 0x7F  # uo[7] is the host port's MISO


class Checks:
    def __init__(self, board, fw):
        self.b = board
        self.c = Pemu(board)
        self.fw = fw
        self.passed = 0
        self.failed = []

    def check(self, name, ok, detail):
        print("%s %s: %s" % ("PASS" if ok else "FAIL", name, detail))
        if ok:
            self.passed += 1
        else:
            self.failed.append(name)

    def program(self, name):
        return read_hex(self.fw + "/" + name + ".hex")

    def idle(self):
        """Every engine stopped and every pin given back."""
        c = self.c
        c.run(0)
        for p in range(15):
            c.release(p)

    # ---- the checks

    def host_port(self):
        c = self.c
        c.reset()
        i = c.chip_id()
        self.check("host port", i == CHIP_ID, "chip id %04x (%04x expected)" % (i, CHIP_ID))
        if i != CHIP_ID:
            return False
        run, owners = c.running(), c.owners()
        self.check("after reset", run == 0 and owners == [0] * 15,
                   "engines running %x, pin owners %s (all 0 expected)" % (run, hexs(owners)))
        return True

    def clock(self, ms):
        c, b = self.c, self.b
        t0 = c.time()
        u0 = b.ticks_us()
        b.sleep_us(ms * 1000)
        t1 = c.time()
        u1 = b.ticks_us()
        mhz = ((t1 - t0) & 0xFFFFFFFF) / b.ticks_diff(u1, u0)
        want = b.clock_hz / 1e6
        self.check("clock", abs(mhz - want) < 0.02 * want,
                   "the cycle counter runs at %.3f MHz (the board makes %.3f)" % (mhz, want))

    def program_memory(self, words):
        c, b = self.c, self.b
        wrong = 0
        u0 = b.ticks_us()
        for e in range(4):
            pattern = [(k * 0x9E37 + e * 0x3C5A + 0x1234) & 0xFFFF for k in range(words)]
            for p in (pattern, [w ^ 0xFFFF for w in pattern]):
                c.load(e, p)
                got = c.program(e, words)
                wrong += sum(1 for k in range(words) if got[k] != p[k])
        ms = b.ticks_diff(b.ticks_us(), u0) / 1000
        self.check("program memory", wrong == 0,
                   "4 engines x %d words, a pattern and its inverse, %d wrong (%.0f ms)" % (words, wrong, ms))

    def mailboxes(self):
        c = self.c
        echo = self.program("echo")
        for e in range(4):
            c.load(e, echo)
            c.run(1 << e)
            sent = [1, 0x1233, 0xFFFF]
            got = []
            for w in sent:
                c.send(e, w)
                got += c.receive_n(e, 1)
            c.run(0)
            want = [(w + 1) & 0xFFFF for w in sent]
            self.check("engine %d runs, mailbox both ways" % e, got == want,
                       "echo.s answered %s to %s" % (hexs(got), hexs(sent)))

    def debugger(self):
        c = self.c
        echo = self.program("echo")  # pull r0 (pc 0), addi r0, 1, push r0 (pc 2), jmp 0
        for e in range(4):
            c.load(e, echo)
            c.run(1 << e)
            c.breakpoint(e, 2)
            c.send(e, 0x41)
            stopped, by_bp = c.stopped()
            pc0 = c.status(e).pc
            r0 = c.regs(e)[0]
            c.set_reg(e, 0, 0xBEEF)
            c.breakpoint(e, 2, on=False)
            c.step(1 << e)  # the push, with the value the host wrote
            pc1 = c.status(e).pc
            got = c.receive_n(e, 1)
            c.resume(1 << e)
            c.send(e, 7)
            after = c.receive_n(e, 1)
            c.run(0)
            ok = (stopped == 1 << e and by_bp == 1 << e and pc0 == 2 and r0 == 0x42
                  and pc1 == 3 and got == [0xBEEF] and after == [8])
            self.check("engine %d debugger" % e, ok,
                       "breakpoint at pc 2: stopped %x, by the breakpoint %x, pc %d, r0 %x; r0 set "
                       "to beef, one step: pc %d, pushed %s; resumed: 7 -> %s"
                       % (stopped, by_bp, pc0, r0, pc1, hexs(got), hexs(after)))

    def same_cycle(self):
        c, b = self.c, self.b
        count = self.program("count")
        for e in range(4):
            c.load(e, count)
        c.run(0xF)  # one write starts all four
        b.sleep_us(100)
        c.stop(0xF)  # one write stops all four
        stopped, _ = c.stopped()
        counts = [c.regs(e)[1] for e in range(4)]
        c.run(0)
        same = all(n == counts[0] for n in counts) and counts[0] > 0
        self.check("one start and one stop for four engines", stopped == 0xF and same,
                   "stopped %x, the four counts %s" % (stopped, hexs(counts)))

    def pins_out(self):
        c, b = self.c, self.b
        b.uio_drive(0, 0)
        pins = self.program("pins")
        vectors = [0, 0x7FFF] + [1 << k for k in range(15)]
        for e in range(4):
            c.load(e, pins)
            for p in range(15):
                c.own(p, e)
            c.run(1 << e)
            wrong = []
            for v in vectors:
                c.send(e, v)
                c.receive_n(e, 2)
                uo, uio = b.uo() & UO_PINS, b.uio()
                if uo != v >> 8 or uio != v & 0xFF:
                    wrong.append("%04x: uo %02x uio %02x" % (v, uo, uio))
            self.idle()
            self.check("engine %d drives every pin" % e, not wrong,
                       "%d patterns on uo[0..6] and uio[0..7]%s" % (len(vectors), first(wrong)))

    def pins_in(self):
        c, b = self.c, self.b
        pins = self.program("pins")
        self.idle()
        for e in range(4):
            c.load(e, pins)
        c.run(0xF)  # no pin given to any engine, so the board can drive the uio pins
        vectors = [(0, 0), (0xF8, 0xFF)] + [(1 << k, 0) for k in range(3, 8)] + [(0, 1 << k) for k in range(8)]
        wrong = []
        for ui, uio in vectors:
            b.ui(ui, ~ui & 0xF8)
            b.uio_drive(uio, 0xFF)
            for e in range(4):
                c.send(e, 0)
                got = c.receive_n(e, 2)
                if len(got) != 2 or got[0] & 0xF8 != ui or got[1] != uio:
                    wrong.append("engine %d read %s for ui %02x uio %02x" % (e, hexs(got), ui, uio))
        b.ui(0, 0xF8)
        b.uio_drive(0, 0)
        self.idle()
        self.check("every engine reads every input", not wrong,
                   "%d patterns on ui[3..7] and uio[0..7]%s" % (len(vectors), first(wrong)))

    def uart(self):
        c, b = self.c, self.b
        b.jumper("uo0", "ui3")
        c.load(1, self.program("uart"))
        c.own(8, 1)  # uo[0], TX
        c.run(1 << 1)
        c.send(1, 0x8000 | 434)  # 115200 baud at 50 MHz: 434 + 7/256 cycles a bit
        c.send(1, 0x4000 | 7)
        sent = [0x55, 0x00, 0xFF, 0xA5, 0x3C]
        got = []
        for x in sent:
            c.send(1, x)
            got += c.receive_n(1, 1)
        self.idle()
        self.check("UART through a wire from uo[0] to ui[3]", got == sent,
                   "uart.s at 115200 baud sent %s, read back %s" % (hexs(sent), hexs(got)))


def hexs(words):
    return " ".join("%x" % w for w in words)


def first(wrong):
    """The first few mismatches, and how many there were."""
    if not wrong:
        return ""
    return "; %d wrong, first: %s" % (len(wrong), ", ".join(wrong[:3]))


def run(board, fw="fw", words=256, clock_ms=200, jumper=False):
    k = Checks(board, fw)
    if not k.host_port():
        print("the host port does not answer, so nothing else can be checked: look at the clock, "
              "rst_n, the design selection and ui[0..2] / uo[7]")
        return len(k.failed)
    k.idle()
    k.clock(clock_ms)
    k.program_memory(words)
    k.mailboxes()
    k.debugger()
    k.same_cycle()
    k.pins_out()
    k.pins_in()
    if jumper:
        k.uart()
    print("%d passed, %d failed%s" % (k.passed, len(k.failed), ": " + ", ".join(k.failed) if k.failed else ""))
    return len(k.failed)


def main(jumper=False):
    from tt_board import TTBoard

    return run(TTBoard(), jumper=jumper)
