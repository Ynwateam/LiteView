"""Measure the 30 to 60 fps path against 180 unseen frames per scene."""
import subprocess
import numpy as np
import bake
import world


def render(tag, name):
    crops, windows = [], {}
    with open(f'{tag}-{name}.log', 'w') as log, subprocess.Popen(
            ['./' + tag, name + '.lv', '2'], stdout=subprocess.PIPE, stderr=log) as proc:
        for i in range(361):
            data = proc.stdout.read(1920 * 1080 * 3)
            frame = np.frombuffer(data, 'u1').reshape(1080, 1920, 3)
            crops.append(frame[60:1020:4, 420:1500:4].copy())
            if name == 'fuji' and i < 300:
                # The tower moves three pixels left per display interval.
                x = 1270 - 3 * (i - 180)
                if 540 < x < 1382:
                    windows[i] = np.stack([frame[y-39:y-15, x-100:x+100, 1]
                                           for y in range(752, 423, -82)]).astype(float)
        assert not proc.stdout.read(1) and not proc.wait()
    if windows:
        values = [abs(windows[i] - (windows[i-1] + windows[i+1]) * .5).mean()
                  for i in windows if i % 2 and i-1 in windows and i+1 in windows]
        print(tag, 'window deviation', round(np.mean(values), 3), 'frames', len(values))
    return np.stack(crops)


for scene in ['fuji', 'city', 'canyon']:
    world.layers = []
    world.r.seed(45)
    getattr(world, scene)()
    reference = np.stack([np.asarray(bake.draw(i, scene))[60:1020:4, 420:1500:4].copy()
                          for i in range(1, 360, 2)]).astype('i2')
    previous = render('previous', scene)
    motion = render('motion', scene)
    assert np.array_equal(previous[::2], motion[::2])
    for label, sequence in [('hold', previous[:-2:2]), ('previous', previous[1::2]),
                            ('motion', motion[1::2])]:
        errors = abs(sequence - reference).mean(axis=(1, 2, 3))
        print(scene, label, 'RGB MAE', round(errors.mean(), 4),
              'p95', round(np.percentile(errors, 95), 3), flush=True)
