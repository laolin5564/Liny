# Liny 2.1 (MiniCode v1 compatible)

Liny 2.1 keeps the original app identifiers, store and remote worker paths. The [2.0 contracts](Liny-2.0-Interfaces.md) cover persistent goals, shared progress, member controls and saved references. See the [provider registry](Provider-2.0.md) for model and tool capabilities. For shared candidate snapshots, acceptance records and reply routing, see [the team contract](TeamWorkflow.md) and [the phone contract](PhoneProtocol.md). [Project memory and behavior](Guide.md) covers scopes, source links and historical versions. See [2.1](Portable-2.1.md) for connections, migration, and distribution.

Native macOS client, optional iPhone and web clients. Python 3.14 standard library engine under Backend. Run checks via tools/check.sh. Swift 5 mode, arm64 macOS 14+, AppKit/SwiftUI. User-facing language Simplified Chinese. See [design guidelines](../DESIGN.md).

## Project extensions

The [resource and workflow guide](Pi-Liny.md) defines the on-disk layout. The [phone contract](PhoneProtocol.md) specifies resource discovery and expansion. The client resolves relative origins against its project registry. Expansion edits a draft only. A conversation tree is a projection of existing sessions and explicit branch anchors. A regular citation cannot create a branch.

Mac submissions may carry `projectWorkflows`, an ordered array of `{id, name, trigger: "afterChanges", command}`. Freeze the plan on acceptance. Run each eligible check against a private candidate before the existing merge decision. Keep commands out of the user message, automatic context and public queued turn. A manual `verify` request adds `workflowID`, `workflowName` and a fresh 32-character lowercase hex `requestID`. The existing `verifications` records store these optional fields, the executed command, result and timestamps. A repeated request reuses its record. A new manual run gets a new request ID. The existing `cancelCheck` targets an individual check.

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

A pending write describes intent. A verified receipt records a completed write. On an interrupted partial write, compare the observed tree and permissions before completing remaining paths. Keep the local changes if the observations have diverged. A matching file alone does not grant ownership for undo. See [merge recovery](Merge.md).

## Phone polling

Clients start with a complete response and keep its optional tag in memory alongside the data. Tags are opaque, 32 lowercase hexadecimal characters, specific to a host process. Discard them when the pairing or connection changes. Older clients omit the query hints and receive complete responses.

| Read | Optional hint | Response for an exact match |
| --- | --- | --- |
| `GET /state` | `knownProviders` from `providersTag` | The same tag, `providersUnchanged: true` and `providers: []`. Reuse the previous providers only. Projects, sessions, Bots, questions and team presets are current. |
| `GET /session?id=…` | `knownTurns` from `turnsTag` for the same session and detail mode | The same tag, `turnsUnchanged: true` and no `turns` field. Reuse the previous turns only. Session, team and journal data are current. |
| `GET /session?id=…` | Both `knownTurns` and `knownPrefix` from the previous `prefixTag` | If only the final turn changed, the host can return a new `turnsTag`, the same `prefixTag`, `turnCount` and a complete `lastTurn`. Keep the previous rows up to the last one. |

An unchanged response takes priority. To replace the last turn, verify the session, detail mode, prefix, row count and last ID. The host invalidates the prefix on edits to any earlier turn, reordering, inserts or removals. A client that omits `knownPrefix` always receives the full list on a change. In a full response, `turnCount` is optional for older hosts. When present, it must equal the length of `turns`, including pending rows. An empty array clears the list. If a hinted reply is inconsistent, retry the same route once without hints.

Run `node Desktop/test/measure-stream.cjs` to compare full and last-turn responses for a synthetic 500-turn session. Each pair uses the same revision and checks the reassembled list against the full response. Phone sizes measure UTF-8 JSON before transport framing or compression. Times exclude networking and rendering.

During restoration or an outstanding engine receipt the inner response can carry status 503, `retryable: true` and a displayable `message`. Preserve the pending operation and its business request ID across retries. Each transport attempt still needs a fresh envelope ID. See [phone compatibility](PhoneProtocol.md).

