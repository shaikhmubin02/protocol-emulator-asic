<!---
This file is used to generate your project datasheet.
-->

## How it works

The instruction set, control registers and bit engine are described in [isa.md](isa.md).

The chip has four small engines. Each one is a processor built for talking to pins: every
instruction takes a known number of clock cycles, so a program can produce or check a waveform
down to the exact cycle. This is proven on the generated Verilog for any program: one cycle per
instruction, 1 + n for a delay of n, and nothing outside an engine (the host, the pins, the other
engines) can stall it, unless the debugger is used to stop it. Each engine has its own 256-word program memory, eight 16-bit registers
and a bit engine (baud generator, TX and RX shifters).

Each engine also has an 8-element LUT fabric for bit-level coding such as bit stuffing or NRZI,
and a CRC unit up to 32 bits. Those are for protocols like USB and Ethernet; UART, SPI, I2C, JTAG
and the like don't need them.

The signed-off layout (gds run 45669465134, `tt_submission/stats/metrics.csv`) is 1724.16 by
710.64 um, 8 by 4 tiles, with 40,848 standard cells and four SRAM macros, one 256 by 16 program
memory per engine. That run's gds, precheck and gl_test jobs passed.

Where the area goes, from the same run's metrics: the four SRAM macros are 112,508 um2 (0.11
mm2) and the standard cells 573,632 um2, of which 139,086 um2 are the 11,051 buffers the flow
added to meet timing. In a synthesis of `src/pemu.v` that keeps the engine module apart
(`bash scripts/area/run.sh`: the typical-corner library, before placement, so without those
buffers) an engine is 7,058 cells (686 flops and 312 latches among them, and its SRAM macro)
with an area of 102,424 um2 without the macro, and the top level (host port, the debugger's
registers and the joins between engines, pin owners, shared cycle counter and flags) is 2,123 cells and 32,013 um2: the four engines are 93% of the logic area.
The 16,384 bits of the four program memories in the library's smallest latch
(`sg13cmos5l_dlhrq_1`, 27.216 um2) would take 0.45 mm2, four times the SRAM macros, before any
logic to write or read them.

The chip runs at 50 MHz. Setup timing is signed off at that clock at the typical (1.2 V, 25 C)
and fast corners, with 5.0 ns to spare at typical and 10.2 ns at fast. At the slow corner
(1.08 V, 125 C) the longest path is 23.9 ns, so there the chip is good for about 42 MHz: run it
at 42 MHz or less if timing must hold at that corner. Hold timing is met at every corner.
The USB programs are written for a 48 MHz clock (32 cycles a USB bit), so they need the chip
clocked at 48 MHz; every other program is written for 50 MHz.

Power at 50 MHz and the typical corner, worked out by OpenSTA from the signed-off netlist and its
parasitics with each net's switching taken from a gate-level simulation: 15.2 mW averaged over a
test in which the four engines each do a transfer at the same time (SPI, UART, I2C and 1-Wire),
from when they start to the end, and 14.0 mW with the clock running and every other input still.
Most of it is the clock: its tree, the clock inputs of the design's 2,989 flops (nothing gates the
clock) and the four program memories, so the switching of that test adds only about 1.2 mW. This
is an estimate from the tools, not a measurement on silicon.

The engines share a 32-bit cycle counter and eight event flags, so they can start together or
wait for each other. Programs that need exact timing keep a deadline in a register and wait for
the counter to reach it, so their timing doesn't depend on which way the code branched. Pins 0
to 14 (uio[7:0] and uo[6:0]) each have an owner: the host decides which engine drives which
pin. Every engine can read every input.

Everything is loaded and controlled over an SPI port on ui[0..2] and uo[7] (mode 0, SCK up to
clk/8). A frame is a command byte, a 16-bit address, then 16-bit words, MSB first, with the
address going up by one per word:

- `0x02` write: words follow the address.
- `0x03` read: one dummy byte, then words.

Address bits [15:14] pick the engine and [13:12] the region:

