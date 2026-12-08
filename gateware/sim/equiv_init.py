#!/usr/bin/env python3
"""Check that every register starts with the same value in two versions of a module.

sim/equiv.sh's proof is about what registers load from one clock to the next, from any
state; it says nothing about the state they start in. This compares that: the value
each register bit has at power-on (in the FPGA) or at time zero (in simulation). A bit
is found in the other version by any name it has there (an output port and the register
behind it are one bit with two names). A bit that has a start value in one version and
none, or no such bit, in the other is reported too.

  equiv_init.py <gold json> <gate json> [name[bit] ...]
(yosys write_json of the flattened module; the names are old register bits that the new
version leaves out on purpose, from sim/equiv.sh's "drop" lines)
"""
import json
import sys


def start_values(path):
    """({bit: '0' / '1'}, {bit: set of 'name[i]'}, {'name[i]': bit}) of the top module"""
    modules = json.load(open(path))['modules']
    module = next(m for m in modules.values() if m.get('attributes', {}).get('top'))
    value_of = {}
    names_of = {}
    bit_of = {}
    for name, net in module['netnames'].items():
        hidden = net.get('hide_name')
        init = net.get('attributes', {}).get('init')
        for i, bit in enumerate(net['bits']):
            if not isinstance(bit, int):
                continue                        # a constant
            if not hidden:
                label = '%s[%d]' % (name, i)
                names_of.setdefault(bit, set()).add(label)
                bit_of[label] = bit
            # the init string is most significant bit first
            if init is not None and i < len(init) and init[len(init) - 1 - i] in '01':
                value_of[bit] = init[len(init) - 1 - i]
    return value_of, names_of, bit_of


def compare(a, b, a_is, b_is):
    """every bit of a that has a start value: the same value in b?"""
    a_value, a_names, _ = a
    b_value, _, b_bit = b
    problems = []
    for bit, value in a_value.items():
        names = sorted(a_names.get(bit, ()))
        if not names:
            continue                            # a bit only yosys named: nothing to pair it by
        other = next((b_bit[n] for n in names if n in b_bit), None)
        if other is None:
            problems.append('%s: starts at %s in the %s version, no such bit in the %s one'
                            % (names[0], value, a_is, b_is))
        elif b_value.get(other, 'none') != value:
            problems.append('%s: starts at %s in the %s version, %s in the %s one'
                            % (names[0], value, a_is, b_value.get(other, 'none'), b_is))
    return problems


def main():
    gold = start_values(sys.argv[1])
    gate = start_values(sys.argv[2])
    problems = compare(gate, gold, 'new', 'old')
    # the other way round finds start values that went missing
    seen = set(p.split(':')[0] for p in problems)
    dropped = set(sys.argv[3:])         # old register bits the new version leaves out on purpose
    problems += [p for p in compare(gold, gate, 'old', 'new')
                 if p.split(':')[0] not in seen and p.split(':')[0] not in dropped]
    print('%d register bits with a start value, %d differ' % (len(gate[0]), len(problems)))
    for line in problems[:40]:
        print('  ' + line)
    return 1 if problems else 0


if __name__ == '__main__':
    sys.exit(main())
