# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
#
# The programs the bring-up checks load, assembled into build/fw (copy that to the board as /fw).
# Needs the assembler: cd ../hw && dune build ./bin/asm.exe

ASM = ../hw/_build/default/bin/asm.exe
HEX = build/fw/echo.hex build/fw/uart.hex build/fw/pins.hex build/fw/count.hex

all: $(HEX)

build/fw/%.hex: fw/%.s
	@mkdir -p build/fw
	$(ASM) $< > $@

build/fw/%.hex: ../hw/firmware/%.s
	@mkdir -p build/fw
	$(ASM) $< > $@

build/fw/%.hex: ../hw/firmware/examples/%.s
	@mkdir -p build/fw
	$(ASM) $< > $@

clean:
	rm -rf build

.PHONY: all clean
