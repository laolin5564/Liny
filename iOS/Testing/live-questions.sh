#!/bin/bash
# Explicit live subscription test. Synthetic data, no external relay traffic.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d "${TMPDIR:-/tmp}/liny-questions.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
flags=(-swift-version 5 -target arm64-apple-macosx14.0 -parse-as-library)
app="$tmp/Tests.app/Contents"
mkdir -p "$app/MacOS" "$app/Helpers"
src="${MOBILE_TEST_SOURCE:-iOS/Liny}"
swiftc "${flags[@]}" -emit-module -emit-library -module-name LivePeer -emit-module-path "$tmp/LivePeer.swiftmodule" \
   -o "$tmp/libLivePeer.dylib" "$src"/{LinkClient,Models,TurnTimeline,ProjectIndex,TeamOverview,PhoneImageDraft}.swift Client/PhoneWire.swift iOS/Testing/LiveQuestionPeer.swift
core=(Client/{Workspace,Connection,Models,ConversationTitle,ImagePayload,InboxIndex,Handoff,Agents,Routine,RoutineRunner,ReviewNotes,PhoneLink,TeamPresets,TeamFlow,WebAnnotations,UsageSummary,Discovery,HistoryImport,QuotaModels,ToolProfiles,BoardIndex,ProjectMemory,Questions,AgentCapabilities,SessionReferences,ModelSources,PhoneWire,QuickActions,PromptTemplates,ProjectWorkflows}.swift)
swiftc "${flags[@]}" -D DEBUG -I "$tmp" -L "$tmp" -lLivePeer "${core[@]}" iOS/Testing/LiveQuestionHost.swift -o "$app/MacOS/Tests"
if [[ $# -gt 0 ]]; then
  unset MINICODE_DEV_ENGINE
  cp "$1" "$app/Helpers/MiniEngine"
else
  export MINICODE_DEV_ENGINE="$PWD/Backend/engine.py"
fi
"$app/MacOS/Tests"
