# Liny 2.1 (MiniCode v1 compatible)

Liny 2.1 keeps the original app identifiers, store and remote worker paths. The [2.0 contracts](Liny-2.0-Interfaces.md) cover persistent goals, shared progress, member controls and saved references. See the [provider registry](Provider-2.0.md) for model and tool capabilities. For shared candidate snapshots, acceptance records and reply routing, see [the team contract](TeamWorkflow.md) and [the phone contract](PhoneProtocol.md). [Project memory and behavior](Guide.md) covers scopes, source links and historical versions. See [2.1](Portable-2.1.md) for connections, migration, and distribution.

Native macOS client, optional iPhone and web clients. Python 3.14 standard library engine under Backend. Run checks via tools/check.sh. Swift 5 mode, arm64 macOS 14+, AppKit/SwiftUI. User-facing language Simplified Chinese. See [design guidelines](../DESIGN.md).

## Transport

Backend/transport.py creates an independent Claude transport for each local or SSH target. Use for_target("") for this Mac, for_target(None) for an unconfigured legacy library and for_target(alias) for SSH. Sessions and jobs are 32 lowercase hex digits. See [official clients](Official-Clients.md) and [model API](Custom-API.md).

- class Offline(Exception): retryable connectivity error. For permanent errors raise ValueError/RuntimeError with actionable Chinese diagnostics.
- doctor() -> dict with 'online':bool, 'version':str, 'auth':bool (desktop worker first-party subscription), 'message':str, 'plan':str, 'models':list of {id,alias,title,efforts}. Model metadata is queried without submitting a user prompt. If unavailable, keep the last catalog. No prompts, no credentials.
- dispatch(jid: str, sid: str, base: Path, message: dict, options: dict) -> str. Base a complete directory snapshot. message is exactly one stream-json user frame dict including type:'user',message:{role:'user',content:[{type:'text',text:...},...]} and optional base64 images produced by engine. options keys 'resume':bool (use --resume with canonical UUID on true, --session-id on false; stable workspace per session), 'model':str ('' means default), 'effort':str ('' means default), 'mode':str ('edit': Read/Glob/Grep/Edit/Write, 'ask': Read/Glob/Grep only, 'agent': edit plus Bash command execution on the selected Mac). Working directory always updated to supplied snapshot when a truly new turn starts. No subdelegation. Only returns after remote start or if already started. Idempotent by jid on any retry. States as below.
- poll(jid: str, offset: int) -> tuple[str,int,list[dict]]. Return (state, new byte offset, raw Claude JSON frames) from offset, no partial lines. state is 'starting','running','ok','cancelled','interrupted','missing' or meaningful lowercase error code. Final state only after last frame delivered, including on failure. On transient disconnect raise Offline. No keys or auth data in diagnostics.
- download(jid: str, dest: Path) -> None. Reconstruct completed edited workspace exactly to previously absent dest; results available after disconnect, even if later turns are started. Avoid roundtripping huge files where possible. No extra files.
- cancel(jid: str) -> str. stop only this task on the selected Mac. Idempotent.
- cleanup(jid: str) -> None. remove only this job's remote transport files after client persisted finished output. Preserve native Claude session for subsequent turns.
Workspaces persist under the per-user launchd domain on the selected Mac. The Claude worker uses the official CLI with stream-json. It does not log in, copy tokens or put prompts in argv.

## Diffs and local worktree

Backend/changes.py + Backend/mergekit.py. All paths pathlib.Path. No network. Output interface is JSON-compatible. stage is per-job directory owned by engine. Paths stage/base original input directory, stage/result complete Claude output (ask will skip), stage/integration and own metadata for merges. Simultaneous projects and conversations.
- capture(root:Path, base:Path) -> dict {'files':int, 'bytes':int, 'branch':str}. Creates snapshot in absent base, root may be git or not, including already saved uncommitted code. See [snapshot exclusions](Merge.md). Branch empty string for non-git. Robust for selected subfolders and macOS Unicode.
- summary(stage:Path) -> list[dict]. Each file: {'path':str, 'kind':str (added|deleted|modified), 'plus':int, 'minus':int, 'binary':bool}. Cache locally. Filter as for integration.
- diff(stage:Path, path:str) -> str. Unified diff for a changed file; sensible binary note. Validate path.
- integrate(root:Path, stage:Path, branch:str) -> dict; undo(root:Path,stage:Path,branch:str) -> dict. Atomic three-way merge into project respecting independent edits, preserving real git index, reversed only own contribution. Prevent writes to wrong branch. Idempotent, reapply after undo supported. Response {'status':str ('applied','unchanged','reverted','conflict'), 'changed':list[str], 'conflicts':list[str], 'reason':str}. Conflict leaves both inputs intact. Include actual changed/deleted/added, binary and executable. Guard against losing data on interruption, identical/parallel worktree.
- Optional optimize disk use by APFS clone if appropriate.

## Swift input surface

Client/PromptEditor.swift by editor owner. Self-contained NSViewRepresentable or SwiftUI View named PromptEditor, exact call
PromptEditor(text: Binding<String>, height: Binding<CGFloat>, focusID: Int, onSend: @escaping () -> Void, onImages: @escaping ([Data]) -> Void, onFiles: @escaping ([URL]) -> Void)
focusID increments to request focus; update height between 44 and 184pt for padding-free adjustable content (I apply .frame(height:height) externally); transparent and no placeholder, parent owns placeholder/attachment chips. Enter submit, Shift-Enter/Option-Enter newline and Chinese input method. Image clipboard and drop give data ready for NSImage, file URLs as passed, no image inserted as text. Multi-line plain text native editing/undo, Cmd+V, copy. Project files dragged from Finder can be dropped, pasted if URLs. Appearance system. No external dependencies.
