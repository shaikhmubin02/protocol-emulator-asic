# Bring-up kit for the demo board

MicroPython for the Tiny Tapeout demo board (RP2350) that loads the chip, talks to its engines
and runs a list of checks on a new chip. The same code also runs against the simulated chip,
the RTL or the signed-off gate-level netlist under Verilator, through the same pins, so it is
tested before there is a board.

| File | What it is |
|---|---|
| `pemu.py` | the host port and the address map: frames, programs, configuration, pin owners, run, mailboxes, the cycle counter, the debugger |
| `tt_board.py` | the chip's pins on the demo board: selects the design, runs its clock (50 MHz) and resets it with the board's SDK; the host port is bit-banged through the RP2350's SIO registers |
| `sim_board.py` | the same pins over TCP from `pemu_sim board` (`sim/board.cpp`) |
| `bringup.py` | the checks |
| `fw/pins.s`, `fw/count.s` | two small programs for the checks, which also load `uart.s` from `hw/firmware` and `echo.s` from `hw/firmware/examples` |
| `sim_test.sh`, `sim_run.py` | the checks against the simulated chip |

`pemu.py` needs only a board object with eight small methods (listed at its top), so it works the
same on the board, in the simulator and on a PC.

## The checks

1. The host port: the chip id reads 0x5045. If it does not, nothing else can be checked and
   `bringup.py` stops there.
2. After reset no engine runs and no pin belongs to an engine.
3. The clock: the chip's cycle counter against the board's own timer.
4. Program memory: all 256 words of each engine, a pattern and its inverse, written and read back.
5. Each engine runs and its mailbox works both ways (`echo.s`).
6. Each engine's debugger: a breakpoint stops it at the right pc with the right register, the
   host changes the register, one step runs one instruction, and the engine carries on.
7. One write starts all four engines and one write stops them: they hold the same count.
8. Each engine drives every output pin (uo[0..6], uio[0..7]).
9. Each engine reads every input (ui[3..7], uio[0..7]).
10. With one wire from uo[0] to ui[3]: `uart.s` at 115200 baud reads back what it sends.

## On the demo board

Build the programs (they need the assembler from `hw/`), then copy the files to the board with
`mpremote`:

    cd hw && dune build ./bin/asm.exe && cd ..
    make -C board
    mpremote fs cp board/pemu.py board/tt_board.py board/bringup.py :
    mpremote fs mkdir :fw
    mpremote fs cp board/build/fw/echo.hex board/build/fw/uart.hex board/build/fw/pins.hex board/build/fw/count.hex :fw/

Turn every ui DIP switch off (the SDK does not drive a ui pin that reads high). The SDK looks the
design up in the project index its firmware has for the chip's shuttle, so the firmware has to
be one that knows this shuttle. Then, in the board's REPL:

    import bringup
    bringup.main()               # bringup.main(jumper=True) with a wire from uo[0] to ui[3]

For other work, `pemu.Pemu(tt_board.TTBoard())` gives the chip; `TTBoard(clock_hz=48000000)`
for the USB programs, which are written for 48 MHz.

I have not run `tt_board.py` on a board yet. It is written from the source of the board's
MicroPython SDK (tt-micropython-firmware v3.1.1): the pin map (ui_in[0..7] on GPIO 17 to 24,
uio[0..7] on GPIO 25 to 32, uo_out[0..7] on GPIO 33 to 40), the SIO register offsets and the
calls that select the design, set the clock and reset it.

## Against the simulated chip

    bash board/sim_test.sh                               # the RTL
    PEMU_SIM=build/gl/pemu_sim bash board/sim_test.sh    # the netlist (make gl in sim/ first)

It runs the host code in MicroPython's unix port if it is installed (`apt install micropython`),
else in Python 3 (`PY=python3` picks it). `pemu_sim board` keeps the chip's clock running, as the board does: each pin
access takes 50 cycles (1 us at 50 MHz) unless the first argument says otherwise; 4 is the fastest
the host port allows. Further arguments stick pins, as a faulty board or chip would, to show
which checks find it: `bash board/sim_test.sh 8 uio5=1`.

## Results in simulation

All 19 checks (the ten above, three of them once per engine) pass in MicroPython 1.22 (the unix
port) against the RTL and against the signed-off gate-level netlist, at 50 cycles per pin access
and at 4; Python 3.12 gives the same on the RTL.
No cycle had a uio pad driven by both the chip and the board.

Each stuck pin is found by the checks that should find it, and only by those (on the RTL, at 8
cycles per access):

| Stuck pin | Checks that fail |
|---|---|
| uo[7] at 0 (the host port's MISO) | the host port, and the run stops there |
| uio[5] at 1 | each engine's "drives every pin", and "every engine reads every input" |
| uo[2] at 0 | each engine's "drives every pin" |
| ui[4] at 1 | "every engine reads every input" |
| ui[3] at 0 | "every engine reads every input", and the UART |
