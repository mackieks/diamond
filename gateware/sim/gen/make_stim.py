"""Build one frame of testbench stimulus.

  make_stim.py --mode 720p        OUT      synthetic VI bus frame
  make_stim.py --vi NAME          OUT      bus timing from a VI register model (vi_regs.py, not in this repository)
  make_stim.py --capture bytes.npy OUT     frame taken from a decoded capture

Writes OUT.hex (one 3-digit hex word {csel, vdata} per VClock cycle, one
frame starting at the VSync line's HSync leading edge) and OUT.npz (mode
parameters plus the active-area Y / C / is_cb planes for the checker).
Interlaced --vi modes write one whole frame (two fields); the npz then also
lists the expected output per field ("spans").
"""
import argparse, json
import numpy as np
import vibus
try:
    import vi_regs          # a VI register model for --vi: not part of this repository
except ImportError:
    vi_regs = None


def from_capture(path, frame_index=3):
    v = np.load(path)
    n = len(v) - (len(v) % 2)
    par = 0 if (v[0:n:2] == 0).mean() > (v[1:n:2] == 0).mean() else 1
    y = v[par:n - 1:2].astype(np.int32)
    c = v[par + 1:n:2].astype(np.int32)
    m = min(len(y), len(c)); y, c = y[:m], c[:m]
    blank = y == 0
    def held(bit):
        f = np.where(blank, (c >> bit) & 1, -1)
        idx = np.where(f >= 0, np.arange(m), 0)
        np.maximum.accumulate(idx, out=idx)
        return f[idx]
    H, V = held(vibus.FLAG_H), held(vibus.FLAG_V)
    hs0 = np.nonzero((H[1:] == 0) & (H[:-1] == 1))[0] + 1
    vs0 = np.nonzero((V[1:] == 0) & (V[:-1] == 1))[0] + 1
    start = int(vs0[frame_index])
    line_len = int(np.median(np.diff(hs0)))
    frame_len = int(np.median(np.diff(vs0)))
    assert start in set(hs0.tolist()), 'VSync does not start on an HSync edge'
    fy = y[start:start + frame_len].reshape(-1, line_len)
    fc = c[start:start + frame_len].reshape(-1, line_len)
    de = fy != 0
    rows = np.nonzero(de.any(1))[0]; cols = np.nonzero(de.any(0))[0]
    mode = vibus.Mode('capture', 54.0, line_len, int(np.argmax(H[start:start + line_len] == 1)),
                      int(cols[0]), int(cols[-1] - cols[0] + 1), frame_len // line_len,
                      int(np.argmax(V[start::line_len][:50] == 1)), int(rows[0]), int(rows[-1] - rows[0] + 1))
    Y = fy[mode.v_first:mode.v_first + mode.height, mode.h_de_start:mode.h_de_start + mode.width]
    C = fc[mode.v_first:mode.v_first + mode.height, mode.h_de_start:mode.h_de_start + mode.width]
    assert (Y != 0).all(), 'capture has Y = 0 inside the active area'
    # CSel is not in the capture: rebuild it toggling every pixel, Cb on the
    # first active pixel (the parity cannot be recovered from the data)
    is_cb = np.zeros(Y.shape, bool); is_cb[:, 0::2] = True
    vd = np.empty((mode.v_total, mode.h_total, 2), np.uint8)
    vd[:, :, 0] = fy; vd[:, :, 1] = fc
    col_parity = (np.arange(mode.h_total) - mode.h_de_start) % 2
    cs = np.repeat((col_parity == 1).astype(np.uint8)[None, :, None], mode.v_total, 0).repeat(2, 2)
    return mode, Y, C, is_cb, vd.reshape(-1), cs.reshape(-1)


def main():
    ap = argparse.ArgumentParser()
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument('--mode', choices=sorted(vibus.MODES))
    g.add_argument('--capture')
    g.add_argument('--vi', choices=sorted(vi_regs.MODES) if vi_regs else [])
    ap.add_argument('--frame', type=int, default=3, help='capture frame index')
    ap.add_argument('out')
    a = ap.parse_args()
    spans = None
    if a.vi and vi_regs.is_interlaced(a.vi):
        mode = vi_regs.mode(a.vi)
        frame = vibus.Mode('frame', 0, 0, 0, 0, mode.width, 0, 0, 0, 2 * mode.height)
        Y, Cb, Cr = vibus.test_pattern(frame)
        C, is_cb = vibus.subsample(Cb, Cr, cb_first=True)
        vd, cs, spans = vi_regs.build_interlaced(a.vi, Y, C, is_cb)
    elif a.mode or a.vi:
        mode = vibus.MODES[a.mode] if a.mode else vi_regs.mode(a.vi)
        Y, Cb, Cr = vibus.test_pattern(mode)
        C, is_cb = vibus.subsample(Cb, Cr, cb_first=True)
        vd, cs = vibus.build_bus(mode, Y, C, is_cb)
    else:
        mode, Y, C, is_cb, vd, cs = from_capture(a.capture, a.frame)
    words = (cs.astype(np.uint16) << 8) | vd
    with open(a.out + '.hex', 'w') as f:
        f.write('\n'.join('%03x' % w for w in words.tolist()))
        f.write('\n')
    np.savez(a.out + '.npz', mode=json.dumps(mode.__dict__), Y=Y, C=C, is_cb=is_cb,
             spans=json.dumps(spans))
    print(json.dumps(mode.__dict__), 'cycles/frame', len(words))


if __name__ == '__main__':
    main()
