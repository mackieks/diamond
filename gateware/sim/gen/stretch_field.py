"""Re-shape a raster script (script_from_records.py output) to a different
number of active lines per field, keeping each field's total line count:
the blank lines after the active run absorb the difference.

  py -3 sim/gen/stretch_field.py IN ACT OUT     (IN.txt / IN.json -> OUT.txt / OUT.json)

Used for the 240p Test Suite's PAL 576i (572 active lines, 286 per field,
625 total), which the captures do not contain.
"""
import json, sys

src, act, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
rows = [l.split() for l in open(src + '.txt') if l.strip()]
res, i = [], 0
while i < len(rows):
    r = rows[i]
    if r[4] != '0':                         # an active run: replace it
        j = i
        while j < len(rows) and rows[j][4] != '0':
            j += 1
        k = j                                # blank lines after it, up to the next VSync line
        while k < len(rows) and rows[k][4] == '0' and rows[k][6] == '-1':
            k += 1
        n_old, tail = j - i, k - j
        total = n_old + tail
        if total >= act + 1:
            for s in range(act):
                t = list(r); t[5] = str(s); res.append(t)
            res += [list(rows[j])] * (total - act) if tail else [list(rows[i])[:3] + ['0', '0', '0'] + list(r[6:])] * (total - act)
        else:
            res += rows[i:k]
        i = k
    else:
        res.append(r); i += 1
open(out + '.txt', 'w').write(''.join(' '.join(x) + '\n' for x in res))
j = json.load(open(src + '.json'))
for rec in j['records']:
    if rec.get('act', 0) > 0:
        rec['act'] = act
json.dump(j, open(out + '.json', 'w'), indent=0)
