# How I checked the chip

Nothing here has run on silicon or on an FPGA. Every claim below rests on simulation of the RTL,
simulation of the signed-off gate netlist, proofs on the generated Verilog, decoders written by
other people reading the chip's pins, and unmodified Linux software talking to the simulated chip.
I say "tested" for simulation, "proved" only together with what exactly is proved, and "shown" for
gate-level runs.

Each section has the same parts, in this order: the claim, why to believe it, and what it does not
cover, then the command that checks it and a way to make that command fail. All commands run on
Ubuntu 24.04 from the repository root; `bash scripts/setup-wsl.sh` installs the tools.

## 1. The RTL against a second, independent model, every cycle

**Claim.** The engine RTL does what a separately written cycle-accurate model of the instruction
set does, every cycle: for random programs, random debugger commands, every firmware in
`hw/firmware`, and the whole chip at its pins.

**Why to believe it.** The model (`hw/src/model.ml`) and the RTL are two different pieces of
code. The lockstep tests run both and compare the program counter, registers, flags, stack
pointer, mailbox counts, every word the host reads and every pin output after each cycle. The
chip-level version drives a test host over the SPI port, with random pin owners and random board
activity, against a separate model of the whole chip. One run of 300 random programs with random
debugger commands made 8,036 breakpoint hits, 2,327 stops caused by another engine and about
90,000 single steps, with no difference.

**A real bug it found.** On its first run it found an RTL bug: the pin read vector put the 15
outputs at positions 8 to 22, which pushed the input pins to 24 to 31. I had read that code many
times without seeing it.

**Why "no differences" can mean little.** My first bit-engine run showed no mismatches, and I did
not trust it. Coverage counts showed that random programs barely touched the bit engine. Later,
"driven pin-cycles" was 0 in 16 seeds. Both were holes in the stimulus, fixed with structured
programs, and the tests now print their coverage counts (for example, over 600,000 random cycles:
4,732 bits sent, 2,545 words received, 69,698 CRC steps) so that a quiet result can be judged.

**What it does not cover.** Two models can share a misreading of the manual: lockstep shows the
RTL equals the model, not that the model is right. Sections 4, 5 and 8 bring in other readings of
the specifications. Lockstep also covers only what the stimulus reaches, which is why section 9
exists.

**In the browser too.** The write-up's playground runs the same model and assembler compiled to
JavaScript (`hw/web`), where OCaml's integers are 32 bits wide instead of 63. A check builds the
model both ways and runs each program in `hw/firmware` and its examples twice (once with a fabric
configuration and random inputs), and 300 random programs with random fabric configurations and
32-bit CRC settings: 410 of 410 runs give the same pins, words pushed to the host and registers in
every cycle. Its first run found 7 random programs that differed. The model shifted a 16-bit
register with OCaml's own shift by up to 63 places, which natively gives 0 for any count up to
63; in JavaScript a shift count wraps around at 32, so a shift by 39 acts as a shift by 7. The model now gives 0 for any shift by 16 or more. Its
native results did not change, and the lockstep tests pass as before.

**Command.** `cd hw && dune build @runtest`; the browser build: `bash scripts/web_check.sh`.
**To make it fail:** change one operator in `hw/src/engine.ml`; section 9 does this 497 times.

## 2. Proofs by induction on the generated Verilog

**Claim.** For any program, any host behaviour, any pin values and any behaviour of the other
engines:

- an engine never changes a pin it does not own, and an engine whose run bit is 0 drives nothing;
- the two-word mailboxes never overflow;
- every instruction takes exactly the cycles `docs/isa.md` section 2 says: 1 cycle for most,
  1 + n for a delay of n, and a wait moves on in the cycle after its condition holds;
- a PIN write in cycle t reaches the engine's output register in cycle t+1, unless the bit engine
  drives that pin;
- a breakpoint stops its engine and every engine joined to it in the same cycle;
- around the engines: a pad is its owner's output, a pin has at most one owner, all engines see
  one cycle counter, and a SIG in one engine at cycle t is seen by every engine at t+1.

**Why to believe it.** The proofs run on the Verilog that goes to the fab, not on the Hardcaml
source, with Yosys's SAT solver by induction. The program memory is a free input, so the proof
covers every program. The properties are in `formal/engine_props.sv`, `formal/timing_props.sv` and
`formal/chip_props.sv`. The chip statements combine two proofs that meet at the engine ports: the
engine proof, and the proof of the chip with the four engines replaced by outputs that can do
anything. Neither is one proof of the whole chip.