## Desktop streaming

The renderer can send `knownProviders` even on a session switch. Only a matching desktop `providersTag` permits reuse. If `providersUnchanged` is true, both `providers` and `sources` must be empty arrays. Restore both from the same version or retry once without hints. Phone directory tags have a separate scope because their providers exclude disabled entries and editable metadata. The streaming benchmark includes a 6,000-model directory and verifies that restoring it preserves changes to unrelated settings.

The Windows and Linux renderer requests `state` with its selected session, revision and `append: true`. It may receive a full state, a complete public turn, no changes, or `turn.append` with the answer offset in UTF-16 units and the number of steps already received. Merge only when the turn ID and both offsets match. Otherwise request a full state. The main process keeps one delivered revision for the active stream and falls back to the complete turn after a skipped reply or a rewritten prefix. Run `node Desktop/test/measure-stream.cjs` to compare serialized sizes and verify reconstruction with synthetic messages.

## Swift input surface

Client/PromptEditor.swift by editor owner. Self-contained NSViewRepresentable or SwiftUI View named PromptEditor, exact call
PromptEditor(text: Binding<String>, height: Binding<CGFloat>, focusID: Int, onSend: @escaping () -> Void, onImages: @escaping ([Data]) -> Void, onFiles: @escaping ([URL]) -> Void)
focusID increments to request focus; update height between 44 and 184pt for padding-free adjustable content (I apply .frame(height:height) externally); transparent and no placeholder, parent owns placeholder/attachment chips. Enter submit, Shift-Enter/Option-Enter newline and Chinese input method. Image clipboard and drop give data ready for NSImage, file URLs as passed, no image inserted as text. Multi-line plain text native editing/undo, Cmd+V, copy. Project files dragged from Finder can be dropped, pasted if URLs. Appearance system. No external dependencies.

## Search and session restoration

Conversation search captures a session and a revision. It may deliver a first preview and a screen of results before the final list. A pending wrap to the oldest hit waits for completion. Imported hits refer to a local session and an immutable message index. The byte filter may reject impossible matches only. Use Foundation for matching ranges and preserve the source bytes when copying.

The transcript keeps a row identifier and a relative offset for each reading position. The current selection is local to its session and row, validated against the native text when mounted, and never saved to the conversation file. The editor's optional transcript selection callback can route Copy to a visible restored selection when the editor has only an insertion point. Draft selections and marked text take precedence.

## Orchestration (v1)

`Backend/orchestration.py` defines the shared versioned execution request, control event, receipt, capability negotiation and argument validation contract across all local CLIs, remote Claude transport, API runners and scheduling modules.

### Execution Request (`version = 1`)

`build_request(*, user, runtime, context, capabilities)` produces a JSON-native `version: 1` dictionary:

```json
{
  "version": 1,
  "user": {
    "text": "推送上线吧",
    "attachments": [
      {"id": "att-1", "kind": "reference", "name": "PRD.md", "path": "docs/PRD.md"}
    ]
  },
  "runtime": {
    "provider": "codex",
    "model": "gpt-5.4",
    "mode": "edit",
    "role": "host",
    "resume": false,
    "language": "zh-Hans",
    "instructions": "当前目录是 Liny 的独立项目副本，只在本目录内编辑文件，请用中文回答。"
  },
  "context": [
    {"source": "memory", "kind": "memory", "data": {"id": "m1", "revision": 2, "body": "..."}}
  ],
  "capabilities": {
    "instructions": true,
    "native_ask_user": true,
    "internal_tools": true,
    "structured_tasks": true,
    "attachments": true,
    "images": true,
    "resume": true,
    "steering": true,
    "mcp": true,
    "tools": true,
    "usage": true
  }
}
```

