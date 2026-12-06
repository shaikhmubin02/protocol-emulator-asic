![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg)

# protocol-emulator-asic

A programmable protocol chip for Tiny Tapeout (IHP 130nm CMOS5L). It has four small engines,
each a processor whose instructions read and write pins and count cycles, so protocols like
UART, SPI and I2C are done in software instead of fixed hardware. The engines can run different
protocols at the same time, and the host loads them over SPI.

![The chip: a host port, four engines (each with a LUT fabric and a CRC unit), shared time and flags, and pins with one owner each](docs/figures/chip_blocks.svg)

This is my entry for the Jane Street protocol emulator ASIC competition. The datasheet with the
address map and the firmware list is in [docs/info.md](docs/info.md), and the instruction set
is in [docs/isa.md](docs/isa.md). [docs/reviewer-guide.md](docs/reviewer-guide.md) lists every claim
with the command that checks it, and [docs/verification.md](docs/verification.md) explains each
layer of checking: what it caught, what it misses, and how to make it fail.
[docs/programming.md](docs/programming.md) goes from a first program to a protocol with its own
line coding.

The RTL was frozen on 2026-11-26 (git tag `rtl-freeze-2026-11-26`). Everything added after
that is firmware and configuration on the same hardware. Before the freeze I published the list
of protocols I planned to try next, with a prediction for each, and the rule for a random draw
of protocols I did not plan: [docs/post-freeze/pool.md](docs/post-freeze/pool.md). After the
freeze, before writing their firmware, I added predictions for 22 more:
[docs/post-freeze/next.md](docs/post-freeze/next.md).

## What runs on it so far

Firmware in `hw/firmware`, each one tested against a model of the device on the other end:

- UART, 8N1 full duplex, the bit time set in cycles and 1/256 cycles (tested at 9600 and 115200 baud)
- SPI controller and SPI target, all four modes
- I2C controller and I2C target at 100 and 400 kHz with clock stretching, checked against the
  timing table in the I2C spec
- WS2812 LED chains
- 1-Wire, including reading a device's ROM ID
- USB low speed: sending and receiving packets, with the line coding, clock recovery and CRC-16
  done on the chip (tested at the 1.5% clock error the spec allows)
- 10BASE-T: sending frames (Manchester, FCS, TP_IDL and link pulses on the chip) and receiving
  them onto a 4-bit bus with the FCS checked. RX jitter tolerance is below what 802.3 asks for at
  50 MHz; the datasheet has the numbers

Each engine also has a small LUT fabric and a CRC unit for bit-level coding; USB and 10BASE-T
use them, and any engine can run them.

After the RTL freeze (tag `rtl-freeze-2026-11-26`) the hardware stays as it is, and new protocols
are firmware and fabric configurations only: CAN 2.0A receive and transmit, HDLC, DALI, MIDI,
DMX512, LIN with an auto-baud responder, a JTAG TAP, controller and monitor, an SWD host, S/PDIF
transmit (biphase-mark, a coding the chip was not designed with, done in the fabric), NEC and RC-5
infrared, Wiegand, PS/2 keyboard and host, Modbus RTU, HDMI-CEC, DShot, I2S transmit, MDIO, AX.25
packet radio (APRS) with Bell 202 audio on three engines, and a USB low-speed keyboard on two
engines that a host written from the USB 2.0 specification enumerates and reads key presses from
(with a PS/2 keyboard on a third engine, the chip is a PS/2-to-USB keyboard adapter). With no new
firmware, the host also runs an SD card, an nRF24L01+ radio and an SX1276 LoRa radio through the
SPI controller. From `next.md` so far: a Morse code keyer with a sidetone, the packets a Qi
wireless power receiver sends (on the S/PDIF fabric configuration, unchanged), an AVR XMEGA
PDI programmer, ARM ITM trace over SWO with local timestamps from the chip's cycle counter, the
computer's side of the Commodore serial bus (IEC), an SDI-12 data recorder, TDM audio, the host
side of the Apple Desktop Bus, a Wii Nunchuk (the I2C target unchanged), and a reader for SSI
absolute encoders, whose program was written from the documents alone as a trial run of the blind
round. Twelve more were written the same way: an STM8 SWIM programmer, a node for the SAE J1850 VPW
vehicle bus, a KNX TP1 node for building automation, a Sony SIRC infrared remote control, the SBUS
output of a radio control receiver, an XY2-100 galvo scanner controller, the console's side of the
N64 and GameCube controller link, a digital caliper's clock-and-data output, a MIPI RFFE
controller, the flight controller's side of bidirectional DShot, the Dreamcast's side of its
Maple bus, and an ISO 14443-A reader's frames to a contactless card. `docs/post-freeze/results.md` has each one next to the prediction I wrote before
trying it, what went wrong on the way, and the decoder limits found.

