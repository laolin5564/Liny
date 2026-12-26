#!/usr/bin/env bash
# Shared JDK and dependency setup for the command-line build and JVM tests.
set -eu
cd "$(dirname "$0")/.."
ROOT="$PWD"
OUT="$ROOT/.build/android"
mkdir -p "$OUT/lib"

if [[ -z "${JAVA_HOME:-}" && "$(uname)" == Darwin ]]; then
    if command -v brew >/dev/null && [[ -d "$(brew --prefix openjdk@17)/libexec/openjdk.jdk/Contents/Home" ]]; then
        JAVA_HOME="$(brew --prefix openjdk@17)/libexec/openjdk.jdk/Contents/Home"
    else
        JAVA_HOME="$(/usr/libexec/java_home -v 17)"
    fi
fi
if [[ -n "${JAVA_HOME:-}" ]]; then export JAVA_HOME PATH="$JAVA_HOME/bin:$PATH"; fi

digest() {
    if command -v sha256sum >/dev/null; then sha256sum "$1" | awk '{print $1}'
    else shasum -a 256 "$1" | awk '{print $1}'; fi
}

dependency() {
    local path="$1" sha="$2" file="$OUT/lib/${1##*/}"
    if [[ ! -f "$file" || "$(digest "$file")" != "$sha" ]]; then
        curl --fail --silent --show-error --location --proto '=https' --retry 2 \
            "https://repo.maven.apache.org/maven2/$path" -o "$file.part"
        [[ "$(digest "$file.part")" == "$sha" ]] || { echo "依赖摘要不匹配 $path" >&2; exit 1; }
        mv "$file.part" "$file"
    fi
}

dependency com/google/zxing/core/3.5.3/core-3.5.3.jar 8d8064c1636fdaef7189dd9055c7d59950a8940a12f2293956446ec3c109fd82
ZXING="$OUT/lib/core-3.5.3.jar"
