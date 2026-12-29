#!/bin/bash
# No arguments: compile and run the local benchmark once, as before.
# tools/bench-client.sh --compare /path/to/baseline --runs 5 --output .dist/results
# Both builds use this checkout's Tests/Performance.swift. Paths are relative to the caller.
set -euo pipefail
unset CDPATH
repo=$(cd "$(dirname "$0")/.." && pwd -P)
usage() {
  echo "用法：tools/bench-client.sh [--compare 旧版源码目录] [--runs 每版次数] [--output 归档父目录] [--desktop]"
  echo "默认只跑一次。指定次数、对照或归档目录时，每次调用在归档父目录（默认 .dist）下新建独立目录。"
  echo "--desktop 同时编译桌面视图，用于依赖完整窗口组件的测试驱动。"
}

baseline=
runs=1
output="$repo/.dist"
archive=$#
desktop=0
while (( $# )); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --desktop) desktop=1; shift; continue ;;
    --compare|--runs|--output) [[ -n "${2:-}" ]] || { usage >&2; exit 2; } ;;
    *) usage >&2; exit 2 ;;
  esac
  case "$1" in
    --compare) baseline=$(cd "$2" && pwd -P) ;;
    --runs) runs=$2 ;;
    --output) output=$2 ;;
  esac
  shift 2
done
if [[ ! "$runs" =~ ^[1-9][0-9]*$ || ${#runs} -gt 18 ]]; then usage >&2; exit 2; fi

tmp_root=$(cd "${TMPDIR:-/tmp}" && pwd -P)
tmp=$(mktemp -d "$tmp_root/liny-benchmark.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
flags=(-O -j 6 -swift-version 5 -target arm64-apple-macosx14.0 -parse-as-library)
driver="$repo/Tests/Performance.swift"
build_variant() (
  cd "$2"
  core=(Client/{Workspace,Connection,Models,ConversationTitle,ImagePayload,InboxIndex,Handoff,Agents,Routine,RoutineRunner,ReviewNotes,PhoneLink,TeamPresets,TeamFlow,WebAnnotations,UsageSummary,Discovery,HistoryImport,QuotaModels,ToolProfiles,BoardIndex,ProjectMemory,Questions,AgentCapabilities,SessionReferences,PhoneWire}.swift)
  # Older session snapshots can predate the model-source feature.
  if [[ -f Client/ModelSources.swift ]]; then core+=(Client/ModelSources.swift); fi
  if [[ -f Client/ProjectWorkflows.swift ]]; then
    core+=(Client/{QuickActions,PromptTemplates,ProjectWorkflows}.swift)
  fi
  if (( desktop )); then
    flags+=(-D LINY_BENCH_ROUND_FIND)
    core=()
    for source in Client/*.swift; do
      [[ "$source" == Client/LinyApp.swift ]] && continue
      if [[ "$source" =~ \ [0-9]+\.swift$ && -f "${source% *}.swift" ]]; then continue; fi
      core+=("$source")
    done
  fi
  mkdir "$tmp/$1"
  if (( archive )); then
    shasum -a 256 "${core[@]}" > "$out/$1.sha256"
    cat "$out/driver.sha256" >> "$out/$1.sha256"
  fi
  swiftc "${flags[@]}" "${core[@]}" "$driver" -o "$tmp/$1/benchmark"
  if (( archive )); then
    shasum -a 256 -c "$out/$1.sha256" >/dev/null
  fi
)

if (( ! archive )); then
  cd "$repo"
  build_variant new "$repo"
  "$tmp/new/benchmark"
  exit
fi

mkdir -p "$output"
output=$(cd "$output" && pwd -P)
out=$(mktemp -d "$output/benchmark.XXXXXXXX")
echo "原始结果目录：$out" >&2
cp "$driver" "$out/Performance.swift"
driver="$out/Performance.swift"
cp "$0" "$out/bench-client.sh"
shasum -a 256 "$driver" > "$out/driver.sha256"
versions=(new)
if [[ -n "$baseline" ]]; then versions=(old new); fi
{
  printf 'new=%s\nold=%s\nruns=%s\ndesktop=%s\nflags=%s\n' "$repo" "$baseline" "$runs" "$desktop" "${flags[*]}"
  date -u
  sw_vers
  uname -m
  swiftc --version
} > "$out/environment.txt"
for version in "${versions[@]}"; do
  root=$repo
  if [[ "$version" == old ]]; then root=$baseline; fi
  build_variant "$version" "$root" 2>&1 | tee "$out/$version.build.log" >&2
done

# Each sample is a fresh process. Keep per-operation timings from Swift separate from
# whole-process CPU / RSS and from compiler diagnostics. Never mix cold and warm labels.
cd "$repo"
printf 'run\tversion\texit\tchecksum\n' > "$out/runs.tsv"
expected=
for ((i=1; i<=runs; i++)); do
  order=("${versions[@]}")
  if [[ -n "$baseline" ]] && (( i % 2 == 0 )); then order=(new old); fi
  for version in "${order[@]}"; do
    file="$out/$version.$i"
    echo "[$i/$runs] $version" >&2
    status=0
    /usr/bin/time -l -o "$file.time" "$tmp/$version/benchmark" > "$file.stdout" 2> "$file.stderr" || status=$?
    cat "$file.stdout"
    cat "$file.stderr" >&2
    checksum=$(awk '$1 == "checksum" {n++; sum=$2} END {if (n == 1) print sum}' "$file.stdout")
    printf '%d\t%s\t%d\t%s\n' "$i" "$version" "$status" "$checksum" >> "$out/runs.tsv"
    if (( status )); then exit "$status"; fi
    if [[ ! "$checksum" =~ ^-?[0-9]+$ || ( -n "$expected" && "$checksum" != "$expected" ) ]]; then
      echo "校验值缺失或不一致，请核对 $file.stdout 和 $out/runs.tsv。" >&2
      exit 1
    fi
    expected=$checksum
  done
done
printf 'checksum %s\n' "$expected" > "$out/complete.txt"
