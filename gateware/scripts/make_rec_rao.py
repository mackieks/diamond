"""Generate src/probe/rec_capture.rao (Gowin Analyzer Oscilloscope config)
for rec_capture_top.sv.

The board's flight recorder (src/probe/rec_blackbox.sv) decides what is
recorded and when; GAO only reads its frozen buffer out. Once frozen (LED_76
on) the recorder replays its ring in a loop on the oscillator clock:
g_first pulses 8 cycles before the oldest entry, then one entry per cycle
(g_valid, g_ent = {ext16, trig, skip16, record144}), up to 1008 entries. GAO
samples on osc, triggers on g_first rising, trigger position 0, and stores
1024 samples = one whole pass. So pressing Start any time after LED_76 lit
gives the same data, immediately.

  py -3 scripts/make_rec_rao.py
"""
import os

BITS = ['g_first', 'g_valid']
SIGNALS = [('g_ent', 177)]               # captured bus
TRIGGERS = ['g_first']
SEGMENTS, PER_SEG, TRIG_POS = 1, 1024, 0
DEPTH = SEGMENTS * PER_SEG


def bus(name, w, ind):
    s = '%s<Bus name="%s[%d:0]">\n' % (ind, name, w - 1)
    for b in range(w - 1, -1, -1):
        s += '%s    <Signal>%s[%d]</Signal>\n' % (ind, name, b)
    return s + '%s</Bus>\n' % ind


ind = '            '
sig = ''.join('%s<Signal>%s</Signal>\n' % (ind, b) for b in BITS) + ''.join(bus(n, w, ind) for n, w in SIGNALS)
trg = ''.join('            <Trigger index="%d">\n                <SignalList>\n                    <Signal>%s</Signal>\n'
              '                </SignalList>\n            </Trigger>\n' % (i, b) for i, b in enumerate(TRIGGERS))
trg += ''.join('            <Trigger index="%d"/>\n' % i for i in range(len(TRIGGERS), 16))
mu = ''.join('            <MatchUnit index="%d" enabled="1" match_type="1" counter_enable="0" counter_width="2" '
             'counter="2" countinuous="0" func="0" value0="R" value1="0" trigger="%d"/>\n' % (i, i)
             for i in range(len(TRIGGERS)))
mu += ''.join('            <MatchUnit index="%d" enabled="0" match_type="0" counter_enable="0" counter_width="2" '
              'counter="2" countinuous="0" func="0" value0="" value1=""/>\n' % i for i in range(len(TRIGGERS), 16))
out = ('<?xml version="1" encoding="UTF-8"?>\n<GAO_CONFIG>\n    <Version>3.0</Version>\n    <Mode>Standard</Mode>\n'
       '    <AoCore index="0" sample_clock="osc" trig_type="0" storage_depth="%d" window_num="%d" '
       'capture_amount="%d" trigger_pos="%d" module_name="rec_capture_top" force_trigger_by_falling_edge="false">\n'
       '        <SignalList>\n%s        </SignalList>\n        <Triggers>\n%s        </Triggers>\n'
       '        <MatchUnits>\n%s        </MatchUnits>\n        <Expressions type="Static">\n'
       '            <Expression>M0</Expression>\n        </Expressions>\n    </AoCore>\n'
       '    <GAO_ID>1010001001001100</GAO_ID>\n</GAO_CONFIG>\n') % (DEPTH, SEGMENTS, PER_SEG, TRIG_POS, sig, trg, mu)
here = os.path.dirname(os.path.abspath(__file__))
dst = os.path.normpath(os.path.join(here, '..', 'src', 'probe', 'rec_capture.rao'))
open(dst, 'w', newline='\n').write(out)
print('wrote', dst, len(BITS) + sum(w for _, w in SIGNALS), 'signals,', SEGMENTS, 'segment(s) x', PER_SEG)
