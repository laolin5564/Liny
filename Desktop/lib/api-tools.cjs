"use strict";

const { spawn } = require("node:child_process");
const { randomUUID } = require("node:crypto");
const fs = require("node:fs/promises");
const path = require("node:path");
const { setImmediate: yieldToLoop } = require("node:timers/promises");
const { APIError, check, redact } = require("./api-common.cjs");

const text = { type: "string" };
const number = { type: "integer", minimum: 1 };
function tool(name, description, required = [], optional = {}) {
  const properties = { ...Object.fromEntries(required.map(field => [field, text])), ...optional };
  return { name, description, parameters: { type: "object", properties, required, additionalProperties: false } };
}
const reads = [
  tool("list_directory", "列出项目副本中相对目录的直接子项，默认项目根目录。", [], { path: text }),
  tool("read_file", "读取项目相对路径的 UTF-8 文件，首尾行号从 1 开始。", ["path"],
    { start_line: number, end_line: number }),
  tool("search_files", "在项目相对目录下递归搜索字面文本，返回文件、行号和匹配行。", ["query"], { path: text }),
];
const edits = [
  tool("write_file", "新建或覆盖项目副本中的 UTF-8 文件，自动创建父目录。", ["path", "content"]),
  tool("replace_text", "将文件中唯一匹配的原文替换为新内容。", ["path", "old_text", "new_text"]),
];
const command = tool("run_command", "在项目副本运行非交互式 " +
  (process.platform === "win32" ? "Windows PowerShell" : "/bin/sh") + " 命令，cwd 为相对目录。",
  ["command"], { cwd: text });
const readOutput = tool("read_tool_output", "读取本轮长输出，首尾字符位置从 1 开始。",
  ["output_id"], { start_char: number, end_char: number });
const labels = {
  list_directory: "列出目录", read_file: "读取文件", search_files: "搜索项目",
  write_file: "写入文件", replace_text: "替换文本", run_command: "执行命令", read_tool_output: "回读输出",
};
const previewSize = 16384;
const scanLines = 8192;

// Keep positions in Unicode characters without expanding the entire output into an array.
function indexOutput(value) {
  if (!/[\uD800-\uDBFF][\uDC00-\uDFFF]/.test(value)) return value;
  const pages = value.match(new RegExp(".{1," + previewSize + "}", "gsu"));
  return {
    length: (pages.length - 1) * previewSize + Array.from(pages.at(-1)).length,
    slice(start, end) {
      const page = Math.floor(start / previewSize);
      const offset = start % previewSize;
      const text = pages.slice(page, Math.ceil(end / previewSize)).join("");
      return Array.from(text).slice(offset, offset + end - start).join("");
    },
  };
}

function shell(platform, env) {
  if (platform !== "win32") return { file: "/bin/sh", args: ["-s"] };
  const system = path.win32.join(env.SystemRoot || env.SYSTEMROOT || "C:\\Windows", "System32");
  // Keep user commands off the process command line. Standard input is UTF-8,
  // including on Windows installations using a legacy console code page.
  const ready = "[Liny.PowerShell.Ready]";
  const script = [
    "$ErrorActionPreference='Stop'",
    "$OutputEncoding=[System.Text.UTF8Encoding]::new($false)",
    "$reader=[IO.StreamReader]::new([Console]::OpenStandardInput(),$OutputEncoding)",
    "$source=$reader.ReadToEnd()",
    "try { [Console]::OutputEncoding=$OutputEncoding } catch { " +
      "$writer=[IO.StreamWriter]::new([Console]::OpenStandardOutput(),$OutputEncoding); " +
      "$writer.AutoFlush=$true; [Console]::SetOut($writer) }",
    "[Console]::Error.Write('" + ready + "')",
    "& ([ScriptBlock]::Create($source))",
    "if (-not $?) { exit 1 }",
  ].join("; ");
  return {
    file: path.win32.join(system, "WindowsPowerShell", "v1.0", "powershell.exe"),
    args: ["-NoProfile", "-NonInteractive", "-Command", script],
    taskkill: path.win32.join(system, "taskkill.exe"),
    ready,
  };
}

function environment(env) {
  const runtime = /^(PATH|PATHEXT|HOME|USER|USERNAME|USERPROFILE|LOGNAME|SHELL|LANG|LC_\w+|TEMP|TMP|TMPDIR|WINDIR|SYSTEMROOT|SYSTEMDRIVE|COMSPEC|PROGRAMDATA|PROGRAMFILES(?:\(x86\))?|PROGRAMW6432|APPDATA|LOCALAPPDATA|PSMODULEPATH|HOMEDRIVE|HOMEPATH|XDG_RUNTIME_DIR|JAVA_HOME|ANDROID_HOME|CARGO_HOME|RUSTUP_HOME|GOROOT|GOPATH)$/i;
  return { ...Object.fromEntries(Object.entries(env).filter(([name]) => runtime.test(name))), NO_COLOR: "1" };
}

