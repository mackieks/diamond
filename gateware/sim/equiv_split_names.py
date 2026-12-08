#!/usr/bin/env python3
"""Write the RENAMES list for proving a module that was split into submodules.

After the split a register `count` of the old module is `u_x.count` in the new one (or
`u_a.count` became `u_a.u_x.count`). This looks every name of the old module up in the
new netlist: a new name fits if it's the old one with instance names added in front of
the signal. Where exactly one fits, with the same width, and the old module has no such
name itself, the line that renames it is written. Ports keep their names.

  sim/equiv.sh <gold src dir> <module>            # fails, but writes both netlists
  sim/equiv_split_names.py <module> <out file> [old=new ...]
  RENAMES=<out file> sim/equiv.sh <gold src dir> <module>

old=new adds a name that changed as well (old in the old module, new in full).
"""
import json
import sys

BS = chr(92)
WORK = 'sim/work/equiv'


def names(path):
    """{name: width} of the module's named signals, without its ports"""
    modules = json.load(open(path))['modules']
    module = next(m for m in modules.values() if m.get('attributes', {}).get('top'))
    return dict((n, len(v['bits'])) for n, v in module['netnames'].items()
                if not v.get('hide_name') and n not in module['ports'])


def escaped(name):
    """yosys wants a backslash before a name with a dot or a bracket in it"""
    return (BS + name) if ('.' in name or '[' in name) else name


def moved_from(old, new):
    """new is old with instance names added: old's instances appear in new's, in order"""
    old_path, new_path = old.split('.'), new.split('.')
    if len(new_path) <= len(old_path) or new_path[-1] != old_path[-1]:
        return False
    rest = iter(new_path[:-1])
    return all(instance in rest for instance in old_path[:-1])


def main():
    module, out = sys.argv[1:3]
    given = dict(a.split('=') for a in sys.argv[3:])
    gold = names('%s/%s_gold.json' % (WORK, module))
    gate = names('%s/%s_gate.json' % (WORK, module))
    by_signal = {}                                  # the signal's own name -> full names
    for name in gate:
        by_signal.setdefault(name.split('.')[-1], []).append(name)
    lines = []
    homeless = []
    for name in sorted(gold):
        found = [n for n in by_signal.get(name.split('.')[-1], [])
                 if moved_from(name, n) and n not in gold]
        if name in given:
            lines.append('%s %s %s' % (module, escaped(name), escaped(given[name])))
        elif len(found) == 1 and gate[found[0]] == gold[name]:
            lines.append('%s %s %s' % (module, escaped(name), escaped(found[0])))
        elif name not in gate and '$' not in name:
            homeless.append(name)
    with open(out, 'w', newline='\n') as f:
        f.write('\n'.join(lines) + '\n')
    print('%d renames; %d old names with no single new place' % (len(lines), len(homeless)))
    if homeless:
        print('  ' + ' '.join(homeless[:40]))


main()
