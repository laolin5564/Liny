"""One Codex app-server turn over private stdio, with steering and approvals."""

from __future__ import annotations

import json
import os
import selectors
import uuid
from collections import Counter

import codex_approval
from provider_stream import PublicError


def policy(access):
    if access not in ("ask", "auto", "full"):
        raise PublicError("无法识别 Codex 权限。")
    return {
        "approvalPolicy": "never" if access == "full" else "on-request",
        "approvalsReviewer": "auto_review" if access == "auto" else "user",
        "sandbox": "danger-full-access" if access == "full" else "workspace-write",
    }


def _inputs(prompt, images):
    return [
        {"type": "text", "text": prompt, "text_elements": []},
        *({"type": "localImage", "path": str(p)} for p in images),
    ]


class Session:
    def __init__(self, stream, workspace, stage, options, prompt, images):
        self.stream = stream
        self.work = stage / ".local"
        self.outgoing = bytearray()
        self.consult = options.get("consult", False)
        self.access = (
            dict(sandbox="read-only", approvalPolicy="never", approvalsReviewer="user")
            if self.consult else policy(options.get("codexAccess", "full"))
        )
        self.thread = dict(cwd=str(workspace), modelProvider="openai", **self.access)
        if self.consult:
            self.thread["ephemeral"] = True
        if stream.model:
            self.thread["model"] = stream.model
        if stream.expected:
            self.thread.update(threadId=stream.expected, excludeTurns=True)
        self.turn = {"input": _inputs(prompt, images)}
        if options.get("effort"):
            self.turn["effort"] = options["effort"]
        self.turn_id = None
        self.next_steer = 0
        self.steering = None
        self.pending = {}
        self.stopping = False
        self.items = {}
        self.usage = Counter()
        self.done = False
        self.send(
            id=1,
            method="initialize",
            params={
                "clientInfo": {"name": "liny", "title": "Liny", "version": "2.0.0"},
                "capabilities": {"experimentalApi": True},
            },
        )

    def send(self, **frame):
        self.outgoing.extend(json.dumps(frame, ensure_ascii=False).encode() + b"\n")

    def steer(self):
        # One in flight keeps input ordered without blocking stream or approvals.
        if self.steering or not self.turn_id or self.stopping or self.done:
            return
        path = next(self.work.glob(f"steer-{self.next_steer}-*"), None)
        if path is None:
            return
        self.next_steer += 1
        self.steering = path.name.rsplit("-", 1)[1]
        try:
            entry = json.loads(path.read_bytes())
            inputs = _inputs(entry["prompt"], entry["images"])
        except (OSError, ValueError, KeyError, TypeError):
            self.steer_ack(False)
            return
        self.send(
            id="steer-" + self.steering,
            method="turn/steer",
            params={
                "threadId": self.stream.native,
                "expectedTurnId": self.turn_id,
                "clientUserMessageId": self.steering,
                "input": inputs,
            },
        )

    def steer_ack(self, accepted):
        self.stream.emit(
            {"type": "steer_ack", "id": self.steering, "accepted": accepted}
        )
        self.steering = None

    def response(self, frame):
        rid = frame["id"]
        if isinstance(rid, str) and rid.startswith("steer-"):
            if self.steering and rid == "steer-" + self.steering:
                result = frame.get("result")
                self.steer_ack(
                    "error" not in frame
                    and isinstance(result, dict)
                    and result.get("turnId") == self.turn_id
                )
            return
        if "error" in frame:
            if rid == 2 and self.stream.expected:
                raise PublicError("Codex 未能恢复原会话，请检查本机 Codex 的会话记录。")
            raise PublicError("Codex 未能启动本轮，请检查 CLI 版本、登录和配置。")
        result = frame["result"]
        if rid == 1:
            self.send(method="initialized")
            self.send(
                id=2,
                method="thread/resume" if self.stream.expected else "thread/start",
                params=self.thread,
            )
        elif rid == 2:
            expected = {
                "danger-full-access": "dangerFullAccess",
                "workspace-write": "workspaceWrite",
                "read-only": "readOnly",
            }[self.access["sandbox"]]
            if (
                result["sandbox"]["type"] != expected
                or result.get("approvalPolicy") != self.access["approvalPolicy"]
                or result.get("approvalsReviewer") != self.access["approvalsReviewer"]
            ):
                raise PublicError(
                    "本机 Codex 返回的权限与所选档位不一致，请检查 Codex 的权限配置。"
                )
            self.stream._init(result["thread"]["id"], result["model"])
            self.turn["threadId"] = self.stream.native
            self.send(id=3, method="turn/start", params=self.turn)
        elif rid == 3:
            self.turn_id = result["turn"]["id"]

    def show(self):
        head = next(iter(self.pending.values()), None)
        self.stream.emit({"type": "codexApproval", "card": head[0] if head else None})

    def request(self, rid, method, params):
        if rid in self.pending:
            return
        mapping = codex_approval.prepare(
            method, params, self.items.get(params.get("itemId"))
        )
        if not mapping:
            self.send(
                id=rid, error={"code": -32601, "message": "Liny 暂不支持这类交互。"}
            )
            return
        card, answers = mapping
        # A server request id is only unique within one connection. Use an opaque
        # one-shot id on disk so delayed replies never affect another approval.
        card["id"] = uuid.uuid4().hex
        self.pending[rid] = (card, answers)
        if len(self.pending) == 1:
            self.show()

    def decision(self):
        if not self.pending:
            return
        rid = next(iter(self.pending))
        card, answers = self.pending[rid]
        file = self.work / ("decision-" + card["id"])
        if not file.is_file():
            return
        choice = json.loads(file.read_bytes())
        self.send(id=rid, result=answers[choice])
        del self.pending[rid]
        if choice == "cancel":
            self.stopping = True
            (self.work / "steer-open").unlink(missing_ok=True)
            self.pending.clear()
        self.show()

    def event(self, frame):
        method = frame.get("method")
        if not method:
            self.response(frame)
            return
        params = frame.get("params") or {}
        if "id" in frame:
            if self.consult:
                # A side question has no interactive approval channel.
                raise PublicError("ChatGPT 需要额外操作才能回答，请切到 ChatGPT 继续。")
            self.request(frame["id"], method, params)
            return
        if method == "serverRequest/resolved":
            rid = params.get("requestId")
            if self.pending.pop(rid, None):
                self.show()
            return
        if not self.stream.native or params.get("threadId") != self.stream.native:
            return
        if self.turn_id and params.get("turnId") not in (None, self.turn_id):
            return
        if method == "turn/started":
            if not self.turn_id:
                self.turn_id = params["turn"]["id"]
        elif not self.turn_id:
            # A resume replays the previous turn's last token count before
            # turn/start is acknowledged. It must not be charged again.
            return
        elif method == "item/agentMessage/delta":
            if not self.consult:
                self.stream._delta(params["itemId"], params["delta"])
        elif method in ("item/started", "item/completed"):
            item = params["item"]
            done = method == "item/completed"
            if self.consult and (
                not done or item["type"] != "agentMessage" or item.get("phase") == "commentary"
            ):
                return
            if done:
                self.items.pop(item["id"], None)
            elif item["type"] in ("commandExecution", "fileChange"):
                self.items[item["id"]] = item
            self.stream.codex_item(item, done)
        elif method == "thread/tokenUsage/updated":
            # last is one model response. total includes previous resumed turns.
            last = params["tokenUsage"]["last"]
            for key in (
                "inputTokens",
                "outputTokens",
                "cachedInputTokens",
                "cacheWriteInputTokens",
            ):
                self.usage[key] += last.get(key) or 0
        elif method == "turn/completed":
            turn = params["turn"]
            if turn["id"] != self.turn_id:
                return
            (self.work / "steer-open").unlink(missing_ok=True)
            if self.stopping and turn["status"] == "interrupted":
                # Same terminal state as Stop in the Liny run bar.
                (self.work / "cancel").touch()
                self.done = True
                return
            if turn["status"] != "completed":
                raise PublicError(
                    "Codex 本轮已中断。"
                    if turn["status"] == "interrupted"
                    else "Codex 本轮未完成，请检查模型、网络和账户用量。"
                )
            if self.pending:
                self.pending.clear()
                self.show()
            self.stream._complete(
                {
                    "duration_ms": turn.get("durationMs"),
                    "usage": {
                        "input_tokens": self.usage["inputTokens"],
                        "cached_input_tokens": self.usage["cachedInputTokens"],
                        "cache_write_input_tokens": self.usage["cacheWriteInputTokens"],
                        "output_tokens": self.usage["outputTokens"],
                    },
                }
            )
            self.done = True


