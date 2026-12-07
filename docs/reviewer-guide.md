# Reviewer guide

Each claim I make about the chip, what backs it, and the command that checks it. Everything runs
on Ubuntu 24.04 (I use WSL); `bash scripts/setup-wsl.sh` installs the tools. Commands are run
from the repository root unless they say otherwise.

## Timing

| Claim | Evidence | Command |
|---|---|---|
| Every instruction takes exactly the cycles the instruction set says, for any program, whatever the host, the pins and the other engines do | induction proof on the generated Verilog, program memory a free input (`formal/timing_props.sv`, properties 1 to 10) | `bash scripts/prove.sh` |
| A PIN write in cycle t is on the pad in cycle t+1 (unless the bit engine drives that pin) | engine proof (property 11) plus the chip proof that a pad is its owner's output register (`formal/chip_props.sv`) | `bash scripts/prove.sh` |
| A pin changes only when the program or the bit engine writes it | `timing_props.sv` property 12 | `bash scripts/prove.sh` |
| Every wait moves on in exactly the cycle after its condition holds, never earlier, or times out with T set (for waits on the baud tick and on a capture edge: only that they never add a cycle) | `timing_props.sv` property 13 | `bash scripts/prove.sh` |
| A SIG in one engine at cycle t is seen by every engine at t+1 | `chip_props.sv` | `bash scripts/prove.sh` |
| All engines see the same cycle counter, and it counts every cycle | `chip_props.sv` | `bash scripts/prove.sh` |
| The proofs do not hold vacuously | 23 copies of the property files, each with one assertion broken on purpose (every engine assertion, and 18 of the timing and chip assertions); every copy must fail | `bash scripts/prove_teeth.sh` |

## Isolation and safety

| Claim | Evidence | Command |
|---|---|---|
| An engine never changes a pin it doesn't own; an engine whose run bit is 0 drives nothing | `formal/engine_props.sv` | `bash scripts/prove.sh` |
| A pin has at most one owner; a pin nobody owns is low and, on a uio pad, not driven | `formal/chip_props.sv` | `bash scripts/prove.sh` |
| The two-word mailboxes never overflow | `formal/engine_props.sv` | `bash scripts/prove.sh` |

## Debugging on the chip

| Claim | Evidence | Command |
|---|---|---|
| A breakpoint stops its engine and every engine joined to it in the same cycle, and they stay stopped until the host resumes them | `timing_props.sv` properties 14 to 16 plus the chip's breakpoint fan-out in `chip_props.sv` | `bash scripts/prove.sh` |
| Breakpoints, join, single steps and register writes work through the pins | cocotb test `test_debug_breakpoint_join_step` | `cd test && make` |

## The RTL matches the model

| Claim | Evidence | Command |
|---|---|---|
| The engine RTL equals the separately written cycle-accurate model every cycle | lockstep on random programs (with and without random debug commands) and on every firmware (`hw/test/test_lockstep.ml`) | `cd hw && dune build @runtest` |
| The whole chip equals the chip model at its pins every cycle | random programs on all four engines, random pin owners and host traffic over SPI (`hw/test/test_chip_lockstep.ml`) | `cd hw && dune build @runtest` |
| The tests catch bugs put into the RTL on purpose | 497 mutants (one operator or constant changed each) built and run against the lockstep tests and the proofs: 477 caught at once, 9 survivors exposing 5 gaps that new tests now close, 11 argued to change nothing visible, 0 open (`docs/mutation.md`) | `python3 scripts/mutate.py run --sample 20` |
| The ALU matches the instruction set for every input; each fabric configuration computes what it is meant to | SAT proofs (`hw/test/test_alu_proof.ml`, `hw/test/test_bitstream_proof.ml`) | `cd hw && dune build @runtest` |

## Protocols

