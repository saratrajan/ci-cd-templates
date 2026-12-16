#!/usr/bin/env bash
# Fixture for media-pipeline.yml: a 2 second clip and a browser screenshot.
set -euo pipefail
out=${1:?output folder}
mkdir -p "$out"

ffmpeg -loglevel error -y -f lavfi -i testsrc=size=320x240:rate=25:duration=2 \
  -f lavfi -i sine=frequency=440:duration=2 -shortest -pix_fmt yuv420p "$out/clip.mp4"
seconds=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$out/clip.mp4")
awk -v s="$seconds" 'BEGIN { exit !(s > 1.9 && s < 2.1) }'

"${CHROME_HEADLESS_SHELL:?}" --no-sandbox --disable-gpu --window-size=320,240 \
  --screenshot="$PWD/$out/frame.png" 'data:text/html,<h1>ok</h1>'
test -s "$out/frame.png"
echo "Made a ${seconds}s clip and a screenshot in $out"