| Region | Offset | What |
|---|---|---|
| 0 | 0x00-0xff | program memory (while the engine's run bit is 0) |
| 1 | 2 x word + half | fabric and CRC configuration, write only: low half, then high half; word 0-7 the fabric elements, 16 the CRC polynomial, 17 its start value |
| 2 | 0x00 | status: [7:0] pc, [8] halted, [9] running, [11:10] inbox, [13:12] outbox, [14] bit engine on |
| 2 | 0x10-0x17 | registers r0-r7 |
| 2 | 0x80-0xff | mailbox: write to the inbox, read from the outbox |
| 3 | 0x00-0x0e | pin owner, one word per pin 0-14: [1:0] the engine that drives it, [2] enable |
| 3 | 0x10 | run, one bit per engine |
| 3 | 0x11 | event flags |
| 3 | 0x12, 0x13 | cycle counter low and high |
| 3 | 0x20 | chip id, reads 0x5045 |

Each mailbox holds two words each way. Read the status word to see how many are waiting before
reading the outbox, and only write the inbox when it has room: a write to a full inbox is dropped,
and a read of an empty outbox takes nothing and returns a value that means nothing.

### Debugging on the chip

Each engine can be stopped, single-stepped and inspected over the host port while it runs
real protocol traffic.

| Region | Offset | What |
|---|---|---|
| 2 | 0x00 | write while stopped: set the pc (also clears HALT and any delay left) |
| 2 | 0x01 | breakpoint: [7:0] pc, [8] on, [9] join; reads back also [10] stopped, [11] stopped by a breakpoint |
| 2 | 0x02 | read: [0] Z, [1] C, [2] T, [4:3] stack depth, [15:8] delay cycles left |
| 2 | 0x10-0x17 | write while stopped: registers r0-r7 |
| 3 | 0x14 | write: [3:0] stop, [7:4] resume, [11:8] step, one bit per engine; read: [3:0] stopped, [7:4] stopped by a breakpoint |

The status word (region 2, 0x00) also has [15] stopped. "Stopped" here means stopped by the
debugger: the engine keeps its state and its bit engine keeps going. An engine whose run bit
(region 3, 0x10) is 0 is held in reset instead, and drives nothing.

- A stop freezes only the engine's sequencer: pc, registers, flags, the delay count. Its bit
  engine, fabric, CRC unit, mailbox and the shared cycle counter keep going, so a byte already
  handed to the TX shifter still goes out.
- A breakpoint stops the engine just before it issues the instruction at that pc.
- Join: when any engine hits its breakpoint, every engine with join set stops in the same clock
  cycle. Reading all four engines afterwards gives one consistent picture of the whole chip at
  that cycle, for example an SPI master and the I2C engine it is waiting on.
- Step runs the sequencer for exactly one clock cycle, which fits the cycle-exact instruction
  set: an instruction with a delay of n takes n + 1 steps, and a wait checks its condition once
  per step. Stop, resume and step act on several engines in the same cycle.
- After resume or step, a breakpoint at the current pc doesn't fire again until the pc has
  moved, so resuming from a breakpoint (or from a wait sitting on one) just carries on.
- Time keeps running while an engine is stopped: after a resume, `wait time` deadlines that
  have passed complete at once, and a protocol partner may have timed out.

### Example firmware

All of these are in `hw/firmware` and assemble with the assembler in `hw/bin`. Times assume a
50 MHz clock unless the row says otherwise; each file says which numbers to change for another clock.

| File | Protocol | Pins | Host words |
|---|---|---|---|
| `uart.s` | UART 8N1, full duplex | TX uo[0], RX ui[3] | byte to send; `0x8000 + n` sets the bit time to n cycles, `0x4000 + f` adds f/256. 115200 baud = 434 + 7/256 |
| `spi_master.s` | SPI controller, modes 0-3 | SCK uo[1], MOSI uo[2], CS uo[3], MISO ui[4] | `0x8000 + mode`; then byte, +0x100 to lower CS first, +0x200 to raise it after. Reply: byte read |
| `i2c_master.s` | I2C controller, 100 and 400 kHz, clock stretching | SCL uio[0], SDA uio[1] | `0x100` START, `0x2xx` write (reply 0 for ACK, 1 for NACK), `0x300` / `0x400` read with ACK / NACK, `0x500` STOP, `0x6xx` speed (100 = 100 kHz, 25 = 400 kHz) |
| `spi_target.s` | SPI target, modes 0-3, SCK up to 1.6 MHz | SCK ui[5], MOSI ui[6], CS ui[7], MISO uio[0] (driven only while CS is low) | `0x8000 + mode` between transactions; other words: next byte to send (0xFF if none). Replies: each byte received, `0x100` when CS goes high. CS has to go low 400 ns before the first edge in modes 0 and 2 |
| `i2c_target.s` | I2C target, 100 and 400 kHz | SCL uio[0], SDA uio[1] | first word: the 7-bit address. Replies: `0x1aa` START for us (aa = address byte, bit 0 = read), `0x2dd` byte written, `0x300` STOP. For a read, one word per byte to send. It stretches SCL while it waits for the host, so a slow host slows the bus instead of losing data |
| `ws2812.s` | WS2812 LED chain | DIN uo[0] | 16 bits of colour per word, GRB, MSB first. The LEDs latch when the words stop |
| `onewire.s` | 1-Wire controller | DQ uio[2] | `0x100` reset (reply 0 if a device answered), `0x2xx` write, `0x300` read, `0x4xx` cycles per microsecond |
| `usb_tx.s` | USB low speed, sending packets (48 MHz clock) | D+ uio[4], D- uio[5] | `0x1pp` SYNC and PID, `0x2dd` data byte, `0x3dd` byte outside the CRC, `0x400` CRC-16 and end of packet, `0x500` end of packet. SYNC, NRZI, bit stuffing, CRC-16 and EOP are done on the chip |
| `usb_rx.s` | USB low speed, receiving packets (48 MHz clock) | D+ uio[4], D- uio[5] | replies: each byte, with bit 8 set once the CRC-16 checks out; `0x8000` at the end of each packet. Clock recovery, NRZI, unstuffing, SE0 and the CRC check are done on the chip |
| `eth_tx.s` | 10BASE-T, sending frames | TD uo[0] | any word sends the frame once. The frame is part of the program (the SPI port is slower than the line), see below. Manchester coding, preamble, FCS, TP_IDL and link pulses are done on the chip |
| `eth_rx.s` | 10BASE-T, receiving frames | RD ui[3]; out: RXD uo[4:1], DV uo[5], strobe uo[6] | reply after each frame: [14:0] bytes including the FCS, [15] set if the FCS is right. The bytes go out on the 4-bit bus as they arrive, low nibble first, each nibble good on the rising edge of the strobe |


### 10BASE-T

At 10 Mbit/s a frame is faster than the SPI port, so neither direction goes through the mailbox.

`eth_tx.s` keeps the frame in program memory, as code at the label `frame`: `ldi r0, a`,
`ldih r0, b`, `tx r0` for each pair of bytes, `wait event tx_empty`, `csrw txcfg, r5`,
`ldi r0, a`, `tx r0` for an odd last byte, then `ret`. The bytes start at the destination address;
the preamble and FCS are added by the program. That fits frames up to about 126 bytes. To change
the frame, stop the engine and write the new code. While idle it sends a link pulse every
15.7 ms, which a link partner needs before it accepts frames. Load the fabric with the `eth_tx`
bitstream and the CRC with polynomial 0x04C11DB7, init 0x13256D64 (all ones, worked back over
the preamble, which also goes through the CRC).

`eth_rx.s` decodes the Manchester code in the fabric (the `eth_rx` bitstream): it takes the
mid-bit edges, skips the ones at bit boundaries, finds the SFD and only lets the frame through,
so the RX words are already bytes. Load the CRC with polynomial 0x04C11DB7, init 0xFFFFFFFF.
Frames of any length work, since nothing is stored on the chip.

Both bitstreams are generated by `hw/src/bitstream.ml`. Measured in simulation at 50 MHz: TX zero
crossings are at most 10 ns off the ideal grid (802.3 allows 20 ns). RX takes +-100 ppm and
decodes every frame with up to 4 ns of jitter on each zero crossing, 28 of 30 at 6 ns, and none
at the 13.5 ns 802.3 asks for, because sampling every 20 ns leaves little room between a
bit-boundary edge (50 ns) and a mid-bit one (100 ns). How much jitter a real link has depends on
the cable and the line receiver; I haven't measured one yet. A faster clock would help.

## How to test

1. Write a program into region 0 of an engine.
2. Give it the pins it needs (region 3, offsets 0-14). Do this before starting it: an engine's
   writes to pins it doesn't own are dropped, so a program that sets its idle levels first thing
   would lose them.
3. Set its run bit.
4. Talk to it through its mailbox.

For example, `uart.s` on engine 1 with uo[0] (pin 8) as TX and ui[3] as RX echoes everything back
when the two pins are wired together.

Some things to know:

- Hold rst_n low after power-up; the engines and the host port start from reset, not from
  whatever the flops came up as. Every flop on the chip has rst_n. Program memory and the fabric
  and CRC configuration (latches) are not reset: they hold junk until written. A program that
  uses the fabric or the CRC unit needs all 10 configuration words written before it starts (8 fabric elements, the CRC polynomial and its start value); one
  that uses neither needs none, because nothing reads the configuration while they are off.
- When the design is deselected on the board it loses power and its programs. Load them again
  after selecting it.
- uo pins read 0 until their engine drives them. A UART on uo[0] therefore looks like a break
  until `uart.s` sets the line high; a device on the other end may see one junk byte.
- Several engines can run different protocols at the same time on different pins.

## External hardware

An SPI host, for example the RP2350 on the demo board (`board/` in the repository has MicroPython
for it that loads the chip and runs bring-up checks). Then whatever the engines are programmed to
talk to, on a Pmod:

- I2C and 1-Wire need pull-up resistors (for example 4.7 k to 3.3 V) on their lines.
- WS2812 LEDs usually want 5 V power; their data input generally works from 3.3 V for short
  chains, otherwise add a level shifter.
- UART, SPI: direct connection at 3.3 V.
- USB low speed: series resistors on D+ and D- and a 1.5 k pull-up on D- (for a device), as for any
  3.3 V USB implementation.
- 10BASE-T, sending: TD through a series capacitor and resistor into a 10BASE-T transformer
  (MagJack). The line idles low, so the capacitor leaves 0 V across the pair when idle. I haven't
  tried this on hardware yet; one pad may not give the full 802.3 amplitude.
- 10BASE-T, receiving: the pair through a transformer into a line receiver or comparator with a
  little hysteresis, whose output goes to ui[3].

For the protocols added after the RTL freeze (`docs/post-freeze/results.md`), the chip's pins are
logic level, so each bus needs its usual physical layer:

- CAN, LIN, KNX TP1 and SAE J1850 VPW: the bus's transceiver (the KNX and J1850 tests model a
  transceiver's delays); DMX512, and Modbus RTU in its usual form: an RS-485 transceiver; DALI: a
  DALI bus interface.
- XY2-100: RS-422 line drivers for the clock, sync and data lines.
- The open-drain buses (PS/2, HDMI-CEC, the Commodore serial bus, STM8 SWIM, the N64 and GameCube
  link) need pull-up resistors, on `uio` pins; PS/2 and the Commodore bus run at 5 V, so they also
  need level shifting.
- Other voltages need level shifting too: SDI-12 at 5 V, MIPI RFFE devices at 1.2 or 1.8 V, and
  calipers at 1.5 V.
- Infrared: a transistor to drive the LED when sending, and an infrared receiver module when
  receiving.
- The USB keyboard: the SPI host holds the descriptors.
