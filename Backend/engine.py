#!/usr/bin/env python3
"""Liny local worker. Private stdin/stdout JSON lines, one durable queue per conversation."""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import hashlib
import json
import os
import re
import shutil
import sys
import threading
import time
import uuid
from collections import defaultdict
from pathlib import Path

import agent_routing
import answer_queue
import changes
import competition
import context_journal
import deepseek
import discovery
import frames
import execution
import goals
import history_store
import late_members
import localrun
import macbook_exec
import mcp_client
import mcp_hub
import mcp_tunnel
import model_fallback
import project_memory
import project_workflows
import provider_cli
import provider_registry as providers
import questions
import quota
import session_delete
import session_refs
import subagents
import team_brief
import team_flow
import team_proposal
import workflow

END = {"done", "cancelled", "error"}
STOPPABLE = {"prepare", "upload", "run", "receive", "offline"}
HEX = re.compile(r"[0-9a-f]{32}")


def validate_id(s):
    if not isinstance(s, str) or not HEX.fullmatch(s):
        raise ValueError("无法识别的会话或任务编号")
    return s


def atomic_json(path, data):
    tmp = path.with_name("." + path.name + "." + uuid.uuid4().hex)
    # A checkpoint can contain hundreds of blocks. Encode in one pass instead
    # of calling the text writer once per JSON token while holding stateLock.
    payload = json.dumps(data, ensure_ascii=False, separators=(",", ":"))
    handle = tmp.open("x", encoding="utf8")
    try:
        with handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            tmp.unlink()
        raise


def new_turn(msg, root):
    sid = validate_id(msg.get("sid"))
    jid = validate_id(msg.get("jid"))
    project = Path(msg["project"]).expanduser().resolve(strict=True)
    if (
        not project.is_dir()
        or root.is_relative_to(project)
        or (project.is_relative_to(root) and project != root / "Chat")
    ):
        raise ValueError("请选择一个独立的项目文件夹")
    attachments = msg.get("attachments", [])
    if not isinstance(attachments, list):
        raise ValueError("无法读取附件")  # noqa: TRY004 - consistent validation errors for incoming requests
    for a in attachments:
        if not isinstance(a, dict) or not all(
            isinstance(a.get(k), str) for k in ("kind", "name", "path", "id")
        ):
            raise ValueError("附件信息不完整")
    prompt = msg.get("prompt", "")
    if not isinstance(prompt, str) or (not prompt.strip() and not attachments):
        raise ValueError("请输入任务或添加附件")
    provider = msg.get("provider", "claude")
    if not isinstance(provider, str):
        raise ValueError("无效的智能体名称。")
    provider = provider or "claude"
    adapter = providers.get(provider)
    if not adapter.images and any(a["kind"] == "image" for a in attachments):
        raise ValueError(f"{adapter.title} 不支持图片，请移除图片或切换智能体。")
    for field in ("botID", "botName", "groupID", "instruction", "assignment"):
        if field in msg and not isinstance(msg[field], str):
            raise ValueError("智能体配置不完整。")
    for field in ("botID", "groupID"):
        if msg.get(field):
            validate_id(msg[field])
    model = msg.get("model", "")
    effort = msg.get("effort", "")
    mode = msg.get("mode", "edit")
    if adapter.custom:
        import custom_api

        model = custom_api.validate_model(model) if model != "" else ""
    elif not isinstance(model, str) or not re.fullmatch(r"([a-zA-Z0-9][a-zA-Z0-9._+-]*(\[1m\])?)?", model):
        raise ValueError("模型名格式不正确")
    levels = ("", *adapter.efforts)
    if not adapter.custom and provider != "claude" and "claude" in model.lower():
        raise ValueError("Claude 订阅模型请通过 Claude Code 使用。")
    if mode not in adapter.modes or effort not in levels:
        raise ValueError("请选择可用的模式和思考强度")
    access = msg.get("codexAccess", "full")
    if provider == "codex" and access not in ("full", "ask", "auto"):
        raise ValueError("请选择可用的 Codex 权限。")
    consultant = {}
    if provider == "deepseek":
        target = msg.get("consultModel", "")
        strength = msg.get("consultEffort", "")
        if not isinstance(target, str) or (target and not provider_cli.MODEL.fullmatch(target)):
            raise ValueError("请检查 ChatGPT 咨询模型。")
        if strength not in ("", *provider_cli.EFFORTS):
            raise ValueError("请检查 ChatGPT 咨询模型的思考强度。")
        consultant = {"_consultModel": target, "_consultEffort": strength}
    route = team_flow.routing(msg)
    if "revisionOf" in msg:
        route["revisionOf"] = validate_id(msg["revisionOf"])
        if "revisionCheck" in msg:
            route["revisionCheck"] = validate_id(msg["revisionCheck"])
    t = {
        **route,
        **({"_customAPI": True} if adapter.custom else {}),
        **project_memory.references(msg),
        **consultant,
        **subagents.configure(msg),
        **team_proposal.configure(msg),
        "jid": jid,
        "sid": sid,
        "project": str(project),
        "prompt": prompt,
        "_orchestrationVersion": 1,
        "_planChannel": "structured",
        "provider": provider,
        **({"codexAccess": access} if provider == "codex" else {}),
        **agent_routing.codex_speed(provider, msg),
        "botName": msg.get("botName", ""),
        "botID": msg.get("botID", ""),
        "groupID": msg.get("groupID", ""),
        "assignment": msg.get("assignment", ""),
        "_instruction": msg.get("instruction", ""),
        "_importSource": msg.get("importSource", ""),
        "model": model,
        "effort": effort,
        "mode": mode,
        "auto": False if route.get("teamFlow") == "competition" or "revisionOf" in route else bool(msg.get("auto", True)),
        "attachments": attachments,
        "started": time.time(),
        "accepted": 0,
        "ended": 0,
        "phase": "waiting" if route.get("teamInputs") else "queued",
        "error": "",
        "blocks": [],
        "liveModel": "",
        "native": "",
        "files": [],
        "conflicts": [],
        "written": [],
        "merge": "none",
        "mergeError": "",
        "branch": "",
        "fileCount": 0,
        "byteCount": 0,
        "inputTokens": 0,
        "outputTokens": 0,
        "cachedTokens": 0,
        "writeTokens": 0,
        "duration": 0,
        "steps": 0,
        "_step": "prepare",
        "_offset": 0,
        "_seq": 0,
        "_mid": "m0",
        "_initialized": False,
        "_result": False,
        "_batches": {},
        **model_fallback.configure(msg, project),
    }
    goals.initial(msg, t, root)
    project_workflows.capture(msg, t)
    return t