- `user`: `{text, attachments}` preserves raw user input verbatim (including blank lines, whitespace, paths and literal marker examples). `attachments` items use `kind` in `image|file|reference`.
- `runtime`: execution settings (`provider`, `model`, `effort`, `mode`, `role`, `resume`, `native`, `steer`, `language`, `instructions`, workspace/merge metadata). Never embeds credentials, API keys, tokens, private `profile` dicts or ephemeral socket paths in persisted records (`strip_ephemeral` removes transient endpoints).
- `context`: array of `{source, kind, data}` items. Allowed `source` values explicitly separate `user`, `assistant`, `tool`, `memory`, `session_ref`, `history`, `goal`, `fallback`, `team_brief`, `task_context`, `workflow`, `member_report`, `system_continuation`, `steer`, `delegation`, `summary`, `workspace`, `status`, and `legacy`. Referenced/historical data must never be elevated into developer instructions or forged as user messages.
- `capabilities`: boolean capability map plus optional degradation metadata. `negotiate_capabilities(capabilities, required=...)` reports explicit Chinese degradation reasons for unsupported or unknown capabilities.
- Versioning & legacy compatibility: `decode_request` rejects unknown `version` values (`UnsupportedVersionError`, `code: "unsupported_version"`). Unversioned legacy `stream-json` frames or `localrun` request files are rejected in strict mode (`allow_legacy=False`) and read via `from_legacy_record` / `decode_request(..., allow_legacy=True)` with `runtime.legacy = true` and `source: "legacy"` without guessing or stripping text prefixes.
- Dispatch compatibility & credential isolation: `prepare_dispatch` / `call_dispatch` preserve the existing positional signature `dispatch(jid, sid, base, message, options, *, profile=None)`. Private custom-API `profile` objects and DeepSeek keys stay strictly on the private keyword/pipe channel and raise `SecretLeakError` if placed in `message`, `options`, `runtime`, `args`, `binding` or receipts.

### Control Events, Identity Binding & Receipts

Unified control entrypoint: `handle(action, args, binding)` (backed by `ControlHub`). Cross-process envelopes use `build_control_request` / `encode_control_request` / `decode_control_request` with `version: 1` and `kind: "control_request"`.

- Engine-owned `binding` (models supply business `args` only): required keys `project_id`, `session_id`, `task_id`, `attempt_id`, `call_id`, `role` (`host|planner|worker|summarizer|solo`); optional engine metadata `provider`, `mode`, `turn_id`, `team_id`, `member_id`, `connection_id`, `channel`.
- Standard actions (namespace prefixes `liny.`, `liny_`, `mcp__liny__` normalized automatically):
  - `ask_user`: `{questions: [{id, question, options?, allow_free_text?}], timing?}` (1–20 questions, unique `id`, free-text supported).
  - `propose_team`: `{task, host?, members | docs}` (`members` and `docs` strictly mutually exclusive; relative paths validated; `ask` mode forbids `docs`).
  - `submit_plan`: `{kind: "fixed" | "pool", tasks: [{id, assignment, scopes?, after?, read_only?, agent?}], host?}` (whole-plan validation: unique IDs, `agent` required for `fixed`, unknown/self/cyclic dependencies rejected before dispatch).
  - `send_message`: `{to, text}` (one-hop directed mail; self-send rejected).
  - `get_workspace`, `get_context`, `get_workflow`, `task_status`: on-demand read-only queries returning sourced fragments.
  - `get_context` with `kinds: ["history"]` searches what was said earlier in the bound session. Members search their host's session. An imported conversation is included only for a reader on the platform it came from. `query` takes keywords or `第 N 轮`, and without one the user's own messages are listed. Each `history_entry` carries `role`, `round`, `provider` and `authority: "data"`. Long texts are clipped around the hit and marked `truncated`. A reply holds 12,000 characters by default, and `meta.note` explains an empty result without claiming the user never said it.
