#!/usr/bin/env bash
# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
#
# Where the logic area goes: a synthesis of src/pemu.v that keeps the engine module apart from
# the top level, mapped to IHP's typical-corner cell library, before placement (so without the
# buffers the layout adds for timing). Prints the cells and area of one engine, of the top level
# (host port, the debugger's registers and the joins between engines, pin owners, shared cycle
# counter and flags) and of the whole design.
# Needs yosys and PDK_ROOT (as for `make GATES=yes`). Takes a few minutes.
set -euo pipefail
cd "$(dirname "$0")/../.."
LIB=$PDK_ROOT/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_typ_1p20V_25C.lib
mkdir -p build
yosys -q -l build/area.log -p "
  read_liberty -lib $LIB
  read_verilog -lib src/RM_IHPSG13_1P_256x16_c2_bm_bist.v
  read_verilog src/pemu.v
  hierarchy -top tt_um_shaikhmubin02_pemu
  synth -top tt_um_shaikhmubin02_pemu
  dfflibmap -liberty $LIB
  abc -liberty $LIB
  opt_clean
  tee -o build/area_stat.txt stat -liberty $LIB"
grep -E "^=== |Number of cells|Chip area|dfrbpq|dlhq|RM_IHPSG13" build/area_stat.txt
