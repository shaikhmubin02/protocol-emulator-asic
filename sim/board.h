// SPDX-FileCopyrightText: © 2026 Mubin
// SPDX-License-Identifier: Apache-2.0
//
// pemu_sim board: the chip's pins as the demo board's processor sees them, over TCP, so that the
// host code in board/ (MicroPython) runs against the simulated chip unchanged. See board.cpp.
#pragma once

namespace board {
int serve(int port);
}
