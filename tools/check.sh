#!/bin/bash
# Full regression by default. Arguments select steps by a part of their name:
#   tools/check.sh                              everything, once before handing work over
#   tools/check.sh AgentClientTests test_goals  only what a change touches, while developing
#   tools/check.sh --list                       step names
# Compiling and the Python modules run side by side. Swift test binaries run one
# after another because several of them use the pasteboard and AppKit.
# LINY_CHECK_JOBS limits the parallel steps. LINY_PYTHON chooses the interpreter.
# Exit status: 0 passed, 1 a step failed, 2 cannot run here, 3 passed except suites a locked screen kept from running.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
if ! xcode-select -p >/dev/null 2>&1; then
  echo "这台机器没有 Xcode 命令行工具。请在装有开发工具的 Mac 上运行 tools/check.sh。" >&2
  exit 2
fi
packed=/opt/homebrew/opt/python@3.14/bin/python3.14
python="${LINY_PYTHON:-}"
if [[ -z "$python" ]]; then
  # The interpreter that tools/engine.sh packs. Another python3 on PATH can be older.
  if [[ -x "$packed" ]]; then python="$packed"
  elif [[ -x .build/pack-env/bin/python ]]; then python="$PWD/.build/pack-env/bin/python"
  elif command -v python3.14 >/dev/null; then python=python3.14
  else python=python3; fi
