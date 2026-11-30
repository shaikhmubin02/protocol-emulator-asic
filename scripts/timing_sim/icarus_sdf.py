# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
"""The signed-off netlist and one of its SDF files in a form Icarus Verilog can annotate.

Icarus reads a subset of SDF, so this script changes the form, never a cell or a connection:
- Icarus cannot look up an instance whose escaped name has a dot (engine0.sram, the fabric's
  latches, some tie cells): it reads the dot as a step down the hierarchy. Those instances are
  renamed, the dot becoming "__", in a copy of the netlist and in the SDF, and the hierarchy
  divider becomes '/'.
- Icarus skips conditional delays (COND). Every arc that has them also has a plain delay, which
  Icarus uses; here the plain delay becomes the largest of the arc's delays, so no arc is faster
  than the analysis says (it raises some xor, xnor and mux arcs, by less than 0.08, 0.11 and
  0.18 ns at the fast, typical and slow corners of the signed-off run).
- Icarus rejects a delay to one bit of a vector port, which only the SRAM has (its 16 read
  delays): the SRAM gets one read delay, the largest of the 16 (they are within 0.08, 0.14 and
  0.23 ns of each other at those corners).
- The header's empty typical values are filled in, and the TIMINGCHECK blocks go: Icarus does
  not run timing checks (the sign-off timing analysis does).
Wire delays (INTERCONNECT) are kept as they are.

The script checks its own work: the netlist copy is the original once the names are put back;
every wire delay is unchanged; every cell delay is the largest of the delays the original gives
for the same instance, input and output.

usage: python icarus_sdf.py <netlist.v> <in.sdf> <out netlist.v> <out.sdf>"""
import collections
import re
import sys

nl_in, sdf_in, nl_out, sdf_out = sys.argv[1:5]
netlist = open(nl_in).read()
sdf = open(sdf_in).read()

# instances: "<cell type> \name.with.dots (" at the start of a line
inst_re = re.compile(r"^(\s*[A-Za-z_][A-Za-z0-9_]*\s+)\\(\S*\.\S*)(\s+\()", re.M)
dotted = {m.group(2) for m in inst_re.finditer(netlist)}
renamed = {n: n.replace(".", "__") for n in dotted}
taken = set(re.findall(r"[A-Za-z_][A-Za-z0-9_$]*", netlist))
clash = [r for r in renamed.values() if r in taken]
assert not clash, f"new names already used: {clash[:5]}"
net_out = inst_re.sub(lambda m: m.group(1) + renamed[m.group(2)] + m.group(3), netlist)

# check: putting the names back gives the original netlist
back = {v: k for k, v in renamed.items()}
restored = re.sub(
    r"^(\s*[A-Za-z_][A-Za-z0-9_]*\s+)([A-Za-z_][A-Za-z0-9_]*)(\s+\()",
    lambda m: m.group(1) + ("\\" + back[m.group(2)] if m.group(2) in back else m.group(2)) + m.group(3),
    net_out, flags=re.M)
assert restored == netlist, "the netlist copy differs in more than the renamed instances"


def sdf_name(tok):
    # an SDF path: hierarchy on unescaped dots, the last part a pin for INTERCONNECT
    parts = re.split(r"(?<!\\)\.", tok)
    parts = [renamed.get(p.replace("\\.", "."), p) for p in parts]
    assert all("\\" not in p for p in parts), tok
    return "/".join(parts)


TRIPLE = r"\(([0-9.:\-]*)\)"
PLAIN = re.compile(r"\n    \(IOPATH (\S+) (\S+) " + TRIPLE + " " + TRIPLE + r"\)(?=\n)")
COND = re.compile(r"\n    \(COND [^\n]*\n     \(IOPATH (\S+) (\S+) " + TRIPLE + " " + TRIPLE + r"\)\)(?=\n)")


def vmax(values):
    # element-wise largest of min:typ:max triples, kept as written
    vals = [v for v in values if v]
    if not vals:
        return ""
    cols = list(zip(*(v.split(":") for v in vals)))
    return ":".join(max(c, key=float) for c in cols)


def base(port):
    return re.sub(r"\[\d+\]$", "", port)


def arcs(cell):
    # every delay of a CELL block, by (input, output without a bit index)
    d = collections.defaultdict(list)
    for m in list(PLAIN.finditer(cell)) + list(COND.finditer(cell)):
        d[(m.group(1), base(m.group(2)))].append((m.group(3), m.group(4)))
    return d


def fold(cell):
    want = {k: (vmax(r for r, _ in v), vmax(f for _, f in v)) for k, v in arcs(cell).items()}
    cell = COND.sub("", cell)
    done = set()

    def one(m):
        k = (m.group(1), base(m.group(2)))
        if k in done:
            return ""
        done.add(k)
        return f"\n    (IOPATH {k[0]} {k[1]} ({want[k][0]}) ({want[k][1]}))"

    return PLAIN.sub(one, cell)


head, *cells = re.split(r"\n (?=\(CELL\n)", sdf)
out_cells = []
for c in cells:
    c = re.sub(r"\n  \(TIMINGCHECK\n.*?\n  \)(?=\n)", "", c, flags=re.S)
    c = fold(c)
    c = re.sub(r"\(INTERCONNECT (\S+) (\S+)",
               lambda m: f"(INTERCONNECT {sdf_name(m.group(1))} {sdf_name(m.group(2))}", c)
    c = re.sub(r"\(INSTANCE ([^)\s]+)\)", lambda m: f"(INSTANCE {sdf_name(m.group(1))})", c)
    out_cells.append(c)
head = head.replace("(DIVIDER .)", "(DIVIDER /)")
head = re.sub(r"\((VOLTAGE|TEMPERATURE) (-?[0-9.]+)::(-?[0-9.]+)\)", r"(\1 \2:\2:\3)", head)
out = "\n ".join([head] + out_cells)
assert "\\" not in out and "(COND" not in out and "TIMINGCHECK" not in out

# checks
ic = lambda s: [re.findall(TRIPLE, l) for l in s.split("\n") if "(INTERCONNECT " in l]
a, b = ic(sdf), ic(out)
assert a == b, "wire delays changed"
n_old = n_new = raised = 0
worst = 0.0
for old, new in zip(cells, out_cells):
    o, n = arcs(old), arcs(new)
    assert set(o) == set(n), "an arc was lost or added"
    for k, vals in o.items():
        assert len(n[k]) == 1
        r, f = n[k][0]
        assert (r, f) == (vmax(x for x, _ in vals), vmax(y for _, y in vals))
        plain = [v for v in vals][0]
        n_old += len(vals)
        n_new += 1
        for new_v, old_v in ((r, plain[0]), (f, plain[1])):
            if new_v and old_v:
                d = max(float(x) - float(y) for x, y in zip(new_v.split(":"), old_v.split(":")))
                if d > 0:
                    raised += 1
                    worst = max(worst, d)
print(f"wire delays: {len(b)}, unchanged")
print(f"cell delays: {n_old} entries -> {n_new} (one per instance, input and output, the largest); "
      f"{raised} rise or fall values raised, by at most {worst:.3f} ns")
print(f"{len(renamed)} instances renamed (a dot in the name became __); the rest of the netlist unchanged")
for path, text in ((nl_out, net_out), (sdf_out, out)):
    try:
        same = open(path, newline="").read() == text  # leave it, so make does not rebuild
    except OSError:
        same = False
    if not same:
        open(path, "w", newline="\n").write(text)
