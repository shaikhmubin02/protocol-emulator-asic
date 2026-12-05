# The blind round: how it runs

I wrote this page on 6 December 2026, before the draw: drand round 6725846, published on
14 December 2026 at 00:00 UTC. The pool, the predictions and the rule of the draw are in
[pool.md](pool.md), written before the RTL freeze, and nothing here changes them. This page fixes
the details pool.md left open, so that they are on record before anyone knows which eight
protocols come up.

## The draw

`python scripts/blind_draw.py --fetch` asks four drand relays for the round, needs at least two
of them to answer, and stops unless all that answer agree. It checks that each relay serves drand's default chain (its hash and public key are in the
script), that the randomness is SHA-256 of the signature, and, with the `py_ecc` package
installed, that the BLS signature verifies against the chain's public key, so the result does not
rest on trusting any server. `python scripts/blind_draw.py <randomness>` draws from a value anyone
can look up. The function that does the draw is the one committed with pool.md, unchanged.

`--fetch` with another round number is a dry run. With round 6702600, for example, it prints U28,
U17, U07, U06, U15, U32, U19 and U16; that says nothing about the real draw.

## Who writes the firmware

pool.md asks that at least three of the eight be written in a fresh session given nothing but
`docs/isa.md`, `docs/info.md` and the assembler. I will give all eight to such sessions, one
fresh session per protocol. pool.md's list names the chip's documents; the one thing added here
is the protocol's own specification, which the task cannot be done without.

Each session gets a folder outside the repository holding:

- `isa.md` and `info.md` as they are at the draw;
- the assembler as a program, with a script that runs it;
- the protocol's specification, quoted from public documents with their sources, gathered by a
  separate session that writes nothing else;
- a one-page task: the protocol, which side the chip plays, and what to hand in.

It gets no simulator, no firmware, no tests and none of my notes, and it is told not to open
anything outside its folder. The session is logged, and I check the log afterwards for any file
or command outside that folder.

What it hands in: the program; a note of how a host uses it (pins, configuration words, every
word to and from the host, its choices of rate and format); and a list of everything it had to
guess because the documents did not say it.

## The test, the feedback and the clock

- I write the model of the other end and the test as for every other protocol: from the same
  specification, without reading the firmware first. The test follows the host note; if the note
  and the program disagree, the program fails.
- The writer can assemble as often as it likes, but it cannot run anything. When a test fails it
  gets back what the test printed and may hand in a corrected program.
- If a failure turns out to be in my model or test rather than in the program, I fix it from the
  specification and say so in the results; that does not count against the program.
- Four hours of work per protocol, counted from the draw: gathering the specification, the
  writer's session and my model and test, added up.
- The documents are frozen from the draw until all eight are done.

## The pilot

Before the draw I ran the whole procedure once, on the SSI absolute encoder reader from
[next.md](next.md), which is not in the pool, to find what the documents leave out while they can
still change. The specification session quoted five manufacturers' documents in about 6 minutes.
The writer handed in an 84-word program, its host note and its list of guesses in under 3
minutes, running the assembler only to check that the program assembled and to count its words;
its log shows it opened nothing outside its folder. I wrote the encoder
model from the specification before reading the program, and the test from the host note. It
works, with two limits (results.md). Added up, the three parts took under 20 minutes.

What it changed, on 6 December, before the draw:

- While setting up the folder, before the writer started, I found that `isa.md` gave the fabric's
  configuration word and the assembler's syntax only by pointing to source files the writer would
  not have, and did not say what the immediate does in `RLC`, `RRC` and `TSTB`. It now has the
  configuration word, how the fabric steps and what each role does (7.3), the assembler's syntax
  (8) and the ALU's details (4.4).
- After the pilot, from the writer's list of guesses: `isa.md` now says in one place which
  instructions leave the flags alone (AND, OR, XOR and MOV keep C; only the waits change T) and
  what `PIN p, sample` reads, and `info.md` says that a pin's owner is the engine that drives it.
- My encoder model had two mistakes, which the first run showed: it took the clock line's
  power-up level for a short clock pulse, and it measured the first read's pause from power-up.
  Both were fixed before the results were recorded.

## What gets reported

For each of the eight, on [results.md](results.md), one of pool.md's three results: works (its
test passes against the model with the program exactly as handed in), works with a stated limit,
or does not fit, with why. A protocol whose four hours run out before its test passes counts as
does not fit, with what was missing. With it: the time taken, the number of program words, how many versions were handed in,
the writer's list of guesses, and the prediction from pool.md next to the result.
