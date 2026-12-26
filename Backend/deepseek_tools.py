"""API function calls over a single Liny working copy and its MCP session."""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import threading
from collections.abc import Callable
from contextlib import ExitStack
from pathlib import Path

import mcp_hub
import provider_registry as providers
from frames import _save_output


def environment() -> dict[str, str]:
    """Only desktop/runtime settings cross into the detached worker and its tools."""
    keep = {
        "HOME",
        "USER",
        "LOGNAME",
        "SHELL",
        "LANG",
        "TMPDIR",
        "TEMP",
        "TMP",
        "__CF_USER_TEXT_ENCODING",
        "XPC_FLAGS",
        "XPC_SERVICE_NAME",
        "SECURITYSESSIONID",
        "DEVELOPER_DIR",
        "SDKROOT",
        "SSL_CERT_FILE",
        "SSL_CERT_DIR",
    }
    env = {k: v for k, v in os.environ.items() if k in keep or k.startswith("LC_")}
    paths = [
        str(Path.home() / ".local/bin"),
        "/opt/homebrew/bin",
        "/usr/local/bin",
        *os.environ.get("PATH", os.defpath).split(os.pathsep),
    ]
    env.update(
        PATH=os.pathsep.join(dict.fromkeys(paths)), PYINSTALLER_RESET_ENVIRONMENT="1"
    )
    return env


def _schema(name, description, parameters):
    return {
        "type": "function",
        "function": {
            "name": name,
            "description": description,
            "parameters": parameters,
        },
    }


def _tool(name, description, required, **optional):
    return _schema(
        name,
        description,
        {
            "type": "object",
            "properties": {key: {"type": "string"} for key in required} | optional,
            "required": required,
            "additionalProperties": False,
        },
    )


_DIR = {"type": "string", "default": "."}
_LINE = {"type": "integer", "minimum": 1}
_TOOLS = {
    "ask": [
        _tool(
            "list_directory", "列出项目副本内指定相对目录的直接子项。", [], path=_DIR
        ),
        _tool(
            "read_file",
            "读项目相对路径的 UTF-8 文件。可指定首尾行号（从 1 开始，含首尾）。",
            ["path"],
            start_line=_LINE,
            end_line=_LINE,
        ),
        _tool(
            "search_files",
            "在项目相对目录下递归查找包含指定字面文本的行，返回路径、行号和内容。",
            ["query"],
            path=_DIR,
        ),
    ],
    "edit": [
        _tool(
            "write_file",
            "在项目副本内按相对路径新建或覆盖一个 UTF-8 文件，自动创建父目录。",
            ["path", "content"],
        ),
        _tool(
            "replace_text",
            "将相对路径文件中唯一一处完整匹配的 old_text 换为 new_text。",
            ["path", "old_text", "new_text"],
        ),
    ],
    "agent": [
        _tool(
            "run_command",
            "在本机的项目副本中运行非交互式 zsh 命令。cwd 是项目相对目录。",
            ["command"],
            cwd=_DIR,
        ),
    ],
}

_OUTPUT_TOOLS = (
    _tool(
        "read_tool_output",
        "从本轮已保存的工具输出中读取原文。按字符或按行指定区间，从 1 开始，含首尾。"
        "长行可用 start_char 和 end_char 分页。",
        ["output_id"],
        start_char=_LINE,
        end_char=_LINE,
        start_line=_LINE,
        end_line=_LINE,
    ),
    _tool(
        "search_tool_output",
        "在本轮完整工具输出中查找字面文本，返回匹配处的字符位置和上下文。"
        "start_char 从 1 开始。",
        ["output_id", "query"],
        start_char=_LINE,
    ),
)
_IMAGE_TOOLS = (
    _tool(
        "list_history_images",
        "列出当前对话的历史图片编号和附近原文。按需查看旧图时使用。start 从 1 开始。",
        [],
        start=_LINE,
    ),
    _tool(
        "load_history_image",
        "调取指定编号的一张历史图片。只在当前问题需要原图时调用。",
        ["image_id"],
    ),
)
_READ_ONLY = {
    "read_file", "list_directory", "search_files",
    "read_tool_output", "search_tool_output", "list_history_images",
}


