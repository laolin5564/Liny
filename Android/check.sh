#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
dependency org/json/json/20250517/json-20250517.jar 3ea61b2a06e31edf1c91134fe9106b0ebb16628be169f3db75bc7a2b06b45796
TMP="$(mktemp -d "$OUT/test.XXXXXXXX")"
PID=""
cleanup() {
    if [[ -n "$PID" ]]; then kill "$PID" 2>/dev/null || true; wait "$PID" 2>/dev/null || true; fi
    rm -rf "$TMP"
}
trap cleanup EXIT
node Android/web/prepare.mjs "$TMP/web"
node --check "$TMP/web/app.js"
node --check "$TMP/web/bridge.js"
CP="$ZXING:$OUT/lib/json-20250517.jar"
# Ignore numbered Finder copies that declare the same public class.
tests=()
for test_source in Android/test/*.java; do
    [[ "$test_source" =~ [[:space:]][0-9]+\.java$ ]] || tests+=("$test_source")
done
javac -encoding UTF-8 -d "$TMP" -cp "$CP" Android/src/org/liny/phone/{PhoneLink,QrDecoder,PairingState,DraftWriter}.java "${tests[@]}"

java -cp "$TMP:$CP" org.liny.phone.DraftWriterTest

# Trust a disposable loopback certificate in this test JVM only.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=localhost' -addext 'subjectAltName=IP:127.0.0.1' \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>"$TMP/openssl.log" || { cat "$TMP/openssl.log"; exit 1; }
password="$(openssl rand -hex 12)"
keytool -importcert -noprompt -alias loopback -file "$TMP/cert.pem" -keystore "$TMP/test.p12" -storepass "$password"
node Android/test/peer.mjs "$TMP" &
PID=$!
for ((i=0; i<100; i++)); do
    [[ -s "$TMP/peer.txt" ]] && break
    if ! kill -0 "$PID" 2>/dev/null; then exit 1; fi
    sleep 0.1
done
java -Djavax.net.ssl.trustStore="$TMP/test.p12" -Djavax.net.ssl.trustStorePassword="$password" \
    -cp "$TMP:$CP" org.liny.phone.PhoneLinkTest "$TMP/peer.txt"
if [[ "$*" == "--desktop" ]]; then
    node Android/test/desktop.cjs "$TMP:$CP"
fi