function execute(cwd, source, signal) {
  check(signal);
  const launch = shell(process.platform, process.env);
  return new Promise((resolve, reject) => {
    const child = spawn(launch.file, launch.args, {
      cwd, env: environment(process.env), windowsHide: true,
      detached: process.platform !== "win32", stdio: ["pipe", "pipe", "pipe"],
    });
    let output = "", failed = false;
    const abort = () => {
      if (!child.pid) return;
      if (launch.taskkill && child.exitCode === null) {
        const killer = spawn(launch.taskkill, ["/PID", String(child.pid), "/T", "/F"], {
          windowsHide: true, stdio: "ignore", env: environment(process.env),
        });
        killer.once("error", () => child.kill());
        killer.once("exit", code => { if (code) child.kill(); });
      } else if (!launch.taskkill) {
        try { process.kill(-child.pid, "SIGKILL"); } catch { child.kill("SIGKILL"); }
      }
    };
    child.once("error", () => { failed = true; });
    child.stdin.on("error", () => {}); // A program can exit before reading stdin.
    for (const stream of [child.stdout, child.stderr]) {
      stream.setEncoding("utf8");
      stream.on("data", part => { output += part; });
      stream.on("error", () => { failed = true; });
    }
    child.once("close", code => {
      signal?.removeEventListener("abort", abort);
      try { check(signal); } catch (error) { reject(error); return; }
      // A nonfunctional PowerShell shim may exit 0 without evaluating the script.
      if (launch.ready && !output.includes(launch.ready)) resolve("错误：无法启动 Windows PowerShell。");
      else if (failed) resolve("错误：无法启动或读取本机命令。");
      else {
        if (launch.ready) output = output.replace(launch.ready, "");
        resolve((code === 0 ? "" : "错误：") + "退出码 " + code + "\n" + output);
      }
    });
    signal?.addEventListener("abort", abort, { once: true });
    child.stdin.end(source + "\n", "utf8");
  });
}

function inside(root, target) {
  const delta = path.relative(root, target);
  return !path.isAbsolute(delta) && delta !== ".." && !delta.startsWith(".." + path.sep);
}

async function target(root, name, create = false) {
  if (!name || path.isAbsolute(name) || path.win32.isAbsolute(name) || /^[a-z]:/i.test(name) ||
      (process.platform === "win32" && name.includes(":"))) throw new APIError("请使用项目相对路径。");
  const location = path.resolve(root, name);
  if (!inside(root, location)) throw new APIError("路径超出项目副本。");
  // Resolve each existing component before creating anything. A dangling link
  // cannot be treated as a missing directory, including Windows junctions.
  let next = root;
  for (const part of path.relative(root, location).split(path.sep).filter(Boolean)) {
    next = path.join(next, part);
    const info = await fs.lstat(next).catch(error => {
      if (create && error.code === "ENOENT") return null;
      throw error;
    });
    if (info?.isSymbolicLink()) {
      next = await fs.realpath(next);
      if (!inside(root, next)) throw new APIError("链接指向项目副本以外。");
    }
  }
  return next;
}

async function read(file, signal) {
  if (!(await fs.stat(file)).isFile()) throw new APIError("请指定普通文件。");
  const bytes = await fs.readFile(file, { signal });
  if (bytes.includes(0)) throw new APIError("不能读取二进制文件。");
  try { return new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes); }
  catch { throw new APIError("需要 UTF-8 文件。"); }
}

async function skipLines(value, offset, count, signal) {
  for (let i = 0; i < count && offset < value.length; i++) {
    if (i && i % scanLines === 0) {
      await yieldToLoop();
      check(signal);
    }
    const end = value.indexOf("\n", offset);
    if (end < 0) return value.length;
    offset = end + 1;
  }
  return offset;
}

async function save(file, value, signal) {
  const info = await fs.stat(file).catch(error => { if (error.code !== "ENOENT") throw error; });
  if (info && !info.isFile()) throw new APIError("目标不是普通文件。");
  const dir = path.dirname(file);
  check(signal);
  await fs.mkdir(dir, { recursive: true });
  const temporary = path.join(dir, ".liny-" + randomUUID());
  try {
    await fs.writeFile(temporary, value, { flag: "wx", mode: info ? info.mode & 0o777 : 0o644, signal });
    check(signal);
    await fs.rename(temporary, file);
  } finally {
    await fs.rm(temporary, { force: true });
  }
}