| Claim | Evidence | Command |
|---|---|---|
| Each firmware in `hw/firmware` works against a model of the device on the other end, written from the protocol's specification | `hw/test/test_protocols.ml`, `test_targets.ml`, `test_ethernet.ml` | `cd hw && dune build @runtest` |
| Four protocols run at once on the four engines, driven only through the pins | cocotb test `test_four_protocols_at_once` (SPI, UART, I2C, 1-Wire against Python device models) | `cd test && make` |
| An outside decoder reads the RTL's pins the same way the tests do | the RTL's pads recorded as waveforms and decoded by the standard sigrok decoders: 26 of 26 fields agree (UART, SPI in all four modes and as a target, I2C master and target, 1-Wire, WS2812, USB TX and RX) | `bash scripts/sigrok_check.sh` (needs `sigrok-cli`) |

## After the freeze

| Claim | Evidence | Command |
|---|---|---|
| The signed-off gate netlist does what the RTL does | two checks against the netlist of the signing-off gds run: (1) formal, Yosys `equiv_*` with the configuration latches and SRAMs as the same black boxes on both sides: 7059 of 7203 matched points proven by induction, every register and output except the heads of the mailbox FIFOs and the host's read data (144 points, below); (2) simulation, the RTL and the netlist side by side under Verilator with the same random programs, host traffic over SPI (empty mailboxes read too), debugger commands and pin levels, every output compared every cycle: 16 seeds, 80 million cycles, equal throughout | `scripts/equiv/run.sh`, `scripts/equiv/lockstep/run.sh <netlist> <cells> 1 16 5000000` (need the netlist from the gds run's artifact and the PDK cell models) |
| The hardware has not changed since the freeze tag `rtl-freeze-2026-11-26` | the hardware sources (all of `hw/src` but the software kept there: the models, the assembler and the fabric configurations), the flow settings and the regenerated Verilog are compared with the tag | `bash scripts/check_freeze.sh` |
| The protocols in `docs/post-freeze/results.md` work on the frozen RTL, each against a model of the other end written from its specification, with the RTL in lockstep with the model every cycle | `hw/test/test_post.ml`, `hw/test/test_post2.ml`, `hw/test/test_usb.ml` (the USB keyboard: the whole chip, a host written from USB 2.0, and the board's processor at the SPI port's speed), `hw/test/test_planned.ml`, `hw/test/test_next.ml`, `hw/test/test_next2.ml` to `hw/test/test_next11.ml`, models in `hw/test/*_node.ml` | `cd hw && dune build @runtest` |
| Each fabric configuration written after the freeze computes the rule it is meant to, for every state and input | SAT proofs with each protocol's tests (the designed-for USB transmit configuration, which had only been simulated, is now proved too, in `test_usb.ml`) | `cd hw && dune build @runtest` |
| Outside decoders read the post-freeze protocols as my tests do | 80 of 80 fields agree (106 of 106 with the designed-for protocols): 37 for the planned post-freeze protocols, including every handshake and data packet of the USB keyboard's enumeration, 15 for the SD card, nRF24L01+ and SX1276 that the host runs through `spi_master.s`, and 28 for Morse code, Qi, AVR PDI, ARM ITM, the Commodore serial bus, SDI-12, TDM audio, the Wii Nunchuk, STM8 SWIM, SBUS, the Maple bus and ISO 14443-A from `next.md`; the decoder limits found on the way and how the check works around each are in `results.md` and `scripts/sigrok_check.py` | `bash scripts/sigrok_check.sh` (needs `sigrok-cli`) |
| Unmodified Linux software works with the chip's RTL and with the signed-off netlist | the whole chip under Verilator, driven through its pins: OpenOCD scans `jtag_tap.s` and finds IDCODE 0x1c0ffee1, then writes and reads its USER register; mbpoll reads holding registers of `modbus.s`, writes one, and reads it back; the Linux kernel enumerates the USB keyboard (`usb_dev_rx.s`, `usb_dev_tx.s`) through USB/IP and vhci_hcd, binds usbhid to it, turns its Caps Lock LED on and reads what it types through hidraw; all three also run on the signed-off gate-level netlist in place of the RTL, and each self-test gives the same results on both, cycle counts included | `bash sim/demo_jtag.sh`, `bash sim/demo_modbus.sh` (need `verilator`, `openocd`, `mbpoll`), `sudo bash sim/demo_usb.sh` (needs vhci_hcd and USB HID in the kernel); on the netlist: `make gl NETLIST=... CELLS=...` in `sim/`, then each with `PEMU_SIM=build/gl/pemu_sim` |
| The MicroPython host code for the demo board works with the chip | `board/`: the host library and 19 bring-up checks (host port, reset state, clock, every word of program memory, each engine's mailbox and debugger, one-write start and stop of four engines, every pin out and in, a UART through one wire), run in MicroPython against the RTL and the signed-off netlist through the chip's pins, at 1 us a pin access and at the host port's limit; five stuck pins are each found by the checks that should find them. Not yet run on a board: `tt_board.py` is written from the board SDK's source | `bash board/sim_test.sh`, `bash board/sim_test.sh 8 uio5=1` (need `verilator` and `micropython` or `python3`) |
| The signed-off netlist works with the delays of its sign-off timing analysis | the cocotb tests in Icarus Verilog with the gds run's SDF file for a corner (`scripts/timing_sim/`; `icarus_sdf.py` changes the file's form for Icarus, not its delays, and checks that). All 9 gate-level tests pass at 50 MHz at the typical and fast corners. `test_sdf_delays` measures an SRAM read in the running simulation and matches the file (it fails without the file). Clock sweeps of the four-protocol and debugger tests: at the typical corner they pass down to 11 and 10 ns and fail from 9 and 8 ns (the analysis's longest path needs 15.0 ns), while on the RTL, without delays, they pass at 9, 7 and 5 ns and at 8, 6 and 5 ns, so the simulation does catch a clock too fast for the paths a test uses; at the fast corner both pass down to 8.5 ns (the analysis needs 9.8); at the slow corner both pass down to 20 ns, where the analysis finds paths up to 3.9 ns too long: a test passes as long as nothing it checks depends on those paths arriving in time, so static timing stays the sign-off (met at 50 MHz at the typical and fast corners; about 42 MHz at the slow one). | `python3 scripts/timing_sim/fetch_sdf.py <owner/repo> <gds run id> gds`, then `bash scripts/timing_sim/run.sh gds/runs/wokwi typ` (or `fast`, `slow`) |

## What is not covered here

- The formal check of the netlist leaves 144 points unproven: the heads of the inbox and outbox
  FIFOs of each engine and the host's read data, which plain induction does not close (deeper
  induction does not either). For those, the evidence is the lockstep simulation of the RTL and
  the netlist and the gate-level cocotb tests, not a proof.
- Nothing here has run on silicon or an FPGA. All evidence is simulation, gate-level
  simulation and proofs.
- The chip-level statements combine two proofs that meet at the engine ports: the engine proof
  and the proof of the chip around free engines. Neither is a single proof of the whole chip.
- Waits on the baud tick and on a capture edge are covered by the cycle-count proof (they never
  add a cycle) but their exact finish cycle is not, because their condition is inside the bit
  engine.
- The 1-Wire RTL lockstep test runs with time scaled down 10 times to keep it short; its
  waveform is written with the timestamps scaled back, so the decoder sees real timing. The same
  goes for DALI, NEC, RC-5 and AX.25 (100 times), and LIN and HDMI-CEC (10 times); LIN also has a
  test at its real rate. The S/PDIF pin-level test runs 5 times slower, because the host port
  cannot feed it at the real rate, and the USB keyboard test shortens the waits between transfers.
  The other post-freeze protocols run at their real rates.
- The post-freeze protocols are checked against models I wrote from the specifications and,
  where one exists, a stock decoder; not against other implementations or real devices.
