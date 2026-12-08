#!/usr/bin/env python3
"""Check that every register is on the same clock in two versions of a module.

sim/equiv.sh's proof compares what each register loads, not when: the SAT model gives
every flip-flop the same step. This compares the "when". A flip-flop bit is found in the
other version by any name its output has there; the two clocks must then have the same
edge and the same source: the same module input, or the same output of the same
primitive or box. A clock made by logic (a divider's register) is compared by name. A
flip-flop bit with no name in the other version is reported too.

  equiv_clocks.py <gold json> <gate json> [name[bit] ...]
(yosys write_json of the flattened module; the names are gold register bits that the new
version leaves out on purpose, from sim/equiv.sh's "drop" lines)
"""
import json
import sys


def register_clocks(path):
    """one entry per flip-flop bit: (names of its output, its clock's source, edge)"""
    modules = json.load(open(path))['modules']
    module = next(m for m in modules.values() if m.get('attributes', {}).get('top'))
    names_of = {}
    for name, net in module['netnames'].items():
        if net.get('hide_name'):
            continue
        for i, bit in enumerate(net['bits']):
            names_of.setdefault(bit, set()).add('%s[%d]' % (name, i))

    # where each bit comes from, if that's a module input or a primitive or box
    source_of = {}
    for name, port in module['ports'].items():
        if port['direction'] == 'input':
            for i, bit in enumerate(port['bits']):
                source_of[bit] = 'input %s[%d]' % (name, i)
    for name, cell in module['cells'].items():
        if cell['type'].startswith('$'):
            continue
        for port, direction in cell.get('port_directions', {}).items():
            if direction == 'output':
                for i, bit in enumerate(cell['connections'][port]):
                    source_of[bit] = '%s.%s[%d]' % (name, port, i)

    registers = []
    for cell in module['cells'].values():
        ports = cell['connections']
        if 'CLK' not in ports or 'Q' not in ports or not cell['type'].startswith('$'):
            continue
        clock_bit = ports['CLK'][0]
        clock = source_of.get(clock_bit) or frozenset(names_of.get(clock_bit, ()))
        edge = cell['parameters'].get('CLK_POLARITY')
        for bit in ports['Q']:
            registers.append((names_of.get(bit, set()), clock, edge))
    return registers


def same_clock(a, b):
    if isinstance(a, str) or isinstance(b, str):
        return a == b
    return bool(a & b)


def show(clock):
    return clock if isinstance(clock, str) else 'logic %s' % sorted(clock)[:2]


def main():
    gold, gate = register_clocks(sys.argv[1]), register_clocks(sys.argv[2])
    dropped = set(sys.argv[3:])         # gold register bits the new version leaves out on purpose
    gate_by_name = {}
    for register in gate:
        for name in register[0]:
            gate_by_name[name] = register
    bad = 0
    matched = set()
    for names, clock, edge in gold:
        found = [gate_by_name[n] for n in sorted(names) if n in gate_by_name]
        if not found:
            if names & dropped:
                print('  %s: left out on purpose' % sorted(names & dropped)[0])
                continue
            print('  no register named %s in the new version' % (sorted(names)[:1] or '(no name)'))
            bad += 1
            continue
        matched.add(id(found[0]))
        if found[0][2] != edge or not same_clock(clock, found[0][1]):
            print('  register %s: clock %s in gold, %s in the new version'
                  % (sorted(names)[0], show(clock), show(found[0][1])))
            bad += 1
    for register in gate:
        if id(register) not in matched:
            print('  no register named %s in the gold version' % (sorted(register[0])[:1] or '(no name)'))
            bad += 1
    print('  %d register bits in gold, %d in the new version, %d on a different clock or unmatched'
          % (len(gold), len(gate), bad))
    sys.exit(1 if bad else 0)


main()
