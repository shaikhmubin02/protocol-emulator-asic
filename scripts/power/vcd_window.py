# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
"""Cut a time window out of a VCD read from stdin, written to stdout.

    fst2vcd -f tb.fst | python3 vcd_window.py > window.vcd           from uo_out's first change to the end
    fst2vcd -f tb.fst | python3 vcd_window.py T0 T1 > window.vcd     from T0 to T1, in the VCD's units

The window starts with a $dumpvars of every signal's value at its start, so a tool reading it sees
the right state, then every change up to its end. By default it starts when tb.uo_out first
changes after time 0, which in the four-protocol test is when the engines start driving pins."""
import sys

auto = len(sys.argv) == 1
t0 = None if auto else int(sys.argv[1])
t1 = None if auto else int(sys.argv[2])
out, inp = sys.stdout, sys.stdin
value = {}  # id code -> its value as written before the code ("0", "b0101 ", ...)
watch = set()  # id codes of tb.uo_out
scope = []

for line in inp:
    out.write(line)
    if line.startswith("$scope"):
        scope.append(line.split()[2])
    elif line.startswith("$upscope"):
        scope.pop()
    elif line.startswith("$var") and scope == ["tb"] and line.split()[4] == "uo_out":
        watch.add(line.split()[3])
    elif "$enddefinitions" in line:
        break


def parse(line):
    s = line.strip()
    if not s or s.startswith("$"):
        return None, None
    if s[0] in "bBrR":
        v, code = s.split()
        return code, v + " "
    return s[1:], s[0]


def start(at):
    out.write(f"#{at}\n$dumpvars\n")
    for code, v in value.items():
        out.write(f"{v}{code}\n")
    out.write("$end\n")


started, now = False, 0
for line in inp:
    if line.startswith("#"):
        now = int(line[1:])
        if t1 is not None and now > t1:
            break
        if not started and t0 is not None and now >= t0:
            started = True
            start(t0)
            if now == t0:
                continue
        if started:
            out.write(line)
        continue
    if started:
        out.write(line)
        continue
    code, v = parse(line)
    if code is None:
        continue
    if auto and now > 0 and code in watch and value.get(code) != v:
        value[code] = v
        started, t0 = True, now
        start(now)
        continue
    value[code] = v
if started and t1 is not None:
    out.write(f"#{t1}\n")
sys.stderr.write(f"window from {t0} to {t1 if t1 is not None else now}, {len(value)} signals\n")
