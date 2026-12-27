// Offline DOM regression using the same assets that go into the Android APK.
// node Android/web/prepare.mjs /tmp/liny-reading-assets
// node Android/test/code-reading.mjs /tmp/liny-reading-assets > /tmp/liny-reading.html
// Open the HTML in a visible test browser. await window.codeReadingResult
// gives per-step observations. This does not exercise a physical gesture,
// Android's selection handles or a system clipboard.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import assert from "node:assert/strict";

function installFixture() {
  history.replaceState({ sid: "reader" }, "");
  const selected = "原文🙂e\u0301 <i>";
  const code = "\t0123456789abcdef " + selected + " abcdef".repeat(140) + "  ";
  const session = { id: "reader", title: "横向阅读回归", pid: "p", updated: 1, provider: "codex", mode: "ask" };
  const index = { providers: [{ id: "codex", title: "模拟模型", available: true, models: [] }],
    projects: [{ id: "p", name: "模拟项目" }], bots: [], sessions: [session], selected: "", revision: 1 };
  const live = { id: "live", provider: "codex", running: true, answer: "~~~text\r\n" + code };
  const turns = [{ id: "earlier", provider: "codex", answer: "上文\n".repeat(120) }, live];
  const staged = new Map(), writes = [];
  window.LinyPhone = {
    readWork: () => null, writeWork: () => true,
    prepare(id, method, path) {
      if (method !== "GET") throw Error("测试只接受读取");
      const endpoint = path.split("?")[0];
      if (!["/state", "/session"].includes(endpoint)) throw Error("意外请求");
      staged.set(id, endpoint);
      return true;
    },
    discard: id => staged.delete(id)
  };
  window.fetch = async url => {
    const path = staged.get(url.split("/").pop());
    if (!path) throw Error("未知测试请求");
    const body = JSON.stringify(path === "/state" ? index : { session, turns });
    if (path === "/session") window.reading.polls++;
    return { ok: true, status: 200, json: async () => JSON.parse(body) };
  };
  Object.defineProperty(navigator, "clipboard", { value: { writeText: async value => writes.push(value) } });
  window.reading = { code, selected, live, writes, polls: 0 };
}

async function exercise() {
  const $ = selector => document.querySelector(selector);
  const tick = () => new Promise(resolve => requestAnimationFrame(resolve));
  async function settled(ready) {
    for (let i = 0; i < 120; i++) {
      if (ready()) { await tick(); await tick(); return; }
      await tick();
    }
    throw Error("测试会话未刷新");
  }
  const pre = () => $("#turns .snippet pre");
  await settled(pre);
  const { selected, code, live, writes } = window.reading;
  const main = $("#main"), selection = getSelection();
  const results = [];
  const check = (step, ok) => results.push({ step, ok, top: main.scrollTop, left: pre()?.scrollLeft });
  const poll = async () => {
    const previous = window.reading.polls;
    window.dispatchEvent(new Event("online"));
    await settled(() => window.reading.polls > previous);
  };
  const select = () => {
    const text = pre().firstChild;
    const start = text.textContent.indexOf(selected);
    if (start < 0) throw Error("找不到选区原文");
    selection.setBaseAndExtent(text, start + selected.length, text, start);
  };
  $("#latest").click();
  await tick();
  const top = main.scrollTop;
  pre().scrollLeft = 115;
  await tick();
  const left = pre().scrollLeft;
  check("代码可独立横滑", left > 0 && top > 0 && main.scrollTop === top && main.scrollWidth <= main.clientWidth + 1);
  select();
  await tick();
  check("选区已建立", selection.toString() === selected);
  const suffix = "\t第二行 & 尾空格  ";
  for (const [phase, text, done] of [
    ["未闭合围栏", "\r\n" + suffix + "\r\n~~", false],
    ["闭合围栏", "~", false],
    ["任务完成", "\r\n代码块外的说明", true]
  ]) {
    live.answer += text;
    live.running = !done;
    await poll();
    check(phase + "位置", pre().scrollLeft === left && Math.abs(main.scrollTop - top) <= 1);
    check(phase + "选区", selection.toString() === selected);
    // If a step lost the selection, explicitly re-establish it to isolate
    // regressions in the following update.
    if (selection.toString() !== selected) { select(); await tick(); }
  }
  selection.removeAllRanges();
  await tick();
  await poll();
  const copyCode = () => $('#turns .snippet [aria-label="复制代码"]').click();
  const copyReply = () => $('#turns .turn:last-child [aria-label="复制回复"]').click();
  copyCode();
  copyReply();
  await tick();
  check("代码与完整回复分别复制", writes.length === 2 && writes[0] === code + "\n" + suffix && writes[1] === live.answer);
  let release;
  const write = navigator.clipboard.writeText;
  navigator.clipboard.writeText = () => new Promise(resolve => { release = resolve; });
  copyCode();
  navigator.clipboard.writeText = async () => { throw Error("denied"); };
  copyReply();
  await tick();
  const denied = $("#toast").textContent;
  release();
  await tick();
  check("旧复制回执不覆盖新失败", /长按|选择|选中|手动|失败/.test(denied) && $("#toast").textContent === denied);
  navigator.clipboard.writeText = write;
  $("#latest").click();
  await tick();
  check("可回到最新", Math.abs(main.scrollHeight - main.clientHeight - main.scrollTop) <= 1);
  return results;
}

function report(results) {
  const failures = results.filter(r => !r.ok).map(r => r.step);
  const field = document.createElement("output");
  field.style.cssText = "position:fixed;inset:0 0 auto;z-index:9999;background:white;color:black;font-size:14px;padding:8px;pointer-events:none";
  document.title = field.textContent = failures.length ? "未通过 · " + failures.join("、") : "通过 · " + results.length + " 项";
  document.body.append(field);
  return results;
}

const asset = name => readFileSync(join(process.argv[2], name), "utf8");
const html = asset("index.html");
const script = source => "<script>" + source.replace(/<\/script/gi, "<\\/script") + "</script>";
const body = [script("(" + installFixture + ")()"), script(asset("bridge.js")), script(asset("app.js")),
  script("window.codeReadingResult = (" + exercise + ")().catch(e => [{step:e.message,ok:false}]).then(" + report + ");")].join("\n");
const fixture = html.replace(/<script src="\/(?:bridge|app)\.js" defer><\/script>/g, "")
  .replace('<link rel="stylesheet" href="/app.css">', () => "<style>" + asset("app.css") + "</style>")
  .replaceAll("/apple-touch-icon.png", "data:image/png;base64," + readFileSync(join(process.argv[2], "touch.png")).toString("base64"))
  .replace("</body>", () => body + "</body>");
assert.doesNotMatch(fixture, /<script src=|<link rel="stylesheet"/);
process.stdout.write(fixture);
