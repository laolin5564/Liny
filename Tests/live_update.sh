#!/bin/bash
# Explicit end-to-end update on a developer Mac: local signing identity, HTTP download,
# quitting with an open sheet, replacement, relaunch and rollback.
# Uses its own bundle identifier and a temporary folder. Never touches Liny or its data.
# An optional folder, such as /Applications, holds the synthetic app during the run.
set -euo pipefail
cd "$(dirname "$0")/.."
pin="$(tr -d '[:space:]' < "$HOME/.config/liny/local-signing.sha1")"
id=cn.laolin.minicode.updatetest
app="${1:-}/Liny Update Test.app"
if [[ -n "${1:-}" && -e "$app" ]]; then echo "$app 已存在" >&2; exit 2; fi
work="$(mktemp -d /private/tmp/liny-live-update.XXXXXX)"
if [[ -z "${1:-}" ]]; then app="$work/apps/Liny Update Test.app"; fi
port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
cleanup() {
  kill "$server" 2>/dev/null || true
  wait "$server" 2>/dev/null || true
  pkill -f "$app/Contents/MacOS/Liny" 2>/dev/null || true
  "$lsregister" -u "$app" 2>/dev/null || true
  rm -rf "$app"
  defaults delete "$id" 2>/dev/null || true
  rm -rf "$work"
}
mkdir -p "$work"/{www,apps,Updates}
python3 -m http.server "$port" --bind localhost --directory "$work/www" >/dev/null 2>&1 &
server=$!
trap cleanup EXIT
swiftc -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 Client/AppUpdate.swift Tests/live_update.swift -o "$work/harness"

make_app() { # path build signer [crash]
  mkdir -p "$1/Contents/MacOS"
  cp "$work/harness" "$1/Contents/MacOS/Liny"
  python3 - "$1/Contents/Info.plist" "$2" "$id" "$port" "$work" "${4:-}" <<'PY'
import plistlib, sys
path, build, identifier, port, root, crash = sys.argv[1:]
info = {"CFBundleIdentifier": identifier, "CFBundleExecutable": "Liny", "CFBundlePackageType": "APPL",
        "CFBundleVersion": build, "CFBundleShortVersionString": f"0.0.{build}", "LSMinimumSystemVersion": "14.0",
        "LSUIElement": True, "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True},
        "LinyUpdateURL": f"http://localhost:{port}/", "HarnessRoot": root}
if crash:
    info["HarnessCrash"] = True
plistlib.dump(info, open(path, "wb"))
PY
  codesign --force --sign "$3" --timestamp=none --identifier "$id" "$1"
}

offer() { # build signer [crash]
  rm -rf "$work/build"
  make_app "$work/build/Liny.app" "$@"
  ditto -c -k --norsrc --noextattr --keepParent "$work/build/Liny.app" "$work/new.zip"
  python3 - "$work" "$1" "$id" <<'PY'
import hashlib, json, sys
from pathlib import Path
root, build, identifier = Path(sys.argv[1]), *sys.argv[2:]
data = (root / "new.zip").read_bytes()
sha = hashlib.sha256(data).hexdigest()
(root / "www" / f"{sha}.zip").write_bytes(data)
(root / "www/latest.json").write_text(json.dumps({
    "app": identifier, "version": f"0.0.{build}", "build": build, "minimumSystem": "14.0",
    "size": len(data), "sha256": sha, "notes": "test"}))
PY
}

expect() { # seconds text
  for ((i = 0; i < $1 * 5; i++)); do
    if grep -Fq "$2" "$work/events" 2>/dev/null; then echo "✓ $2"; return; fi
    sleep 0.2
  done
  echo "✗ 没有等到：$2"; cat "$work/events" "$work/Updates/install.log" 2>/dev/null || true
  exit 1
}

make_app "$app" 1 "$pin"
offer 2 "$pin"
open "$app"
expect 40 '1 launched enabled=true message=-'
expect 40 '1 ready 2'
expect 60 '2 launched enabled=true message=-'
expect 40 '2 check current'
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$work/Updates/previous/Contents/Info.plist")" == 1

offer 3 -
rm "$work/events"
sleep 1
open "$app"
expect 40 '2 download failed("新版本的签名与当前 Liny 不一致，已停止更新。")'

offer 4 "$pin" crash
rm "$work/events"
sleep 1
open "$app"
expect 40 '2 ready 4'
expect 90 '新版本未能启动，已换回 Liny 0.0.2。'
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")" == 2
echo '在线更新实机流程通过'
