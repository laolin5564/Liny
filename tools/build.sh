#!/bin/bash
# Usage: tools/build.sh <output directory> [community|public|release|debug]
# release updates from the private server, public from GitHub. Each needs its own signing identity.
set -euo pipefail
cd "$(dirname "$0")/.."
repo="$PWD"
target="$1"
style="${2:-}"
if [[ -z "$style" ]]; then
  if [[ -f "$HOME/.config/liny/local-signing.sha1" ]]; then style=release; else style=community; fi
fi
case "$style" in
  community|public|debug|release) ;;
  *) echo '请选择 community、public、release 或 debug。' >&2; exit 2 ;;
esac
cache="${MINICODE_BUILD_CACHE:-$repo/.build}"
# Without the address this build could never receive the next one. Fail before the long build.
updates=""
if [[ "$style" == release || "$style" == public ]]; then updates="$(python3 -B tools/update.py address "$style")"; fi
mkdir -p "$target" "$cache"
target="$(cd "$target" && pwd)"
cache="$(cd "$cache" && pwd)"
buildTemp="${TMPDIR:-/tmp}"
tmp="$(mktemp -d "${buildTemp%/}/minicode-build.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
if [[ "$style" == release ]]; then
  # Local releases must include uncommitted inputs, including tests and private artwork.
  # Only reuse the packaging environment. Never pick up an old engine, icon or hook cache.
  workspace="$repo"
  if [[ -n "${MINICODE_BUILD_PYTHON:-}" && "$MINICODE_BUILD_PYTHON" != /* ]]; then
    MINICODE_BUILD_PYTHON="$repo/$MINICODE_BUILD_PYTHON"
  elif [[ -z "${MINICODE_BUILD_PYTHON:-}" && -x "$cache/pack-env/bin/python" ]]; then
    MINICODE_BUILD_PYTHON="$cache/pack-env/bin/python"
  fi
  cache="$tmp/cache"
  mkdir "$cache"
  export PYINSTALLER_CONFIG_DIR="$tmp/pyinstaller"
  python3 -B tools/release_source.py capture "$tmp/source" "$tmp/build-inputs.sha256" > "$tmp/Source.sha256"
  echo "正式版源码清单 $(cat "$tmp/Source.sha256")"
  cd "$tmp/source"
  repo="$PWD"
fi
name=Liny
options=(-O -whole-module-optimization)
if [[ "$style" == "debug" ]]; then
  options=(-Onone -D DEBUG)
  name=LinyQA
fi
app="$tmp/$name.app"
mkdir -p "$app/Contents"/{MacOS,Resources,Helpers}
cp -X LICENSE "$app/Contents/Resources/LICENSE"
cp -X Resources/Terminal/xterm* "$app/Contents/Resources/"
cp -RX Resources/PromptDefaults "$app/Contents/Resources/"
cp -X Resources/Info.plist "$app/Contents/Info.plist"
if [[ "$style" == "debug" ]]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier cn.laolin.minicode.qa' \
    -c "Set :CFBundleName $name" -c "Set :CFBundleDisplayName $name" \
    -c "Set :CFBundleExecutable $name" "$app/Contents/Info.plist"
fi
if [[ -n "$updates" ]]; then plutil -insert LinyUpdateURL -string "$updates" "$app/Contents/Info.plist"; fi
plutil -lint "$app/Contents/Info.plist"
if [[ ! -f "$cache/AppIcon.icns" || tools/icon.swift -nt "$cache/AppIcon.icns" ]]; then
  swift tools/icon.swift "$cache/AppIcon.iconset"
  /usr/bin/iconutil -c icns -o "$cache/AppIcon.icns" "$cache/AppIcon.iconset"
fi
cp -X "$cache/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
# Source distributions use the built-in SF Symbols. Private builds may supply their own artwork.
if [[ "$style" == release || "$style" == debug ]]; then
  for image in Resources/QuotaLogos/Quota*.{svg,png}; do
    if [[ -f "$image" ]]; then cp -X "$image" "$app/Contents/Resources/"; fi
  done
fi
if [[ ! -x "$cache/bin/MiniEngine" || -n "$(find Backend docs/{Swarm,TeamWorkflow,Multi-Model-Orchestration}.md -type f \( -name "*.py" -o -name "*.pl" -o -name "*.md" \) -newer "$cache/bin/MiniEngine" -print -quit)" || tools/engine.sh -nt "$cache/bin/MiniEngine" ]]; then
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
compile_client() {
  swiftc -swift-version 5 -target arm64-apple-macosx14.0 "${options[@]}" -module-name "$name" -j 6 "${client[@]}" -o "$app/Contents/MacOS/$name"
}
if [[ "$style" == release ]]; then
  python3 -B tools/release_source.py verify "$tmp/Source.sha256" "$repo" "$workspace"
  compile_client &
  compiler=$!
  result=0
  LINY_PYTHON="$noticePython" LINY_TEST_ENGINE="$app/Contents/Helpers/MiniEngine" \
    ./tools/check.sh | tee "$tmp/full.log" || result=$?
  wait "$compiler"
  if (( result != 0 )); then exit "$result"; fi
  python3 -B tools/release_source.py verify "$tmp/Source.sha256" "$repo" "$workspace"
  cp "$tmp/Source.sha256" "$app/Contents/Resources/"
else
  compile_client
fi
python3 -B tools/signing.py sign "$app" --style "$style"
if [[ -e "$target/$name.app" ]]; then
  existing=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/$name.app/Contents/Info.plist")
  fresh=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
  [[ "$existing" == "$fresh" && "$existing" == cn.laolin.minicode* ]] || { echo '输出位置已有不同的应用。'; exit 1; }
  mv "$target/$name.app" "$tmp/old.app"
fi
if ! ditto --norsrc --noextattr "$app" "$target/$name.app" || ! python3 -B tools/signing.py verify "$target/$name.app" --style "$style"; then
  if [[ -d "$tmp/old.app" ]]; then
    [[ ! -e "$target/$name.app" ]] || mv "$target/$name.app" "$tmp/incomplete.app"
    mv "$tmp/old.app" "$target/$name.app"
  fi
  exit 1
fi
if [[ "$style" == release ]]; then
  cp "$tmp/build-inputs.sha256" "$tmp/full.log" "$target/"
fi
echo "Built $target/$name.app"
case "$style" in
  release) echo "归档后用 tools/update.py publish 发布到更新服务器。" ;;
  public) echo "归档后用 tools/update.py github 生成 latest.json，和安装包一起附到 GitHub 发布页。" ;;
esac