async function search(root, dir, query, signal) {
  if (!query) throw new APIError("请输入要搜索的文本。");
  const matches = [];
  async function visit(folder) {
    for (const entry of await fs.readdir(folder, { withFileTypes: true })) {
      check(signal);
      const location = path.join(folder, entry.name);
      if (entry.isDirectory()) await visit(location);
      if (!entry.isFile()) continue;
      let body;
      try { body = await read(location, signal); }
      catch { check(signal); continue; }
      if (!body.includes(query)) continue;
      const prefix = path.relative(root, location) + ":";
      const batch = [];
      for (let start = 0, number = 1; start < body.length; number++) {
        const lf = body.indexOf("\n", start);
        const end = lf < 0 ? body.length : lf;
        const line = body.slice(start, lf >= 0 && body[end - 1] === "\r" ? end - 1 : end);
        if (line.includes(query)) batch.push(prefix + number + ":" + line);
        start = end + 1;
        if (number % scanLines === 0) {
          if (batch.length) matches.push(batch.join("\n"));
          batch.length = 0;
          await yieldToLoop();
          check(signal);
        }
      }
      if (batch.length) matches.push(batch.join("\n"));
    }
  }
  await visit(dir);
  return matches.join("\n") || "未找到匹配的文本。";
}

function valid(schema, args) {
  const { required, properties } = schema.parameters;
  if (required.some(key => !Object.hasOwn(args, key))) return false;
  return Object.entries(args).every(([key, value]) => {
    if (!Object.hasOwn(properties, key)) return false;
    return properties[key].type === "integer" ? Number.isSafeInteger(value) && value > 0
      : typeof value === "string" && !value.includes("\0");
  });
}

async function projectTools({ cwd, mode, signal, onStep, key }) {
  let root;
  try {
    root = await fs.realpath(cwd);
    if (!(await fs.stat(root)).isDirectory()) throw new Error();
  } catch {
    throw new APIError("无法打开本轮项目副本。");
  }
  const enabled = [...reads];
  if (mode === "edit" || mode === "agent") enabled.push(...edits);
  if (mode === "agent") enabled.push(command);
  const outputs = new Map();
  const schemas = () => outputs.size ? [...enabled, readOutput] : enabled;

  async function invoke(name, args) {
    if (name === "list_directory") {
      const entries = await fs.readdir(await target(root, args.path ?? "."), { withFileTypes: true });
      return entries.map(item => item.name + (item.isDirectory() ? "/" : item.isSymbolicLink() ? "@" : ""))
        .sort().join("\n") || "空目录。";
    }
    if (name === "search_files") return search(root, await target(root, args.path ?? "."), args.query, signal);
    if (name === "read_file") {
      if (args.end_line < (args.start_line || 1)) throw new APIError("行号范围有误。");
      const value = await read(await target(root, args.path), signal);
      const skip = (args.start_line || 1) - 1;
      const start = await skipLines(value, 0, skip, signal);
      const end = args.end_line ? await skipLines(value, start, args.end_line - skip, signal) : value.length;
      return value.slice(start, end);
    }
    if (name === "read_tool_output") {
      const value = outputs.get(args.output_id);
      if (!value) throw new APIError("未找到本轮输出。");
      const start = (args.start_char || 1) - 1;
      const end = Math.min(args.end_char || value.length, value.length, start + previewSize);
      if (start >= end) throw new APIError("字符范围有误。");
      return value.slice(start, end);
    }
    if (name === "run_command") {
      if (!args.command.trim()) throw new APIError("请提供非空命令。");
      return execute(await target(root, args.cwd ?? "."), args.command, signal);
    }
    const file = await target(root, args.path, name === "write_file");
    if (name === "write_file") {
      await save(file, args.content, signal);
      return "已写入 " + args.path + "。";
    }
    const source = await read(file, signal);
    const offset = source.indexOf(args.old_text);
    if (!args.old_text || offset < 0 || offset !== source.lastIndexOf(args.old_text)) {
      throw new APIError("原文未唯一匹配，请读取文件并补充上下文。");
    }
    await save(file, source.slice(0, offset) + args.new_text + source.slice(offset + args.old_text.length), signal);
    return "已修改 " + args.path + "。";
  }

  async function call(name, args) {
    check(signal);
    const schema = schemas().find(item => item.name === name);
    if (!schema) return "错误：当前模式没有该工具。";
    if (!valid(schema, args)) return "错误：请检查工具参数和行号。";
    onStep(redact(labels[name] + (args.path ? " · " + args.path : ""), key));
    check(signal);
    try {
      const raw = await invoke(name, args);
      check(signal);
      if (name === "read_tool_output") return raw; // Already redacted before indexing.
      const result = redact(raw, key);
      if (result.length <= previewSize) return result;
      const indexed = indexOutput(result);
      if (indexed.length <= previewSize) return result;
      const id = "output-" + (outputs.size + 1);
      outputs.set(id, indexed);
      return indexed.slice(0, previewSize / 2) + "\n…共 " + indexed.length +
        " 字符，调用 read_tool_output 回读，output_id=" + id + "…\n" +
        indexed.slice(indexed.length - previewSize / 2, indexed.length);
    } catch (error) {
      check(signal);
      return "错误：" + (error instanceof APIError ? error.message : "请检查路径、文件和操作权限。");
    }
  }
  return { call, schemas };
}

module.exports = { projectTools, shell };
