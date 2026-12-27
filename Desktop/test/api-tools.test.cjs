"use strict";

const assert = require("node:assert/strict");
const { test } = require("node:test");
const fs = require("node:fs/promises");
const os = require("node:os");
const path = require("node:path");
const { setTimeout: delay } = require("node:timers/promises");
const { randomUUID } = require("node:crypto");
const { projectTools, shell } = require("../lib/api-tools.cjs");

async function fixture(t, mode) {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "Liny 临时文件 "));
  t.after(() => fs.rm(root, { recursive: true, force: true }));
  const cwd = path.join(root, "副本");
  await fs.mkdir(cwd);
  const ctrl = new AbortController(), steps = [], key = "fixture-" + randomUUID();
  const tools = await projectTools({ cwd, mode, key, signal: ctrl.signal, onStep: line => steps.push(line) });
  return { root, cwd, ctrl, steps, key, ...tools };
}

test("project mode declarations and read-only tools", async t => {
  const { cwd, schemas, call } = await fixture(t, "ask");
  await fs.writeFile(path.join(cwd, "sample.txt"), "第一行\r\n第二行\n第三行");
  await fs.writeFile(path.join(cwd, "binary"), Buffer.from([0, 1, 2]));
  assert.deepEqual(schemas().map(s => s.name), ["list_directory", "read_file", "search_files"]);
  assert.equal(await call("list_directory", {}), "binary\nsample.txt");
  assert.equal(await call("read_file", { path: "sample.txt", start_line: 2, end_line: 2 }), "第二行\n");
  assert.equal(await call("search_files", { query: "三行" }), "sample.txt:3:第三行");
  assert.match(await call("read_file", { path: "binary" }), /^错误/);
  assert.match(await call("write_file", { path: "blocked", content: "no" }), /^错误/);
  assert.match(await call("run_command", { command: "echo never" }), /^错误/);
  assert.match(await call("read_file", { path: "binary", unrelated: true }), /^错误/);
  assert.match(await call("read_file", { path: "sample.txt", start_line: true }), /^错误/);
});

test("UTF-8 edits preserve BOM, line endings and literal replacements", async t => {
  const { cwd, call, schemas } = await fixture(t, "edit");
  assert.ok(!schemas().some(s => s.name === "run_command"));
  const name = "目录/中文 文件.txt";
  assert.match(await call("write_file", { path: name, content: "\uFEFF示例\r\nred red\n" }), /已写入/);
  assert.match(await call("replace_text", { path: name, old_text: "red", new_text: "$1" }), /^错误/);
  assert.match(await call("replace_text", { path: name, old_text: "red red", new_text: "$& 蓝色" }), /已修改/);
  assert.equal(await fs.readFile(path.join(cwd, name), "utf8"), "\uFEFF示例\r\n$& 蓝色\n");
  assert.deepEqual(await fs.readdir(path.join(cwd, "目录")), ["中文 文件.txt"]);
  assert.match(await call("search_files", { path: "目录", query: "$&" }), /文件\.txt:2:\$& 蓝色/);
});

test("file tools reject parent, absolute, Windows drive-relative and UNC paths", async t => {
  const { root, cwd, call } = await fixture(t, "edit");
  const names = ["../outside", path.join(root, "outside"), "C:\\external\\file", "C:relative", "\\\\remote\\file"];
  if (process.platform === "win32") names.push("file:stream");
  for (const name of names) {
    assert.match(await call("write_file", { path: name, content: "bad" }), /^错误/);
    assert.match(await call("read_file", { path: name }), /^错误/);
  }
  assert.deepEqual(await fs.readdir(cwd), []);
  assert.deepEqual(await fs.readdir(root), ["副本"]);
});

test("paths cannot follow outside symlinks or junctions", async t => {
  const { root, cwd, call } = await fixture(t, "edit");
  const other = path.join(root, "outside");
  await fs.mkdir(other);
  await fs.writeFile(path.join(other, "untouched"), "original");
  await fs.symlink(other, path.join(cwd, "link"), process.platform === "win32" ? "junction" : "dir");
  for (const name of ["link/untouched", "link/new/child.txt"]) {
    assert.match(await call("write_file", { path: name, content: "bad" }), /^错误/);
    assert.match(await call("read_file", { path: name }), /^错误/);
  }
  assert.equal(await fs.readFile(path.join(other, "untouched"), "utf8"), "original");
  assert.deepEqual(await fs.readdir(other), ["untouched"]);
  assert.equal(await call("search_files", { query: "original" }), "未找到匹配的文本。");
});

test("long tool output is redacted, can be paged in-memory and never changes the workspace", async t => {
  const { cwd, key, call, schemas } = await fixture(t, "ask");
  const body = "A".repeat(13000) + "中间标记" + key + "B".repeat(13000);
  await fs.writeFile(path.join(cwd, "sample"), body);
  const preview = await call("read_file", { path: "sample" });
  assert.ok(preview.length < body.length);
  assert.match(preview, /output_id=output-1/);
  assert.ok(schemas().some(s => s.name === "read_tool_output"));
  assert.equal(await call("read_tool_output", { output_id: "output-1", start_char: 13001, end_char: 13004 }), "中间标记");
  const inner = await call("read_tool_output", { output_id: "output-1", start_char: 13001, end_char: 13100 });
  assert.match(inner, /密钥已隐藏/);
  assert.ok(!inner.includes(key));
  assert.deepEqual(await fs.readdir(cwd), ["sample"]);
});