Engines can be debugged on the chip over the host port: breakpoints, single cycle steps, and
reading or changing registers while stopped. A breakpoint on one engine can stop the others in
the same clock cycle, so the whole chip can be inspected at one moment of a protocol exchange.

## How it's checked

The design is written in [Hardcaml](https://github.com/janestreet/hardcaml) (`hw/`), which
generates the Verilog in `src/`. Next to it is a cycle-accurate model of an engine written
separately in OCaml, and most of the testing compares the two:

- Lockstep: the RTL and the model run side by side and are compared every cycle, on hundreds of
  random programs and on the real firmware. The same is done for the whole chip at its pins,
  with a separate model of the chip, while a test host drives the SPI port.
- Mutation testing (`docs/mutation.md`): every one-operator or one-constant change to the RTL
  source, 497 of them, built and run against the lockstep tests and the proofs. 477 were caught
  at once; of the 20 others, 9 exposed 5 gaps in the tests, each gap now closed by a test that
  catches it, and 11 change nothing a program or the host can see, each argued.
- Proofs with a SAT solver: the ALU against the instruction set for every input, and the LUT
  fabric configurations against what they are meant to compute.
- Induction proofs on the generated Verilog (`formal/`, `scripts/prove.sh`): for any program,
  an engine never changes a pin it doesn't own, an engine whose run bit is 0 drives nothing, and the
  mailboxes never overflow.
- A timing proof on the same Verilog (`formal/timing_props.sv`): every instruction takes
  exactly the cycles the instruction set says, whatever the host, the pins and the other engines
  do. One cycle for most instructions, 1 + n for a delay of n, and a wait moves on in the cycle
  after it sees its pin. Apart from the debugger, nothing outside an engine can stall it, so a program's timing can be
  worked out from the program and what it waits for. During development, five timing bugs planted
  on purpose (a host write that pauses a delay, a delay one cycle too long, and so on) each made
  the proof fail.
  The same proof also covers: a PIN write reaches the engine's output register exactly one cycle
  later (unless the bit engine is driving that pin), a pin changes only when the program or the
  bit engine writes it, every kind of wait moves on exactly in the cycle after its condition
  holds (or times out, which sets T; for waits on the baud tick and on a capture edge it shows only
  that they never add a cycle), and a breakpoint stops its engine and every engine joined
  to it in the same cycle.
- A proof of the chip around the engines (`formal/chip_props.sv`), with each engine replaced by
  outputs that can do anything: a pad is its owner's output register with nothing in between,
  a pin has at most one owner, a breakpoint reaches the other engines in the same cycle, every
  engine sees the same cycle counter, and a SIG in one engine is seen by all of them one cycle
  later. Put together with the engine proof: a PIN write at cycle t is on the pad at t+1.
  Each kind of assertion also has a planted break that must make it fail (`scripts/prove_teeth.sh`,
  23 in all), so they do not hold vacuously.
- An outside check: the protocol tests can record the RTL's pins as waveforms, and
  `scripts/sigrok_check.sh` decodes them with the standard sigrok protocol decoders (UART, SPI,
  I2C, 1-Wire, WS2812, USB, and after the freeze CAN, MIDI, DMX512, LIN, JTAG, SWD, NEC, RC-5,
  S/PDIF, Wiegand, PS/2, Modbus, CEC, DALI, I2S, MDIO, the USB keyboard's whole enumeration,
  the SD card, nRF24L01+ and SX1276 that the host runs through the SPI controller, Morse, Qi,
  AVR PDI, ARM ITM trace, the Commodore serial bus, SDI-12, TDM audio, the Wii Nunchuk, STM8
  SWIM, SBUS, the Maple bus and ISO 14443-A). All 106 decoded fields
  agree with what the tests sent and received.
- cocotb tests in `test/` that drive the chip only through its pins, as the board will. They
  also run on the signed-off netlist with the delays its sign-off timing analysis computed
  (`scripts/timing_sim/`): all pass at 50 MHz at the typical and fast corners.
- Power from switching activity (`scripts/power/`): OpenSTA with the sign-off parasitics, each
  net's switching taken from the four-protocol cocotb test on the signed-off netlist. At 50 MHz
  and the typical corner, 15.2 mW while the four engines each do a transfer at the same time and
  14.0 mW with only the clock running; an estimate from the tools, not a measurement.
- The signed-off netlist against the RTL (`scripts/equiv/`): formally with Yosys (7059 of 7203
  matched points proven; the 144 at the mailbox FIFO heads and in the host's read data are
  tested, not proven), and in simulation, both under
  Verilator with the same random board activity and every output compared every cycle
  (80 million cycles, equal).
- Unmodified Linux software on the other end (`sim/`): the whole chip's RTL under Verilator,
  driven through its pins. OpenOCD scans `jtag_tap.s` through its remote_bitbang driver and finds
  the TAP's IDCODE, and mbpoll reads and writes holding registers of `modbus.s` through a
  pseudo-terminal. The Linux kernel's own USB stack enumerates the USB keyboard through
  USB/IP and vhci_hcd: `lsusb` lists it, usbhid binds to it, and a program turns its Caps Lock
  LED on through hidraw and reads back what the chip types. All three also run on the
  signed-off gate-level netlist in place of the RTL.

## Layout

- `hw/` - Hardcaml source, the engine model, the assembler, firmware and tests; `hw/web` builds
  the assembler and the model for the browser, for the write-up's playground
- `src/` - generated Verilog, plus the LibreLane config
- `test/` - cocotb tests
- `formal/` - property wrappers for the induction proofs
- `sim/` - the chip under Verilator with Linux software on the other end
- `board/` - MicroPython for the demo board: the host library and the bring-up checks, tested
  against the simulated chip
- `docs/info.md` - Tiny Tapeout datasheet page
- `scripts/` - setup and helper scripts

## Running the tests

I develop on WSL (Ubuntu 24.04). To install the tools:

    bash scripts/setup-wsl.sh

The Hardcaml tests (lockstep, protocols, SAT proofs):

    cd hw
    dune build @runtest

The induction proofs:

    bash scripts/prove.sh

The browser build of the assembler and the model, and the check that it gives the same pins as
the native build in every cycle, for every firmware and 300 random programs (needs `js_of_ocaml`
and `node`):

    bash scripts/web_check.sh

The sigrok check (needs `sigrok-cli`):

    bash scripts/sigrok_check.sh

The cocotb tests:

    source ~/.venvs/asic/bin/activate
    cd test
    make

The Linux demos (need `verilator`, `openocd` and `mbpoll`; the USB one needs root and a kernel
with `USBIP_VHCI_HCD` and `USB_HID`, as WSL2's has):

    bash sim/demo_jtag.sh
    bash sim/demo_modbus.sh
    sudo bash sim/demo_usb.sh

The same demos on the signed-off gate-level netlist (from the gds run's artifact) with the PDK's
cell models:

    cd sim
    make gl NETLIST=<path>/tt_um_shaikhmubin02_pemu.v CELLS=<path>/sg13cmos5l_stdcell.v
    PEMU_SIM=build/gl/pemu_sim bash demo_jtag.sh
    PEMU_SIM=build/gl/pemu_sim bash demo_modbus.sh
    sudo env PEMU_SIM=build/gl/pemu_sim bash demo_usb.sh

The cocotb tests on the signed-off netlist with the delays of one corner (typ, fast or slow),
from the gds run's SDF files (loading one takes Icarus 20 to 30 minutes):

    python3 scripts/timing_sim/fetch_sdf.py <owner/repo> <gds run id> gds
    bash scripts/timing_sim/run.sh gds/runs/wokwi typ

The power estimate, from the gds run's `tt_submission` files (needs OpenSTA, GTKWave's `fst2vcd`
and `PDK_ROOT`, as for `make GATES=yes`):

    bash scripts/power/run.sh <path>/tt_submission

Started from the Tiny Tapeout [ttihp-verilog-template](https://github.com/TinyTapeout/ttihp-verilog-template/tree/cmos5l).

## License

Apache 2.0, see [LICENSE](LICENSE).
