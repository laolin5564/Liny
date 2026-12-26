#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
node --test iOS/Testing/fixture.test.mjs
iOS/Testing/interop.sh
device="${LINY_SIMULATOR_ID:-}"
if [[ -z "$device" ]]; then
    device="$(xcrun simctl list devices available -j | python3 -c '
import json,sys
phones = [d for devices in json.load(sys.stdin)["devices"].values() for d in devices if d["name"].startswith("iPhone")]
if not phones: sys.exit("没有可用的 iPhone 模拟器")
print(next((d for d in phones if d["state"]=="Booted"), phones[-1])["udid"])
')"
fi
mkdir -p .build/ios
log="$(mktemp "$PWD/.build/ios/fixture.XXXXXX")"
node iOS/Testing/fixture.mjs > "$log" 2>&1 &
peer=$!
trap 'kill "$peer" 2>/dev/null || true; wait "$peer" 2>/dev/null || true; rm -f "$log"' EXIT
for ((i=0; i<100; i++)); do
    if grep -q 'test peer ready' "$log"; then break; fi
    if ! kill -0 "$peer" 2>/dev/null; then cat "$log"; exit 1; fi
    sleep 0.1
done
grep -q 'test peer ready' "$log" || { cat "$log"; exit 1; }
xcodebuild -project iOS/Liny.xcodeproj -scheme Liny -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath .build/ios/Derived \
    -parallel-testing-enabled NO test "$@"