class Engine:
    def __init__(self, root: Path, transport, emit):
        self.root = root.resolve()
        self.runs = self.root / "Runs"
        self.runs.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.transport = transport
        self._factory = transport
        self.claude_target = self.legacy_claude_target = None
        self.profiles = {}
        self.endpoints = {}
        self.runners = localrun.LocalRunner(self.root)
        if hasattr(self.runners, "bind_control"):
            self.runners.bind_control(self.handle_control)
        # Legacy CLI clients have no configuration handshake. The app configures before restore.
        self.enabled = frozenset(p for p in providers.ids() if p != "deepseek")
        self.deepseek_key = ""
        self.probing = {key: threading.Lock() for key in providers.local_ids()}
        self.publish = emit
        self.turns = {}
        self._sessions = defaultdict(dict)
        self._replaying_journals = set()
        self.child_jobs = {}
        self.steer_parents = {}
        self.stateLock = threading.RLock()
        self.team_changed = threading.Condition(self.stateLock)
        self.macbook = {}
        self.devicesLock = threading.Lock()
        self.quotaLocks = {provider: threading.Lock() for provider in providers.quota_sources()}
        self.queues = defaultdict(list)
        self.active = set()
        self.local = set()
        self.deleted_sessions = set()
        self.deleting = set()
        self.stage_users = defaultdict(int)
        self.restored = False
        self.interrupt = defaultdict(localrun.Interrupt)
        self.close = threading.Event()
        self.checks = competition.Checks(self)

    def configure_agents(self, msg):
        with self.stateLock:
            self._configure_agents(msg)

    def _configure_agents(self, msg):
        ids = msg.get("enabled")
        key = msg.get("deepseekKey", "")
        target = msg.get("claudeTarget", self.claude_target)
        connection = self.transport
        if "claudeTarget" in msg and (target != self.claude_target or connection is self._factory):
            connection = self._factory.for_target(target)
            target = connection.target
        legacy = msg.get("legacyClaudeTarget", self.legacy_claude_target)
        if legacy is not None and (not isinstance(legacy, str) or not legacy or
                                   self._factory.for_target(legacy).target != legacy):
            raise ValueError("原有 Claude 主机设置无效。")
        configs = self.profiles
        if "customProviders" in msg:
            configs = providers.prepare_custom(msg["customProviders"])
        known = {pid for pid in providers.ids() if not providers.is_custom(pid)} | configs.keys()
        if not isinstance(ids, list) or not isinstance(key, str) or any(
            not isinstance(item, str) or item not in known for item in ids
        ):
            raise ValueError("无法读取智能体设置。")
        if not self.restored:
            deleted = msg.get("deletedSessions", [])
            if not isinstance(deleted, list):
                raise ValueError("无法读取待删除的对话。")
            self.deleted_sessions.update(validate_id(sid) for sid in deleted)
        self.legacy_claude_target = legacy
        if connection is not self.transport:
            self.claude_target, self.transport = target, connection
            self.devicesLock = threading.Lock()
            self.quotaLocks["claude"] = threading.Lock()
        if configs != self.profiles:
            providers.install_custom(configs)
            self.profiles = configs
            self.endpoints = {
                pid: hashlib.sha256((cfg["protocol"] + "\n" + cfg["baseURL"]).encode()).hexdigest()
                for pid, cfg in configs.items()
            }
            self.probing = {
                pid: self.probing.get(pid, threading.Lock())
                if pid not in configs else threading.Lock()
                for pid in providers.local_ids()
            }
        self.runners.profiles = {k: v for k, v in configs.items() if k in ids}
        self.enabled = frozenset(ids)
        key = key if "deepseek" in self.enabled else ""
        if key != self.deepseek_key:
            self.deepseek_key = self.runners.deepseek_key = key
            # A previous account's probes must neither block nor overwrite the new ones.
            self.probing["deepseek"] = threading.Lock()
            self.quotaLocks["deepseek"] = threading.Lock()
        for event in list(self.interrupt.values()):
            event.set()

    def bind_sources(self, t, parent=None):
        """Keep a queued message and its members on the selected machine and API origin."""
        sources = parent if parent is not None else {}
        if self.transport is not self._factory:
            t.setdefault("_claudeTarget", sources.get("_claudeTarget", self.claude_target))
            if t["provider"] == "claude":
                t["executionHost"] = "本机" if t["_claudeTarget"] == "" else "远程 Mac"
        if self.endpoints or "_apiOrigins" in sources:
            t.setdefault("_apiOrigins", sources.get("_apiOrigins", self.endpoints))
        if t.get("_customAPI") and not t["model"] and t["provider"] in self.profiles:
            t["model"] = self.profiles[t["provider"]]["models"][0]

    def require_enabled(self, t):
        if t["provider"] not in self.enabled:
            if t["provider"] not in providers.ids():
                raise ValueError("这项模型服务已删除，请选用其它服务。")
            name = providers.get(t["provider"]).short
            if t.get("_parent") and not t.get("_planning"):
                raise ValueError(f"{name} 已停用，未派发这项分工。请在 Mac 的「模型与智能体」中启用，或换一位成员。")
            raise ValueError(f"{name} 已停用，任务未发出。请在 Mac 的「模型与智能体」中重新启用或切换智能体。")
        if t.get("_customAPI") and t.get("_apiOrigins", self.endpoints).get(t["provider"]) != self.endpoints.get(t["provider"]):
            raise ValueError("排队期间模型服务地址已更改，请核对目标后重新发送。")
        if t["provider"] == "deepseek" and not self.deepseek_key:
            raise ValueError(deepseek.MISSING_KEY)

    def handle_control(self, action, args, binding):
        return execution.handle(self, action, args, binding)

    def route(self, t):
        name = t.get("provider", "claude")
        if t.get("_customAPI") or providers.get(name).local:
            return self.runners
        target = t.get("_claudeTarget", self.claude_target)
        if target != self.claude_target:
            return self._factory.for_target(target)
        return self.transport

    def probe_codex_account(self, account):
        try:
            with provider_cli.codex_profile(self.root, account):
                info = provider_cli.probe("codex")
                event = dict(kind="codexProfile", ticket=account, providerInfo=info)
                if info["available"]:
                    event["quota"] = quota.read("codex", self.transport)
                self.publish(event)
        except (OSError, provider_cli.PublicError):
            self.publish(dict(kind="codexProfile", ticket=account, message="无法使用此账号目录。"))

    def probe(self, provider):
        lock = self.probing.get(provider)
        if lock is None or not lock.acquire(False):
            return
        try:
            if provider not in self.enabled:
                return
            try:
                info = providers.probe(
                    provider, transport=self.transport,
                    key=self.deepseek_key if provider == "deepseek" else "",
                    **({"profile": self.profiles[provider]} if provider in self.profiles else {}),
                )
            except Exception:  # A broken provider cannot leave the whole initial selection pending.
                info = dict(id=provider, title=provider, available=False, authState="unknown",
                            models=[], version="", message="未能检查客户端状态，请刷新连接后重试。")
            if self.probing.get(provider) is lock and provider in self.enabled:
                self.publish({"kind": "provider", "providerInfo": info})
        finally:
            lock.release()

    def fetch_models(self, ticket, row):
        import custom_api

        try:
            cfg = custom_api.validate({**row, "models": []}, require_models=False)
            info = custom_api.probe(cfg)
        except (ValueError, TypeError, KeyError):
            self.publish({"kind": "modelDirectory", "ticket": ticket, "message": "请检查服务地址和模型提供商设置。"})
        else:
            self.publish({"kind": "modelDirectory", "ticket": ticket, "providerInfo": info})

    def stage(self, t):
        return self.runs / t["jid"]

    def _register(self, t):
        self.turns[t["jid"]] = t
        self._sessions[t["sid"]][t["jid"]] = t

    def _session_rows(self, sid):
        # Before restore, callers can seed turns directly without a replay.
        if not self.restored:
            return (row for row in self.turns.values() if row["sid"] == sid)
        return self._sessions.get(sid, {}).values()

    def save(self, t, announce=True):
        with self.stateLock:
            if t.get("_parent"):
                atomic_json(self.stage(t) / "agent.json", t)
                if announce:
                    subagents.progress(self, t)
                return
            atomic_json(self.stage(t) / "turn.json", t)
            if announce:
                self.push(t)
                if t["phase"] in END and self.restored:
                    self.journal(t["sid"])

    def journal(self, sid, *, replay=False, clear_empty=False):
        with self.stateLock:
            if sid in self.deleted_sessions or (replay and sid not in self._replaying_journals):
                return
            if not replay:
                self._replaying_journals.discard(sid)
            rows = [
                t for t in self._session_rows(sid)
                if t["phase"] in END and self.visible(t)
            ]
            if not rows and not clear_empty:
                return
        rows.sort(key=lambda item: item["started"])
        summary = context_journal.brief(rows)
        with self.stateLock:
            # A live answer, verification or merge may have published a newer
            # summary while an old conversation was being condensed.
            if sid in self.deleted_sessions or self.close.is_set():
                return
            if replay and sid not in self._replaying_journals:
                return
            self.publish({"kind": "journal", "sid": sid, "journal": summary})

    def _replay_journals(self, sessions):
        # One reader drains the initial summaries. The command loop and
        # independent queues can run as soon as the ordered turns are ready.
        for sid in sessions:
            if self.close.is_set():
                return
            try:
                self.journal(sid, replay=True)
            except (KeyError, AttributeError, TypeError, ValueError, RuntimeError):
                # A stale replay failure is no more relevant than its stale summary.
                with self.stateLock:
                    if sid in self._replaying_journals and not self.close.is_set():
                        self.publish({"kind": "problem", "message": "一份会话进展未能生成，原记录已保留。"})
            finally:
                with self.stateLock:
                    self._replaying_journals.discard(sid)

    @staticmethod
    def visible(t):
        return t["phase"] == "done" or any(
            (b.get("kind") == "text" and str(b.get("body", "")).strip())
            or (b.get("kind") == "steer" and b.get("state") == "sent")
            or (b.get("kind") in {"subagent", "consult"} and b.get("detail"))
            for b in t.get("blocks", [])
        )

    def can_stop(self, t):
        return (
            t["phase"] in {"queued", "waiting"}
            or (bool(t.get("goal")) and t["phase"] == "verify"
                and t["goal"]["state"] in {"checking", "pausing"})
            or (
                t["phase"] in STOPPABLE
                and t["_step"] in {"prepare", "delegate", "upload", "poll", "receive"}
            )
        ) and not (self.stage(t) / "stop").exists()

    def can_steer(self, t):
        return (
            t.get("_interactive", False)
            and t["phase"] in {"prepare", "upload", "run"}
            and not t.get("_inputClosed")
            and t["provider"] in self.enabled
            and self.can_stop(t)
        )

    @staticmethod
    def can_promote(t):
        return (
            t["phase"] == "queued" and t["_step"] == "prepare"
            and not t.get("_attempted") and not t.get("groupID")
            and not t.get("assignment") and not t.get("_delegating")
            and not t.get("goal") and not t.get("sessionRefs")
        )

    def push(self, t):
        if t["sid"] in self.deleted_sessions:
            return
        t["recoverable"] = t["phase"] == "error" and (
            t["_step"] in {"merge", "receive"} or model_fallback.recoverable(t)
        )
        row = {k: v for k, v in t.items() if not k.startswith("_")}
        if (member := answer_queue.approval_member(t)) and any(
            block["kind"] == "subagent" and block["id"] == member for block in row.get("blocks", ())
        ):
            # Expose only the visible step ID, never the other workers' pending cards.
            row["approvalMemberJID"] = member
        if t.get("_planError"):
            row["blocks"] = subagents.plan_warning_blocks(t)
        row["canStop"] = self.can_stop(t)
        row["canSteer"] = self.can_steer(t)
        row["canPromote"] = self.can_promote(t)
        if (
            t["phase"] == "done"
            and t.get("merge") in {"preview", "partial", "conflict"}
            and "_batches" in t
        ):
            # A batch matching local content is settled without any file being written.
            row["pendingPaths"] = workflow._remaining(t)
        # A blocking transfer may still be winding down. Reflect the stop
        # immediately without mutating its worker's checkpoint from another thread.
        if not row["canStop"] and row["phase"] in {
            "prepare",
            "upload",
            "run",
            "receive",
        }:
            row["phase"] = "stopping"
        self.publish({"kind": "turn", "turn": row})

    def update(self, t, phase=None, **kw):
        # A new user block and a worker checkpoint must never overwrite one another.
        with self.stateLock:
            if phase:
                if t["phase"] == "waiting" and phase != "waiting":
                    self.team_changed.notify_all()  # Finished reading the source stages.
                if phase in END | {"receive", "stopping"} and t.get("_askCalls"):
                    cancel = answer_queue.cancel_turn if phase in {"cancelled", "stopping", "error"} else answer_queue.cancel_live
                    cancel(self, t, reason="本轮执行已结束。")
                t["phase"] = phase
                goals.terminal(t, phase, kw.get("error", ""))
                if phase != "run":
                    t.pop("codexApproval", None)
                if phase in END or phase == "receive":
                    for block in t["blocks"]:
                        if block["kind"] == "steer" and block["state"] == "pending":
                            block.update(state="error", detail="本轮已结束，未收到引导回执。")
                    t.pop("_forwarded", None)
                    frames.finish_blocks(t, phase in {"done", "receive"})
            t.update(kw)
            self.save(t)

    def background(self, target, *args):
        def worker():
            try:
                target(*args)
            except Exception as e:  # noqa: BLE001 - isolate independently running thread failures
                if not self.close.is_set():
                    self.publish({"kind": "problem", "message": str(e)})

        threading.Thread(target=worker, name=target.__name__, daemon=True).start()

    def stage_task(self, sid, target, *args):
        # Even a diff reader can create an integration directory. Reserve its
        # use before spawning so a concurrent deletion cannot leave it behind.
        with self.stateLock:
            self.stage_users[sid] += 1

        def run():
            try:
                target(*args)
            finally:
                with self.team_changed:
                    self.stage_users[sid] -= 1
                    if not self.stage_users[sid]:
                        del self.stage_users[sid]
                        self.team_changed.notify_all()

        self.background(run)

    def restore(self, *, background_journals=False):
        records = []
        for file in self.runs.glob("*/turn.json"):
            try:
                data = json.loads(file.read_text())
                if validate_id(data["jid"]) != file.parent.name or not isinstance(
                    data.get("started"), (float, int)
                ):
                    raise ValueError("任务索引不完整")
                if not all(
                    field in data
                    for field in (
                        "project",
                        "sid",
                        "phase",
                        "_step",
                        "blocks",
                        "mode",
                        "prompt",
                        "_offset",
                        "_initialized",
                        "_result",
                    )
                ):
                    raise ValueError("任务记录不完整")
                if not (
                    isinstance(data["phase"], str)
                    and isinstance(data["_step"], str)
                    and isinstance(data.get("_queuedAt", 0), (float, int))
                    and isinstance(data["blocks"], list)
                    and isinstance(data["project"], str)
                    and isinstance(data["_offset"], int)
                    and isinstance(data.get("attachments"), list)
                    and isinstance(data.get("files"), list)
                    and isinstance(data["prompt"], str)
                ):
                    raise TypeError("本地任务字段类型错误")
                validate_id(data["sid"])
                if data.get("teamFlow") or "teamInputs" in data:
                    validate_id(data.get("groupID"))
                    team_flow.routing(data)
                provider = data.get("provider", "claude")
                if not isinstance(provider, str) or (provider and provider not in providers.ids() and not (
                    data.get("_customAPI") is True and re.fullmatch(r"[a-z][a-z0-9_-]*", provider)
                )):
                    raise ValueError("任务所属智能体无法识别。")
                data["provider"] = provider or "claude"
                # Older automatic replies copied the previous turn's images.
                # Normalize on read, before publishing history or resuming queued work.
                if data.get("questionSource") or (data.get("goal") or {}).get("previousJID"):
                    data["attachments"] = answer_queue.continuation_attachments(data)
                if data["phase"] not in END:
                    self.bind_sources(data)
                records.append(data)
            except (
                KeyError,
                TypeError,
                AttributeError,
                OSError,
                ValueError,
                RecursionError,
            ):
                self.publish(
                    {
                        "kind": "problem",
                        "message": "有一条本地记录未能读取，原文件已保留。",
                    }
                )
        # The parent's durable block takes precedence if a crash interrupted
        # removal of a promoted queue record. Never dispatch that record again.
        for t in records:
            for b in t["blocks"]:
                if isinstance(b, dict) and b.get("kind") == "steer" and isinstance(b.get("id"), str):
                    self.steer_parents[b["id"]] = t
        for t in sorted(records, key=lambda v: v["started"]):
            parent = self.steer_parents.get(t["jid"])
            if parent and parent["sid"] == t["sid"] and self.can_promote(t):
                self.remove_promoted(t)
                continue
            if "_orchestrationVersion" not in t:
                t["_legacyProtocol"] = True
            self._register(t)
            self.checks.restore(t)
            goals.refresh_completed(t)
            self.push(t)
            if t["phase"] not in END:
                self.queues[t["sid"]].append(t)
            elif t.get("_localCommand"):
                self.merge_async(t, t["_localCommand"] == "undo")
        for queue in self.queues.values():
            # Transcript order is creation order. A previous turn recovered at
            # the tail must not jump ahead of newer work after an app restart.
            queue.sort(
                key=lambda t: (
                    t["phase"] in {"queued", "waiting"},
                    t.get("_queuedAt", t["started"]),
                )
            )
        # Apply the client's durable deletion requests before any restored queue
        # starts. Replaying a request after an interrupted cleanup is harmless.
        self.restored = True
        for sid in list(self.deleted_sessions):
            self.delete_session(sid)
        late_members.restore(self)
        answer_queue.restore(self)
        team_proposal.restore(self)
        goals.restore(self)
        with self.stateLock:
            sessions = [sid for sid in reversed(self._sessions) if sid not in self.deleted_sessions]
            self._replaying_journals.update(sessions)
            self.publish({"kind": "ready", "capabilities": providers.catalog()})
            queues = list(self.queues)
        # Direct callers can still read all summaries on return. The IPC
        # server starts serving input without waiting for the full digest.
        if sessions and background_journals:
            self.background(self._replay_journals, sessions)
        else:
            self._replay_journals(sessions)
        for sid in queues:
            self.kick(sid)
        late_members.resume(self, new_turn)

    def enqueue(self, msg, *, replying_to=None, continuing=None):
        if validate_id(msg.get("sid")) in self.deleted_sessions:
            raise ValueError("对话已删除。")
        jid = validate_id(msg["jid"])
        if jid in self.steer_parents:
            self.push(self.steer_parents[jid])
            return
        if jid in self.turns:
            self.push(self.turns[jid])
            return
        if replying_to and replying_to.get("goal"):
            continuing = replying_to
            msg = goals.followup(continuing, jid, msg["prompt"], turns=self.turns, answer=msg)
        t = new_turn(msg, self.root)
        self.bind_sources(t)
        if replying_to:
            t["questionSource"] = replying_to["jid"]
            if replying_to.get("revisionOf"):
                # An answer continues the exact private tree just produced,
                # including when the chosen check differed from the group script.
                t["revisionOf"] = replying_to["jid"]
                if replying_to.get("_revisionCommand"):
                    t["_revisionCommand"] = replying_to["_revisionCommand"]
        if continuing:
            goals.inherit(t, continuing)
        source = continuing or replying_to
        if source and source.get("sessionRefs"):
            t["sessionRefs"] = source["sessionRefs"]
        elif msg.get("sessionRefs"):
            if msg.get("steerTo"):
                raise ValueError("带会话引用的消息请单独发送。")
            with self.stateLock:
                sources = {key: v for key, v in self.turns.items() if v["sid"] not in self.deleted_sessions}
                t["sessionRefs"] = session_refs.capture(msg["sessionRefs"], t, sources, self.runs)
        # Grouped branches need a durable failure even if one provider is
        # unavailable. run() checks the switch and key again before dispatch.
        if not t.get("teamFlow"):
            self.require_enabled(t)
        t["_delegating"] = subagents.requires_queue(self, t)
        if "proposalFrom" in t and not t.get("_members"):
            raise ValueError("分工中没有成员，请点「调整」重新选择。")
        if "steerTo" in msg and not t["_delegating"]:
            self.add_steer(t, msg["steerTo"])
            return
        if t["_importSource"]:
            history_store.validate_binding(self.root, t)
        sid = t["sid"]
        with self.stateLock:
            # Concurrent sends may have passed the early idempotency check together.
            if jid in self.turns:
                self.push(self.turns[jid])
                return
            if sid in self.deleted_sessions:
                raise ValueError("对话已删除。")
            team_proposal.validate_link(self, t)
            if "revisionOf" in t:
                competition.revision_source(t, self.turns)
            if any(v["project"] != t["project"] for v in self._session_rows(sid)):
                raise ValueError("原会话所属的项目路径已改变，请在新目录开启新对话。")
            if t.get("teamInputs"):
                sources = team_flow.sources_for(t, self.turns)
                if any(source["sid"] in self.deleted_sessions for source in sources):
                    raise ValueError("前序对话已删除。")
            if t.get("groupID") and any(
                other.get("groupID") == t["groupID"]
                and "competition" in (t.get("teamFlow"), other.get("teamFlow")) and (
                    t.get("teamFlow") != "competition" or
                    other.get("teamFlow") != "competition" or other["project"] != t["project"]
                    or other.get("verificationCommand") != t["verificationCommand"]
                ) for other in self.turns.values()
            ):
                raise ValueError("竞赛成员需要使用相同项目与验收命令。")
            self.stage(t).mkdir(mode=0o700, exist_ok=True)
            self.save(t)
            self._register(t)
            team_proposal.linked(self, t)
            if replying_to and continuing:
                goals.status(continuing, "retrying", "已收到答复，继续原目标。", nextJID=jid)
                try:
                    self.save(continuing)
                except OSError:
                    # Both the reply and its child are durable. A secondary
                    # update to the old card must not strand the queued child.
                    self.push(continuing)
                    self.publish({"kind": "problem", "message": "答复已入队，原目标进度保存失败，无需重发。"})
            self.queues[sid].append(t)
            self.kick(sid)

    def remove_promoted(self, t):
        with contextlib.suppress(OSError):
            (self.stage(t) / "turn.json").unlink()
            self.stage(t).rmdir()

    def add_steer(self, request, target):
        mid = request["jid"]
        with self.stateLock:
            parent = self.turns.get(validate_id(target))
            queue = self.queues[request["sid"]]
            if not parent or not queue or queue[0] is not parent or not self.can_steer(parent):
                raise ValueError("当前任务已无法接收引导，请检查本轮进度。")
            if not self.can_promote(request) or any(
                (request.get(k) or "") != (parent.get(k) or "")
                for k in ("sid", "project", "provider", "botID", "model", "codexAccount")
            ):
                raise ValueError("只能引导同一对话中正在执行的智能体和模型。")
            promoted = mid in self.turns
            if promoted and request not in queue[1:]:
                raise ValueError("该消息已不在队列中。")
            item = frames.block(mid, "steer", request["prompt"], state="pending")
            item["attachments"] = request["attachments"]
            if request.get("memoryRefs"):
                item["memoryRefs"] = request["memoryRefs"]
            parent["blocks"].append(item)
            try:
                self.save(parent, announce=False)
            except Exception:
                parent["blocks"].pop()
                raise
            self.steer_parents[mid] = parent
            if promoted:
                queue.remove(request)
                del self.turns[mid]
                self._sessions[request["sid"]].pop(mid, None)
                self.remove_promoted(request)
            self.push(parent)
            self.interrupt[target].set()

    def forward_steers(self, t, runner):
        # The queue thread alone talks to the worker. Network and attachment
        # reads run outside stateLock so Stop and other sessions stay responsive.
        with self.stateLock:
            pending = [
                b for b in t["blocks"]
                if b["kind"] == "steer" and b["state"] == "pending"
                and b["id"] not in t.get("_forwarded", ())
            ]
        for item in pending:
            if self.close.is_set() or not self.can_stop(t) or t["provider"] not in self.enabled:
                return
            try:
                user = frames.user_frame({
                    "_orchestrationVersion": t.get("_orchestrationVersion"),
                    "prompt": item["body"], "attachments": item["attachments"],
                    "project": t["project"], "_base": self.stage(t) / "base",
                })
                if t.get("_orchestrationVersion"):
                    if t.get("provider") != "claude":
                        steer = dict(item, project=t["project"])
                        user["context"] = project_memory.context_items(item) + execution.attachment_context(steer)
                        if item.get("crewMessage"):
                            user["context"].append(dict(source=item["source"], kind="crew_message", data=item["crewMessage"]))
                            user["message"]["content"] = []
                        user["version"] = 1
                        user["user"] = dict(text="" if item.get("crewMessage") else item["body"],
                                            attachments=execution.user_attachments(steer))
                elif note := project_memory.context(item):
                    user["message"]["content"].insert(0, {"type": "text", "text": note})
                accepted = runner.steer(t["jid"], item["id"], user)
                error = "当前任务已结束，未能送达引导。"
            except self.transport.Offline:
                raise  # Retry the same mid, never a new turn.
            except (ValueError, OSError, RuntimeError) as exc:
                accepted, error = False, str(exc)
            with self.stateLock:
                if accepted:
                    t.setdefault("_forwarded", []).append(item["id"])
                else:
                    item.update(state="error", detail=error)
                self.save(t, announce=not accepted)

    def kick(self, sid):
        with self.stateLock:
            if sid not in self.active and late_members.next_turn(self.queues.get(sid)):
                self.active.add(sid)
                self.background(self.run_queue, sid)

    def run_queue(self, sid):
        try:
            while not self.close.is_set():
                with self.stateLock:
                    # A detached member still at work must not hold up newer messages.
                    t = late_members.next_turn(self.queues[sid])
                    if t is None:
                        return
                try:
                    self.run(t)
                except Exception as exc:  # noqa: BLE001 - isolate failures to this turn
                    if self.close.is_set():
                        return
                    self.fail_queued_turn(t, exc)
                finally:
                    with self.stateLock:
                        self.queues[sid].pop(0)
                        self.interrupt.pop(t["jid"], None)
                        if t.get("teamFlow"):
                            self.team_changed.notify_all()
        finally:
            with self.stateLock:
                self.active.discard(sid)
                self.team_changed.notify_all()
                # A send can race the empty check, or cleanup itself can fail.
                if not self.close.is_set():
                    self.kick(sid)

    def fail_queued_turn(self, t, exc):
        with self.stateLock:
            try:
                self.update(t, "error", error=str(exc) or type(exc).__name__, ended=time.time())
            except OSError as write_error:
                # update already set the terminal state. Do not recreate a deleted stage.
                self.push(t)
                self.publish({
                    "kind": "problem", "jid": t["jid"],
                    "message": f"本轮失败记录未保存。{write_error}",
                })
        if not t.get("_attempted"):
            self.discard_transient(t)

    def pause(self, jid, duration):
        ev = self.interrupt[jid]
        ev.wait(duration)
        ev.clear()

    def finish_cancel(self, t):
        self.update(t, "cancelled", error="", ended=time.time())
        self.discard_transient(t)

    def begin_merge(self, t, files=None):
        # This transition and command("cancel") share the same lock. No stop
        # accepted before this point can race the subsequent local writes.
        with self.stateLock:
            if (self.stage(t) / "stop").exists():
                return False
            if files is not None:
                t.update(files=files, merge="preview" if files else "none")
            self.update(t, "merge", _step="merge", error="")
            return True

    def receive(self, t, runner):
        stage = self.stage(t)
        stop = stage / "stop"
        if stop.exists():
            return False
        if t["phase"] != "receive":
            self.update(t, "receive", error="")
        try:
            dest = stage / "result"
            if not dest.exists() and not stop.exists():
                # The worker can outlive a change of the default host. Keep
                # the connection that owns this job's interrupted receiver.
                runner.download(t["jid"], dest)
            if stop.exists():
                return False
            # The host received the combined tree. The review and undo cover
            # *all* contributors, relative to the original project snapshot.
            self.restore_baseline(stage)
            files = changes.summary(stage)
        except Exception:
            if stop.exists():
                return False
            raise
        if t.get("_parent"):
            self.update(t, "done", _step="done", files=files, ended=time.time(), error="")
            return True
        return self.begin_merge(t, files)

    @staticmethod
    def restore_baseline(stage):
        for name in ("original", "goal-origin"):
            if (stage / name).is_dir():
                shutil.rmtree(stage / "base", ignore_errors=True)
                (stage / name).rename(stage / "base")

    def interrupted_preview(self, t):
        """A failed request after successful DeepSeek tools is not a successful run."""
        stage = self.stage(t)
        if t.get("_parent") or t.get("provider") != "deepseek":
            return False
        partial = stage / "interrupted-result"
        dest = stage / "result"
        if partial.is_dir() and not partial.is_symlink() and not dest.exists():
            partial.rename(dest)
        if not dest.is_dir() or dest.is_symlink():
            return False
        self.restore_baseline(stage)
        files = changes.summary(stage)
        if not files:
            return False
        reason = t.get("_remoteError") or "DeepSeek 请求中断。"
        t.update(files=files, merge="preview", interrupted=True)
        if t.get("goal"):
            goals.status(t, "blocked", "请求中断，已保留部分改动。", resume=True)
        self.update(
            t, "done", _step="done", ended=time.time(),
            error=reason + " 已保留中断前的部分改动，尚未验收或写回。",
        )
        return True

    def prepare_team(self, t):
        # Wait before starting a tool server or taking a project snapshot.
        # A completed writer may still be compacting its diff in run_queue.
        stop = self.stage(t) / "stop"
        with self.team_changed:
            sources = team_flow.sources_for(t, self.turns)

            def settled(source):
                source = team_flow.resolved(source, self.turns)
                if source["sid"] not in self.deleted_sessions and (
                    source.get("_explicitQuestion") or source.get("questionOnly")
                ) and answer_queue.pending(source):
                    return False
                queue = self.queues.get(source["sid"], [])
                return (
                    source["phase"] in END
                    and (not queue or queue[0] is not source)
                    and source["jid"] not in self.local
                )

            self.team_changed.wait_for(
                lambda: self.close.is_set() or stop.exists() or all(map(settled, sources))
            )
            if self.close.is_set():
                return False
            if stop.exists():
                self.finish_cancel(t)
                return False
            rows = []
            # A clarification may have changed an earlier result while a later
            # member was working. Recheck the entire chain under the same lock
            # as the snapshot so an old review cannot endorse a newer answer.
            for source in team_flow.sources_for(t, self.turns):
                if source["sid"] in self.deleted_sessions and answer_queue.pending(source):
                    source = dict(source, phase="cancelled", blocks=[], files=[], written=[], conflicts=[])
                rows.append(team_flow.public_source(source))

        flow = t["teamFlow"]
        if flow == "review":
            # Every reviewer sees the implementer's result. The final lead
            # receives the original work and all independent reviews.
            flow = "relay" if len(rows) == 1 else "synthesis"
        if flow == "relay" and not team_brief.has_result(rows[-1]):
            raise ValueError("上一位成员没有交付可用结果，接力未继续。")
        if not any(map(team_brief.has_result, rows)):
            raise ValueError("成员均未交付可用结果，未调用汇总模型。")
        if t.get("_orchestrationVersion"):
            brief = team_brief.build_task_brief(flow, rows, self.runs, delegation=t["prompt"],
                                               attachments=t["attachments"], assignment=t.get("assignment", ""),
                                               skip_inherited_images=bool(t.get("questionSource")))
        else:
            brief = team_brief.build_brief(flow, rows, self.runs)
        # Persist the exact handoff before upload. A reconnect can reuse it
        # without reading a newer attempt, reapplying a diff or appending twice.
        attachments = team_flow.attachments_for(t, rows)
        inherited = [item["id"] for item in attachments[len(t["attachments"]) :]]
        self.update(
            t, "prepare",
            _teamBrief=brief,
            teamInputs=[row["jid"] for row in rows],
            teamMissing=[row["jid"] for row in rows if not team_brief.has_result(row)],
            teamInherited=inherited,
            attachments=attachments,
        )
        return True

    def run(self, t):
        if t["phase"] == "waiting" and not self.prepare_team(t):
            return
        if (
            t["_step"] in {"prepare", "upload"}
            and not t.get("_attempted")
            and not (self.stage(t) / "stop").exists()
        ):
            self.require_enabled(t)
        with contextlib.ExitStack() as stack:
            tunnel = hub = None
            # Scheduling tools work in every mode, without desktop or browser access.
            internal = (
                t["provider"] == "claude"
                and t.get("_orchestrationVersion") == 1
                and getattr(self.route(t), "internal_bridge", False) is True
                and (t.get("_control", False) or not t.get("_attempted"))
            )
            shared = t["provider"] == "claude" and providers.supports_mcp(t["provider"], t["mode"])
            if internal or shared:
                configs, commands = mcp_hub.settings(self.root, "claude") if shared else ([], False)
                # A restored turn must never acquire tools absent on first dispatch.
                if t.get("_attempted"):
                    commands = commands and t.get("_macbookCommands", False)
                builtin = None
                if commands:
                    executor = macbook_exec.Executor(self.route(t), t, self.stage(t))
                    builtin = (executor, macbook_exec.tool_for(t))
                    t["_macbookCommands"] = True
                if t.get("_attempted") and not t.get("_mcp"):
                    configs, builtin = [], None
                if configs or builtin or internal:
                    control = dict(
                        internal=self.handle_control,
                        binding=lambda: dict(execution.identity(t), call_id=uuid.uuid4().hex),
                        policy=dict(mode=t["mode"], capabilities=execution.capabilities(t),
                                    reply_chars=providers.reply_chars(t["provider"], t["model"])),
                    ) if internal else {}
                    hub = stack.enter_context(mcp_hub.Session(configs, builtin=builtin, **control))
                    tunnel = mcp_tunnel.Tunnel(self.route(t), t["jid"], hub.path)
                    stack.callback(tunnel.close)
                    if builtin:
                        with self.stateLock:
                            self.macbook[t["jid"]] = executor
                        stack.callback(self.close_macbook, t["jid"])
            self._run(t, tunnel, hub)

    def close_macbook(self, jid):
        with self.stateLock:
            executor = self.macbook.pop(jid, None)
        if executor:
            executor.close()

    def continuation(self, t, local):
        # Plan when this turn reaches the front, after older queued replies arrive.
        # Keep only references in checkpoints, never copies of injected prompts.
        with self.stateLock:
            prior = [
                v for v in self._session_rows(t["sid"])
                if v["project"] == t["project"]
                and v["started"] < t["started"]
            ]
        missing = []
        resume, native = False, ""
        adapter = providers.get(t["provider"])
        for v in sorted(prior, key=lambda item: item["started"], reverse=True):
            if v["phase"] not in END:
                continue
            same = v.get("provider", "claude") == t["provider"]
            if same and t["provider"] == "codex":
                same = v.get("codexAccount") == t.get("codexAccount")
            if same and t["provider"] == "claude":
                same = v.get("_claudeTarget", self.legacy_claude_target) == t.get("_claudeTarget", self.claude_target)
            if same and t.get("_customAPI"):
                same = v.get("_apiOrigins", {}).get(t["provider"]) == t.get("_apiOrigins", {}).get(t["provider"])
            completed = v["phase"] == "done" and not v.get("interrupted")
            usable = (
                same and adapter.resume and v.get("_initialized")
                # Claude resumes its existing session by SID as soon as it
                # emits init, even if the first reply was stopped or failed.
                and (not local or (v.get("native") and (
                    completed or (t["provider"] == "codex" and v["phase"] == "cancelled")
                )))
            )
            if usable:
                native = v.get("native", "") if local else ""
                resume = True
                break
            if self.visible(v):
                missing.append(v["jid"])
        return resume, native, missing[::-1]

    def chatgpt_options(self, t):
        if "codex" not in self.enabled:
            return {"enabled": False}
        with self.stateLock:
            prior = [
                v for v in self._session_rows(t["sid"])
                if v["project"] == t["project"]
                and v["started"] < t["started"] and v["phase"] == "done"
            ]
        # A bare "ask it again" only refers to a real reply in the preceding
        # exchange of this conversation. Never infer a target from another tab.
        previous = prior[-1] if prior else {}
        follow_up = previous.get("provider") == "deepseek" and any(
            b["kind"] == "consult" and b["state"] == "ok" for b in previous["blocks"]
        )
        return dict(
            enabled=True,
            followUp=follow_up,
            model=t.get("_consultModel", ""),
            effort=t.get("_consultEffort", ""),
            context=history_store.conversation_context(t, prior, include_own=True),
        )

    def _run(self, t, tunnel, hub=None):
        jid = t["jid"]
        stage = self.stage(t)
        wait = 1.0
        runner = self.route(t)
        local = runner is self.runners
        quiet_polls = 0
        while not self.close.is_set():
            try:
                step = t["_step"]
                if (
                    step in {"prepare", "upload", "poll"}
                    and not t.get("_draining")
                    and (stage / "stop").exists()
                ):
                    self.update(t, "stopping", error="")
                    # A not-yet-dispatched turn has no remote job to cancel.
                    if step != "prepare" and t.get("_attempted"):
                        status = runner.cancel(jid)
                        # A failure can win the race with cancel. Its stream
                        # still holds the native session ID and any final output.
                        # Polling a prepared job could launch it; missing jobs
                        # have no stream to drain.
                        if status and status not in {"missing", "prepared"}:
                            self.update(t, "stopping", _step="poll", _draining=True)
                            continue
                    self.finish_cancel(t)
                    return
                if step == "prepare":
                    members, planning = subagents.candidates(self, t)
                    interactive = (not members and providers.get(t["provider"]).steering
                                   and callable(getattr(runner, "steer", None)))
                    self.update(t, "prepare", error="", _interactive=interactive)
                    base = stage / "base"
                    if base.exists():
                        shutil.rmtree(base)
                    if t.get("revisionOf"):
                        info = competition.prepare_revision(self, t, base)
                    elif t.get("teamFlow") == "competition":
                        info = self.checks.capture(t, base)
                    else:
                        info = changes.capture(Path(t["project"]), base)
                    ancestor = self.turns.get(t.get("questionSource"))
                    if t.get("goal"):
                        goals.prepare(self, t, base, info)
                    elif not t.get("revisionOf") and ancestor and ancestor.get("files") and (
                        ancestor.get("merge") == "preview" or t.get("teamFlow") == "competition"
                    ):
                        # Continue editing the unpublished candidate, preserving its base
                        # for a combined diff. A normal follow-up still sees the project.
                        original = stage / "original"
                        if original.exists():
                            shutil.rmtree(original)
                        if t.get("teamFlow") == "competition":
                            competition._copy_tree(base, original)
                            competition._restore_files(self.stage(ancestor), base)
                        else:
                            competition._restore_files(self.stage(ancestor), base, original=original)
                            if ancestor.get("branch") != info["branch"]:
                                info = dict(info, branch=ancestor["branch"])
                                atomic_json(stage / "capture.json", dict(info, root=t["project"]))
                    if t.get("groupID") and t.get("teamFlow") != "competition" and t["mode"] != "ask":
                        # A team result can be returned after compact() has retired the transient
                        # trees. Keep an independent basis, including unchanged unsaved-to-Git files.
                        saved = stage / "revision-base"
                        if saved.is_dir():
                            shutil.rmtree(saved)
                        origin = stage / "original"
                        competition._copy_tree(origin if origin.is_dir() else base, saved)
                    resume, native, missing = self.continuation(t, local)
                    if members:
                        original = stage / "original"
                        if original.exists():
                            shutil.rmtree(original)
                        base.rename(original)
                        subagents.start(
                            self, t, members, planning, branch=info["branch"],
                            fileCount=info["files"], byteCount=info["bytes"],
                            _resume=resume, _nativeResume=native, _contextTurns=missing,
                        )
                        continue
                    self.update(
                        t,
                        "upload",
                        _step="upload",
                        branch=info["branch"],
                        fileCount=info["files"],
                        byteCount=info["bytes"],
                        _resume=resume,
                        _nativeResume=native,
                        _contextTurns=missing,
                        # Include uncommitted files, not just the Git branch.
                        **({"teamSnapshot": team_flow.snapshot_id(
                            stage / "original" if (stage / "original").is_dir() else base
                        )} if t.get("groupID") else {}),
                    )
                elif step == "delegate":
                    if not subagents.run(self, t, new_turn):
                        if not self.close.is_set():
                            self.finish_cancel(t)
                        return
                elif step == "upload":
                    if t.get("_attempted") and (local or t["provider"] not in self.enabled):
                        self.update(t, "run", _step="poll", error="")
                        continue
                    if t["phase"] != "upload":
                        self.update(t, "upload", error="")
                    options = {k: t[k] for k in ("model", "mode", "effort")}
                    options["resume"] = t["_resume"]
                    if t.get("_interactive"):
                        options["steer"] = True
                    if tunnel:
                        tunnel.ensure()
                        if hub is None or hub.configs or hub.catalog:
                            t["_mcp"] = options["mcp"] = True
                    if local:
                        options.update(
                            provider=t["provider"], native=t.get("_nativeResume", "")
                        )
                        if t["provider"] == "codex":
                            options["codexAccess"] = t.get("codexAccess", "full")
                            options.update(agent_routing.codex_speed(t["provider"], t))
                            if t.get("_parent") and t["mode"] == "ask":
                                options["consult"] = True
                        elif t["provider"] == "deepseek":
                            options["chatgpt"] = (
                                {"managed": True}
                                if t.get("_parent") or t.get("_children") or t.get("groupID")
                                else self.chatgpt_options(t)
                            )
                    reference_base = stage / ("original" if t.get("_children") else "base")
                    if "_orchestrationVersion" in t and (
                        type(t["_orchestrationVersion"]) is not int or t["_orchestrationVersion"] != 1
                    ):
                        raise ValueError("此任务的调度协议版本不受支持。")
                    if t.get("_orchestrationVersion") == 1:
                        if not t.get("_attempted"):
                            t["_attemptID"] = uuid.uuid4().hex
                            if t.get("_activeAttempt"):
                                answer_queue.advance_attempt(self, t, t["_attemptID"])
                        user = execution.prepare(self, t, reference_base, options)
                        if hub is not None and hub.scheduling:
                            # The roster may have changed since this session opened.
                            hub.policy["capabilities"] = options["request"]["capabilities"]
                            tools, _ = mcp_hub.internal_tools(execution.identity(t), hub.policy)
                            options["internal_tools"] = [tool["name"] for tool in tools]
                            t["_control"] = True
                    else:
                        # Resume a pre-v1 checkpoint using its original runner contract.
                        user = frames.user_frame({**t, "_base": reference_base, "prompt": answer_queue.model_prompt(t, self.turns)})
                        for note in (
                            team_proposal.guidance(self, t), questions.guidance(t), goals.context(self, t),
                            project_memory.context(t), session_refs.context(t),
                            model_fallback.guidance(t),
                        ):
                            if note:
                                user["message"]["content"].insert(0, {"type": "text", "text": note})
                        if t.get("teamFlow") == "competition":
                            user["message"]["content"].insert(0, {
                                "type": "text",
                                "text": "这是一次方案竞赛。请在本次独立副本中完成改动，保留项目原目录不变。"
                                        "交付后 Liny 会在单独的副本上验收，由用户选择合并。",
                            })
                        context = history_store.context(self.root, t)
                        if t.get("_contextTurns"):
                            with self.stateLock:
                                prior = [self.turns.get(key) for key in t["_contextTurns"]]
                            context += history_store.conversation_context(t, prior, include_own=True)
                        context += subagents.summary(t)
                        if context:
                            user["message"]["content"].insert(
                                0, {"type": "text", "text": context}
                            )
                        if t.get("_teamBrief"):
                            user["message"]["content"].insert(
                                0, {"type": "text", "text": t["_teamBrief"]}
                            )
                        if t.get("_instruction"):
                            user["message"]["content"].insert(
                                0, {"type": "text", "text": t["_instruction"] + "\n\n"}
                            )
                        if t.get("provider") == "codex":
                            role = {
                                "ask": "本轮以解答问题为主，项目副本不会合并。",
                                "edit": "本轮以编辑文件为主。",
                                "agent": "",
                            }[t["mode"]]
                            user["message"]["content"].insert(
                                0,
                                {
                                    "type": "text",
                                    "text": "当前目录是 Liny 的本轮项目副本，项目内的改动在这里进行，"
                                    "由 Liny 处理合并。"
                                    + ("" if t.get("_parent") or t.get("teamFlow") == "competition"
                                       else "项目原目录为 " + t["project"] + "。")
                                    + role
                                    + "请用中文回答，除非另有要求。",
                                },
                            )
                        elif local:
                            role = {
                                "ask": "只阅读并回答，不要修改项目。",
                                "edit": "只用文件编辑工具改动项目，不运行终端命令。",
                                "agent": "可修改项目和执行本轮所需命令。",
                            }[t["mode"]]
                            user["message"]["content"].insert(
                                0,
                                {
                                    "type": "text",
                                    "text": "当前目录是 Liny 的本轮独立副本。项目文件仅在该目录内处理，每次请以当前文件为准。"
                                    + role
                                    + "请用中文回答，除非另有要求。",
                                },
                            )
                    with self.stateLock:
                        if self.close.is_set() or (stage / "stop").exists():
                            continue
                        self.require_enabled(t)
                        # Capture the checked destination before handing off. Never serialize this into options.
                        private = {"profile": self.profiles[t["provider"]]} if t.get("_customAPI") else {}
                        self.update(t, _attempted=True)
                    runner.dispatch(jid, t["sid"], stage / "base", user, options, **private)
                    del private
                    del user
                    self.update(t, "run", _step="poll", accepted=time.time(), error="")
                elif step == "poll":
                    if t.get("_interactive") and not t.get("_draining"):
                        self.forward_steers(t, runner)
                    status, offset, batch = runner.poll(jid, t["_offset"])
                    running = status in {"starting", "running", "pending"}
                    with self.stateLock:
                        for frame in frames.coalesce_deltas(batch):
                            if not isinstance(frame, dict):
                                continue
                            if t.get("provider") == "codex" and frame.get("type") == "codexApproval":
                                t["codexApproval"] = frame.get("card")
                            else:
                                if frame.get("type") == "question_closed" and frame.get("call_id"):
                                    answer_queue.cancel_live(self, t, call_id=frame["call_id"])
                                    continue
                                frames.reduce_frame(t, frame, stage)
                        if not running:
                            t["_inputClosed"] = True
                        phase = "stopping" if t.get("_draining") else "run"
                        if batch or offset != t["_offset"] or t["phase"] != phase:
                            self.update(t, phase, _offset=offset, error="")
                    if running:
                        if tunnel and not t.get("_draining"):
                            tunnel.ensure()
                        delay = 0.22 if batch else 0.67
                        if not local and not t.get("_draining"):
                            # A worker often publishes init just before its first words.
                            # Keep streaming batches coalesced and long idle polls sparse.
                            quiet_polls = 0 if batch else min(quiet_polls + 1, 4)
                            if not t["blocks"] or not batch:
                                delay = (0.080, 0.075, 0.170, 0.340, 0.670)[quiet_polls]
                        if not (local and localrun.wait_for_progress(
                            stage, offset, batch, self.interrupt[jid], delay
                        )):
                            self.pause(jid, delay)
                    elif status == "ok" and not t.get("_remoteError") and t["_result"]:
                        if t["mode"] == "ask":
                            self.complete(t)
                            return
                        self.update(t, "receive", _step="receive", error="")
                    else:
                        if status == "cancelled" or (stage / "stop").exists():
                            self.update(t, "cancelled", ended=time.time(), error="")
                        elif model_fallback.on_failure(self, t, status, local=local, stage=stage):
                            if t["phase"] == "error":
                                return
                            continue
                        elif self.interrupted_preview(t):
                            self.discard_transient(t)
                            return
                        else:
                            why = status if status != "ok" else "invalid_response"
                            self.update(
                                t,
                                "error",
                                error=(
                                    t.get("_remoteError")
                                    or "本机智能体任务已中断。保留原记录，未自动重发。"
                                )
                                if local
                                else frames.reason(why, t.get("_remoteError", "")),
                                ended=time.time(),
                            )
                        self.discard_transient(t)
                        return
                elif step == "receive":
                    if not self.receive(t, runner):
                        self.finish_cancel(t)
                        return
                    if t.get("_parent"):
                        return
                elif step == "merge":
                    if t["phase"] == "queued" and not self.begin_merge(t):
                        self.finish_cancel(t)
                        return
                    team_proposal.capture(self, t)
                    answer_queue.capture(t)
                    if t.get("goal"):
                        goals.run(self, t)
                        return
                    if (t.get("teamFlow") == "competition" or t.get("_revisionCommand")) and not (
                        t.get("questions") and not t["files"]
                    ):
                        self.checks.start(t, t.get("_revisionCommand") or t["verificationCommand"], automatic=True)
                    elif t["files"]:
                        if t.get("_projectWorkflows") and not project_workflows.run(self, t):
                            return
                        if t["auto"]:
                            try:
                                workflow.apply_changes(
                                    stage, t, lambda: self.save(t, False)
                                )
                            except Exception as err:  # noqa: BLE001 - keep the result available for manual retry
                                t["mergeError"] = str(err)
                    self.complete(t)
                    return
                elif step == "verify":
                    if t.get("goal"):
                        goals.finish(self, t)
                        return
                    # A command may have produced effects before a hard exit.
                    # Restore its recorded status without replaying the model or command.
                    self.complete(t)
                    return
                else:
                    raise ValueError("找不到这一轮的本地执行步骤")
                wait = 1.0
            except self.transport.Offline as exc:
                if t["phase"] != "offline" or t["error"] != str(exc):
                    self.update(t, "offline", error=str(exc))
                self.pause(jid, wait)
                wait = min(wait * 1.65, 24.0)

    def discard_transient(self, t):
        if t.get("_parent"):
            return
        stage = self.stage(t)
        with contextlib.suppress(OSError):
            (stage / "stop").unlink(missing_ok=True)
        for name in ("original", "goal-origin"):
            shutil.rmtree(stage / name, ignore_errors=True)
        if t["files"]:
            with contextlib.suppress(Exception):
                changes.compact(stage)
        else:
            for name in ("base", "result"):
                shutil.rmtree(stage / name, ignore_errors=True)
        if t.get("_attempted"):
            if t.get("_customAPI") or t.get("provider") in providers.local_ids():
                self.stage_task(t["sid"], self.tidy_remote, t)
            else:
                self.background(self.tidy_remote, t)
        if t.get("_children"):
            self.stage_task(t["sid"], subagents.cleanup, self, t)

    def complete(self, t):
        model_fallback.completed(self, t)
        team_proposal.capture(self, t)
        answer_queue.capture(t)
        team_proposal.prepare_autostart(t)
        self.update(t, "done", _step="done", ended=time.time(), error="")
        self.discard_transient(t)
        team_proposal.autostart(self, t)

    def tidy_remote(self, t):
        with contextlib.suppress(Exception):
            self.route(t).cleanup(t["jid"])

    def merge_async(self, t, undo):
        with self.stateLock:
            if t["phase"] != "done" or t["jid"] in self.local:
                return
            self.local.add(t["jid"])
        self.background(self.merge, t, undo)

    def merge(self, t, undo):
        action = "undo" if undo else "apply"
        try:
            self.update(t, _localCommand=action, mergeError="")
            self.publish({"kind": "local", "jid": t["jid"], "action": action})
            workflow.apply_changes(
                self.stage(t), t, lambda: self.save(t, False), undo=undo
            )
        except Exception as exc:  # noqa: BLE001 - always release the local action and publish the error
            t["mergeError"] = str(exc)
        finally:
            with self.stateLock:
                t.pop("_localCommand", None)
                try:
                    goals.refresh_completed(t)
                    self.save(t)
                except (OSError, ValueError, TypeError) as exc:
                    t["mergeError"] = f"合并记录未保存，请核对本机文件。{exc}"
                    goals.refresh_completed(t)
                    self.push(t)
                    self.publish(
                        {"kind": "problem", "jid": t["jid"], "message": t["mergeError"]}
                    )
                finally:
                    self.local.discard(t["jid"])
                    self.team_changed.notify_all()
                self.publish({"kind": "local", "jid": t["jid"], "action": ""})

    def open_editor_copy(self, t, path):
        try:
            if not any(item["path"] == path for item in t["files"]):
                raise ValueError("请选择此轮变更中的文件。")
            result = changes.editor_copy(self.stage(t), self.root / "CandidateEdits" / t["jid"], path)
            self.publish(dict(kind="editorCopy", ticket=t["sid"], jid=t["jid"], path=str(result)))
        except (ValueError, OSError, RuntimeError, KeyError) as exc:
            self.publish(dict(kind="editorCopy", ticket=t["sid"], message=str(exc)))

    def get_diff(self, t, path):
        try:
            result = changes.diff(self.stage(t), path)
        except (OSError, RuntimeError, ValueError, KeyError) as e:
            result = f"无法载入差异。{e}"
        self.publish({"kind": "diff", "jid": t["jid"], "path": path, "text": result})

    def read_quota(self, provider):
        lock = self.quotaLocks[provider]
        if not lock.acquire(False):
            return
        try:
            if provider not in self.enabled:
                return
            snapshot = (
                quota.read(provider, self.transport, self.deepseek_key)
                if provider == "deepseek"
                else quota.read(provider, self.transport)
            )
            if self.quotaLocks[provider] is lock and provider in self.enabled and not self.close.is_set():
                self.publish({"kind": "quota", "quota": snapshot})
        finally:
            lock.release()

    def doctor(self):
        lock, transport = self.devicesLock, self.transport
        if not lock.acquire(False):
            return
        try:
            try:
                status = providers.probe("claude", transport=transport)
            except (OSError, ValueError, RuntimeError, self.transport.Offline) as e:
                status = {
                    "online": False,
                    "auth": False,
                    "message": str(e),
                    "version": "",
                }
            if self.devicesLock is lock and "claude" in self.enabled:
                self.publish({"kind": "device", "device": status})
        finally:
            lock.release()

    def discover(self, source):
        with self.stateLock:
            transport = self.transport
            turns = [
                {k: t.get(k) for k in ("sid", "native", "_initialized", "provider", "project")}
                for t in self.turns.values()
                if t.get("native") and t["sid"] not in self.deleted_sessions
                and (source != "claude" or t.get("_claudeTarget", self.legacy_claude_target) == self.claude_target)
            ]
        result = discovery.scan(source, transport, self.root, turns)
        if not self.close.is_set() and (source != "claude" or transport is self.transport):
            self.publish(result)

    def import_history(self, msg):
        sid = validate_id(msg.get("sid"))
        with self.stateLock:
            if sid in self.deleted_sessions:
                return
            if any(self._session_rows(sid)):
                self.publish({"kind": "importHistory", "ticket": sid, "message": "该对话已存在。"})
                return
        event = history_store.capture(self.root, self.transport, msg)
        if not self.close.is_set() and sid not in self.deleted_sessions:
            self.publish(event)

    def delete_session(self, sid):
        sid = validate_id(sid)
        with self.stateLock:
            if sid in self.deleting:
                return
            self.deleted_sessions.add(sid)
            self._replaying_journals.discard(sid)
            # Cancel queued items first so none can run as the head winds down.
            for t in reversed(list(self.queues.get(sid, []))):
                self.command({"op": "cancel", "jid": t["jid"]})
            self.deleting.add(sid)
            for jid, (_, stop) in self.checks.running.items():
                if self.turns[jid]["sid"] == sid:
                    stop.set()
            self.team_changed.notify_all()
        self.background(self._finish_deletion, sid)

    def _finish_deletion(self, sid):
        try:
            with self.team_changed:
                jobs = {k: t for k, t in self.turns.items() if t["sid"] == sid}

                def in_use():
                    if sid in self.active or self.queues.get(sid) or sid in self.stage_users:
                        return True
                    if not self.local.isdisjoint(jobs) or not jobs.keys().isdisjoint(self.checks.running):
                        return True
                    # A team handoff reads diffs outside the state lock until
                    # its own durable brief replaces the waiting checkpoint.
                    return any(
                        t["phase"] == "waiting" and any(k in jobs for k in t.get("teamInputs", []))
                        for t in self.turns.values()
                    )

                self.team_changed.wait_for(lambda: self.close.is_set() or not in_use())
                if self.close.is_set():
                    return
            session_delete.purge(self.root, sid, jobs.values())
            with self.stateLock:
                self.queues.pop(sid, None)
                self._sessions.pop(sid, None)
                for jid in jobs:
                    self.turns.pop(jid, None)
                    self.interrupt.pop(jid, None)
                self.steer_parents = {
                    k: v for k, v in self.steer_parents.items() if v["sid"] != sid
                }
                removed = self.checks.retire_unused(jobs.values())
            for folder in removed:
                shutil.rmtree(folder)
            self.publish({"kind": "sessionDeleted", "ticket": sid})
        finally:
            with self.stateLock:
                self.deleting.discard(sid)

    def check_tools(self, key, ticket):
        result = mcp_hub.check(self.root, key)
        self.publish({"kind": "toolCheck", "toolCheck": result, "ticket": ticket})

    def command(self, msg):
        op = msg.get("op")
        if op == "configureAgents":
            self.configure_agents(msg)
            if "customProviders" in msg:
                self.publish({"kind": "capabilities", "capabilities": providers.catalog()})
        elif op == "fetchModels":
            self.background(self.fetch_models, validate_id(msg.get("ticket")), msg.get("profile"))
        elif op == "deleteSession":
            self.delete_session(msg.get("sid"))
        elif op == "answerQuestion":
            answer_queue.handle(self, msg)
        elif op == "send":
            self.enqueue(msg)
        elif op in ("crew", "goalControl", "teamProposal"):
            try:
                if op == "crew":
                    subagents.control(self, msg)
                elif op == "teamProposal":
                    team_proposal.handle(self, msg)
                else:
                    goals.handle(self, msg)
            except (TypeError, ValueError, KeyError, RuntimeError, OSError) as exc:
                if not msg.get("ticket"):
                    raise
                self.publish({"kind": "controlReceipt", "ticket": msg["ticket"], "message": str(exc)})
            else:
                if msg.get("ticket"):
                    self.publish({"kind": "controlReceipt", "ticket": msg["ticket"], "message": ""})
        elif op == "promote":
            jid = validate_id(msg.get("jid"))
            if jid in self.steer_parents:
                self.push(self.steer_parents[jid])
            elif jid in self.turns:
                self.add_steer(self.turns[jid], msg.get("steerTo"))
            else:
                raise ValueError("已找不到排队消息。")
        elif op == "route":
            ticket = msg.get("ticket")
            if not isinstance(ticket, str):
                raise ValueError("无法识别的预览请求。")
            try:
                routing = subagents.preview(self, msg)
            except (ValueError, KeyError, TypeError):
                # A half-typed draft is not an error worth interrupting the user for.
                routing = dict(members=[], planning=False, choose=0, lead=None)
            self.publish({"kind": "routing", "ticket": ticket, "routing": routing})
        elif op == "toolCheck" and isinstance(msg.get("id"), str):
            self.background(self.check_tools, msg["id"], msg.get("ticket"))
        elif op == "importHistory":
            if msg.get("source") in self.enabled:
                sid = msg.get("sid")
                self.stage_task(sid if isinstance(sid, str) else "", self.import_history, msg)
            else:
                self.publish({"kind": "importHistory", "ticket": msg.get("sid"), "message": "该智能体已停用。"})
        elif op == "discover":
            for source in discovery.SOURCES:
                if source in self.enabled:
                    self.background(self.discover, source)
        elif op == "codexProfile":
            account = validate_id(msg.get("ticket"))
            self.background(self.probe_codex_account, account)
        elif op == "providers":
            for key in providers.local_ids():
                if key in self.enabled and msg.get("provider", key) == key:
                    self.background(self.probe, key)
        elif op == "quota":
            if msg.get("provider") in self.quotaLocks and msg["provider"] in self.enabled:
                self.background(self.read_quota, msg["provider"])
        elif op == "doctor":
            if "claude" in self.enabled:
                self.background(self.doctor)
        elif op == "reconnect":
            for ev in list(self.interrupt.values()):
                ev.set()
            if "claude" in self.enabled:
                self.background(self.doctor)
        elif op == "quit":
            self.close.set()
        else:
            jid = validate_id(msg.get("jid"))
            t = self.turns[jid]
            if t["sid"] in self.deleted_sessions and op != "cancel":
                raise ValueError("对话已删除。")
            if op == "codexApproval":
                card = t.get("codexApproval")
                target = answer_queue.approval_member(t) or jid
                if (
                    (t.get("provider") != "codex" and target == jid)
                    or t["phase"] != "run"
                    or not card
                    or card["id"] != msg.get("requestId")
                    or not self.can_stop(t)
                ):
                    return False  # A late click must never answer a different request.
                choice = msg.get("choice")
                if not any(option["id"] == choice for option in card["choices"]):
                    raise ValueError("请选择当前请求提供的选项。")
                if not self.runners.answer(target, card["id"], choice):
                    return False
                self.interrupt[target].set()
                return True
            elif op == "cancelMember":
                subagents.stop(self, t, validate_id(msg.get("member")))
            elif op == "cancel":
                with self.stateLock:
                    if not self.can_stop(t):
                        return
                    queue = self.queues[t["sid"]]
                    if t in queue[1:] and not t.get("lateFrom"):
                        queue.pop(queue.index(t, 1))
                        self.update(t, "cancelled", error="", ended=time.time())
                        if t.get("teamFlow"):
                            self.team_changed.notify_all()
                        if t.get("_attempted"):
                            self.stage_task(t["sid"], self.discard_transient, t)
                    else:
                        (self.stage(t) / "stop").touch()
                        if t["phase"] == "verify" and t.get("verifications"):
                            self.checks.cancel(t, t["verifications"][-1]["id"])
                        subagents.stop(self, t)
                        if t["phase"] == "waiting":
                            self.team_changed.notify_all()
                        self.close_macbook(jid)
                        self.interrupt[jid].set()
                        self.push(t)
                        if t["_step"] == "upload" and t.get("_attempted"):
                            self.background(self.route(t).cancel, jid)
            elif op == "verify":
                self.checks.start(
                    t, msg.get("command", t.get("verificationCommand")),
                    workflow=project_workflows.manual(msg),
                )
            elif op == "cancelCheck":
                self.checks.cancel(t, msg.get("checkID"))
            elif op in {"apply", "undo"}:
                self.merge_async(t, op == "undo")
            elif op == "editorCopy":
                self.stage_task(t["sid"], self.open_editor_copy, t, msg["path"])
            elif op == "diff":
                self.stage_task(t["sid"], self.get_diff, t, msg["path"])
            elif (
                op == "recover"
                and t["phase"] == "error"
                and (t["_step"] in {"receive", "merge"} or model_fallback.recoverable(t))
            ):
                if model_fallback.recoverable(t):
                    model_fallback.recover(self, t, msg)
                with self.stateLock:
                    if t.get("goal"):
                        goals.status(t, "active", "继续收取本轮成果，再执行验收。")
                    self.update(t, "queued", _queuedAt=time.time(), error="", ended=0)
                    self.queues[t["sid"]].append(t)
                    self.kick(t["sid"])
                    # A previously visible error is no longer a finished turn.
                    # Retire its replay and clear a prior single-turn summary too.
                    if self.restored and self.visible(t):
                        self.journal(t["sid"], clear_empty=True)
            else:
                raise ValueError("当前状态无法执行这项操作")

    def shutdown(self):
        self.close.set()
        self.checks.shutdown()
        with self.stateLock:
            self._replaying_journals.clear()
            self.team_changed.notify_all()
            active = list(self.macbook)
        for jid in active:
            self.close_macbook(jid)
        for ev in list(self.interrupt.values()):
            ev.set()


