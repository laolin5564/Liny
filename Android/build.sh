#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
if [[ ! -d "$SDK" && -d "$HOME/Android/Sdk" ]]; then SDK="$HOME/Android/Sdk"; fi
TOOLS="${ANDROID_BUILD_TOOLS:-$(find "$SDK/build-tools" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -1)}"
PLATFORM="${ANDROID_PLATFORM:-$(find "$SDK/platforms" -mindepth 1 -maxdepth 1 -name 'android-[0-9]*' | sort -V | tail -1)}"
API="$PLATFORM/android.jar"
[[ -f "$API" && -x "$TOOLS/aapt2" && -x "$TOOLS/d8" ]] || {
    echo "请设置 ANDROID_HOME，安装 Android SDK Platform 30 或更新版本与 Build Tools 34 或更新版本。" >&2
    exit 1
}
TMP="$(mktemp -d "$OUT/apk.XXXXXXXX")"
trap 'rm -rf "$TMP"' EXIT
OUTPUT="${1:-.dist}"
mkdir -p "$TMP/classes" "$TMP/dex" "$TMP/res/drawable-nodpi" "$OUTPUT"
cp -R Android/res/. "$TMP/res/"
cp Mobile/touch.png "$TMP/res/drawable-nodpi/liny.png"
node Android/web/prepare.mjs "$TMP/assets"
node --check "$TMP/assets/app.js"
node --check "$TMP/assets/bridge.js"
cp Android/LICENSE-APACHE-2.0.txt LICENSE "$TMP/assets/"
printf "ZXing Core 3.5.3. Copyright ZXing authors. Apache License 2.0. See LICENSE-APACHE-2.0.txt.\n" > "$TMP/assets/NOTICE.txt"
"$TOOLS/aapt2" compile --dir "$TMP/res" -o "$TMP/resources.zip"
"$TOOLS/aapt2" link -o "$TMP/unsigned.apk" -I "$API" --manifest Android/AndroidManifest.xml \
    --java "$TMP/java" -A "$TMP/assets" "$TMP/resources.zip"

# Match check.sh: numbered Finder copies can declare the same public class.
sources=()
for source_file in Android/src/org/liny/phone/*.java; do
    [[ "$source_file" =~ [[:space:]][0-9]+\.java$ ]] || sources+=("$source_file")
done
javac -encoding UTF-8 -source 8 -target 8 -bootclasspath "$TOOLS/core-lambda-stubs.jar:$API" -cp "$ZXING" \
    -d "$TMP/classes" "${sources[@]}" "$TMP/java/org/liny/phone/R.java"
jar cf "$TMP/app.jar" -C "$TMP/classes" .
"$TOOLS/d8" --release --min-api 26 --lib "$API" --output "$TMP/dex" "$TMP/app.jar" "$ZXING"
(cd "$TMP/dex" && zip -q -0 "$TMP/unsigned.apk" classes*.dex)
"$TOOLS/zipalign" -f -p 4 "$TMP/unsigned.apk" "$TMP/aligned.apk"

# A per-workspace test key only. Neither it nor the random password enters the APK or source tree.
SIGN="$ROOT/.build/android-signing"
if [[ ! -f "$SIGN/test.p12" ]]; then
    (
        umask 077
        mkdir -p "$SIGN"
        openssl rand -hex 24 > "$SIGN/password"
        keytool -genkeypair -noprompt -storetype PKCS12 -keystore "$SIGN/test.p12" \
            -storepass:file "$SIGN/password" -alias test -dname "CN=Liny Android Test" \
            -keyalg RSA -keysize 3072 -validity 10000
    )
fi
NAME="Liny-Android-2.2.1-3-test.apk"
"$TOOLS/apksigner" sign --ks "$SIGN/test.p12" --ks-key-alias test --ks-pass "file:$SIGN/password" \
    --v4-signing-enabled false --out "$TMP/$NAME" "$TMP/aligned.apk"
"$TOOLS/zipalign" -c -p 4 "$TMP/$NAME"
"$TOOLS/apksigner" verify --verbose --print-certs "$TMP/$NAME"
mv "$TMP/$NAME" "$OUTPUT/$NAME"
printf '%s  %s\n' "$(digest "$OUTPUT/$NAME")" "$NAME" | tee "$OUTPUT/$NAME.sha256"
echo "已生成 $OUTPUT/$NAME"
