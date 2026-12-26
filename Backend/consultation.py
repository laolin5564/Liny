"""One independent ChatGPT answer for the active Liny task."""

from collections.abc import Callable
from pathlib import Path
from tempfile import TemporaryDirectory

import frames
import provider_cli
from provider_stream import PublicError


def ask_chatgpt(
    workspace: Path,
    stage: Path,
    question: str,
    context: str,
    model: str,
    effort: str,
    cancelled: Callable[[], bool],
) -> tuple[str, str]:
    """Use the current snapshot, with a separate Codex thread and input queue."""
    if cancelled():
        raise PublicError("已取消向 ChatGPT 咨询。")
    instruction = (
        "你是本次受邀回答的 ChatGPT。请直接回答用户的原问题，不要再委派或咨询其他智能体。"
        "只可查阅当前项目副本，不要修改文件或执行会改变环境的操作。"
        "除非用户另有要求，请用中文回答。"
    )
    parts = [instruction, context, "用户的原始请求如下。\n" + question]
    message = {
        "type": "user",
        "message": {
            "role": "user",
            "content": [{"type": "text", "text": s} for s in parts if s],
        },
    }
    options = dict(
        provider="codex",
        mode="ask",
        model=model,
        effort=effort,
        native="",
        resume=False,
        consult=True,
    )
    turn = {"blocks": [], "_mid": "m0", "_seq": 0}

    def receive(frame):
        if frame.get("type") == "codexApproval" and frame.get("card"):
            raise PublicError("ChatGPT 的咨询请求需要额外授权，未能完成。")
        frames.reduce_frame(turn, frame)

    try:
        # Never consume DeepSeek's steer-* files or write decisions in its queue.
        with TemporaryDirectory(dir=stage, prefix=".consult-") as private:
            provider_cli.run(
                workspace, Path(private), message, options, receive, cancelled
            )
    except PublicError:
        # The adapter provides user-facing login and permission errors.
        raise
    except Exception:  # noqa: BLE001 - never forward CLI diagnostics to another provider
        if cancelled():
            raise PublicError("已取消向 ChatGPT 咨询。") from None
        raise PublicError(
            "未能向 ChatGPT 咨询，请检查本机 Codex 登录、模型和网络。"
        ) from None
    if cancelled():
        raise PublicError("已取消向 ChatGPT 咨询。")
    if not turn.get("_result") or turn.get("_remoteError"):
        raise PublicError("ChatGPT 未完成本次咨询。")
    # The normalized Codex result is a completion marker. The actual public
    # answer precedes it, possibly split across several text deltas.
    last = turn["blocks"][-1] if turn["blocks"] else None
    if not last or last["kind"] != "text" or not last["body"].strip():
        raise PublicError("ChatGPT 没有返回可用的答复。")
    return turn.get("liveModel") or model, last["body"]
