#!/usr/bin/env bash
# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
#
# The bring-up checks (bringup.py) against the simulated chip: the same host code that runs on
# the demo board, with sim_board.py in place of tt_board.py, bit-banging the host port pin by pin.
#   bash board/sim_test.sh [cycles per pin access [PIN=0|1 ...]]   on the RTL (default 50: 1 us
#                                                  at 50 MHz); PIN=level sticks a pin, a fault
#   PEMU_SIM=build/gl/pemu_sim bash board/sim_test.sh  on the gate-level netlist (make gl in sim/)
# 4 cycles per access is the fastest the host port allows (SCK = clk/8). Runs the host code
# in MicroPython (the unix port) if it is installed, else in Python 3; PY=python3 picks one.
set -euo pipefail
cd "$(dirname "$0")"
cycles=${1:-50}
shift || true
port=${PORT:-3336}
make -s
pemu_sim=${PEMU_SIM:-build/pemu_sim}
[ -n "${PEMU_SIM:-}" ] || make -s -C ../sim
case $pemu_sim in /*) ;; *) pemu_sim=../sim/$pemu_sim ;; esac
"$pemu_sim" board "$port" > build/sim_board.log &
sim=$!
trap 'kill $sim 2>/dev/null || true' EXIT
for _ in $(seq 50); do grep -q 127.0.0.1 build/sim_board.log && break; sleep 0.1; done
py=${PY:-$(command -v micropython || command -v python3)}
echo "== $py, $cycles cycles per pin access, ${PEMU_SIM:-build/pemu_sim}"
"$py" -c 'import sys; print(sys.implementation.name, sys.version)'
rc=0
"$py" sim_run.py "$port" "$cycles" "$@" || rc=$?
wait $sim 2>/dev/null || true
cat build/sim_board.log
exit $rc
