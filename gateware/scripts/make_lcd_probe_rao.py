"""Generate src/probe/lcd_probe.rao: GAO config of the LCD probe build
(src/top/lcd_top.sv with PROBE = 1, scripts/build_lcd.sh probe).

Core 0, clk_lcd ("clk"): output line 240 of a shown frame. Trigger: dbg_trig
rising (first DE pixel of the line), 1024 samples from 16 before. Signals:
dbg_de, dbg_rgb[23:0] (scaler output), and that line's scaler parameters
dbg_pos0 (16.16 first source position), dbg_step, dbg_xlim, dbg_wv, dbg_black.
Core 1, VClock: input active line 240 as decoded. Trigger: dbg_vtrig rising,
2048 samples from 32 before. Signals: dbg_vce (pixel enable), dbg_vde,
dbg_vcb (Cb pixel), dbg_vy, dbg_vc.

  py -3 scripts/make_lcd_probe_rao.py
"""
import os

CORES = [
    dict(clock='clk', depth=1024, pos=16, trig='dbg_trig',
         sig=[('dbg_de', 1), ('dbg_rgb', 24), ('dbg_pos0', 28), ('dbg_step', 18), ('dbg_xlim', 11),
              ('dbg_wv', 4), ('dbg_black', 1)]),
    dict(clock='VClock', depth=2048, pos=32, trig='dbg_vtrig',
         sig=[('dbg_vce', 1), ('dbg_vde', 1), ('dbg_vcb', 1), ('dbg_vy', 8), ('dbg_vc', 8)]),
]


def siglist(sig, ind):
    out = ''
    for n, w in sig:
        if w == 1:
            out += '%s<Signal>%s</Signal>\n' % (ind, n)
        else:
            out += '%s<Bus name="%s[%d:0]">\n' % (ind, n, w - 1)
            out += ''.join('%s    <Signal>%s[%d]</Signal>\n' % (ind, n, b) for b in range(w - 1, -1, -1))
            out += '%s</Bus>\n' % ind
    return out


body = ''
for i, c in enumerate(CORES):
    trg = ('            <Trigger index="0">\n                <SignalList>\n                    <Signal>%s</Signal>\n'
           '                </SignalList>\n            </Trigger>\n' % c['trig'])
    trg += ''.join('            <Trigger index="%d"/>\n' % k for k in range(1, 16))
    mu = ('            <MatchUnit index="0" enabled="1" match_type="1" counter_enable="0" counter_width="2" '
          'counter="2" countinuous="0" func="0" value0="R" value1="0" trigger="0"/>\n')
    mu += ''.join('            <MatchUnit index="%d" enabled="0" match_type="0" counter_enable="0" counter_width="2" '
                  'counter="2" countinuous="0" func="0" value0="" value1=""/>\n' % k for k in range(1, 16))
    body += ('    <AoCore index="%d" sample_clock="%s" trig_type="0" storage_depth="%d" window_num="1" '
             'capture_amount="%d" trigger_pos="%d" module_name="lcd_top" force_trigger_by_falling_edge="false">\n'
             '        <SignalList>\n%s        </SignalList>\n        <Triggers>\n%s        </Triggers>\n'
             '        <MatchUnits>\n%s        </MatchUnits>\n        <Expressions type="Static">\n'
             '            <Expression>M0</Expression>\n        </Expressions>\n    </AoCore>\n'
             % (i, c['clock'], c['depth'], c['depth'], c['pos'], siglist(c['sig'], '            '), trg, mu))
out = ('<?xml version="1" encoding="UTF-8"?>\n<GAO_CONFIG>\n    <Version>3.0</Version>\n    <Mode>Standard</Mode>\n'
       + body + '    <GAO_ID>1010001001001100</GAO_ID>\n</GAO_CONFIG>\n')
here = os.path.dirname(os.path.abspath(__file__))
dst = os.path.normpath(os.path.join(here, '..', 'src', 'probe', 'lcd_probe.rao'))
open(dst, 'w', newline='\n').write(out)
print('wrote', dst)