test("preview and paged output count whole Unicode characters across boundaries", async t => {
  const { cwd, call, schemas } = await fixture(t, "ask");
  const file = path.join(cwd, "sample");
  const first = "a".repeat(8191) + "😀" + "b".repeat(8191) + "🐠";
  await fs.writeFile(file, first);
  assert.equal(await call("read_file", { path: "sample" }), first);
  assert.ok(!schemas().some(s => s.name === "read_tool_output"));
  const tail = "🚢" + "c".repeat(8191);
  await fs.writeFile(file, first + tail);
  const preview = await call("read_file", { path: "sample" });
  assert.ok(preview.isWellFormed());
  assert.match(preview, /😀\n…共 24576 字符/);
  assert.ok(preview.endsWith(tail));
  const output_id = "output-1";
  assert.equal(await call("read_tool_output", { output_id }), first);
  assert.equal(await call("read_tool_output", { output_id, start_char: 16384, end_char: 16385 }), "🐠🚢");
  assert.equal(await call("read_tool_output", { output_id, start_char: 16385 }), tail);
  assert.match(await call("read_tool_output", { output_id, start_char: 24577 }), /^错误/);
});

test("large line ranges and searches preserve CRLF, line numbers and final lines", async t => {
  const { cwd, call } = await fixture(t, "ask");
  const body = "\n".repeat(8191) + "hit1\r\nhit2\nhit3\r";
  await fs.writeFile(path.join(cwd, "many"), body);
  assert.equal(await call("read_file", { path: "many", start_line: 8192, end_line: 8193 }), "hit1\r\nhit2\n");
  assert.equal(await call("read_file", { path: "many", start_line: 8194 }), "hit3\r");
  assert.equal(await call("read_file", { path: "many", start_line: 8195 }), "");
  assert.equal(await call("search_files", { query: "hit" }), "many:8192:hit1\nmany:8193:hit2\nmany:8194:hit3\r");
});

test("cancellation during a large single-file search stops before caching output", async t => {
  const { cwd, call, ctrl, schemas } = await fixture(t, "ask");
  await fs.writeFile(path.join(cwd, "many"), "hit\n".repeat(20000));
  const readFile = fs.readFile;
  t.mock.method(fs, "readFile", async (...args) => {
    const bytes = await readFile(...args);
    setImmediate(() => ctrl.abort());
    return bytes;
  });
  await assert.rejects(call("search_files", { query: "hit" }), { name: "AbortError" });
  assert.ok(!schemas().some(s => s.name === "read_tool_output"));
});

test("Windows launch uses the system PowerShell and a constant stdin bootstrap", () => {
  const runtime = shell("win32", { SystemRoot: "D:\\Windows" });
  assert.equal(runtime.file, "D:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe");
  assert.equal(runtime.taskkill, "D:\\Windows\\System32\\taskkill.exe");
  assert.deepEqual(runtime.args.slice(0, 3), ["-NoProfile", "-NonInteractive", "-Command"]);
  assert.match(runtime.args[3], /UTF8Encoding/);
  assert.match(runtime.args[3], /OpenStandardInput/);
  assert.match(runtime.args[3], /ReadToEnd/);
  assert.ok(runtime.args[3].includes(runtime.ready));
  assert.deepEqual(shell("linux", {}), { file: "/bin/sh", args: ["-s"] });
});

test("development command runs inside the working copy and does not inherit model secrets", async t => {
  const { cwd, call, key, steps } = await fixture(t, "agent");
  const previous = process.env.LINY_API_TEST_SECRET;
  process.env.LINY_API_TEST_SECRET = key;
  t.after(() => {
    if (previous === undefined) delete process.env.LINY_API_TEST_SECRET;
    else process.env.LINY_API_TEST_SECRET = previous;
  });
  await fs.mkdir(path.join(cwd, "sub"));
  const command = process.platform === "win32"
    ? 'if ($env:LINY_API_TEST_SECRET) { exit 19 }; [IO.File]::WriteAllText("ok","成功"); Write-Output "完成"'
    : 'test -z "$LINY_API_TEST_SECRET" || exit 19; printf 成功 > ok; printf 完成';
  const result = await call("run_command", { cwd: "sub", command });
  assert.match(result, /^退出码 0[\s\S]*完成/);
  assert.equal(await fs.readFile(path.join(cwd, "sub", "ok"), "utf8"), "成功");
  assert.match(await call("run_command", { command: "exit 3" }), /^错误：退出码 3/);
  assert.match(await call("run_command", { cwd: "..", command: "echo never" }), /^错误/);
  assert.ok(!steps.some(line => line.includes("LINY_API_TEST_SECRET")));
});

test("aborting an active shell closes the command tree before a follow-up write", { timeout: 10000 }, async t => {
  const { cwd, call, ctrl } = await fixture(t, "agent");
  const command = process.platform === "win32"
    ? 'Set-Content started 1; Start-Sleep -Seconds 20; Set-Content late 1'
    : 'printf 1 > started; sleep 20; printf 1 > late';
  const task = call("run_command", { command });
  try {
    const deadline = Date.now() + 6000;
    while (Date.now() < deadline) {
      if (await fs.stat(path.join(cwd, "started")).catch(() => null)) break;
      await delay(15);
    }
    await fs.access(path.join(cwd, "started"));
  } finally {
    ctrl.abort();
  }
  await assert.rejects(task, { name: "AbortError" });
  assert.deepEqual(await fs.readdir(cwd), ["started"]);
});
