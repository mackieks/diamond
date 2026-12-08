"""Recompute the number tables in the RTL from their formulas, and compare.

  py -3 tools/number_tables.py            check every table against its formula
  py -3 tools/number_tables.py --print    ... and print each table as computed

Each table has its formula in a comment beside it. This is the same sum in Python,
so that a changed range can be recomputed instead of edited by hand:

  src/video/colour_ctl.sv       contrast, saturation, scanlines, gamma, colour temperature
  src/output/backlight_pwm.sv   the backlight's on-time for each brightness level
  src/osd/osd_selftest.sv       the self-test's limits for the VClock rate
  src/top/lcd_top.sv            ... and lcd_top's copy of those limits
"""
import math
import os
import re
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
LEVELS = range(11)                      # every setting has the levels 0 .. 10


def nearest(value):
    """The nearest whole number; a half goes away from zero."""
    whole = int(math.floor(abs(value) + 0.5))
    return whole if value >= 0 else -whole


# ------------------------------------------------------------ colour_ctl: the gains
def contrast_gain(level):
    """Luma gain, 128 = 1: 0.5 .. 1.5 in 0.1 steps."""
    return nearest(128 * (0.5 + 0.1 * level))


def saturation_gain(level):
    """Chroma gain, 128 = 1: 0 .. 1 in 0.2 steps, then 1.4 .. 3.0 in 0.4 steps."""
    if level <= 5:
        return nearest(128 * 0.2 * level)
    return nearest(128 * (1.4 + 0.4 * (level - 6)))


def scanline_factor(level):
    """A dark line's gain factor, 128 = 1: 1 .. 0 in 0.1 steps."""
    return nearest(128 * (1 - 0.1 * level))


# ------------------------------------------------------------ colour_ctl: gamma
# colour_adj makes y + bend * y * (219 - y) / 32768, with y = Y - 16 (0 .. 219)
Y_RANGE = 219
BEND_DIVISOR = 32768
# the curve stops rising at black (or, for a positive bend, at white) when the bend
# is larger than this: its slope there is 1 - 219 * |bend| / 32768
BEND_LIMIT = BEND_DIVISOR // Y_RANGE    # 149


def gamma_exponent(level):
    """g: 0.5 .. 1.0 in 0.1 steps, then 1.2 .. 2.0 in 0.2 steps."""
    if level <= 5:
        return 0.5 + 0.1 * level
    return 1.2 + 0.2 * (level - 6)


def gamma_bend(level):
    """The bend that puts mid grey (y = 109.5) on 219 * 0.5^g."""
    scale = 4.0 * BEND_DIVISOR / Y_RANGE                    # 598.5
    bend = nearest(scale * (0.5 ** gamma_exponent(level) - 0.5))
    return max(-BEND_LIMIT, min(BEND_LIMIT, bend))


# ------------------------------------------------------------ colour_ctl: temperature
KELVIN_WARM, KELVIN_NEUTRAL, KELVIN_COOL = 3500.0, 6500.0, 10000.0   # levels 0, 5, 10


def level_kelvin(level):
    """The levels are evenly spaced in mired (10^6 / kelvin) on each side of neutral."""
    warm, neutral, cool = [1e6 / k for k in (KELVIN_WARM, KELVIN_NEUTRAL, KELVIN_COOL)]
    if level <= 5:
        mired = warm + (neutral - warm) * level / 5.0
    else:
        mired = neutral + (cool - neutral) * (level - 5) / 5.0
    return 1e6 / mired


def blackbody_rgb(kelvin):
    """Tanner Helland's fit to the colour of a black body, 0 .. 255 per channel.

    https://tannerhelland.com/2012/09/18/convert-temperature-rgb-algorithm-code.html
    """
    t = kelvin / 100.0
    if t <= 66:
        red = 255.0
        green = 99.4708025861 * math.log(t) - 161.1195681661
    else:
        red = 329.698727446 * (t - 60) ** -0.1332047592
        green = 288.1221695283 * (t - 60) ** -0.0755148492
    if t >= 66:
        blue = 255.0
    elif t <= 19:
        blue = 0.0
    else:
        blue = 138.5177312231 * math.log(t - 10) - 305.0447927307
    return [max(0.0, min(255.0, channel)) for channel in (red, green, blue)]


def temperature_fit(level):
    """Red, green and blue gains (256 = 1) straight from the fit."""
    neutral = blackbody_rgb(KELVIN_NEUTRAL)
    # each channel against its 6500 K value, so that level 5 is neutral
    gains = [channel / at_neutral
             for channel, at_neutral in zip(blackbody_rgb(level_kelvin(level)), neutral)]
    # all three against the largest, so that no gain is above 1
    return [256.0 * gain / max(gains) for gain in gains]


def temperature_gains(level):
    """Red, green and blue gains (256 = 1) as the tables hold them."""
    red, green, blue = temperature_fit(level)
    if 5 < level < 10:
        # the fit has a kink at 6600 K that would drop green from 256 to 239 in one
        # level. Levels 6 .. 9 go by equal ratios from 256 to the fit's level 10
        green = 256.0 * (temperature_fit(10)[1] / 256.0) ** ((level - 5) / 5.0)
    return [nearest(red), nearest(green), nearest(blue)]


