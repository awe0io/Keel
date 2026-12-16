#!/usr/bin/env bash
# The app's unit tests (KeelTests) on the newest iPhone simulator, from a
# build-for-testing already in build/DerivedData (ios.yml builds it).
set -euo pipefail
cd "$(dirname "$0")/.."

udid=$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
best = None
for runtime, devices in json.load(sys.stdin)["devices"].items():
    match = re.search(r"iOS-(\d+)-(\d+)", runtime)
    if not match:
        continue
    version = tuple(map(int, match.groups()))
    for device in devices:
        if device["name"].startswith("iPhone") and (best is None or version > best[0]):
            best = (version, device["udid"])
if best is None:
    sys.exit("no iPhone simulator")
print(best[1])
')

xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b >/dev/null

# A second try for a flaky simulator, as screenshots.sh does.
for attempt in 1 2; do
  if xcodebuild test-without-building \
    -project Keel.xcodeproj \
    -scheme Keel \
    -destination "id=$udid" \
    -derivedDataPath build/DerivedData \
    -only-testing:KeelTests \
    | { if command -v xcbeautify >/dev/null; then xcbeautify --renderer github-actions; else cat; fi; }; then
    exit 0
  fi
  echo "app tests: attempt $attempt failed" >&2
done
exit 1
