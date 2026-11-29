# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
#
# The chip's RTL under Verilator with Linux software on the other end. `make` builds
# build/pemu_sim and assembles the firmware it uses; see main.cpp for what it runs.

VERILATOR ?= verilator
TOP = tt_um_shaikhmubin02_pemu
RTL = ../src/pemu.v ../test/sim_models.v \
      ../test/models/RM_IHPSG13_1P_core_behavioral_bm_bist.v \
      ../test/models/RM_IHPSG13_1P_256x16_c2_bm_bist.v
ASM = ../hw/_build/default/bin/asm.exe
FIRMWARE = jtag_tap modbus usb_dev_rx usb_dev_tx
FABRIC = ../hw/_build/default/post/fabric_words.exe
CONFIGS = usb_rx usb_tx

all: build/pemu_sim $(FIRMWARE:%=build/%.hex) $(CONFIGS:%=build/%.fabric)

build/pemu_sim: $(RTL) chip.cpp chip.h main.cpp usb.cpp usb.h board.cpp board.h
	@mkdir -p build/obj
	$(VERILATOR) --cc --exe --build -j 1 -O2 --no-timing -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD -Wno-COMBDLY -Wno-STMTDLY \
	  -DFUNCTIONAL \
	  --top-module $(TOP) -Mdir build/obj -o ../pemu_sim $(RTL) \
	  $(CURDIR)/chip.cpp $(CURDIR)/main.cpp $(CURDIR)/usb.cpp $(CURDIR)/board.cpp -CFLAGS "-O2 -I$(CURDIR)"

build/%.hex: ../hw/firmware/%.s
	@mkdir -p build
	$(ASM) $< > $@

# a fabric configuration's 8 words (hw/post/fabric_words.ml)
build/%.fabric: $(FABRIC)
	@mkdir -p build
	$(FABRIC) $* > $@

# The same harness around the signed-off gate-level netlist instead of the RTL:
#   make gl NETLIST=<tt_um_shaikhmubin02_pemu.v from the gds run> CELLS=<the PDK's sg13cmos5l_stdcell.v>
# then run a demo with PEMU_SIM=build/gl/pemu_sim. The cell models are the ones the netlist
# lockstep uses (scripts/equiv/lockstep/run.sh); -DSYNTHESIS is explained there.
GL_MODELS = ../test/sim_models.v ../test/models/RM_IHPSG13_1P_core_behavioral_bm_bist.v \
            ../test/models/RM_IHPSG13_1P_256x16_c2_bm_bist.v ../scripts/equiv/cells_seq_nolatch.v

gl: build/gl/pemu_sim $(FIRMWARE:%=build/%.hex) $(CONFIGS:%=build/%.fabric)

build/gl/comb_cells.v: $(CELLS)
	@test -n "$(CELLS)" || { echo "usage: make gl NETLIST=... CELLS=..."; exit 1; }
	@mkdir -p build/gl
	python3 ../scripts/equiv/comb_cells.py $(CELLS) $@

build/gl/pemu_sim: $(NETLIST) build/gl/comb_cells.v $(GL_MODELS) chip.cpp chip.h main.cpp usb.cpp usb.h board.cpp board.h
	@test -n "$(NETLIST)" || { echo "usage: make gl NETLIST=... CELLS=..."; exit 1; }
	$(VERILATOR) --cc --exe --build -j 1 -O1 --no-timing -Wno-fatal -Wno-lint -Wno-style -Wno-LATCH \
	  -Wno-UNOPTFLAT -Wno-TIMESCALEMOD -Wno-COMBDLY -Wno-STMTDLY -Wno-MULTIDRIVEN -DFUNCTIONAL -DSYNTHESIS \
	  --top-module $(TOP) -Mdir build/gl/obj -o ../pemu_sim $(NETLIST) build/gl/comb_cells.v $(GL_MODELS) \
	  $(CURDIR)/chip.cpp $(CURDIR)/main.cpp $(CURDIR)/usb.cpp $(CURDIR)/board.cpp -CFLAGS "-I$(CURDIR)"

clean:
	rm -rf build

.PHONY: all gl clean
