#!/usr/bin/env bash
# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
#
# Timed gate-level simulation: the cocotb tests on the signed-off netlist, with the delays the
# sign-off timing analysis wrote for one corner. Icarus Verilog (13) runs it; loading the SDF
# takes it about half an hour, then it simulates about 300 cycles a second.
#
#   python3 scripts/timing_sim/fetch_sdf.py <owner/repo> <gds run id> gds   # once
#   bash scripts/timing_sim/run.sh gds/runs/wokwi typ                        # every test at 50 MHz
#   bash scripts/timing_sim/run.sh gds/runs/wokwi slow COCOTB_TEST_FILTER=test_clock_sweep \
#        SWEEP_PS=24000,22000,20000                        # the two sweep tests at three clocks
#
# Corners: typ (1.20 V, 25 C), slow (1.08 V, 125 C), fast (1.32 V, -40 C). Further arguments go
# to make: CLOCK_PS sets the clock of every test; SWEEP_PS runs the four-protocol test and the
# debugger test once per period (SWEEP_DEBUG_PS gives the debugger test its own list). With an
# SDF loaded, test_sdf_delays also measures an SRAM read in the running simulation and checks it
# against the file. Needs PDK_ROOT (as for `make GATES=yes`).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
runs=$(cd "$1" && pwd)
corner=$2
shift 2
case $corner in
  typ) c=nom_typ_1p20V_25C ;; slow) c=nom_slow_1p08V_125C ;; fast) c=nom_fast_1p32V_m40C ;;
  *) echo "corner: typ, slow or fast" >&2; exit 2 ;;
esac
mkdir -p "$here/../../test/sim_build/timing"
out=$(cd "$here/../../test/sim_build/timing" && pwd)
nl=$(ls "$runs"/final/nl/*.nl.v)
python3 "$here/icarus_sdf.py" "$nl" "$runs"/final/sdf/$c/*.sdf "$out/netlist.v" "$out/$corner.sdf"
cd "$here/../../test"
make GATES=yes GL_NETLIST="$out/netlist.v" SDF="$out/$corner.sdf" "$@"
