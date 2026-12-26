#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
Scripts/ffmpeg.sh macosx
prefix=.build/vendor/macosx
clang -std=c17 -Wall -Wextra -Werror -ISources/CFandir/include -I"$prefix/include" \
  Sources/CFandir/Reader.c Tests/reader.c "$prefix"/lib/*.a -lz \
  -framework Security -framework CoreFoundation -framework CoreMedia -framework CoreVideo -o .build/reader-test
.build/reader-test "$@"
