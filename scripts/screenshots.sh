#!/usr/bin/env bash
# Takes the screenshots: runs the UI tests (KeelUITests) on an iPhone and an
# iPad simulator against the throwaway Stalwart with the demo account, then
# copies each screenshot out of the result bundle with its name, e.g.
# `iphone-dark-1-inbox.png`.
#
#   xcodegen generate && scripts/screenshots.sh [output dir]
#
# Needs macOS with Xcode. CI runs it after a merge that changes the app, and
# by hand for a branch (.github/workflows/screenshots.yml).
# The account is seeded afresh for each device, because opening mail marks
# it read.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$(mkdir -p "${1:-screenshots}" && cd "${1:-screenshots}" && pwd)"
DERIVED="$ROOT/build/DerivedData"
cd "$ROOT"

beautify() {
  if command -v xcbeautify >/dev/null; then xcbeautify --renderer github-actions; else cat; fi
}

# The newest simulator of a kind: an iPhone Pro, an iPad Pro 13-inch.
pick() {
  xcrun simctl list devices available -j | python3 -c '
import json, re, sys
kind = sys.argv[1]
best = None
for runtime, devices in json.load(sys.stdin)["devices"].items():
    match = re.search(r"iOS-(\d+)-(\d+)", runtime)
    if not match:
        continue
    version = tuple(map(int, match.groups()))
    for device in devices:
        name = device["name"]
        if not name.startswith(kind):
            continue
        if kind == "iPhone":
            fit = 2 if "Pro" in name and "Max" not in name else 1 if "Max" not in name and "Plus" not in name else 0
        else:
            fit = 2 if "Pro" in name and "13" in name else 1 if "Pro" in name or "Air" in name else 0
        if best is None or (version, fit) > best[0]:
            best = ((version, fit), device["udid"], name)
if best is None:
    sys.exit(f"No {kind} simulator")
print(best[1])
print(f"{kind}: {best[2]} (iOS {best[0][0][0]}.{best[0][0][1]})", file=sys.stderr)
' "$1"
}

# Screenshots out of a result bundle, named after their attachments.
export_screenshots() {
  local raw
  raw="$(mktemp -d)"
  xcrun xcresulttool export attachments --path "$1" --output-path "$raw" >/dev/null
  python3 - "$raw" "$OUT" "$2" <<'PY'
import json, os, re, shutil, sys
raw, out, kind = sys.argv[1:4]
copied = 0
try:
    with open(os.path.join(raw, "manifest.json")) as f:
        manifest = json.load(f)
    for test in manifest:
        for item in test.get("attachments", []):
            name = item.get("suggestedHumanReadableName") or item["exportedFileName"]
            name = re.sub(r"_\d+_[0-9A-Fa-f-]{36}(?=\.\w+$)", "", name)
            name = re.sub(r'[\\/:*?"<>|\r\n]', "-", name)
            # The screens the test names. What XCTest adds itself on a
            # failure (the element tree, its own shots) goes to debug/, to
            # see why a query found nothing.
            if re.match(r"(iphone|ipad)-.*\.(png|jpe?g|heic)$", name, re.I):
                shutil.copy(os.path.join(raw, item["exportedFileName"]), os.path.join(out, name))
                copied += 1
            else:
                debug = os.path.join(out, "debug")
                os.makedirs(debug, exist_ok=True)
                shutil.copy(os.path.join(raw, item["exportedFileName"]), os.path.join(debug, f"{kind}-{name}"))
except (OSError, KeyError, TypeError, ValueError) as error:
    print(f"manifest.json not as expected ({error}); copying the files as they are")
    for name in os.listdir(raw):
        if name.lower().endswith((".png", ".jpg", ".jpeg", ".heic")):
            shutil.copy(os.path.join(raw, name), os.path.join(out, name))
            copied += 1
print(f"{copied} screenshots → {out}")
PY
}

set -o pipefail
xcodebuild build-for-testing \
  -project Keel.xcodeproj \
  -scheme Keel \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$DERIVED" | beautify

status=0
for kind in iPhone iPad; do
  udid="$(pick "$kind")"
  # A simulator that is still booting answers UI queries too slowly; let it
  # finish first.
  xcrun simctl boot "$udid" 2>/dev/null || true
  xcrun simctl bootstatus "$udid" -b >/dev/null
  result="$ROOT/build/Screens-$kind.xcresult"
  # A second try for a flaky simulator, with the account seeded afresh.
  for attempt in 1 2; do
    scripts/dev-stalwart.sh start
    python3 scripts/demo-account.py
    rm -rf "$result"
    passed=1
    xcodebuild test-without-building \
      -project Keel.xcodeproj \
      -scheme Keel \
      -destination "id=$udid" \
      -derivedDataPath "$DERIVED" \
      -resultBundlePath "$result" \
      -only-testing:KeelUITests | beautify || passed=0
    [[ "$passed" == 1 ]] && break
    echo "$kind: attempt $attempt failed" >&2
  done
  [[ "$passed" == 1 ]] || status=1
  [[ -d "$result" ]] && export_screenshots "$result" "$kind"
done

exit "$status"