fi
limit="${LINY_CHECK_JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 4)}"
if [[ ! "$limit" =~ ^[1-9][0-9]*$ || ${#limit} -gt 18 ]]; then
  echo "LINY_CHECK_JOBS 需要填写正整数。" >&2
  exit 2
fi
list=""
filters=()
for arg in "$@"; do
  if [[ "$arg" == --list ]]; then list=1; else filters+=("$arg"); fi
done
tmp="$(mktemp -d "${TMPDIR:-/tmp}/liny-tests.XXXXXXXX")" || exit 2
[[ -n "$tmp" && -d "$tmp" ]] || exit 2
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/log" "$tmp/ok" || exit 2
trap 'kill $(jobs -p) 2>/dev/null; exit 130' INT TERM
began=$SECONDS

flags=(-swift-version 5 -target arm64-apple-macosx14.0 -warnings-as-errors -parse-as-library)
core=(Client/{Workspace,Connection,Models,ConversationTitle,ImagePayload,InboxIndex,Handoff,Agents,Routine,RoutineRunner,ReviewNotes,PhoneLink,TeamPresets,TeamFlow,WebAnnotations,UsageSummary,Discovery,HistoryImport,QuotaModels,ToolProfiles,BoardIndex,ProjectMemory,Questions,AgentCapabilities,SessionReferences,PhoneWire}.swift)
# Older session snapshots can predate the model-source feature.
if [[ -f Client/ModelSources.swift ]]; then core+=(Client/ModelSources.swift); fi
core+=(Client/{QuickActions,PromptTemplates,ProjectWorkflows}.swift)
desktop=()
client=()
for source in Client/*.swift; do
  # Finder may leave numbered conflict copies next to the source after a sync.
  if [[ "$source" =~ \ [0-9]+\.swift$ && -f "${source% *}.swift" ]]; then continue; fi
  client+=("$source")
  if [[ "$source" != Client/LinyApp.swift ]]; then desktop+=("$source"); fi
done

wanted() {
  if (( ${#filters[@]} == 0 )); then return 0; fi
  local part
  for part in "${filters[@]}"; do
    if [[ "$1" == *"$part"* ]]; then return 0; fi
  done
  return 1
}

steps=()
# step NAME COMMAND...  starts one check in the background and records its result.
step() {
  local name="$1"
  shift
  if ! wanted "$name"; then return 0; fi
  steps+=("$name")
  if [[ -n "$list" ]]; then return 0; fi
  while (( $(jobs -rp | wc -l) >= limit )); do sleep 0.05; done
  (
    started=$SECONDS
    if "$@" >"$tmp/log/$name" 2>&1; then
      if [[ "$name" == test_* ]] && ! grep -Eq '^Ran [1-9][0-9]* tests? in ' "$tmp/log/$name"; then
        echo "没有运行测试，请核对 Python 测试发现规则。" >>"$tmp/log/$name"
        echo "✗ $name"
        exit 1
      fi
      : >"$tmp/ok/$name"
      echo "✓ $name $((SECONDS - started))s"
    else
      echo "✗ $name $((SECONDS - started))s"
    fi
  ) &
}

suites=()
# suite NAME SOURCES...  compiles Tests/NAME.swift with its sources. The binary runs later.
suite() {
  local name="$1"
  shift
  if wanted "$name"; then suites+=("$name"); fi
  step "$name" swiftc "${flags[@]}" "$@" "Tests/$name.swift" -o "$tmp/bin/$name"
}

for name in ClientTests ConversationTitleTests SteeringTests InboxTests LinyTests TeamHandoffTests TeamFlowTests CompetitionTests ProjectMemoryTests TeamPhoneTests AgentClientTests UsageTests DiscoveryTests HistoryImportTests QuotaTests BoardTests ToolProfileTests ModelSourceTests ProviderPluginTests SessionReferenceTests ProjectExtensionTests Liny2Tests; do
  suite "$name" "${core[@]}"
done
# The portable source archive omits the companion. A partial checkout must still fail.
if [[ -f Client/CompanionTransport.swift || -f Tests/CompanionTransportTests.swift || ! -f tools/source-files.txt ]] ||
    grep -Fxq 'Tests/CompanionTransportTests.swift' tools/source-files.txt; then
  suite CompanionTransportTests Client/CompanionTransport.swift
fi
suite EditorTests -O -D EDITOR_TESTS Client/PromptEditor.swift Client/ImagePayload.swift
suite MarkdownSelectionTests Client/MessageMarkdown.swift
suite ReviewNotesTests Client/ReviewNotes.swift
suite AppUpdateTests Client/AppUpdate.swift
suite PaneLayoutTests Client/PaneLayout.swift
suite WorkspaceEditorTests Client/WorkspaceEditor.swift
suite WorkspaceTerminalTests Client/WorkspaceTerminal.swift
suite QuickOpenTests Client/FileSearch.swift
suite QuickActionsTests Client/QuickActions.swift
suite PromptTemplateTests Client/QuickActions.swift Client/PromptTemplates.swift
suite GitWorktreesTests Client/GitWorktrees.swift
suite RepoWorkspaceTests Client/RepoWorkspace.swift
suite WebPreviewTests "${core[@]}" Client/{Visuals,WebPreview}.swift
suite ProposalDirectoryTests -j 6 "${desktop[@]}"
suite TranscriptTests -j 6 "${desktop[@]}"
suite SidebarTests -j 6 "${desktop[@]}"
step typecheck-Client swiftc "${flags[@]}" -typecheck "${client[@]}"
step typecheck-screen swiftc "${flags[@]}" -typecheck tools/screen.swift
for script in worker control discover history; do
  step "perl-$script" perl -c "Backend/remote/$script.pl"
done
if [[ -f Backend/remote/liny_wechat.py || ! -f tools/source-files.txt ]] ||
    grep -Fxq 'Backend/remote/liny_wechat.py' tools/source-files.txt; then
  step syntax-liny_wechat "$python" -B -c 'import sys; from pathlib import Path; p = Path(sys.argv[1]); compile(p.read_bytes(), str(p), "exec")' Backend/remote/liny_wechat.py
fi
step node-phone-relay node --test Tests/phone_client.test.js Tests/relay.test.mjs
for file in Tests/test_*.py; do
  if [[ "$file" =~ \ [0-9]+\.py$ && -f "${file% *}.py" ]]; then continue; fi
  module="${file##*/}"
  module="${module%.py}"
  step "$module" "$python" -B -m unittest discover -s Tests -p "$module.py"
done

if [[ -n "$list" ]]; then
  printf '%s\n' ${steps[@]+"${steps[@]}"}
  exit 0
fi
if (( ${#steps[@]} == 0 )); then
  echo "没有名称包含「${filters[*]}」的检查。用 tools/check.sh --list 查看全部名称。" >&2
  exit 2
fi
wait

# The user can switch or lock the desktop while a preceding test runs.
# Read the entire plist. A locked background session may belong to another user.
screen_status() {
  ioreg -n Root -d1 -a 2>/dev/null | "$python" -B -c '
import os, plistlib, sys
try:
    root = plistlib.loads(sys.stdin.buffer.read())
    if isinstance(root, list):
        root = root[0]
    for session in root["IOConsoleUsers"]:
        if session.get("kCGSSessionOnConsoleKey") and session.get("kCGSSessionUserIDKey") == os.getuid():
            sys.exit(3 if session.get("CGSSessionScreenIsLocked") else 0)
except (ValueError, KeyError, IndexError, TypeError, AttributeError, OSError, plistlib.InvalidFileException):
    pass
sys.exit(2)
'
}
skipped=()
unknown=()
passed=0
for name in ${suites[@]+"${suites[@]}"}; do
  if [[ ! -e "$tmp/ok/$name" ]]; then continue; fi
  if grep -q AXUIElement "Tests/$name.swift"; then
    screen_status
    case $? in
      0) ;;
      3) skipped+=("$name"); echo "– $name 已编译，屏幕锁定时无法运行"; continue ;;
      *) unknown+=("$name"); echo "– $name 已编译，无法确认当前桌面状态"; continue ;;
    esac
  fi
  started=$SECONDS
  if LINY_CHECK_PYTHON="$python" "$tmp/bin/$name" >>"$tmp/log/$name" 2>&1; then
    if grep -Eq '(^|[[:space:]])(passed|OK)([[:space:]:]|$)|通过' "$tmp/log/$name"; then
      passed=$((passed + 1))
      echo "✓ $name 运行 $((SECONDS - started))s"
      continue
    fi
    echo "测试程序没有完成标记，请检查是否提前退出。" >>"$tmp/log/$name"
  fi
  rm -f "$tmp/ok/$name"
  echo "✗ $name 运行 $((SECONDS - started))s"
done

failed=()
for name in "${steps[@]}"; do
  if [[ ! -e "$tmp/ok/$name" ]]; then failed+=("$name"); fi
done
if (( ${#failed[@]} )); then
  for name in "${failed[@]}"; do
    printf '\n──── %s ────\n' "$name"
    cat "$tmp/log/$name"
  done
  printf '\n未通过 %d 项：%s\n' "${#failed[@]}" "${failed[*]}"
  echo "修好后可只重跑这几项：tools/check.sh ${failed[*]}"
else
  count() { cat "$tmp"/log/* | sed -n "$1" | awk '{ total += $1 } END { print total + 0 }'; }
  summary="Swift $passed 组"
  if wanted node-phone-relay; then summary+="，Node $(count 's/^ℹ tests \([0-9]*\)$/\1/p') 项"; fi
  summary+="，Python $(count 's/^Ran \([0-9]*\) tests* in .*/\1/p') 项"
  if (( ${#filters[@]} )); then scope="所选 ${#steps[@]} 项检查通过"; else scope="全部通过"; fi
  if (( ${#skipped[@]} + ${#unknown[@]} )); then scope="检查未全部运行，实际通过"; fi
  echo "${scope}：${summary}，用时 $((SECONDS - began)) 秒（$("$python" --version 2>&1)）"
fi
if (( ${#skipped[@]} )); then
  echo "Mac 屏幕已锁定，${#skipped[@]} 组界面测试只编译、没有运行：${skipped[*]}"
  echo "解锁后补跑：tools/check.sh ${skipped[*]}"
fi
if (( ${#unknown[@]} )); then
  echo "无法确认当前桌面状态，没有运行：${unknown[*]}。请在当前用户桌面补跑：tools/check.sh ${unknown[*]}"
fi
if (( ${#failed[@]} )); then exit 1; fi
if (( ${#unknown[@]} )); then exit 2; fi
if (( ${#skipped[@]} )); then exit 3; fi