def excerpt(text, limit, key=None, size=None, *, display=False):
    if len(text) <= limit:
        return text
    size = size or len(text)
    if not key:
        note = "完整输出未能保存，请检查本机存储空间。"
    elif display:
        note = "可展开查看完整输出。"
    else:
        note = f"可用 read_tool_output 或 search_tool_output 回读，output_id={key}。"
    marker = f"\n…（共 {size} 字符，已省略中间部分。{note}）…\n"
    room = limit - len(marker)
    return text[:room // 2] + marker + text[-(room - room // 2):]


class _Error(Exception):
    pass


class Tools:
    def __init__(
        self, workspace: Path, stage: Path, mode: str, cancelled: Callable[[], bool],
        *, budget=65536, history=None, provider="deepseek",
    ):
        if mode not in _TOOLS:
            raise ValueError("请选择问答、编辑或开发模式。")
        self.root = workspace.resolve(strict=True)
        self.stage = stage
        self.history = history
        self.outputs = {}
        self.inline = max(1024, min(16384, budget // 6))
        self.total = max(self.inline, budget // 3)
        self.cancelled = cancelled
        self.local = {}
        # Each mode includes the tools of the preceding ones.
        for level in ("ask", "edit", "agent"):
            for spec in _TOOLS[level]:
                self.local[spec["function"]["name"]] = spec
            if level == mode:
                break
        self.schemas = list(self.local.values())
        if history and history.images:
            self._enable(_IMAGE_TOOLS)
        self.servers = (
            mcp_hub.services(stage.parent.parent, provider)
            if providers.supports_mcp(provider, mode) else []
        )
        self.stack = ExitStack()
        self.remote = set()

    def _enable(self, specs):
        for spec in specs:
            name = spec["function"]["name"]
            if name not in self.local:
                self.local[name] = spec
                self.schemas.append(spec)

    def parallel(self, name):
        return name in _READ_ONLY and name in self.local and name not in self.remote

    def __enter__(self):
        if self.servers and not self.cancelled():
            try:
                self.hub = self.stack.enter_context(mcp_hub.Session(self.servers))
                for item in self._rpc("tools/list", {}).get("tools", []):
                    schema = item.get("inputSchema")
                    if not isinstance(schema, dict) or schema.get("type") != "object":
                        continue
                    name = item["name"]
                    if name in self.local or any(
                        name == spec["function"]["name"]
                        for spec in _OUTPUT_TOOLS + _IMAGE_TOOLS
                    ):
                        continue
                    description = item.get("description")
                    if not isinstance(description, str) or not description:
                        description = name
                    self.schemas.append(_schema(name, description, schema))
                    self.remote.add(name)
            except (OSError, _Error):
                # A missing optional MCP service must not disable project tools.
                self.stack.close()
        return self

    def __exit__(self, *exc):
        self.stack.close()

    def _check(self):
        if self.cancelled():
            raise _Error("本轮已停止。")

    def _rpc(self, method, params):
        # Some MCP tools wait indefinitely. Cancellation closes the session on exit.
        reply = {}

        def request():
            try:
                reply.update(
                    self.hub.respond({"id": 1, "method": method, "params": params})
                )
            except (OSError, mcp_hub.ToolError, KeyError, TypeError, ValueError):
                pass

        thread = threading.Thread(target=request, daemon=True)
        thread.start()
        while thread.is_alive():
            thread.join(0.08)
            self._check()
        if "result" not in reply:
            raise _Error("MCP 工具未返回结果。")
        return reply["result"]

    def _mcp(self, name, args):
        # Chat tool replies carry text. LinyVision can omit the image and
        # still supply OCR text plus screen coordinates.
        if name == "desktop_read_screen":
            args = {"image": False, **args}
        result = self._rpc("tools/call", {"name": name, "arguments": args})
        parts = [
            piece["text"]
            for piece in result.get("content", [])
            if isinstance(piece, dict) and isinstance(piece.get("text"), str)
        ]
        if not parts and "structuredContent" in result:
            parts.append(json.dumps(result["structuredContent"], ensure_ascii=False))
        if result.get("isError"):
            raise _Error("\n".join(parts) or "MCP 工具调用失败。")
        return "\n".join(parts) or "MCP 工具已执行，未返回文本。"

    def call(self, name: str, args: dict) -> str:
        try:
            self._check()
            if not isinstance(name, str) or not isinstance(args, dict):
                raise _Error("请提供工具名和对象参数。")
            if name in self.remote:
                return self._mcp(name, args)
            if name not in self.local:
                raise _Error("当前模式没有该工具。")
            params = self.local[name]["function"]["parameters"]
            if (
                set(params["required"]) - args.keys()
                or args.keys() - params["properties"].keys()
            ):
                raise _Error("工具参数不完整或存在多余字段。")
            for key, value in args.items():
                if params["properties"][key]["type"] == "integer":
                    if (
                        not isinstance(value, int)
                        or isinstance(value, bool)
                        or value < 1
                    ):
                        raise _Error("行号和位置应为正整数。")
                elif not isinstance(value, str) or "\0" in value:
                    raise _Error("请提供有效的文本参数。")
            return getattr(self, "_" + name)(**args)
        except _Error as exc:
            return "错误：" + str(exc)
        except UnicodeError:
            return "错误：需要 UTF-8 文本。"
        except (OSError, RuntimeError, ValueError, TypeError):
            return "错误：操作失败，请核对路径、权限和工具参数。"

    def _path(self, path):
        if not path or Path(path).is_absolute():
            raise _Error("请使用项目相对路径。")
        target = (self.root / path).resolve()
        if not target.is_relative_to(self.root):
            raise _Error("路径超出项目副本。")
        return target

    def preview(self, text, limit=None, key=None):
        """Main thread only. Remember only outputs actually produced by this job."""
        limit = self.inline if limit is None else limit
        if len(text) <= limit:
            return text, key
        if key is None:
            key = _save_output(self.stage, text)
            if key:
                self.outputs[key] = len(text)
                self._enable(_OUTPUT_TOOLS)
        return excerpt(text, limit, key, self.outputs.get(key)), key

    def _open_output(self, key):
        if key not in self.outputs:
            raise _Error("找不到本轮的工具输出，请核对 output_id。")
        directory = self.stage / "ToolOutput"
        path = directory / (key + ".txt")
        if directory.is_symlink() or path.is_symlink() or not path.is_file():
            raise _Error("完整工具输出已不可用。")
        return path.open(encoding="utf-8", newline="")

    def _read_tool_output(
        self, output_id, start_char=None, end_char=None, start_line=None, end_line=None
    ):
        by_line = start_line is not None or end_line is not None
        if by_line and (start_char is not None or end_char is not None):
            raise _Error("请只选择字符区间或行号区间。")
        if end_char is not None and end_char < (start_char or 1):
            raise _Error("结束位置不能早于起始位置。")
        if end_line is not None and end_line < (start_line or 1):
            raise _Error("结束行不能早于起始行。")
        with self._open_output(output_id) as source:
            pos, stop = 0, self.outputs[output_id]
            if by_line:
                for _ in range((start_line or 1) - 1):
                    self._check()
                    line = source.readline()
                    if not line:
                        break
                    pos += len(line)
            else:
                skip = min((start_char or 1) - 1, stop)
                while pos < skip:
                    self._check()
                    text = source.read(min(65536, skip - pos))
                    if not text:
                        break
                    pos += len(text)
                if end_char is not None:
                    stop = min(stop, end_char)
            room = min(self.inline - 128, max(0, stop - pos))
            if by_line and end_line is not None:
                lines = []
                for _ in range(end_line - (start_line or 1) + 1):
                    self._check()
                    line = source.readline(room + 1)
                    if not line:
                        break
                    lines.append(line[:room])
                    room -= len(line)
                    if room < 0:
                        break
                else:
                    stop = pos + sum(map(len, lines))
                text = "".join(lines)
            else:
                text = source.read(room)
        if not text:
            return "所选范围没有内容。"
        if pos + len(text) < stop:
            text += f"\n…（后续原文从 start_char={pos + len(text) + 1} 继续读取。）"
        return text

    def _search_tool_output(self, output_id, query, start_char=1):
        if not query:
            raise _Error("请提供要查找的文本。")
        rows, room = [], self.inline - 128
        with self._open_output(output_id) as source:
            # Preserve enough overlap to match Unicode text across chunks,
            # without bringing the full log back into memory for each search.
            offset, scan, buf = 0, start_char - 1, ""
            while True:
                self._check()
                chunk = source.read(65536)
                buf += chunk
                boundary = len(buf) - len(query) - 80 if chunk else len(buf)
                while scan - offset < boundary:
                    match = buf.find(query, scan - offset)
                    if match < 0 or match >= boundary:
                        break
                    position = offset + match + 1
                    snippet = buf[max(0, match - 80):match + min(len(query), 160) + 80]
                    row = f"第 {position} 个字符 ｜{snippet}"
                    if len(row) >= room:
                        rows.append(f"还有更多匹配，请从 start_char={position} 继续。")
                        return "\n".join(rows)
                    rows.append(row)
                    room -= len(row) + 1
                    scan = position
                if not chunk:
                    break
                scan = max(scan, offset + boundary)
                trim = min(len(buf), max(0, scan - offset - 80))
                offset += trim
                buf = buf[trim:]
        return "\n".join(rows) or "未找到匹配的文本。"

    def _list_history_images(self, start=1):
        return self.history.list_images(start, self.inline)

    def _load_history_image(self, image_id):
        return self.history.load(image_id)

    def _list_directory(self, path="."):
        directory = self._path(path)
        return (
            "\n".join(
                p.name + ("@" if p.is_symlink() else "/" if p.is_dir() else "")
                for p in sorted(directory.iterdir())
            )
            or "空目录。"
        )

    def _read_file(self, path, start_line=1, end_line=None):
        target = self._path(path)
        if not target.is_file():
            raise _Error("找不到该文件。")
        if end_line is not None and end_line < start_line:
            raise _Error("结束行不能早于起始行。")
        lines = []
        with target.open(encoding="utf-8", newline="") as source:
            for i, line in enumerate(source, 1):
                if not i % 256:
                    self._check()
                if i >= start_line:
                    if "\0" in line:
                        raise _Error("无法读取二进制文件。")
                    lines.append(line)
                if i == end_line:
                    break
        return "".join(lines) or "所选范围没有内容。"

    def _search_files(self, query, path="."):
        start = self._path(path)
        if not query or not start.is_dir():
            raise _Error("请提供要查找的文本和项目相对目录。")
        hits = []
        for directory, folders, files in os.walk(start):
            folders.sort()
            for name in sorted(files):
                self._check()
                file = Path(directory) / name
                if file.is_symlink() or not file.is_file():
                    continue
                try:
                    with file.open(encoding="utf-8") as source:
                        for i, line in enumerate(source, 1):
                            if not i % 256:
                                self._check()
                            if "\0" in line:
                                break
                            if query in line:
                                hits.append(
                                    f"{file.relative_to(self.root)}:{i}:{line.rstrip()}"
                                )
                except (OSError, UnicodeError):
                    continue
        return "\n".join(hits) or "未找到匹配的文本。"

    def _write_file(self, path, content):
        target = self._path(path)
        target.parent.mkdir(parents=True, exist_ok=True)
        mode = stat.S_IMODE(target.stat().st_mode) if target.is_file() else 0o644
        with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as tmp:
            pending = Path(tmp.name)
            try:
                tmp.write(content.encode("utf-8"))
                tmp.flush()
                os.fchmod(tmp.fileno(), mode)
                self._check()
                pending.replace(target)
            finally:
                pending.unlink(missing_ok=True)
        return f"已写入 {path}。"

    def _replace_text(self, path, old_text, new_text):
        target = self._path(path)
        if not target.is_file() or not old_text:
            raise _Error("请提供已有文件和非空原文。")
        content = target.read_bytes().decode("utf-8")
        if (
            "\0" in content
            or old_text not in content
            or content.find(old_text) != content.rfind(old_text)
        ):
            raise _Error("原文未唯一匹配，请读取文本文件并补充上下文。")
        return self._write_file(path, content.replace(old_text, new_text, 1))

    def _run_command(self, command, cwd="."):
        from provider_cli import _stop

        directory = self._path(cwd)
        if not directory.is_dir() or not command.strip():
            raise _Error("请提供命令和有效的项目相对目录。")
        # Keep output on disk while running so a silent child or full pipe
        # cannot block cancellation. _stop handles the entire process group.
        with tempfile.TemporaryFile() as output:
            proc = subprocess.Popen(
                ["/bin/zsh", "-f", "-c", command],
                cwd=directory,
                env={**environment(), "PWD": str(directory), "NO_COLOR": "1"},
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
            try:
                while True:
                    self._check()
                    try:
                        code = proc.wait(timeout=0.08)
                        break
                    except subprocess.TimeoutExpired:
                        continue
            finally:
                _stop(proc)
            output.seek(0)
            text = output.read().decode("utf-8", "replace")
            return ("错误：" if code else "") + f"退出码 {code}\n{text}"