def run(process, stream, workspace, stage, options, prompt, images, cancelled):
    """Drain stdout even while waiting on a human or writing a large turn."""
    session = Session(stream, workspace, stage, options, prompt, images)
    incoming = bytearray()
    os.set_blocking(process.stdin.fileno(), False)
    with selectors.DefaultSelector() as reader:
        reader.register(process.stdout, selectors.EVENT_READ)
        writing = False
        while not session.done and not cancelled():
            session.decision()
            session.steer()
            if session.outgoing and not writing:
                reader.register(process.stdin, selectors.EVENT_WRITE)
                writing = True
            for key, _ in reader.select(0.08):
                if key.fileobj is process.stdin:
                    try:
                        count = os.write(key.fd, session.outgoing)
                    except BlockingIOError:
                        continue
                    del session.outgoing[:count]
                    if not session.outgoing:
                        reader.unregister(process.stdin)
                        writing = False
                    continue
                chunk = os.read(key.fd, 65536)
                if not chunk:
                    raise PublicError("Codex 连接已断开，本轮未重复发送。")
                incoming.extend(chunk)
                while (end := incoming.find(b"\n")) >= 0:
                    line = incoming[:end]
                    del incoming[: end + 1]
                    if line.strip():
                        session.event(json.loads(line))
                    if session.done or cancelled():
                        return
