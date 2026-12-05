#!/usr/bin/env bash
# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
#
# Power from switching activity: the four-protocol cocotb test (SPI, UART, I2C and 1-Wire on the
# four engines at once) on the signed-off gate-level netlist, its waveform cut from when the
# engines start driving pins to the end, and OpenSTA's report_power with the sign-off parasitics
# at the typical corner, 50 MHz.
#
#   bash scripts/power/run.sh <the gds run's tt_submission directory>
#
# Needs PDK_ROOT (as for `make GATES=yes`), fst2vcd (GTKWave) and OpenSTA (`sta` on the PATH, or
# STA=<path>). The simulation takes about 4 minutes and the VCD about 1 GB (in a temporary
# directory, removed at the end).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
export SUB=$(cd "$1" && pwd)
STA=${STA:-sta}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$here/../../test"
cp "$SUB"/*.v gate_level_netlist.v
make GATES=yes COCOTB_TEST_FILTER=test_four_protocols_at_once
export VCD=$tmp/run.vcd
fst2vcd -f tb.fst | python3 "$here/vcd_window.py" > "$VCD"
"$STA" -no_init -no_splash -exit "$here/power.tcl"