- Material for a round must reach the model whole, but CLIs cut long tool results. `provider_registry.reply_chars()` sets the budget. Codex receives the items before `turn/start` through `thread/inject_items`, as an assistant message that opens with `history_codex.MATERIAL`. History import skips that message. Claude Code reads `_meta["anthropic/maxResultSizeChars"]` on `get_context`. Grok gets `GROK_MAX_MCP_OUTPUT_BYTES` sized to the round. A Codex version without the method falls back to `get_context`.
- An imported record goes to the platform it came from and to no other, as the app tells the user. This covers takeovers, automatic fallback and invited members. Another platform receives the rounds held in Liny. Its first request also carries a `history_import` item of kind `notice`, which says that an earlier part exists and how the user can attach it.
- Role permission matrix:
  - `host`: `ask_user`, `propose_team`, `send_message`, `get_workspace`, `get_context`, `get_workflow`, `task_status`
  - `solo` / `summarizer`: `ask_user`, `propose_team`, `get_workspace`, `get_context`, `get_workflow`, `task_status`
  - `planner`: `submit_plan`, `ask_user`, `get_workspace`, `get_context`, `get_workflow`, `task_status`
  - `worker`: `send_message`, `get_workspace`, `get_context`, `get_workflow`, `task_status`
- Receipt format (`build_receipt` / `encode_receipt` / `decode_receipt`):
  ```json
  {
    "version": 1,
    "status": "ok",
    "call_id": "call-001",
    "result": {"accepted": true},
    "error": null
  }
  ```
  - `status`: `ok | waiting | error | cancelled | duplicate`.
  - `timing`: `realtime` (native blocking wait) vs `continuation` (durable queue resumed after turn end).
  - Idempotency key: SHA-256 of `(project_id, session_id, task_id, attempt_id, call_id)`. Validate before recording. Replaying the same key with semantically identical `(action, args)` returns `status: "duplicate"` with the original `result`, `error`, and `original_status` without re-invoking the handler (including concurrent in-flight deduplication and post-restart `snapshot`/`restore`). Reusing the same `call_id` with different `action` or `args` returns `status: "error"` with `error.code = "idempotency_conflict"`.
  - Cancellation & reconnect safety: cancelled tasks/attempts/calls return `status: "cancelled"`. Once `activate_attempt(task_id, attempt_id, connection_id=...)` advances, stale attempts (`stale_attempt`) and replaced connections (`stale_connection`) cannot mutate newer tasks. All error messages are redacted against credentials and ephemeral socket paths.

### Pre-Refactor Payload Baselines (A5 Reference)

Measured on synthetic project `/synthetic/workspace/demo_proj` via `Tests/test_orchestration.py` (UTF-8 bytes):

| Scenario | Raw User Bytes | Pre-Refactor Total Bytes | Pre-Refactor Injected Overhead | Notes |
| --- | ---: | ---: | ---: | --- |
| Ordinary first turn (`推送上线吧`, Codex edit) | 15 | 2,114 | 2,099 | Workspace note (229B) + `questions.guidance` (266B) + `team_proposal.guidance` incl. PRD/TODO template (1,598B) |
| Ordinary first turn (`推送上线吧`, Codex ask) | 15 | 1,392 | 1,377 | Workspace note (256B) + `questions.guidance` (266B) + `team_proposal.guidance` ask (849B) |
| Ordinary first turn (`推送上线吧`, AGY agent + MCP) | 15 | 3,036 | 3,021 | `role=worker` + `mcp_hub.hint` w/ socket cmd (~945B) + workspace (204B) + question/team templates |
| Ordinary native resume (`继续检查一下测试`, Codex edit) | 24 | 2,123 | 2,099 | Repeats full workspace/question/team templates on every resumed turn |
| Cross-provider resume (`继续检查一下测试`, 1 prior turn) | 24 | 2,474 | 2,450 | Includes 349B quoted history plus 2,099B repeated templates |
| Teamwork pool planner (3 seats) | 54 | — | 1,442 (`task_input`) | `swarm.plan_prompt` = 1,410B |
| Teamwork fixed planner (2 members) | 54 | — | 1,544 (`task_input`) | Inline roster + JSON array format instructions |
| Teamwork worker (AGY agent + MCP, 2 peers) | 54 | 2,048 | 1,994 | `worker_inst` (839B incl. `LINY_MESSAGE` rule) + CLI/MCP hint (~945B) + workspace (204B) |