# ------------------------------------------------------------ backlight_pwm
def backlight_on_cycles(level, period):
    """On-time in clocks of the PWM period.

    The LEDs light from about 25 % duty, so the light is taken as duty - 25 %.
    Level 1 is 5 % of light (30 % duty) and level 10 is 75 % (always on), with equal
    ratios of light between the levels; level 0 is one more ratio down.
    """
    ratio = (75.0 / 5.0) ** (1.0 / 9.0)                     # 1.351 per level
    return nearest(period * (0.25 + 0.05 * ratio ** (level - 1)))


# ------------------------------------------------------------ osd_selftest
def heartbeat_limits(window_log2=23, vclock_hz=54e6, osc_hz=25e6):
    """The heartbeats (one per 32 VClocks) in a window of 2^window_log2 oscillator
    clocks at 54 MHz, - 10 % and + 10 %, each rounded outwards to a hundred."""
    nominal = vclock_hz / 32 * 2 ** window_log2 / osc_hz    # 566 231
    return (int(math.floor(0.9 * nominal / 100.0)) * 100,
            int(math.ceil(1.1 * nominal / 100.0)) * 100)


# ------------------------------------------------------------ the source's numbers
def read(path):
    with open(os.path.join(ROOT, path), encoding='utf-8') as source:
        return source.read()


def function_table(text, name):
    """The 11 values of a `case (level)` table function in colour_ctl."""
    body = re.search(r'function\b[^;]*\b%s\s*\(.*?endfunction' % name, text, re.S)
    if not body:
        raise SystemExit('colour_ctl: no function %s' % name)
    entry = re.compile(r"(?:4'd(\d+)|(default))\s*:\s*%s\s*=\s*(-?)\d+'s?d(\d+)\s*;" % name)
    values = {}
    for level, default, minus, digits in entry.findall(body.group(0)):
        values['default' if default else int(level)] = -int(digits) if minus else int(digits)
    return [values.get(level, values.get('default')) for level in LEVELS]


def backlight_table(text):
    """The 11 on-times of backlight_pwm's duty table, and its period."""
    clk_hz = int(re.search(r'CLK_HZ\s*=\s*([\d_]+)', text).group(1).replace('_', ''))
    pwm_hz = int(re.search(r'PWM_HZ\s*=\s*([\d_]+)', text).group(1).replace('_', ''))
    period = clk_hz // pwm_hz
    values = {int(level): int(digits)
              for level, digits in re.findall(r"4'd(\d+):\s*on_cycles\s*<=\s*15'd(\d+);", text)}
    if not re.search(r'default:\s*on_cycles\s*<=\s*PERIOD;', text):
        raise SystemExit('backlight_pwm: no "default: on_cycles <= PERIOD"')
    return [values.get(level, period) for level in LEVELS], period


def numbers(text, pattern, what):
    found = re.search(pattern, text, re.S)
    if not found:
        raise SystemExit('%s not found' % what)
    return tuple(int(digits) for digits in found.groups())


# ------------------------------------------------------------ compare
def compare(what, in_source, computed, show):
    if show:
        print('    %s' % ' '.join(str(value) for value in computed))
    wrong = [(place, a, b) for place, (a, b) in enumerate(zip(in_source, computed)) if a != b]
    if not wrong and len(in_source) == len(computed):
        print('%-46s ok' % what)
        return True
    for place, a, b in wrong:
        print('%-46s DIFFERS: entry %d is %s in the source, the formula gives %s' % (
            what, place, a, b))
    return False


def main():
    show = '--print' in sys.argv[1:]
    results = []

    colour = read('src/video/colour_ctl.sv')
    for name, formula in (('contrast_gain', contrast_gain),
                          ('saturation_gain', saturation_gain),
                          ('scanline_factor', scanline_factor),
                          ('gamma_bend', gamma_bend)):
        results.append(compare('colour_ctl ' + name, function_table(colour, name),
                               [formula(level) for level in LEVELS], show))
    if show:
        print('    colour temperature, kelvin: %s' % ' '.join(
            '%.0f' % level_kelvin(level) for level in LEVELS))
    for channel, name in enumerate(('temp_red', 'temp_green', 'temp_blue')):
        results.append(compare('colour_ctl ' + name, function_table(colour, name),
                               [temperature_gains(level)[channel] for level in LEVELS], show))

    in_source, period = backlight_table(read('src/output/backlight_pwm.sv'))
    results.append(compare('backlight_pwm on_cycles (period %d)' % period, in_source,
                           [backlight_on_cycles(level, period) for level in LEVELS], show))

    limits = heartbeat_limits()
    results.append(compare(
        'osd_selftest HB_MIN, HB_MAX',
        numbers(read('src/osd/osd_selftest.sv'),
                r"HB_MIN\s*=\s*20'd(\d+).*?HB_MAX\s*=\s*20'd(\d+)", 'HB_MIN / HB_MAX'),
        limits, show))
    results.append(compare(
        'lcd_top SELFTEST_HB_MIN, SELFTEST_HB_MAX',
        numbers(read('src/top/lcd_top.sv'),
                r"SELFTEST_HB_MIN\s*=\s*SIM \? 20'd\d+ : 20'd(\d+).*?"
                r"SELFTEST_HB_MAX\s*=\s*SIM \? 20'd\d+ : 20'd(\d+)", 'SELFTEST_HB_MIN / MAX'),
        limits, show))

    print('RESULT: %s' % ('PASS' if all(results) else 'FAIL'))
    return 0 if all(results) else 1


if __name__ == '__main__':
    sys.exit(main())
