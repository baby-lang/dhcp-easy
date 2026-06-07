#!/usr/bin/env python3
from pathlib import Path
import math
import struct
import zlib

ROOT = Path(__file__).resolve().parent
ICON_DIR = ROOT / "icon"
ICONSET = ICON_DIR / "AppIcon.iconset"
ICON_DIR.mkdir(exist_ok=True)
if ICONSET.exists():
    for item in ICONSET.iterdir():
        item.unlink()
else:
    ICONSET.mkdir(exist_ok=True)


def mix(a, b, t):
    return tuple(int(a[i] * (1 - t) + b[i] * t) for i in range(4))


def over(dst, src):
    sa = src[3] / 255
    da = dst[3] / 255
    out_a = sa + da * (1 - sa)
    if out_a <= 0:
        return (0, 0, 0, 0)
    return tuple(
        int((src[i] * sa + dst[i] * da * (1 - sa)) / out_a)
        for i in range(3)
    ) + (int(out_a * 255),)


def rounded_rect_alpha(x, y, left, top, right, bottom, radius):
    if x < left or x > right or y < top or y > bottom:
        return 0
    cx = min(max(x, left + radius), right - radius)
    cy = min(max(y, top + radius), bottom - radius)
    d = math.hypot(x - cx, y - cy)
    return max(0, min(1, radius + 0.5 - d))


def line_alpha(px, py, ax, ay, bx, by, width):
    vx, vy = bx - ax, by - ay
    wx, wy = px - ax, py - ay
    length2 = vx * vx + vy * vy
    t = 0 if length2 == 0 else max(0, min(1, (wx * vx + wy * vy) / length2))
    cx, cy = ax + t * vx, ay + t * vy
    d = math.hypot(px - cx, py - cy)
    return max(0, min(1, width / 2 + 0.5 - d))


def circle_alpha(px, py, cx, cy, r):
    d = math.hypot(px - cx, py - cy)
    return max(0, min(1, r + 0.5 - d))


def draw_base(size=1024):
    data = [(0, 0, 0, 0)] * (size * size)
    radius = 220
    for y in range(size):
        for x in range(size):
            a = rounded_rect_alpha(x, y, 0, 0, size - 1, size - 1, radius)
            if a <= 0:
                continue
            t = (x * 0.58 + y * 0.42) / size
            color = mix((20, 132, 98, 255), (24, 74, 165, 255), t)
            glow1 = max(0, 1 - math.hypot(x - 190, y - 160) / 620)
            glow2 = max(0, 1 - math.hypot(x - 840, y - 820) / 520)
            color = mix(color, (76, 222, 176, 255), glow1 * 0.38)
            color = mix(color, (96, 160, 255, 255), glow2 * 0.30)
            data[y * size + x] = color[:3] + (int(255 * a),)
    return data


def paint(data, size, color, alpha_func):
    for y in range(size):
        for x in range(size):
            a = alpha_func(x, y)
            if a > 0:
                src = color[:3] + (int(color[3] * a),)
                data[y * size + x] = over(data[y * size + x], src)


def make_icon(size=1024):
    data = draw_base(size)
    s = size / 1024
    nodes = [
        (512 * s, 350 * s, 94 * s),
        (280 * s, 650 * s, 78 * s),
        (512 * s, 710 * s, 78 * s),
        (744 * s, 650 * s, 78 * s),
    ]
    center = nodes[0]

    for node in nodes[1:]:
        paint(data, size, (255, 255, 255, 228), lambda x, y, n=node: line_alpha(x, y, center[0], center[1], n[0], n[1], 54 * s))

    for x, y, r in nodes:
        paint(data, size, (5, 40, 50, 58), lambda px, py, x=x, y=y, r=r: circle_alpha(px, py, x, y + 12 * s, r))
        paint(data, size, (250, 255, 252, 255), lambda px, py, x=x, y=y, r=r: circle_alpha(px, py, x, y, r))
        paint(data, size, (18, 142, 116, 255), lambda px, py, x=x, y=y, r=r: circle_alpha(px, py, x, y, r * 0.48))

    for idx, width in enumerate([48, 78, 112]):
        x = (260 + idx * 150) * s
        y = 835 * s
        w = 112 * s
        h = 70 * s
        paint(data, size, (255, 255, 255, 226), lambda px, py, x=x, y=y, w=w, h=h: rounded_rect_alpha(px, py, x, y, x + w, y + h, 18 * s))
        paint(data, size, (116, 198, 255, 235), lambda px, py, x=x, y=y, w=width * s, h=h: rounded_rect_alpha(px, py, x, y, x + w, y + h, 18 * s))

    return data


def resize_nearest(data, src, dst):
    out = []
    for y in range(dst):
        sy = min(src - 1, int(y * src / dst))
        row = sy * src
        for x in range(dst):
            sx = min(src - 1, int(x * src / dst))
            out.append(data[row + sx])
    return out


def write_png(path, data, size):
    raw = bytearray()
    for y in range(size):
        raw.append(0)
        for x in range(size):
            raw.extend(data[y * size + x])
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xffffffff)
    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9))
    png += chunk(b"IEND", b"")
    path.write_bytes(png)


base = make_icon(1024)
write_png(ICON_DIR / "icon_1024.png", base, 1024)

outputs = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for filename, pixels in outputs:
    img = base if pixels == 1024 else resize_nearest(base, 1024, pixels)
    write_png(ICONSET / filename, img, pixels)

chunks = []
for chunk_type, filename in [
    (b"icp4", "icon_16x16.png"),
    (b"icp5", "icon_32x32.png"),
    (b"icp6", "icon_32x32@2x.png"),
    (b"ic07", "icon_128x128.png"),
    (b"ic08", "icon_256x256.png"),
    (b"ic09", "icon_512x512.png"),
    (b"ic10", "icon_512x512@2x.png"),
]:
    payload = (ICONSET / filename).read_bytes()
    chunks.append(chunk_type + struct.pack(">I", len(payload) + 8) + payload)

body = b"".join(chunks)
(ICON_DIR / "AppIcon.icns").write_bytes(b"icns" + struct.pack(">I", len(body) + 8) + body)
print(ICON_DIR / "AppIcon.icns")