**Broken copies of the properties.** A proof that holds vacuously is worse than no proof.
`scripts/prove_teeth.sh` builds 23 copies of the property files, each with one assertion broken on
purpose (an expectation flipped, or a needed condition dropped): every assertion of
`engine_props.sv`, and 18 of the timing and chip assertions. All 23 must fail to prove, and they
do. During development, five timing bugs planted in the RTL (a host write that pauses a delay, a
delay one cycle too long, and so on) each made the timing proof fail; that check is not kept as a
script, but the 497 mutants of section 9 also run against the proofs.

**A real story.** The chip proof once failed with a counterexample whose printed values satisfied
every assertion. Both causes were in my script: `setundef -anyseq` ran before the ties and gave
harness wires a second, free driver, and `connect -set` first unsets its target, which left a net
undriven. Yosys `check` found it.

**What it does not cover.** Waits on the baud tick and on a capture edge are proved never to add a
cycle, but their exact finish cycle is not, because their condition is inside the bit engine. The
statements are about time and pins, not about what a program computes.

**Command.** `bash scripts/prove.sh`, then `bash scripts/prove_teeth.sh`. **To make it fail:**
edit a Hardcaml operator, regenerate `src/pemu.v` (`cd hw && dune build && ./_build/default/bin/generate.exe chip > ../src/pemu.v`), and run `prove.sh`.

## 3. SAT proofs of the ALU and of every fabric configuration

**Claim.** The ALU matches the instruction set for every input. Each of the 11 LUT fabric
configurations in use computes exactly the rule it is meant to compute, for every state and input.

