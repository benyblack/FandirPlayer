#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
Scripts/fixtures.sh
if [[ ! -d Vendor/CFandir.xcframework/ios-arm64 ]]; then
  Scripts/build-apple.sh --mac-only
else
  Scripts/build-apple.sh
fi
Scripts/test-core.sh "$PWD"/Demo/Media/*
python3 Tests/network.py
python3 -m unittest discover -s Tests -p 'test_*.py'
