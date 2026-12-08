"""Add zero initial values to a GHDL --synth --out=verilog netlist.

VHDL signals without an explicit initial value still start defined
(boolean -> false, natural -> range low, usually 0), and the FPGA powers its
flip-flops and block RAM up at 0. GHDL's Verilog output leaves such registers
uninitialised, so in Icarus they start as X, and X never leaves a feedback
loop (counters, toggles). This script adds `initial <reg> = 0;` for every reg
that has no initial value, and zero-fills memories, in place.

  zero_init.py netlist.v
"""
import re, sys

path = sys.argv[1]
src = open(path).read()
has_init = set(re.findall(r'^\s*initial\s+(\w+)\s*=', src, re.M))
out = []
n_reg = n_mem = 0
for line in src.splitlines():
    out.append(line)
    m = re.match(r'^(\s*)reg\s*(\[[^\]]+\])?\s*(\\?\S+?)\s*(\[[^\]]+\])?\s*;\s*(//.*)?$', line)
    if not m:
        continue
    ind, _, name, mem, _ = m.groups()
    if name in has_init:
        continue
    if mem:
        lo, hi = [int(x) for x in re.findall(r'\d+', mem)[:2]]
        lo, hi = min(lo, hi), max(lo, hi)
        out.append('%sinteger zi_%s; initial for (zi_%s = %d; zi_%s <= %d; zi_%s = zi_%s + 1) %s[zi_%s] = 0;'
                   % (ind, name, name, lo, name, hi, name, name, name, name))
        n_mem += 1
    else:
        out.append('%sinitial %s = 0;' % (ind, name))
        n_reg += 1
open(path, 'w').write('\n'.join(out) + '\n')
print('zero_init: %d regs, %d memories initialised' % (n_reg, n_mem))
