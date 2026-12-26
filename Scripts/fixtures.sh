#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Demo/Media
for codec in h264 hevc; do
  encoder=libx264
  extra=(-threads 4)
  if [[ $codec = hevc ]]; then encoder=libx265; extra=(-x265-params log-level=error:pools=4); fi
  ffmpeg -y -v error -f lavfi -i "testsrc2=size=640x360:rate=30:duration=6" \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=6" \
    -c:v "$encoder" -g 30 -bf 3 -preset fast "${extra[@]}" -c:a aac "Demo/Media/$codec.ts"
  ffmpeg -y -v error -i "Demo/Media/$codec.ts" -c:v copy -c:a ac3 "Demo/Media/$codec.mkv"
done
# Real alternating fields, including moving edges. Keep the tests independent of provider access.
for order in tff bff; do
  mode=interleave_top
  if [[ $order == bff ]]; then mode=interleave_bottom; fi
  ffmpeg -y -v error -f lavfi -i "testsrc2=size=640x384:rate=50:duration=6" \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=6" \
    -vf "tinterlace=mode=$mode" \
    -c:v libx264 -threads 4 -flags +ilme+ildct -x264-params "$order=1" -g 25 -bf 3 -c:a ac3 "Demo/Media/$order.ts"
done