**Why to believe it.** Each configuration is compared with the same rule written as plain logic
(`hw/test/test_bitstream_proof.ml` and each protocol's tests), using the same `Fabric_logic`
functor the RTL is built from. A single flipped LUT bit is caught.

**A real find.** While I wrote the USB keyboard I noticed that the USB transmit configuration
from before the freeze had only ever been simulated against a reference, although this repository
said it was proved. It is proved now, in `hw/test/test_usb.ml`.

**What it does not cover.** The proof says the configuration computes the rule, not that the rule
is the right line coding for the standard: sections 4 and 5 check that. It says nothing about the
bit engine's timing around the fabric.

**Command.** `cd hw && dune build @runtest`. **To make it fail:** flip one bit of a configuration in
`hw/post/fabric_post.ml` or `hw/src/bitstream.ml`.

## 4. Protocol tests against the other end, written from the specification

**Claim.** Each firmware in `hw/firmware` works against a model of the device on the other end,
written from the protocol's specification, not from my firmware.

**Why to believe it.** The models are in `hw/test/*_node.ml`, `test_protocols.ml`,
`test_targets.ml`, `test_ethernet.ml`, `devices.ml`, `dali_gear.ml` and `usb_host.ml`: an I2C EEPROM that stretches the clock, a
wired-AND CAN bus with CRC-15 and stuffing, a USB host written from USB 2.0, checkers for the
timing limits of each standard. The firmware runs on the engine RTL in lockstep with the model
while this happens. Where two ends make sense, two engines run them against each other.

**Bugs it found.** The I2C master released SCL a quarter period early after a repeated START, low
for 2.2 us where the specification asks at least 4.7 us; my EEPROM model's clock stretching had
hidden it (fixed, 4 program words). A real RTL bug: every mailbox read frame popped one extra word,
because read data is fetched ahead at each word boundary, including after the last word. After the
freeze, the USB keyboard's first ACK came out one bit short, because the transmit-idle status is
already set after the tick that sends the last bit (fixed in firmware). What I got wrong on every
post-freeze protocol is in `docs/post-freeze/results.md`.

**What it does not cover.** These models are mine, from specifications I read. They are not other
implementations or real devices. Some tests run time scaled down to keep lockstep short (DALI, NEC,
RC-5 and AX.25 100 times, LIN, HDMI-CEC and 1-Wire 10 times); their recordings are written with
the real timing. The S/PDIF pin-level test runs 5 times slower instead, because the host port
cannot feed it at the real rate.

**Command.** `cd hw && dune build @runtest`. **To make it fail:** change a constant in a firmware
file, for example a baud rate.

## 5. Decoders I did not write

**Claim.** The stock sigrok decoders, written by other people, read the chip's pins the same way
my tests do: 106 of 106 recorded fields agree. 26 are for the protocols the chip was designed for, 65
for those added after the freeze, including every handshake and data packet of the USB keyboard's
enumeration (28 of the 65 are for Morse code, Qi, AVR PDI, ARM ITM, the Commodore serial bus,
SDI-12, TDM audio, the Wii Nunchuk, STM8 SWIM, SBUS, the Maple bus and ISO 14443-A, from `next.md`), and 15 for the SD card, nRF24L01+ and SX1276 that the host
runs through `spi_master.s`.

**Why to believe it.** The tests record the RTL's pads and write what they sent and saw.
`scripts/sigrok_check.py` decodes the recording and compares the fields. A decoder and my model are
independent readings of the specification.

**What it found.** My SPI test target changed MISO on the falling edge in every mode, which in
modes 1 and 2 is the sampling edge. The chip read 5a, sigrok read b4. The chip was right and my
target model was wrong. In the other direction, each time my model and the chip agreed and the
decoder did not, the specification settled it: twelve decoder limits, listed with the workaround for
each in `docs/post-freeze/results.md`. One of them is a crash: the AVR PDI decoder stops at a
BREAK, so the BREAKs of that test are checked by my device model only.

**What it does not cover.** There is no stock decoder for HDLC, 10BASE-T, AX.25 audio, DShot or
the Apple Desktop Bus, and none for the SX1276 (the SPI decoder reads its bytes). A decoder agrees on fields, not on edge
placement in cycles.

**Command.** `bash scripts/sigrok_check.sh` (needs `sigrok-cli`). **To make it fail:** change a
baud constant in a recorded firmware.

## 6. Through the pins, on the gate-level netlist, and with its delays

**Claim.** The chip works when driven only through its pins, and the signed-off gate-level netlist
gives the same results as the RTL, also with the delays the sign-off timing analysis computed
for it, at 50 MHz at the typical and fast corners.

**Why to believe it.** The cocotb tests in `test/test.py` load programs over the SPI host port as
a board would: four protocols running at once against Python device models, the debugger's
same-cycle stop, and four protocols written after the freeze (CAN receive, the JTAG TAP, DMX512,
S/PDIF). All 10 pass on the RTL. On the netlist, the gate-level job of the signing-off gds run
ran the 6 that existed then and they passed (5 on the netlist; the power-up test is skipped at
gate level), and the 4 post-freeze tests pass on the same netlist locally, with
the same results as on the RTL.

The signing-off gds run also wrote an SDF file for each corner: the timing analysis's delay for
every cell and wire of exactly the submitted netlist, from the routed layout. `scripts/timing_sim/`
loads one into Icarus Verilog under the same tests. Icarus reads only part of SDF, so
`icarus_sdf.py` rewrites the form, not the timing. It renames the 1,508 instances whose names
contain a dot (the SRAMs, the fabric's latches, some tie cells), which Icarus cannot find. Where a
cell's delay depends on its other inputs, it keeps the largest, and each SRAM gets one read delay,
the largest of its 16 bits. Then it checks that the netlist is otherwise unchanged and that all
92,230 wire delays are as in the file. `test_sdf_delays` measures an SRAM read in the running
simulation and compares it with the file: 1.88 and 1.93 ns at the fast corner, 3.03 and 3.12 ns
at the typical one and 5.08 and 5.22 ns at the slow one, as the file says to within the 10 ps the
cell models keep time in. Without the file it measures 0 and fails. That test is there because of
my first timed run: Icarus could not parse the SRAMs' per-bit read delays, stopped reading the
file there without failing, and the tests passed with 12,303 of the 40,359 cells in the file
running without delays.

With the delays, all 9 tests that run at gate level pass at 50 MHz at the typical and fast
corners, with the same replies as on the RTL (the four-protocol test also in the same 74,531
cycles). Two tests, the four protocols and the debugger's register write, then run at shorter
clock periods. At the typical corner, where the analysis's longest path needs 15.0 ns, the
four-protocol test passes down to 11 ns and fails from 9 ns, and the debugger test passes down to
10 ns and fails from 8 ns, with wrong data, unknown values on the pins or no answer. On the RTL,
without delays, the four-protocol test passes at 9, 7 and 5 ns and the debugger test at 8, 6 and
5 ns, so the failures come from the delays: the simulation does catch a clock too fast for the
paths a test uses. At the fast corner, where the analysis needs 9.8 ns, both pass down to 8.5 ns, the shortest I ran. At the
slow corner (1.08 V, 125 C) both pass at every period from 24 ns down to 20 ns, although the
analysis finds paths there up to 3.9 ns longer than 20 ns. A test passes there as long as nothing
it checks depends on those paths arriving in time; the analysis covers every path, a test only
some.

**What it does not cover.** Icarus does not run timing checks, so a setup or hold violation shows
only if it changes something a test reads, and the tests use only some paths. A pass at a clock
period says the paths those tests use are fast enough, not that every path is: the static timing
analysis is the check for that and stays the sign-off. The delays are the flow's estimates for
three corners, not measurements. The tests are directed and few.

**Command.** `cd test && make`, and `make GATES=yes` with the netlist from the gds run. With the
delays: `python3 scripts/timing_sim/fetch_sdf.py <owner/repo> <gds run id> gds`, then
`bash scripts/timing_sim/run.sh gds/runs/wokwi typ` (20 to 30 minutes to load the file, then 100
to 300 cycles a second). **To make it fail:** change a program word a test loads; for the delay
check, run `test_sdf_delays` without loading the file.

## 7. The RTL against the netlist

**Claim.** The signed-off netlist (gds run 45669465134) does what the RTL does.

**Formal.** Yosys `equiv_*` proves 7,059 of 7,203 matched points by induction: every register and
output except the heads of each engine's inbox and outbox FIFOs and the host's read data (144
points). The configuration latches and the SRAMs are cut out as the same black boxes on both
sides, so this is equivalence of the logic around them.

**Simulation.** `scripts/equiv/lockstep` puts the RTL and the netlist in one Verilator model with
the same random programs, host traffic (empty mailboxes read too), debugger commands and pin
levels, and compares every output every cycle: 16 seeds, 80.1 million cycles, equal throughout.
The status words read back show the mailboxes full, empty and in between.

**The bugs were in my script.** The first pass left 2,271 points unproven. OpenROAD writes every
bus bit as its own net (`\engine0.pc[3]`) while the RTL has an 8-bit `engine0.pc`, and
`equiv_make` pairs by name and width, so only 1-bit signals had paired. Splitting the buses on both
sides fixed it.

**What it does not cover.** The 144 points are tested, not proved; deeper induction does not close
them. Equivalence is about function, not timing.

**Command.** `bash scripts/equiv/run.sh <netlist.v> <stdcell.v>` (13 minutes, 3 GB) and
`bash scripts/equiv/lockstep/run.sh <netlist.v> <stdcell.v> 1 16 5000000` (first seed, seeds,
cycles a seed: the 80.1 million cycles). **To make it fail:** change one gate
in the netlist file.

## 8. Unmodified Linux software on the other end

**Claim.** Software I did not write works with the chip's RTL, driven only through its pins under
Verilator (`sim/`), and with the signed-off gate-level netlist in place of the RTL.

**Why to believe it.** OpenOCD, through its remote_bitbang driver, finds the TAP of `jtag_tap.s`
(IDCODE 0x1c0ffee1) and writes and reads its USER register. `mbpoll` reads, writes and reads back
holding registers of `modbus.s` through a pseudo-terminal. The Linux kernel's own USB stack
enumerates the chip as a keyboard through USB/IP and `vhci_hcd`: `lsusb` lists it, `usbhid` binds
to it, and a program turns Caps Lock on through hidraw and reads back "hello from the chip". In
such a run every answer came 3.50 to 3.56 bit times after the host's packet (USB allows 2 to 6.5).
All three also run on the netlist of the signing-off gds run (`make gl` in `sim/`), about five
times slower in simulation, and each program's self-test (`pemu_sim jtag --selftest`, and the same
for `modbus` and `usb`) gives the same results on both, cycle counts included.

**A real find.** The first time, all the key reports went to the kernel's console and none to my
program, because the console keyboard handler opens the device at once. The board now starts
typing when the host turns Caps Lock on, which makes the demo work in both directions.

**What it does not cover.** The chip is a simulation, not hardware, and the USB keyboard needs a
processor next to the chip that holds the descriptors (modelled at the SPI port's real speed). The
netlist runs without delays, so this is not a timing check.

**Command.** `bash sim/demo_jtag.sh`, `bash sim/demo_modbus.sh`, `sudo bash sim/demo_usb.sh`. On
the netlist: `make gl NETLIST=... CELLS=...` in `sim/`, then the same scripts with
`PEMU_SIM=build/gl/pemu_sim`.
**To make it fail:** change the IDCODE words `sim/main.cpp` hands the TAP, and OpenOCD reports
an unexpected IDCODE.

## 9. Testing the tests: mutation

**Claim.** If I break the RTL in one small way, a test notices. I measured that.

**How.** `scripts/mutate.py` makes every one-operator or one-constant change to `hw/src/engine.ml`
and `hw/src/chip.ml` it can: 497 mutants. Each is built in a private copy and run against the
lockstep tests, then the proofs. A survivor is either harmless or a gap in the tests.

**Result** (`docs/mutation.md` has every survivor): 477 caught at once (476 by the lockstep tests,
1 by the proofs). Of the 20 that survived, 9 showed real gaps, each now closed by a new test that
catches it, and 11 change nothing a program or the host can see, each argued. The gaps were good
ones. Random programs never ran long enough for the cycle counter's high half to change, so four
ways of breaking TIME_HI went unnoticed. No test pushed into a mailbox in the same cycle the other
side popped it (the new test finds 856 such cycles). The datasheet promised that a write to a full
inbox is dropped, and nothing had ever tried it.

**The time my runner was wrong.** I once had "66 of 66 killed". It was not true: the test runner
can leave a `.corrected` file identical to the source when every test passes, and my script counted
the file's existence as a kill. Mutants in `chip.ml` "killed" by a test that cannot see `chip.ml`
gave it away. The runner now compares contents, `--baseline` checks that the unmutated source
passes, and "did not compile" is reported apart from "not caught".

**What it does not cover.** Mutants are single small changes in two files. They do not model a
wrong idea shared by the RTL and the model, or errors in firmware. "Harmless" is my argument, not a
proof.

**Command.** `python3 scripts/mutate.py run --sample 20` (about 70 s a mutant; all 497 took
9.4 hours). **To make it fail:** weaken a test, and the mutants it caught survive.

## The layers on one page

| Layer | Catches | Misses | Command |
|---|---|---|---|
| 1. Lockstep, RTL vs model | any cycle where RTL and model differ | a misreading both share; what the stimulus does not reach | `cd hw && dune build @runtest` |
| 2. Induction proofs, with broken copies | pin ownership, mailbox bounds, cycle counts for any program, same-cycle stop | exact finish of baud and capture waits | `bash scripts/prove.sh` |
| 3. SAT proofs | the ALU and each fabric configuration against its rule | whether the rule is the right line coding | `cd hw && dune build @runtest` |
| 4. Models of the other end | firmware errors at the pins, timing limits | my own misreading of a specification | `cd hw && dune build @runtest` |
| 5. sigrok decoders | disagreement with an outside reading (106 of 106 agree) | edge placement; protocols with no decoder | `bash scripts/sigrok_check.sh` |
| 6. cocotb, RTL and netlist, with the sign-off delays | host port and pins, the netlist, delays on the paths the tests use | paths the tests do not use (static timing covers them) | `cd test && make`; `bash scripts/timing_sim/run.sh` |
| 7. RTL vs netlist | a netlist that differs: 7,059 of 7,203 points proved, 80.1 million cycles equal | the 144 points at the mailbox FIFO heads and in the host's read data are tested, not proved | `bash scripts/equiv/run.sh` |
| 8. Linux software | protocols as real software uses them | hardware, real pads and hosts | `sudo bash sim/demo_usb.sh` |
| 9. Mutation | gaps in layers 1 to 3 (497: 9 survivors exposed 5 gaps, now closed; 11 argued; 0 open) | wrong ideas; firmware errors | `python3 scripts/mutate.py run` |

## What none of this covers

- Silicon. Pad delays, the SRAM's analog behaviour, clock quality and the 3.3 V board are not
  simulated here.
- Timing closure: it comes from the flow's static timing analysis, and holds at 50 MHz at the
  typical and fast corners only; at the slow corner the chip is good for about 42 MHz
  (`docs/info.md`). The timed simulation checks only the paths the tests use.
- A misreading of a specification shared by my model, my tests and me. The decoders and the Linux
  software are my defence, and they cover some protocols, not all.
- The 144 points of the netlist check at the mailbox FIFO heads and in the host's read data: tested,
  not proved.

The hardware has not changed since the freeze tag `rtl-freeze-2026-11-26`;
`bash scripts/check_freeze.sh` compares the hardware sources (all of `hw/src` but the models, the
assembler and the fabric configurations, which are software), the flow settings and the
regenerated Verilog with the tag.
