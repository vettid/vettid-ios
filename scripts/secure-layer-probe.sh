#!/usr/bin/env bash
# Takes simulator screenshots of the secure-layer probe test (AppTests/SecureLayerProbeTests.swift):
# a red SwiftUI colour and a green Metal square on the secure layer, switched on, off and on again. Prints the share of red and green
# pixels of each picture: on a layer that hides captures they are about zero while it is on.
# Usage: scripts/secure-layer-probe.sh <output dir>   (one xcodebuild at a time)
set -euo pipefail
out=${1:?output dir}
mkdir -p "${out}"
phase="${out}/phase"
: > "${phase}"
cd "$(dirname "$0")/.."
dest=$(scripts/simulator-destination.sh)
TEST_RUNNER_VETTID_TEST_SECURE_PROBE="${phase}" xcodebuild test -project VettID.xcodeproj -scheme VettID -destination "${dest}" \
  -parallel-testing-enabled NO -only-testing:VettIDTests/SecureLayerProbeTests > "${out}/xcodebuild.log" 2>&1 &
pid=$!
last=""
while kill -0 "${pid}" 2>/dev/null; do
  now=$(cat "${phase}" 2>/dev/null || true)
  if [[ -n "${now}" && "${now}" != "${last}" && "${now}" != "done" ]]; then
    last="${now}"
    sleep 3
    xcrun simctl io booted screenshot "${out}/${now}.png" >/dev/null 2>&1 || true
  fi
  sleep 1
done
wait "${pid}" || true
python3 -I - "${out}" <<'PY'
import glob, os, struct, sys, zlib

def pixels(path):
    data = open(path, "rb").read()
    pos, idat, w, h, ch = 8, b"", 0, 0, 0
    while pos < len(data):
        n, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + n]
        if kind == b"IHDR":
            w, h, depth, ctype, _, _, interlace = struct.unpack(">IIBBBBB", body)
            assert depth == 8 and interlace == 0 and ctype in (2, 6), "unsupported PNG"
            ch = 3 if ctype == 2 else 4
        elif kind == b"IDAT":
            idat += body
        pos += 12 + n
    raw, stride, prev, out = zlib.decompress(idat), w * ch, bytearray(w * ch), []
    for y in range(h):
        f = raw[y * (stride + 1)]
        row = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for x in range(stride):
            a = row[x - ch] if x >= ch else 0
            b = prev[x]
            c = prev[x - ch] if x >= ch else 0
            if f == 1: row[x] = (row[x] + a) & 255
            elif f == 2: row[x] = (row[x] + b) & 255
            elif f == 3: row[x] = (row[x] + ((a + b) >> 1)) & 255
            elif f == 4:
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                pr = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                row[x] = (row[x] + pr) & 255
        out.append(row)
        prev = row
    return out, w, h, ch

for p in sorted(glob.glob(os.path.join(sys.argv[1], "*.png"))):
    rows, w, h, ch = pixels(p)
    red = green = 0
    for row in rows:
        for x in range(0, w * ch, ch * 4):
            r, g, b = row[x], row[x + 1], row[x + 2]
            red += r > 200 and g < 90 and b < 90
            green += g > 200 and r < 60 and b < 60
    total = h * ((w * ch) // (ch * 4) + 1)
    print(f"{os.path.basename(p)}: red {red / total:.1%} green {green / total:.1%}")
PY
