#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d "${TMPDIR:-/tmp}/liny-phone-interop.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
flags=(-swift-version 5 -target arm64-apple-macosx14.0 -parse-as-library)
swiftc "${flags[@]}" -emit-module -emit-library -module-name NativePeer \
    -emit-module-path "$tmp/NativePeer.swiftmodule" -o "$tmp/libNativePeer.dylib" \
    iOS/Liny/{LinkClient,Models,TurnTimeline,ProjectIndex,TeamOverview,DeviceVault,PhoneDrafts,PhoneImageDraft,TaskDelivery,InboxDigest,PhoneStore}.swift Client/PhoneWire.swift iOS/Testing/NativePeer.swift
core=(Client/{Workspace,Connection,Models,ConversationTitle,ImagePayload,InboxIndex,Handoff,Agents,Routine,RoutineRunner,ReviewNotes,PhoneLink,TeamPresets,TeamFlow,WebAnnotations,UsageSummary,BoardIndex,ProjectMemory,Questions,AgentCapabilities,SessionReferences,ModelSources,PhoneWire}.swift)
for module in QuotaModels Discovery HistoryImport ToolProfiles QuickActions PromptTemplates ProjectWorkflows; do
    if [[ -f "Client/$module.swift" ]]; then core+=("Client/$module.swift"); fi
done
swiftc "${flags[@]}" -I "$tmp" -L "$tmp" -lNativePeer "${core[@]}" iOS/Testing/DesktopPeer.swift -o "$tmp/desktop"
"$tmp/desktop"