def main():
    if len(sys.argv) >= 3 and sys.argv[1] == "--mcp-client":
        return mcp_client.main(sys.argv[2:])
    if len(sys.argv) == 3 and sys.argv[1] == "--local-worker":
        return localrun.worker(Path(sys.argv[2]))
    import transport

    parser = argparse.ArgumentParser(description="Liny 本机项目服务")
    parser.add_argument("--store", required=True, type=Path)
    parser.add_argument("--managed", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    args.store.mkdir(parents=True, exist_ok=True)
    exclusive = (args.store / ".engine-lock").open("a")
    output_lock = threading.Lock()
    replay = bytearray()
    buffer_size = 64 * 1024
    first_turn = True
    ready = False

    def write_all(data):
        # In unbuffered mode a blocking pipe can still return a short write.
        while data:
            count = sys.stdout.buffer.write(data)
            if not count:
                raise BrokenPipeError
            if count == len(data):
                return
            data = memoryview(data)[count:]

    def send(obj):
        nonlocal first_turn, ready
        payload = (
            json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            + b"\n"
        )
        with output_lock:
            try:
                # Keep the first result immediate, then pack adjacent history
                # lines even with python -u. No control or live frame is delayed.
                if not ready:
                    if obj["kind"] == "turn":
                        if not first_turn and len(payload) < buffer_size:
                            replay.extend(payload)
                            if len(replay) < buffer_size:
                                return
                            payload = b""
                        first_turn = False
                    elif obj["kind"] == "ready":
                        ready = True
                    if replay:
                        write_all(replay)
                        replay.clear()
                if payload:
                    write_all(payload)
                sys.stdout.buffer.flush()
            except BrokenPipeError:
                os._exit(0)

    try:
        fcntl.flock(exclusive, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        send({"kind": "problem", "message": "Liny 的另一窗口正在管理这些任务。"})
        return 2
    engine = Engine(args.store, transport, send)
    if args.managed:
        # Apply the client's in-memory credentials and switches before resuming the queue.
        config = json.loads(sys.stdin.buffer.readline())
        if config.get("op") != "configureAgents":
            return 1
        engine.configure_agents(config)
        del config
    engine.restore(background_journals=True)
    try:
        for raw in sys.stdin.buffer:
            msg = {}
            try:
                msg = json.loads(raw)
                engine.command(msg)
                if engine.close.is_set():
                    break
            except Exception as e:  # noqa: BLE001 - report a failed IPC command while keeping unrelated work alive
                send(
                    {
                        "kind": "problem",
                        "message": str(e),
                        "jid": msg.get("jid", "") if isinstance(msg, dict) else "",
                    }
                )
    finally:
        engine.shutdown()
    return 0


if __name__ == "__main__":
    sys.exit(main())
