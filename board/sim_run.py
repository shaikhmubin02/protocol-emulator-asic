# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
"""bringup.py against `pemu_sim board`: sim_run.py <port> <cycles per pin access> [PIN=0|1 ...]
Each PIN=level is a stuck pin (a fault the checks should find), e.g. uio5=1."""
import sys

import bringup
from sim_board import SimBoard

board = SimBoard(port=int(sys.argv[1]), cycles_per_access=int(sys.argv[2]))
for fault in sys.argv[3:]:
    pin, level = fault.split("=")
    board.cmd("f %s %s" % (pin, level))
    print("fault: %s stuck at %s" % (pin, level))
failed = bringup.run(board, fw="build/fw", clock_ms=2, jumper=True)
print("uio pads driven from both sides: %d cycles" % board.contention())
board.close()
sys.exit(1 if failed else 0)
