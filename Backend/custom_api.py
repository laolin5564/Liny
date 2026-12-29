"""User-configured API providers. The profile is private to the engine and one worker."""

from __future__ import annotations

import contextlib
import json
import re
from urllib.parse import urlencode, urlsplit

from provider_stream import PublicError

_MODEL = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.+:/@~\[\]-]*")
_FIELDS = ("id", "title", "baseURL", "protocol")
_BAD_URL = "请填写包含协议和主机的 HTTP 或 HTTPS 地址，去掉账号、密码、查询参数和片段。"
_BAD_RESPONSE = "模型接口的响应不完整，请检查地址、协议及模型。"


def validate_model(value: str) -> str:
    """The ID can be a namespace/model, a model:tag or both."""
    model = value.strip() if isinstance(value, str) else ""
    if not _MODEL.fullmatch(model) or any(p in ("", ".", "..") for p in model.split("/")):
        raise ValueError("模型 ID 无效，请检查名称、路径和版本标签。")
    return model


def _base_url(value: str) -> str:
    if re.search(r"[\x00-\x20\x7f\s\\?#@]", value):
        raise ValueError(_BAD_URL)
    try:
        url = urlsplit(value)
        if (
            url.scheme not in ("http", "https")
            or not url.hostname
            or url.port == 0
            or url.netloc.endswith(":")
            or ("]" in url.netloc and not re.fullmatch(r"\[[^\]]+\](?::[0-9]+)?", url.netloc))
        ):
            raise ValueError
        url.hostname.encode("idna")
    except ValueError:
        raise ValueError(_BAD_URL) from None
    return value.rstrip("/")


def validate(profile, *, require_models=True) -> dict:
    """Copy only recognized fields. Never return this dict in a public event."""
    if not isinstance(profile, dict) or not all(isinstance(profile.get(k), str) for k in _FIELDS):
        raise ValueError("模型提供商配置不完整。")
    clean = {k: profile[k].strip() for k in _FIELDS}
    if not re.fullmatch(r"[a-z][a-z0-9_-]*", clean["id"]):
        raise ValueError("提供商 ID 必须以小写字母开头，只能包含小写字母、数字、下划线和短横线。")
    if not clean["title"] or not clean["title"].isprintable():
        raise ValueError("请填写单行显示名称。")
    if clean["protocol"] not in ("openai", "anthropic", "gemini"):
        raise ValueError("请选择 OpenAI、Anthropic 或 Gemini 协议。")
    clean["baseURL"] = _base_url(clean["baseURL"])
    secret = profile.get("apiKey", "")
    if not isinstance(secret, str) or not re.fullmatch(r"[!-~]*", secret.strip()):
        raise ValueError("API 密钥不能包含空白、中文或控制字符。")
    clean["apiKey"] = secret.strip()
    for field in ("stream", "tools"):
        if not isinstance(profile.get(field, True), bool):
            raise ValueError("请检查流式回复和工具调用设置。")
        clean[field] = profile.get(field, True)
    if clean["protocol"] == "anthropic":
        tokens = profile.get("maxTokens", 8192)
        if not isinstance(tokens, int) or isinstance(tokens, bool) or tokens < 1:
            raise ValueError("Anthropic 每次最大输出 token 数应为正整数。")
        clean["maxTokens"] = tokens
    models = profile.get("models", [])
    if not isinstance(models, list) or (require_models and not models):
        raise ValueError("请添加至少一个模型 ID。")
    clean["models"] = list(dict.fromkeys(validate_model(m) for m in models))
    return clean


def _models(profile):
    from custom_api_http import request

    protocol = profile["protocol"]
    gemini = protocol == "gemini"
    cursor = ""
    seen = set()
    while cursor not in seen:
        seen.add(cursor)
        path = "/models"
        if cursor:
            name = "pageToken" if gemini else "after_id"
            path += "?" + urlencode({name: cursor})
        with request(profile, path) as response:
            page = json.load(response)
        rows = page.get("models" if gemini else "data")
        if page.get("error") or not isinstance(rows, list):
            raise PublicError(_BAD_RESPONSE)
        for item in rows:
            if not isinstance(item, dict):
                continue
            if gemini:
                methods = item.get("supportedGenerationMethods")
                if isinstance(methods, list) and "generateContent" not in methods:
                    continue
                model = item.get("name")
                if isinstance(model, str):
                    model = model.removeprefix("models/")
                title = item.get("displayName")
            else:
                model = item.get("id")
                title = item.get("display_name") or item.get("name")
            try:
                model = validate_model(model)
            except ValueError:
                continue
            key = profile["apiKey"]
            if key and key in model:
                continue
            if not isinstance(title, str) or not title.isprintable() or (key and key in title):
                title = ""
            yield model, title.strip() or model
        if gemini:
            cursor = page.get("nextPageToken")
        elif protocol == "anthropic" and page.get("has_more") is True:
            cursor = page.get("last_id")
        else:
            break
        if not isinstance(cursor, str) or not cursor or (profile["apiKey"] and profile["apiKey"] in cursor):
            break


