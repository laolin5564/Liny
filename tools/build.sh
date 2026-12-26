#!/bin/bash
# Usage: tools/build.sh <output directory> [community|release|debug]
set -euo pipefail
cd "$(dirname "$0")/.."
repo="$PWD"
target="$1"
style="${2:-}"
if [[ -z "$style" ]]; then
  if [[ -f "$HOME/.config/liny/local-signing.sha1" ]]; then style=release; else style=community; fi
fi
case "$style" in
  community|debug|release) ;;
  *) echo '请选择 community、release 或 debug。' >&2; exit 2 ;;
esac
cache="${MINICODE_BUILD_CACHE:-$repo/.build}"
mkdir -p "$target" "$cache"
target="$(cd "$target" && pwd)"
cache="$(cd "$cache" && pwd)"
buildTemp="${TMPDIR:-/tmp}"
tmp="$(mktemp -d "${buildTemp%/}/minicode-build.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
name=Liny
options=(-O -whole-module-optimization)
signOptions=()
if [[ "$style" == "community" ]]; then signOptions=(--community); fi
if [[ "$style" == "debug" ]]; then
  options=(-Onone -D DEBUG)
  name=LinyQA
  signOptions=(--debug)
fi
app="$tmp/$name.app"
mkdir -p "$app/Contents"/{MacOS,Resources,Helpers}
cp -X LICENSE "$app/Contents/Resources/LICENSE"
cp -X Resources/Info.plist "$app/Contents/Info.plist"
if [[ "$style" == "debug" ]]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier cn.laolin.minicode.qa' \
    -c "Set :CFBundleName $name" -c "Set :CFBundleDisplayName $name" \
    -c "Set :CFBundleExecutable $name" "$app/Contents/Info.plist"
fi
plutil -lint "$app/Contents/Info.plist"
if [[ ! -f "$cache/AppIcon.icns" || tools/icon.swift -nt "$cache/AppIcon.icns" ]]; then
  swift tools/icon.swift "$cache/AppIcon.iconset"
  /usr/bin/iconutil -c icns -o "$cache/AppIcon.icns" "$cache/AppIcon.iconset"
fi
cp -X "$cache/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
# Source distributions use the built-in SF Symbols. Private builds may supply their own artwork.
if [[ "$style" != community ]]; then
  for image in Resources/QuotaLogos/Quota*.{svg,png}; do
    if [[ -f "$image" ]]; then cp -X "$image" "$app/Contents/Resources/"; fi
  done
fi
if [[ ! -x "$cache/bin/MiniEngine" || -n "$(find Backend -type f \( -name "*.py" -o -name "*.pl" \) -newer "$cache/bin/MiniEngine" -print -quit)" || tools/engine.sh -nt "$cache/bin/MiniEngine" ]]; then
  ./tools/engine.sh "$cache" "${MINICODE_BUILD_PYTHON:-}"
fi
cp -X "$cache/bin/MiniEngine" "$app/Contents/Helpers/MiniEngine"
noticePython="${MINICODE_BUILD_PYTHON:-$cache/pack-env/bin/python}"
if ! test -x "$noticePython"; then noticePython=python3; fi
"$noticePython" -B tools/notices.py "$app/Contents/Resources/THIRD-PARTY-NOTICES.txt"
client=()
for source in Client/*.swift; do
  if [[ "$source" =~ \ [0-9]+\.swift$ && -f "${source% *}.swift" ]]; then continue; fi
  client+=("$source")
done
swiftc -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 -O tools/screen.swift -o "$app/Contents/Helpers/LinyVision"
swiftc -swift-version 5 -target arm64-apple-macosx14.0 "${options[@]}" -module-name "$name" -j 6 "${client[@]}" -o "$app/Contents/MacOS/$name"
python3 -B tools/signing.py sign "$app" ${signOptions[@]+"${signOptions[@]}"}
if [[ -e "$target/$name.app" ]]; then
  existing=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/$name.app/Contents/Info.plist")
  fresh=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
  [[ "$existing" == "$fresh" && "$existing" == cn.laolin.minicode* ]] || { echo '输出位置已有不同的应用。'; exit 1; }
  mv "$target/$name.app" "$tmp/old.app"
fi
if ! ditto --norsrc --noextattr "$app" "$target/$name.app" || ! python3 -B tools/signing.py verify "$target/$name.app" ${signOptions[@]+"${signOptions[@]}"}; then
  if [[ -d "$tmp/old.app" ]]; then
    [[ ! -e "$target/$name.app" ]] || mv "$target/$name.app" "$tmp/incomplete.app"
    mv "$tmp/old.app" "$target/$name.app"
  fi
  exit 1
fi
echo "Built $target/$name.app"
