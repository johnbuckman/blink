#!/usr/bin/env python3
"""Fits blink-linux's SceneKit-imitation constants (BLINK_TUNE knobs) to the Mac's pictures.

    tools/linux/tune.py BLINK SAMPLES MACDIR WORKDIR [knob=value,...]

Renders the SceneKit-look cases of render-cases.txt at 400x300 with BLINK, scores each
against the Mac picture (RMSE over the picture, on grey for transparency), and moves one
knob at a time while the mean score improves (coordinate descent). Prints the best
BLINK_TUNE string; put the values in tuneDefaults in Sources/CBlinkRender/blink_render.c.
Needs Python 3 with Pillow and numpy.
"""
import os, subprocess, sys, math
import numpy as np
from PIL import Image

blink, samples, macdir, work = sys.argv[1:5]
start = dict(kv.split('=') for kv in sys.argv[5].split(',')) if len(sys.argv) > 5 and sys.argv[5] else {}
start = {k: float(v) for k, v in start.items()}
here = os.path.dirname(os.path.abspath(__file__))
os.makedirs(work, exist_ok=True)

BASE = ['-w', '400', '-h', '300', '--material', 'grey', '--backdrop', 'dark', '--lighting', 'studio', '--floor', 'matte']
WANT = os.environ.get('TUNE_CASES', 'shaded studio cap-studio adapter-st step-st m-clay m-plastic m-rubber m-metal m-anod m-hex '
                      'v-back v-right v-top v-front l-window l-sunset l-overcast light-st light-sh glossy ortho').split()
cases = []
for line in open(os.path.join(here, 'render-cases.txt')):
    if line.startswith('#') or '|' not in line:
        continue
    name, file, opts = [x.strip() for x in line.split('|')]
    if name in WANT:
        cases.append((name, file, opts.split()))

def load(path, size=None):
    im = Image.open(path).convert('RGBA')
    if size and im.size != size:
        im = im.resize(size, Image.LANCZOS)
    a = np.asarray(im).astype(np.float32) / 255
    rgb, al = a[..., :3], a[..., 3:4]
    return rgb * al + 0.5 * (1 - al)

refs = {n: load(os.path.join(macdir, n + '.png'), (400, 300)) for n, _, _ in cases}

def score(tune):
    env = dict(os.environ, BLINK_TUNE=','.join(f'{k}={v:g}' for k, v in tune.items()))
    procs = []
    for n, f, o in cases:
        out = os.path.join(work, n + '.png')
        procs.append((n, out, subprocess.Popen([blink, 'render', os.path.join(samples, f), '-o', out] + BASE + o,
                                                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)))
        if len(procs) % 3 == 0:
            for _, _, p in procs[-3:]:
                p.wait()
    errs = {}
    for n, out, p in procs:
        p.wait()
        d = load(out) - refs[n]
        errs[n] = float(np.sqrt(np.mean(d * d)))
    return float(np.mean(list(errs.values()))), errs

KNOBS = {   # name: (min, max, first step)
    'iblrot': (-math.pi, math.pi, math.pi / 4), 'iblflip': (0, 1, 1),
    'direct': (0.2, 3, 0.25), 'ibl': (0.2, 4, 0.3), 'ibldiffuse': (0.2, 3, 0.25), 'spec': (0, 4, 0.3),
    'specdirect': (0, 4, 0.3), 'ao': (0, 3, 0.3), 'aoradius': (0.02, 0.3, 0.03), 'shadowmodel': (0, 1, 0.25),
    'shadowsoft': (0.0005, 0.02, 0.002), 'shadowfloor': (0.3, 2, 0.2), 'floorao': (0, 2, 0.2),
    'floorlight': (0.3, 3, 0.25), 'floorlight_albedo': (0.3, 1, 0.08), 'exposure': (0.5, 2, 0.1),
    'aospec': (0, 1, 0.25), 'metalspec': (0.5, 3, 0.25), 'glassopacity': (0.05, 0.9, 0.1), 'resinopacity': (0.3, 1, 0.1),
    'glasstint': (0, 3, 0.3), 'fresnelexp': (0.5, 5, 0.5),
}
only = os.environ.get('TUNE_KNOBS')
order = only.split() if only else list(KNOBS)
best = dict(start)
bs, berr = score(best)
print(f'start {bs:.4f}', flush=True)
for rnd in range(int(os.environ.get('TUNE_ROUNDS', '2'))):
    for k in order:
        lo, hi, step = KNOBS[k]
        cur = best.get(k)
        if cur is None:
            cur = float(subprocess.run([blink, '--tune-default', k], capture_output=True, text=True).stdout or 0)
        if k == 'iblflip':
            trials = [1 - round(cur)]
        elif k == 'iblrot':
            trials = [cur + i * step for i in range(-3, 5) if i != 0]
        else:
            s = step / (2 ** rnd)
            trials = [cur - 2 * s, cur - s, cur + s, cur + 2 * s]
        improved = False
        for t in trials:
            t = max(lo, min(hi, t))
            trial = dict(best, **{k: t})
            sc, err = score(trial)
            if sc < bs - 1e-4:
                bs, berr, best, improved = sc, err, trial, True
        print(f'round {rnd} {k:<18} {best.get(k, cur):8.4f}  score {bs:.4f}' + ('  *' if improved else ''), flush=True)
print('BLINK_TUNE=' + ','.join(f'{k}={v:g}' for k, v in best.items()))
for n, e in sorted(berr.items(), key=lambda x: -x[1]):
    print(f'  {n:<12} {e:.4f}')
