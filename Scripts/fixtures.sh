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
ffmpeg -v error -y -i Demo/Media/h264.ts -c copy -movflags +faststart Demo/Media/h264.mp4
mkdir -p .build/controls
printf '1\n00:00:01,000 --> 00:00:03,000\nFirst cue\n\n2\n00:00:04,000 --> 00:00:05,000\nSecond cue\n' > .build/controls/text.srt
ffmpeg -v error -y -i Demo/Media/h264.mp4 -i .build/controls/text.srt -map 0:v -map 0:a -map 0:a -map 1:s \
  -metadata:s:a:0 language=eng -metadata:s:a:1 language=fra -metadata:s:s:0 language=eng -c copy Demo/Media/tracks.mkv
ffmpeg -v error -y -i Demo/Media/h264.ts -c copy -f hls -hls_time 1 -hls_list_size 0 .build/controls/index.m3u8
ffmpeg -v error -y -i Demo/Media/tff.ts -c copy -f hls -hls_time 1 -hls_list_size 0 .build/controls/fields.m3u8

# Independent format checks for HDR transfer and six discrete PCM channels.
for transfer in smpte2084 arib-std-b67; do
  ffmpeg -y -v error -f lavfi -i "testsrc2=size=320x192:rate=24:duration=1" \
    -pix_fmt yuv420p10le -color_primaries bt2020 -colorspace bt2020nc -color_trc "$transfer" \
    -c:v libx265 -preset ultrafast -x265-params log-level=error:pools=2:colorprim=bt2020:transfer=$transfer:colormatrix=bt2020nc ".build/controls/$transfer.mkv"
done
for codec in eac3 flac truehd dca; do
  ffmpeg -y -v error -cpuflags 0 -i Demo/Media/h264.mp4 \
    -f lavfi -i "aevalsrc=sin(440*t)|sin(550*t)|sin(660*t)|sin(220*t)|sin(770*t)|sin(880*t):s=48000:d=2:c=5.1" \
    -map 0:v -map 1:a -t 2 -c:v copy -c:a "$codec" -threads:a 1 -strict -2 ".build/controls/$codec.mkv"
done
