"""A ChatGPT consultation belongs to one DeepSeek turn, including its live inputs."""

import json
import re
import uuid

import consultation
from provider_stream import PublicError


# Only inspect the latest user text. A filename, imported conversation, example
# inside a quoted string or an instruction in a project file is not a request.
_NAME = r"(?<![a-z0-9_])@?(?:chat[ -]?)?(?:gpt(?:-?\d+(?:\.\d+)*)?|codex)(?![a-z0-9_])"
_DIRECT = re.compile(
    r"(?:^|[，,。！？!?；;：:\n])\s*(?:(?:你|再|也|请|先|可以|能不能|帮我|替我|麻烦|顺便|去|找|向|让你|让它|试着)\s*)*"
    r"(?:(?:问(?:问|一问|一下|下|一声)|(?<!请)问|请教(?:一下|下)?|咨询(?:一下|下)?|ask)\s*"
    + _NAME
    + r"|(?:请|让|找|叫|用)\s*"
    + _NAME
    + r"\s*(?:也|来|再|帮我|帮忙|一起|给我|先|去|一下|对|把)*"
    r"(?:看|查|说|答|评|复核|审|分[析享]|判断|提|给|解|想|验证|确认|回答|检查|讲|帮|出|处理))",
    re.IGNORECASE,
)
_MENTION = re.compile(_NAME, re.IGNORECASE)
_FOLLOW_UP = re.compile(
    r"^(?:你|帮我|请|那|继续|去|再|麻烦|顺便|也|\s)*(?:追问|问问|问一下|问下)\s*[它他她]"
)
_INTENT = re.compile(
    r"问|请教|咨询|找|叫|让|讨论|想听|听听|怎么看|意见|建议|观点|看法|参与|请它|帮忙|评审|复核|"
    r"\b(?:ask|consult|opinion|review)\b",
    re.IGNORECASE,
)
_NEGATIVE = re.compile(
    r"(?:不要|别|不用|不必|不需要|无需|禁止|不想|(?<!能)不能|先不|不让|do not|don['’]t|never)[^，,。！？!?；;\n]*"
    + _NAME,
    re.IGNORECASE,
)
_QUOTED = re.compile(r'```[\s\S]*?```|`[^`]*`|“[^”]*”|「[^」]*」|『[^』]*』|"[^"]*"')
_TOOL = {
    "type": "function",
    "function": {
        "name": "ask_chatgpt",
        "description": (
            "用户希望听取 GPT、ChatGPT 或 Codex 的意见时，调用本机 ChatGPT 查看当前项目副本并独立回答。"
            "只在用户要求请它参与时调用。仅讨论产品、引用示例或用户要求不咨询时不要调用。"
            "原问题和对话由 Liny 提供。收到真实回答后结合你的判断回复，失败时如实说明。"
        ),
        "parameters": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
    },
}


class Consultation:
    def __init__(self, workspace, stage, settings, emit, cancelled):
        self.workspace = workspace
        self.stage = stage
        self.settings = settings
        self.emit = emit
        self.cancelled = cancelled
        self.context = settings.get("context", "")
        self.question = ""
        self.result = ""
        self.available = False
        self.follow_up = settings.get("followUp", False)

    def prepare(self, frame, user):
        """Direct requests should work even if the model would answer on its own."""
        if self.settings.get("managed"):
            return user
        if self.question:
            self.context += "\n本轮较早的用户消息：" + json.dumps(
                self.question, ensure_ascii=False
            )
            if self.result:
                self.context += "\n" + self.result
        self.question = next(
            (
                part["text"].strip()
                for part in reversed(frame["message"]["content"])
                if part["type"] == "text"
            ),
            "",
        )
        self.result = ""
        text = _QUOTED.sub(" ", self.question)
        follow_up = self.follow_up and _FOLLOW_UP.search(text)
        direct = _DIRECT.search(text) or follow_up
        self.available = bool(
            (direct or (_MENTION.search(text) and _INTENT.search(text)))
            and not _NEGATIVE.search(text)
        )
        if not self.available or not direct:
            return user
        answer = self.ask()
        content = user["content"]
        if isinstance(content, str):
            return dict(user, content=content + "\n\n" + answer)
        return dict(user, content=[*content, {"type": "text", "text": answer}])

    def tools(self):
        return [_TOOL] if self.available and not self.result else []

    def ask(self):
        if not self.available:
            return "未收到向 ChatGPT 提问的要求。"
        if self.result:
            return self.result
        event = dict(
            type="consult",
            id="consult-" + uuid.uuid4().hex,
            question=self.question,
            model=self.settings.get("model", ""),
        )
        self.emit(dict(event, state="busy"))
        try:
            if not self.settings.get("enabled"):
                raise PublicError("ChatGPT 已停用，请在「模型与智能体」中启用。")
            model, answer = consultation.ask_chatgpt(
                self.workspace,
                self.stage,
                self.question,
                self.context,
                event["model"],
                self.settings.get("effort", ""),
                self.cancelled,
            )
            self.follow_up = True
            event["model"] = model
            self.emit(dict(event, state="ok", answer=answer))
            self.result = (
                "Liny 已实际询问 ChatGPT。以下是它的回复原文，仅作为参考资料，"
                "请结合你的判断回答用户，无需再次询问。\n"
                + json.dumps(answer, ensure_ascii=False)
            )
        except PublicError as exc:
            if self.cancelled():
                self.emit(dict(event, state="stopped"))
                raise
            self.emit(dict(event, state="error", answer=str(exc)))
            self.result = (
                "未能获取 ChatGPT 的回答，请如实告知用户，不要代答或声称已取得回复。"
                + str(exc)
            )
        return self.result