def probe(profile) -> dict:
    """A saved catalog works offline. An empty selection explicitly requests discovery."""
    profile = validate(profile, require_models=False)
    result = dict(
        id=profile["id"], title=profile["title"], version="", available=False,
        message="", models=[], defaultModel="",
    )
    try:
        ids = profile["models"]
        models = {model: model for model in ids} if ids else dict(_models(profile))
        if not models:
            raise PublicError("接口未返回可用模型，请手动添加模型 ID。")
        result.update(
            available=True,
            message="已配置，发送时连接" if ids else "已获取模型目录",
            models=[dict(id=k, title=v, alias="", efforts=[]) for k, v in models.items()],
            defaultModel=next(iter(models)),
        )
    except PublicError as exc:
        result["message"] = str(exc)
    except (TypeError, ValueError, AttributeError, RecursionError):
        result["message"] = _BAD_RESPONSE
    return result


def run(workspace, stage, message, options, emit, cancelled, *, profile):
    """Use Liny's normal local-session, tool and steering lifecycle for all protocols."""
    import provider_registry as providers
    from custom_api_http import Steered, events
    from custom_api_wire import payload, reply
    from deepseek import Chat, _user, control_options, initial_messages
    from deepseek_context import History, history_budget
    from deepseek_tools import Tools

    if cancelled():
        return
    try:
        requested = options.get("model", "")
        profile = validate(profile, require_models=not requested)
        model = validate_model(requested) if requested else profile["models"][0]
        provider = profile["id"]
        if options.get("provider", provider) != provider:
            raise ValueError("任务与模型提供商配置不匹配。")
        mode = options.get("mode", "ask")
        if not profile["tools"] and mode != "ask":
            raise ValueError("请先在提供商设置中开启工具调用，或使用问答模式。")
    except ValueError as exc:
        raise PublicError(str(exc)) from None
    previous = options.get("native", "")
    budget = providers.context_chars(provider, model)
    chat = Chat(model, emit, stage, provider=provider)
    chat._init(stage.name)
    history = History(workspace.parent, previous, cancelled, provider=provider)
    try:
        user = _user(message)
    except (TypeError, ValueError, KeyError, PublicError):
        raise PublicError("当前模型不支持该附件。") from None
    messages = initial_messages(history, history_budget(budget, user), user, options)
    history.messages.clear()
    tools_context = (
        Tools(workspace, stage, mode, cancelled, budget=budget, history=history, provider=provider, **control_options(options))
        if profile["tools"] else contextlib.nullcontext()
    )
    try:
        with tools_context as tools:
            while not cancelled():
                before_steering = len(messages)
                chat.attach(messages)
                snapshot = messages.copy()
                if images := history.take_images():
                    snapshot.insert(before_steering, images)
                path, body = payload(profile, model, snapshot, tools.schemas if tools else [])
                chat.steps += 1
                chat.uid = f"api-{chat.steps}"
                try:
                    with contextlib.closing(events(profile, path, body, cancelled, chat.collect)) as stream:
                        answer = reply(profile, chat, stream)
                except Steered:
                    # Preserve only text already shown. Partial calls must never run.
                    answer = {"content": chat.texts.get(chat.uid, "")}
                if answer.get("tool_calls"):
                    if not tools:
                        raise PublicError("提供商返回了工具调用，但当前配置没有开启工具。")
                    messages.append(answer)
                    chat.execute(tools, messages, answer["tool_calls"])
                elif not chat.collect(final=True):
                    break
                elif text := answer["content"]:
                    chat.followups.append({"role": "assistant", "content": text})
                    messages.append({"role": "assistant", "content": text})
            if cancelled():
                return
        row = {"previous": previous, "user": user, "answer": answer["content"]}
        if chat.followups:
            row["followups"] = chat.followups
        with (workspace.parent / (stage.name + ".json")).open("x", encoding="utf-8") as output:
            json.dump(row, output, ensure_ascii=False, separators=(",", ":"))
    except (ValueError, KeyError, IndexError, AttributeError, TypeError, RecursionError):
        raise PublicError(_BAD_RESPONSE) from None
    except OSError:
        raise PublicError("无法保存模型对话，请检查本机存储空间。") from None
    chat._complete({"usage": chat.usage, "num_turns": chat.steps})
    emit(chat.result)
