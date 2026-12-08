"""Wii / GameCube digital video bus model for the testbenches.

Bus format (as decoded by GCVideo's gcdv_decoder): every pixel is two VClock
cycles, a Y byte followed by a C byte. CSel toggles once per pixel, on the Y
byte; CSel low = Y+Cb pair, high = Y+Cr pair. During blanking Y = 0x00 and
the C byte carries the timing flags (active-low C/V/H/B/K, F, N, I).

All frames here start at the HSync leading edge of the line where VSync
starts (pixel (0, 0) of the raster), which is also how gc_frontend /
line_reblanker count lines.
"""
from dataclasses import dataclass
import numpy as np

FLAG_C, FLAG_F, FLAG_V, FLAG_H, FLAG_B, FLAG_K, FLAG_N, FLAG_I = 7, 6, 5, 4, 3, 2, 1, 0


@dataclass
class Mode:
    name: str
    vclk_mhz: float
    h_total: int
    h_sync: int
    h_de_start: int     # first active pixel, counted from the HSync leading edge
    width: int
    v_total: int
    v_sync: int         # VSync lines, starting at line 0
    v_first: int        # first active line
    height: int
    progressive: bool = True
    pal: bool = False
    khz15: bool = False  # 15 kHz mode: 4 VClock cycles per pixel (Y Y C C), line doubled
    interlaced: bool = False  # two fields per frame, v_total = frame lines (vi_regs)

    @property
    def frame_pixels(self):
        return self.h_total * self.v_total

    def expected_output(self):
        """Output modeline: the input one, or the line-doubled one for 15 kHz.
        For doubled modes the line doubler regenerates HSync/VSync itself, so
        their widths and the DE start after HSync are only required to be
        constant (None)."""
        if not self.khz15:
            return self
        return Mode(self.name + '_doubled', self.vclk_mhz, self.h_total, None, None,
                    self.width, 2 * self.v_total, None, 2 * self.v_first, 2 * self.height)


MODES = {
    # 720x480p59.94 exactly as found in normal.dsl
    '480p':     Mode('480p', 54.0, 858, 64, 122, 720, 525, 6, 36, 480),
    # CEA-861 1280x720p60 timing (VIC 4), VClock = 2 x 74.25 MHz
    '720p':     Mode('720p', 148.5, 1650, 40, 260, 1280, 750, 5, 25, 720),
    # 960x720p60 at VClock 108 MHz (pixel clock 54 MHz)
    '960x720':  Mode('960x720', 108.0, 1200, 32, 152, 960, 750, 5, 25, 720),
    # short-frame variants of the HD modes (same lines, fewer of them) for
    # quick regression runs; same clocks and horizontal timing
    # 240p (15 kHz, non-interlaced) at the Wii's 54 MHz VClock; exercises
    # the GCVideo line doubler
    '240p':     Mode('240p', 54.0, 858, 64, 122, 720, 263, 3, 20, 240, khz15=True),
    '720p_short':    Mode('720p_short', 148.5, 1650, 40, 260, 1280, 90, 5, 25, 48),
    '960x720_short': Mode('960x720_short', 108.0, 1200, 32, 152, 960, 90, 5, 25, 48),
}


def flags_byte(mode, hs, vs, field=0):
    f = 0
    f |= (0 if (hs or vs) else 1) << FLAG_C   # composite sync, active low
    f |= (field & 1) << FLAG_F
    f |= (0 if vs else 1) << FLAG_V
    f |= (0 if hs else 1) << FLAG_H
    f |= 1 << FLAG_B                          # burst flag inactive
    f |= 1 << FLAG_K                          # burst blank inactive
    f |= (1 if mode.pal else 0) << FLAG_N
    f |= (1 if mode.progressive else 0) << FLAG_I
    return f


