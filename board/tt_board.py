# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
"""The chip's pins on the Tiny Tapeout demo board (RP2350), for pemu.py.

Uses the board's MicroPython SDK (ttboard) to select the design, run its clock and reset it,
and the RP2350's SIO registers for the pins the host port toggles, which is several times faster
than going through Pin objects. On this board ui_in[0..7] are GPIO 17-24, uio[0..7] GPIO 25-32
and uo_out[0..7] GPIO 33-40 (the SDK's pin map for the RP2350 demo board).

Written from the SDK's source (tt-micropython-firmware v3.1.1); I have not run it on a board yet.
"""
import time

from machine import Pin, mem32

_SIO = 0xD0000000
_GPIO_IN = _SIO + 0x004  # GPIO 0-31
_GPIO_HI_IN = _SIO + 0x008  # GPIO 32-47
_OUT_SET = _SIO + 0x018
_OUT_CLR = _SIO + 0x020
_UI0 = 17


class TTBoard:
    def __init__(self, project="tt_um_shaikhmubin02_pemu", clock_hz=50000000):
        from ttboard.demoboard import DemoBoard
        from ttboard.mode import RPMode

        tt = DemoBoard.get()
        # AttributeError if the design is not in the SDK's index for this shuttle
        if not getattr(tt.shuttle, project).enable():
            raise RuntimeError("the SDK would not enable %s" % project)
        if tt.mode != RPMode.ASIC_RP_CONTROL:  # setting it again would redo the SDK's pin setup
            tt.mode = RPMode.ASIC_RP_CONTROL  # the RP2350 drives ui_in
        tt.uio_oe_pico.value = 0  # and leaves every uio pin to the chip
        tt.ui_in.value = 0b010  # the host port idle: CSn high
        tt.clock_project_PWM(clock_hz)
        self.tt = tt
        self.clock_hz = clock_hz

    # ---- the interface pemu.py needs

    def ui(self, set_mask, clr_mask):
        mem32[_OUT_SET] = set_mask << _UI0
        mem32[_OUT_CLR] = clr_mask << _UI0

    def uo(self):
        return (mem32[_GPIO_HI_IN] >> 1) & 0xFF

    def uio(self):
        return ((mem32[_GPIO_IN] >> 25) & 0x7F) | ((mem32[_GPIO_HI_IN] & 1) << 7)

    def uio_drive(self, value, mask):
        self.tt.uio_in.value = value
        self.tt.uio_oe_pico.value = mask

    def reset(self, low):
        self.tt.reset_project(low)

    def sleep_us(self, us):
        time.sleep_us(us)

    def ticks_us(self):
        return time.ticks_us()

    def ticks_diff(self, a, b):
        return time.ticks_diff(a, b)

    # ---- the board around the chip

    def release_ui(self, mask):
        """Stop driving these ui pins, for a wire from a chip output on the Pmod headers."""
        for k in range(8):
            if mask & (1 << k):
                Pin(_UI0 + k, Pin.IN)

    def jumper(self, src, dst):
        """On the board a jumper is a wire: let go of the input it drives, and say which."""
        if dst.startswith("ui") and not dst.startswith("uio"):
            self.release_ui(1 << int(dst[2:]))
        print("needs a wire from %s to %s" % (src, dst))
