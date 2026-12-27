#!/bin/bash
# Archive a signed release, then verify the extracted bundle before returning it.
set -euo pipefail
signer="$(cd "$(dirname "$0")" && pwd)/signing.py"
sourceApp="$1"
dest="$2"
mode="${3:-release}"
flags=()
if [[ "$mode" == "community" ]]; then flags=(--community)
elif [[ "$mode" != "release" ]]; then echo '请选择 community 或 release。' >&2; exit 2; fi
if [[ "$(basename "$sourceApp")" != "Liny.app" || ! -d "$sourceApp/Contents" ]]; then
  echo "请选择已构建的 Liny.app" >&2
  exit 1
fi
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$sourceApp/Contents/Info.plist")" == "cn.laolin.minicode" ]]
python3 -B "$signer" verify "$sourceApp" ${flags[@]+"${flags[@]}"}
stamp="$sourceApp/Contents/Resources/Source.sha256"
if [[ "$mode" == release && -f "$stamp" ]]; then
  python3 -B "$(dirname "$signer")/release_source.py" verify "$stamp" "$(dirname "$signer")/.."
fi
tmp="$(mktemp -d "${TMPDIR:-/tmp}/minicode-zip.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
/usr/bin/ditto -c -k --norsrc --noextattr --keepParent "$sourceApp" "$tmp/Liny.zip"
/usr/bin/ditto -x -k "$tmp/Liny.zip" "$tmp/extracted"
app="$tmp/extracted/Liny.app"
if [[ "$mode" == community ]]; then
  python3 -B "$signer" verify "$app" --community
else
  python3 -B "$signer" compare "$sourceApp" "$app"
fi
for exe in MacOS/Liny Helpers/MiniEngine Helpers/LinyVision; do
  test -x "$app/Contents/$exe"
  /usr/bin/cmp "$sourceApp/Contents/$exe" "$app/Contents/$exe"
done
mkdir -p "$(dirname "$dest")"
mv "$tmp/Liny.zip" "$dest"
/usr/bin/shasum -a 256 "$dest"