def test_pattern(mode, kind='bars'):
    """Active-area YCbCr 4:4:4 planes (uint8): colour bars + ramps + a box."""
    w, h = mode.width, mode.height
    Y = np.zeros((h, w), np.int32); Cb = np.full((h, w), 128, np.int32); Cr = np.full((h, w), 128, np.int32)
    # BT.601 75% bars: white yellow cyan green magenta red blue black
    bars = [(180, 128, 128), (162, 44, 142), (131, 156, 44), (112, 72, 58),
            (84, 184, 198), (65, 100, 212), (35, 212, 114), (16, 128, 128)]
    top = h // 2
    for i, (y, cb, cr) in enumerate(bars):
        x0, x1 = i * w // 8, (i + 1) * w // 8
        Y[:top, x0:x1] = y; Cb[:top, x0:x1] = cb; Cr[:top, x0:x1] = cr
    ramp = np.linspace(16, 235, w).round().astype(np.int32)
    Y[top:top + h // 4, :] = ramp
    Y[top + h // 4:, :] = 16 + (np.arange(w) * 7 + np.arange(h - top - h // 4)[:, None] * 3) % 220
    Cb[top + h // 4:, :] = 16 + (np.arange(w) * 3) % 225
    Cr[top + h // 4:, :] = 16 + (np.arange(h - top - h // 4)[:, None] * 5 + np.zeros(w, np.int32)) % 225
    # 1-pixel outline marks the exact active area edges
    Y[0, :] = 235; Y[-1, :] = 235; Y[:, 0] = 235; Y[:, -1] = 235
    return Y, Cb, Cr


def subsample(Cb, Cr, cb_first=True):
    """4:4:4 -> per-pixel C byte + is_cb flag (co-sited pairs)."""
    h, w = Cb.shape
    is_cb = np.zeros((h, w), bool)
    is_cb[:, 0::2] = cb_first
    is_cb[:, 1::2] = not cb_first
    C = np.where(is_cb, Cb, Cr)
    if cb_first:
        # pair (2k, 2k+1) carries Cb[2k] and Cr[2k]
        C[:, 1::2] = Cr[:, 0::2][:, :C[:, 1::2].shape[1]]
    return C.astype(np.int32), is_cb


def build_bus(mode, Y, C, is_cb):
    """One frame of bus bytes: returns (vdata[2N], csel[2N]) as uint8 arrays."""
    H, V = mode.h_total, mode.v_total
    y = np.zeros((V, H), np.int32)
    c = np.zeros((V, H), np.int32)
    hs = (np.arange(H) < mode.h_sync)[None, :].repeat(V, 0)
    vs = np.zeros((V, H), bool)
    # VSync starts at the HSync leading edge of line 0 and ends at the HSync
    # leading edge v_sync lines later (progressive)
    vs[:mode.v_sync, :] = True
    flags = np.vectorize(lambda a, b: flags_byte(mode, a, b))(hs, vs)
    c[:, :] = flags
    y0, x0 = mode.v_first, mode.h_de_start
    y[y0:y0 + mode.height, x0:x0 + mode.width] = Y
    c[y0:y0 + mode.height, x0:x0 + mode.width] = C
    # CSel: Cb phase (low) on the pixels flagged is_cb, alternating everywhere
    # else with the same parity as the active area
    col_parity = (np.arange(H) - x0) % 2          # 0 on the first active pixel
    first_is_cb = bool(is_cb[0, 0])
    csel_px = ((col_parity == 0) != first_is_cb).astype(np.uint8)[None, :].repeat(V, 0)
    if mode.khz15:
        # 15 kHz: every byte is held for two cycles (Y Y C C); the decoder
        # takes C on the third cycle after the CSel edge
        vd = np.stack([y, y, c, c], axis=2).astype(np.uint8)
        cs = np.repeat(csel_px[:, :, None], 4, axis=2)
    else:
        vd = np.stack([y, c], axis=2).astype(np.uint8)
        cs = np.repeat(csel_px[:, :, None], 2, axis=2)
    return vd.reshape(-1), cs.reshape(-1)


def expected_rgb(Y, C, is_cb, state=None):
    """Bit-exact model of ycbcr422_to_rgb.v for the active area (raster order).

    Chroma registers persist across lines; they only advance on active
    pixels, plus one prev<=cur transfer on the cycle after DE falls.
    Output pixel j of a line uses prev after processing stream cycle j+2.
    """
    h, w = Y.shape
    cur_cb = cur_cr = prev_cb = prev_cr = 128
    if state is not None:
        cur_cb, cur_cr, prev_cb, prev_cr = state
    out_cb = np.zeros((h, w), np.int32); out_cr = np.zeros((h, w), np.int32)
    for r in range(h):
        pa_cb = np.zeros(w + 2, np.int32); pa_cr = np.zeros(w + 2, np.int32)
        for t in range(w + 2):
            if t < w:
                if is_cb[r, t]:
                    prev_cb, prev_cr = cur_cb, cur_cr
                    cur_cb = C[r, t]
                else:
                    cur_cr = C[r, t]
            elif t == w:
                prev_cb, prev_cr = cur_cb, cur_cr
            pa_cb[t] = prev_cb; pa_cr[t] = prev_cr
        idx = np.minimum(np.arange(w) + 2, w + 1)
        out_cb[r] = pa_cb[idx]; out_cr[r] = pa_cr[idx]
    return ycbcr_to_rgb(Y, out_cb, out_cr), (cur_cb, cur_cr, prev_cb, prev_cr)


def ycbcr_to_rgb(Y, Cb, Cr):
    y = Y.astype(np.int64); cb = Cb.astype(np.int64) - 128; cr = Cr.astype(np.int64) - 128
    r = (75 * y + 102 * cr - 1224) >> 6
    g = (75 * y - 51 * cr - 25 * cb - 1224) >> 6
    b = (75 * y + 129 * cb - 1224) >> 6
    return np.clip(np.dstack([r, g, b]), 0, 255).astype(np.uint8)
