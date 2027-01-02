"""Check the visible inset of the output card, with and without trailing diff counts."""
import subprocess
import sys

from driver import UI


ui = UI(*sys.argv[1:])
ui.open_case('session-preview-live')
rows = [ui.element(f'preview-answer:{kind}')['frame'] for kind in ('tasks', 'changes')]
screen = ui.capture('output-card')[0]['frame']
width, height = round(screen['width']), round(screen['height'])
# The whole row is one accessibility element. Measure the accessory in the rendered row.
pixels = subprocess.check_output([
    'ffmpeg', '-v', 'error', '-i', str(ui.output / 'output-card.png'), '-vf',
    f'scale={width}:{height},format=gray', '-f', 'rawvideo', '-',
])


def trailing_inset(frame):
    right = round(frame['x'] + frame['width'])
    center = round(frame['y'] + frame['height'] / 2)
    # Scan the central band to exclude the separator and rounded corners.
    band = [pixels[y * width + right - 32:y * width + right] for y in range(center - 8, center + 8)]
    for inset in range(32):
        if any(abs(line[-1 - inset] - line[0]) > 24 for line in band):
            return inset
    raise AssertionError(f'Missing disclosure in {frame}')


insets = [trailing_inset(row) for row in rows]
print('Task and file disclosure insets (pt):', insets)
assert all(12 <= inset <= 20 for inset in insets), insets
assert abs(insets[0] - insets[1]) <= 1, insets
