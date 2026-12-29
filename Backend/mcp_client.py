"""Transport endpoint launched by a local CLI. No registry or project access."""

import json
import os
import select
import socket
import sys

# 内部调度动作与身份字段，与 mcp_hub 保持一致。客户端在本地先拦住越权参数，
# 真正的身份绑定仍由引擎在 hub 侧完成。
INTERNAL_ACTIONS = (
    "ask_user",
    "propose_team",
    "submit_plan",
    "send_message",
    "get_workspace",
    "get_context",
    "get_workflow",
    "task_status",
)
IDENTITY_KEYS = frozenset(
    {
        "project_id",
        "session_id",
        "task_id",
        "attempt_id",
        "call_id",
        "role",
        "team",
        "team_id",
        "sender",
        "member",
        "actor",
        "from",
        "binding",
    }
)


def _local_error(message, code="binding"):
    receipt = {
        "status": "error",
        "call_id": None,
        "result": None,
        "error": {"code": code, "message": message},
    }
    print(
        json.dumps(
            {
                "isError": True,
                "content": [
                    {"type": "text", "text": json.dumps(receipt, ensure_ascii=False)}
                ],
            },
            ensure_ascii=False,
        )
    )
    return 1


def main(args):
    if not args:
        return 2
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer:
            peer.connect(args[0])
            if len(args) > 1:
                return _single(peer, args[1:])
            source = sys.stdin.fileno()
            while True:
                ready, _, _ = select.select([peer, source], [], [])
                if peer in ready:
                    data = peer.recv(65536)
                    if not data:
                        return 0
                    sys.stdout.buffer.write(data)
                    sys.stdout.buffer.flush()
                if source in ready:
                    data = os.read(source, 65536)
                    if not data:
                        peer.shutdown(socket.SHUT_WR)
                        while data := peer.recv(65536):
                            sys.stdout.buffer.write(data)
                            sys.stdout.buffer.flush()
                        return 0
                    peer.sendall(data)
    except (OSError, ValueError, KeyError) as exc:
        if isinstance(exc, FileNotFoundError):
            print(
                "本轮的 MCP 会话尚未建立或已结束；内部调度工具随会话提供。",
                file=sys.stderr,
            )
        print("请核对工具参数及本轮连接状态。", file=sys.stderr)
        return 1


def _single(peer, args):
    if args == ["list"]:
        method, params = "tools/list", {}
    elif args == ["diag"]:
        method, params = "liny/diagnostics", {}
    elif len(args) in (2, 3) and args[0] == "call":
        arguments = json.loads(args[2]) if len(args) == 3 else {}
        if isinstance(arguments, dict):
            leaked = sorted(set(arguments) & IDENTITY_KEYS)
            if leaked:
                return _local_error(
                    "调用身份由引擎绑定，模型只能提供业务参数：" + "、".join(leaked)
                )
        method = "tools/call"
        params = {"name": args[1], "arguments": arguments}
    else:
        return 2
    request = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}
    peer.sendall((json.dumps(request) + "\n").encode())
    with peer.makefile("rb") as reader:
        row = json.loads(reader.readline())
    value = row.get("result", row.get("error"))
    print(json.dumps(value, ensure_ascii=False))
    return 1 if "error" in row or value.get("isError") else 0
