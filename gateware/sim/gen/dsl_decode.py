# Decode a DSView .dsl capture of the Wii digital video bus into one byte per VClock cycle.
import sys, zipfile, numpy as np
src, out = sys.argv[1], sys.argv[2]
z = zipfile.ZipFile(src)
NB = 15
BLK = 2097152 * 8
DATA_CH = {0: 6, 1: 4, 2: 2, 3: 0, 4: 3, 5: 1, 6: 5, 7: 7}   # probe index -> VData bit
CLK = 8
def ch(i, blk):
    return np.unpackbits(np.frombuffer(z.read(f'L-{i}/{blk}'), dtype=np.uint8), bitorder='little')

# ---- clock edges ----
edges = []
prev = None
for b in range(NB):
    c = ch(CLK, b).astype(np.int8)
    if prev is not None:
        c = np.concatenate(([prev], c)); off = b * BLK - 1
    else:
        off = 0
    e = np.nonzero(np.diff(c) == 1)[0] + 1 + off
    edges.append(e); prev = c[-1]
r = np.concatenate(edges).astype(np.float64)
T = 500.0 / 54.0
n = np.round(np.diff(r) / T).astype(np.int64)
print('edges', len(r), 'step histogram', np.bincount(n)[:6].tolist())
k = np.concatenate(([0], np.cumsum(n)))
A = np.vstack([k, np.ones_like(k, dtype=np.float64)]).T
(Tf, r0), *_ = np.linalg.lstsq(A, r, rcond=None)
res = r - (r0 + k * Tf)
W = 1025
ker = np.ones(W) / W
res_s = np.convolve(np.pad(res, (W//2, W//2), mode='edge'), ker, mode='valid')
print('period %.6f (%.5f MHz)  raw resid rms %.3f  after smoothing rms %.3f' % (Tf, 500/Tf, res.std(), (res - res_s).std()))
K = int(k[-1])
kk = np.arange(K + 1, dtype=np.float64)
grid = r0 + kk * Tf + np.interp(kk, k.astype(np.float64), res_s)

# ---- data transition phase relative to the tracked grid (first 3 blocks) ----
nb = 20; hist = np.zeros(nb)
for b in range(3):
    for i in DATA_CH:
        d = ch(i, b).astype(np.int8)
        t = (np.nonzero(np.diff(d) != 0)[0] + 1 + b * BLK).astype(np.float64)
        ki = np.searchsorted(grid, t) - 1
        ok = (ki >= 0) & (ki < K)
        ph = (t[ok] - grid[ki[ok]]) / Tf
        hist += np.histogram(ph, bins=nb, range=(0, 1))[0]
print('transition phase hist:', ' '.join('%d' % x for x in hist))
# sample in the middle of the quietest half-period
best = None
for s in range(nb):
    w = sum(hist[(s + j) % nb] for j in range(nb // 2))
    if best is None or w < best[0]: best = (w, s)
sample_phase = ((best[1] + nb / 4.0) / nb) % 1.0
print('quiet window starts at bin %d, sampling at phase %.3f' % (best[1], sample_phase))

# ---- sample data ----
pos = np.round(grid + sample_phase * Tf).astype(np.int64)
pos = pos[pos < NB * BLK - 1]
vals = np.zeros(len(pos), dtype=np.uint8)
for b in range(NB):
    lo, hi = np.searchsorted(pos, [b * BLK, (b + 1) * BLK])
    if lo == hi: continue
    p = pos[lo:hi] - b * BLK
    for i, bit in DATA_CH.items():
        d = ch(i, b)
        p2 = p[p < len(d)]
        vals[lo:lo + len(p2)] |= (d[p2] << bit).astype(np.uint8)
np.save(out, vals)
print('bytes', len(vals), 'saved to', out)
