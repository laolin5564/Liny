// node --test Tests/phone_client.test.js
// Exercise the shipped script with inert DOM objects and a private fake transport.
"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const path = require("node:path");
const source = name => fs.readFileSync(path.join(__dirname, "../Mobile", name), "utf8");
const html = source("index.html");
const js = source("app.js");
const settle = () => new Promise(resolve => setImmediate(resolve));

class Element {
  constructor(tag) {
    this.tag = tag;
    this.nodes = [];
    this.attributes = new Map();
    this.events = new Map();
    const classes = new Set();
    this.classList = {
      toggle: (key, on = !classes.has(key)) => {
        if (on) classes.add(key);
        else classes.delete(key);
        return on;
      },
      contains: key => classes.has(key)
    };
    this.style = {};
    this.dataset = {};
    this.value = "";
    this.hidden = false;
    this.clientWidth = 320;
    this.scrollHeight = 48;
    this.scrollTop = 0;
  }
  get children() { return this.nodes.filter(child => child instanceof Element); }
  get childElementCount() { return this.children.length; }
  get lastChild() { return this.nodes.at(-1); }
  get textContent() { return this.nodes.map(x => x instanceof Element ? x.textContent : x).join(""); }
  set textContent(value) { this.replaceChildren(value); }
  setAttribute(name, value) { this.attributes.set(name, value); }
  removeAttribute(name) { this.attributes.delete(name); }
  getAttribute(name) { return this.attributes.get(name); }
  addEventListener(event, handler) { this.events.set(event, handler); }
  fire(event = "click", extra = {}) {
    return this.events.get(event)?.({ target: this, preventDefault() {}, ...extra });
  }
  insertBefore(child, sibling) {
    if (child instanceof Element) {
      child.remove();
      child.parent = this;
    }
    const index = sibling == null ? this.nodes.length : this.nodes.indexOf(sibling);
    this.nodes.splice(index, 0, child);
  }
  add(child) { this.append(child); }
  append(...items) { for (const child of items) this.insertBefore(child, null); }
  prepend(child) { this.insertBefore(child, this.nodes[0]); }
  remove() {
    if (this.parent) this.parent.nodes.splice(this.parent.nodes.indexOf(this), 1);
    this.parent = null;
  }
  replaceChildren(...items) {
    this.children.forEach(child => child.remove());
    this.nodes = [];
    this.append(...items);
  }
  replaceWith(other) { this.parent.insertBefore(other, this); this.remove(); }
  find(predicate) {
    if (predicate(this)) return this;
    for (const child of this.children) {
      const found = child.find(predicate);
      if (found) return found;
    }
  }
  querySelector() { return this.find(el => el.getAttribute("aria-current") === "page"); }
  scrollIntoView(options) { this.scrolled = options.block; }
  showModal() { this.open = true; }
  close() { this.open = false; }
  blur() {}
  focus() {}
}
const findButton = (root, label) => {
  const found = root.find(node => node.tag === "button" && (node.getAttribute("aria-label") === label || node.textContent === label));
  assert.ok(found, "Missing button: " + label);
  return found;
};
function memory(entries) {
  const store = new Map(entries);
  return {
    getItem: key => store.get(key) ?? null,
    setItem: (key, value) => store.set(key, String(value)),
    removeItem: key => store.delete(key)
  };
}
function client(respond, { code, local = memory(), tab = memory(), initial = null, screen, legacy = false } = {}) {
  const nodes = new Map();
  for (const [, tag, id, attrs] of html.matchAll(/<([a-z0-9]+)\b[^>]*?\bid="([^"]+)"([^>]*)>/g)) {
    const element = new Element(tag);
    element.hidden = /\bhidden\b/.test(attrs);
    nodes.set(id, element);
  }
  const $ = id => {
    assert.ok(nodes.has(id), "missing HTML id " + id);
    return nodes.get(id);
  };
  const document = Object.assign(new Element("document"), {
    getElementById: $, createElement: tag => new Element(tag),
    createElementNS: (namespaceURI, tag) => Object.assign(new Element(tag), { namespaceURI }),
    querySelectorAll: () => []
  });
  if (legacy) {
    $("sheet").showModal = undefined;
    $("sheet").close = undefined;
  }
  const location = { hash: code ? "#pair=" + code : "", search: "" };
  const history = {
    state: initial,
    replaceState(value, title, url) {
      assert.equal(url, "/");
      this.state = value;
      location.hash = "";
    },
    pushState(...args) { this.replaceState(...args); },
    back() { this.state = { sid: "" }; window.fire("popstate", { state: this.state }); }
  };
  const calls = [];
  const window = Object.assign(new Element("window"), {
    localStorage: local, sessionStorage: tab,
    navigator: { onLine: true },
    innerWidth: screen?.width, innerHeight: screen?.height,
    visualViewport: screen && Object.assign(new Element("viewport"), {
      scale: 1, width: screen.width, height: screen.visible || screen.height, pageTop: 0
    }),
    miniRequest: async (url, options) => {
      assert.equal(location.hash, "");
      assert.equal(options.credentials, "omit");
      assert.equal(options.cache, "no-store");
      assert.equal(options.method, options.body ? "POST" : "GET");
      calls.push({ url, body: options.body && JSON.parse(options.body), auth: options.headers.Authorization });
      const reply = await respond(url, calls.at(-1).body);
      const status = reply.statusCode || 200;
      return { ok: status >= 200 && status < 300, status, json: async () => structuredClone(reply) };
    }
  });
  const errors = [];
  const context = {
    document, location, history, window, URLSearchParams, AbortController, crypto: require("node:crypto").webcrypto,
    setTimeout: () => 1, clearTimeout: () => {}, requestAnimationFrame: fn => fn(),
    getComputedStyle: () => ({ paddingTop: "12", paddingBottom: "8", lineHeight: "23" }),
    Option: class extends Element { constructor(label, value) { super("option"); this.textContent = label; this.value = value; } },
    console: { error: () => errors.push("unexpected log") }
  };
  vm.runInNewContext((legacy ? "Object.hasOwn = undefined;\n" : "") + js,
    context, { filename: "Mobile/app.js" });
  const type = value => { $("prompt").value = value; $("prompt").fire("input"); };
  return { $, type, window, local, tab, calls, history, location, errors };
}

function fixture() {
  const agent = (id, title) => ({ id, title, available: true, models: [{ id: "selected", title: "模型", efforts: ["low", "high"] }] });
  const providers = [agent("claude", "Claude"), agent("codex", "Codex"), agent("agy", "Antigravity"), agent("grok", "Grok")];
  const bots = [{ id: "review", name: "审查", provider: "codex", model: "selected", mode: "ask", effort: "high" }];
  const sessions = [];
  const turns = {};
  const index = { providers, bots, sessions, selected: "", projects: [{ id: "p", name: "项目" }], revision: 1 };
  function add(id, provider = "claude", title = id) {
    const s = { id, pid: "p", title, provider, mode: "agent", auto: true, running: false, updated: 1 };
    sessions.push(s);
    turns[id] = [];
    return s;
  }
  function serve(url) {
    if (url === "/pair") return { token: "test-device" };
    if (url === "/state") return index;
    if (url.startsWith("/session?")) {
      const id = new URLSearchParams(url.split("?")[1]).get("id");
      return { session: sessions.find(s => s.id === id), turns: turns[id] };
    }
    throw new Error("Unexpected request " + url);
  }
  return { index, turns, add, serve };
}

test("CSP-compatible static surface with a single same-origin bridge", () => {
  assert.match(html, /<title>Liny<\/title>/);
  assert.match(html, /apple-touch-icon" href="\/apple-touch-icon\.png"/);
  assert.doesNotMatch(html + js, /MiniCode/);
  assert.deepEqual([...html.matchAll(/<script src="([^"]+)"/g)].map(m => m[1]), ["/bridge.js", "/app.js"]);
  assert.doesNotMatch(html, /\son\w+\s*=|<style\b|\sstyle=|(?:src|href)="(?:https?:)?\/\//i);
  assert.doesNotMatch(js, /innerHTML|outerHTML|insertAdjacentHTML|document\.write|\bfetch\s*\(|console\./);
  assert.match(js, /window\.miniRequest\(/);
  const ids = [...html.matchAll(/\bid="([^"]+)"/g)].map(m => m[1]);
  assert.equal(new Set(ids).size, ids.length);
  for (const match of js.matchAll(/\$\("([^"]+)"\)/g)) assert.ok(ids.includes(match[1]), match[1]);
});

test("no token or a rejected pairing shows a recoverable scan instruction", async () => {
  const empty = client(() => assert.fail());
  assert.equal(empty.calls.length, 0);
  assert.match(empty.$("welcomeBody").textContent, /二维码/);
  const failure = client(() => ({ statusCode: 401, error: "已失效" }), { code: "test-pair" });
  await settle();
  assert.equal(failure.calls.length, 1);
  assert.equal(failure.calls[0].auth, undefined);
  assert.deepEqual(failure.calls[0].body, { code: "test-pair", name: "手机" });
  assert.match(failure.$("welcomeBody").textContent, /二维码/);
  assert.doesNotMatch(failure.$("welcomeBody").textContent, /test-pair/);
});

test("authorized reload, expired login and explicit revocation", async () => {
  const f = fixture();
  let expired = false;
  const c = client(url => expired ? { statusCode: 401, error: "过期" } : f.serve(url), { code: "test-pair" });
  await settle();
  assert.equal(c.calls[1].auth, "Bearer test-device");
  assert.equal(c.$("home").hidden, false);
  assert.equal(c.$("providers").childElementCount, 4);
  expired = true;
  c.window.fire("online");
  await settle();
  assert.equal(c.local.getItem("minicode.token"), null);
  assert.equal(c.$("home").hidden, true);
  assert.match(c.$("welcomeBody").textContent, /配对已失效/);
  const d = client(url => url === "/revoke" ? { ok: true } : f.serve(url), { code: "test-pair" });
  await settle();
  d.$("connection").fire();
  await findButton(d.$("panel"), "断开本机配对").fire();
  assert.equal(d.calls.at(-1).url, "/revoke");
  assert.equal(d.local.getItem("minicode.token"), null);
  assert.equal(d.$("dock").hidden, true);
});

test("lost acceptance reply survives a reload without changing the send ID", async () => {
  const f = fixture();
  const submissions = [];
  function serve(url, body) {
    if (url !== "/send") return f.serve(url);
    submissions.push(body);
    if (submissions.length === 1) {
      f.add("already-accepted");
      throw new Error("response lost");
    }
    return { sids: ["already-accepted"], jids: ["original"] };
  }
  const c = client(serve, { code: "test-pair" });
  await settle();
  c.type("提交一次");
  c.$("composer").fire("submit");
  c.$("composer").fire("submit");
  await settle();
  assert.equal(submissions.length, 1);
  assert.match(submissions[0].requestID, /^[a-f0-9]{32}$/);
  assert.equal(c.$("send").disabled, true);
  assert.equal(c.$("prompt").value, "提交一次");
  const d = client(serve, { local: c.local, tab: c.tab });
  await settle();
  assert.deepEqual(submissions, [submissions[0], submissions[0]]);
  assert.equal(d.history.state.sid, "already-accepted");
  assert.equal(d.$("prompt").value, "");
  assert.equal(d.$("thread").hidden, false);
  d.window.fire("online");
  await settle();
  assert.equal(submissions.length, 2);
});

test("choose project, model, effort and manual merge, then dispatch a Bot and two agents", async () => {
  const f = fixture();
  const bodies = [];
  const c = client((url, body) => {
    if (url !== "/send") return f.serve(url);
    bodies.push(body);
    if (body.sid) return { sids: [body.sid], jids: ["next"] };
    const sids = body.targets.map((t, i) => {
      const id = "s" + i;
      Object.assign(f.add(id, t.provider), t);
      return id;
    });
    return { sids, jids: ["j0", "j1", "j2"] };
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("project").fire();
  findButton($("panel"), "项目").fire();
  $("settings").fire();
  const pick = (label, value) => {
    const field = $("panel").children.find(row => row.children[0]?.textContent === label).lastChild;
    field.value = value;
    field.fire("change");
  };
  pick("模型", "selected");
  pick("思考强度", "low");
  const auto = $("panel").find(node => node.type === "checkbox");
  auto.checked = false;
  auto.fire("change");
  $("close").fire();
  $("parallel").fire();
  const choices = $("panel").children.filter(node => node.tag === "button");
  choices[1].fire();
  choices.at(-1).fire();
  $("close").fire();
  c.type("一起检查");
  $("composer").fire("submit");
  await settle();
  assert.equal(bodies[0].pid, "p");
  assert.equal(bodies[0].auto, false);
  assert.deepEqual(bodies[0].targets, [
    { provider: "claude", mode: "agent", model: "selected", effort: "low", botID: "" },
    { provider: "codex", mode: "agent", model: "", effort: "", botID: "" },
    { provider: "codex", mode: "ask", model: "selected", effort: "high", botID: "review" }
  ]);
  assert.equal($("team").children.length, 3);
  c.type("第一位的草稿");
  $("team").children[2].fire();
  await settle();
  assert.equal($("prompt").value, "");
  c.type("继续审查");
  $("composer").fire("submit");
  await settle();
  assert.equal(bodies[1].sid, "s2");
  assert.deepEqual(bodies[1].targets, bodies[0].targets.slice(2));
  $("team").children[0].fire();
  await settle();
  assert.equal($("prompt").value, "第一位的草稿");
});

test("a late session response cannot replace the newly selected conversation", async () => {
  const f = fixture();
  f.add("old");
  f.add("new");
  let release;
  const c = client(url => url === "/session?id=old" ? new Promise(resolve => { release = resolve; }) : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  $("back").fire();
  $("sessions").children[1].fire();
  release(f.serve("/session?id=old"));
  await settle();
  assert.equal($("subject").textContent, "new");
  assert.equal(c.history.state.sid, "new");
});

test("turn actions keep their ID, streamed text is inert and stale diffs are ignored", async () => {
  const f = fixture();
  f.add("a");
  const first = { id: "j1", prompt: "test", answer: "<script>bad()</script>", provider: "codex", canApply: true,
    files: [{ path: "源/新增 ?#.md", plus: 2, minus: 1 }, { path: "B", plus: 0, minus: 3 }] };
  const current = { id: "j2", prompt: "go", answer: "第一段", provider: "claude",
    activity: "读取目录", running: true, canCancel: true };
  f.turns.a.push(first, current);
  let release;
  const commands = [];
  const c = client((url, body) => {
    if (url.startsWith("/diff?")) {
      const args = new URLSearchParams(url.split("?")[1]);
      if (args.get("path") === "B") return { text: "second diff" };
      return new Promise(resolve => { release = resolve; });
    }
    if (url === "/action") {
      commands.push(body);
      if (body.action === "apply") Object.assign(first, { canApply: false, canUndo: true });
      if (body.action === "cancel") Object.assign(current, { running: false, canCancel: false });
      return { ok: true };
    }
    return f.serve(url);
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  assert.match($("turns").textContent, /<script>bad\(\)<\/script>/);
  assert.equal($("turns").find(node => node.tag === "script"), undefined);
  assert.match($("progress").textContent, /读取目录/);
  current.answer += "，下一段";
  c.window.fire("online");
  await settle();
  assert.match($("turns").textContent, /下一段/);
  findButton($("turns"), "查看文件差异").fire();
  const pending = $("panel").children[0].children[0].fire();
  assert.ok(c.calls.at(-1).url.endsWith(encodeURIComponent(first.files[0].path)));
  $("panelBack").fire();
  await $("panel").children[0].children[1].fire();
  release({ text: "old diff" });
  await pending;
  assert.match($("panel").textContent, /second diff/);
  assert.doesNotMatch($("panel").textContent, /old diff/);
  $("close").fire();
  const apply = findButton($("turns"), "合并");
  await Promise.all([apply.fire(), apply.fire()]);
  await settle();
  await findButton($("turns"), "撤回").fire();
  await settle();
  await findButton($("progress"), "停止").fire();
  await settle();
  assert.deepEqual(commands, [
    { id: "j1", action: "apply" }, { id: "j1", action: "undo" }, { id: "j2", action: "cancel" }
  ]);
});

test("desktop-created parallel sessions keep stable tabs and Bot identities", async () => {
  const f = fixture();
  f.add("reader", "codex").groupID = "team-a";
  const bot = f.add("checker", "codex");
  Object.assign(bot, { groupID: "team-a", botID: "review" });
  f.add("unrelated", "grok").groupID = "team-b";
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  assert.equal($("team").hidden, false);
  assert.equal($("team").children.length, 2);
  assert.equal($("team").children[1].textContent, "审查");
  f.index.sessions.reverse();
  c.window.fire("online");
  await settle();
  assert.equal($("team").children[1].textContent, "审查");
  $("team").children[1].fire();
  await settle();
  assert.equal(c.history.state.sid, "checker");
  assert.match($("targetText").textContent, /审查/);
});

test("pairing in the same tab invalidates old pending requests and late replies", async () => {
  const f = fixture();
  let finishOld;
  const c = client((url, body) => {
    if (url === "/send") return new Promise(resolve => { finishOld = resolve; });
    if (url === "/pair" && body.code === "second-pair") return { token: "second-device" };
    return f.serve(url);
  }, { code: "test-pair" });
  await settle();
  c.type("任务属于第一台设备");
  c.$("composer").fire("submit");
  assert.equal(c.$("send").disabled, true);
  c.location.hash = "#pair=second-pair";
  c.window.fire("hashchange");
  await settle();
  assert.equal(c.location.hash, "");
  assert.equal(c.calls.at(-1).auth, "Bearer second-device");
  assert.equal(c.$("prompt").value, "");
  assert.equal(c.$("dispatch").hidden, true);
  finishOld({ sids: ["old"], jids: ["old-job"] });
  await settle();
  assert.equal(c.$("home").hidden, false);
  assert.equal(c.calls.filter(item => item.url === "/send").length, 1);
  assert.doesNotMatch(c.tab.getItem("minicode.work") || "", /第一台设备/);
});

test("an explicitly rejected message stays editable in its originating conversation", async () => {
  const f = fixture();
  f.add("origin");
  f.add("other");
  let rejectFirst;
  const c = client((url, body) => {
    if (url === "/send") return new Promise(resolve => { rejectFirst = resolve; });
    return f.serve(url);
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  c.type("原始任务");
  $("composer").fire("submit");
  $("back").fire();
  $("sessions").children[1].fire();
  await settle();
  c.type("另一个会话的内容");
  rejectFirst({ statusCode: 400, error: "模型不可用" });
  await settle();
  assert.equal($("prompt").value, "另一个会话的内容");
  $("back").fire();
  $("sessions").children[0].fire();
  await settle();
  assert.equal($("prompt").value, "原始任务");
  assert.equal($("send").disabled, false);
  assert.equal(c.calls.filter(item => item.url === "/send").length, 1);
});

test("explicit read-only selection survives changing projects and agents", async () => {
  const f = fixture();
  const selected = f.add("selected", "codex");
  Object.assign(selected, { mode: "ask", auto: false, model: "selected", effort: "high" });
  f.index.selected = selected.id;
  const c = client((url, body) => {
    if (url !== "/send") return f.serve(url);
    return { sids: ["selected"], jids: ["task"] };
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  assert.equal($("mode").textContent, "问答");
  assert.match($("targetText").textContent, /Codex · 模型 · 高/);
  $("project").fire();
  findButton($("panel"), "无项目对话").fire();
  $("project").fire();
  findButton($("panel"), "项目").fire();
  $("providers").children[3].fire();
  assert.equal($("mode").textContent, "问答");
  c.type("不要改文件");
  $("composer").fire("submit");
  await settle();
  const sent = c.calls.find(call => call.url === "/send").body;
  assert.equal(sent.targets[0].mode, "ask");
  assert.equal(sent.targets[0].provider, "grok");
  assert.equal(sent.auto, false);
});

test("desktop updates cannot change the recipient under an active phone draft", async () => {
  const f = fixture();
  const s = f.add("origin", "codex");
  Object.assign(s, { mode: "ask", model: "selected", effort: "high" });
  const c = client(url => url === "/send" ? { sids: ["origin"], jids: ["j"] } : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  c.type("在原会话接着讲");
  Object.assign(s, { provider: "grok", mode: "agent", effort: "", model: "" });
  c.window.fire("online");
  await settle();
  assert.match($("targetText").textContent, /Codex/);
  assert.equal($("mode").textContent, "问答");
  $("composer").fire("submit");
  await settle();
  assert.deepEqual(c.calls.find(call => call.url === "/send").body.targets, [
    { provider: "codex", mode: "ask", model: "selected", effort: "high", botID: "" }
  ]);
});

test("the Bot target carries its complete saved settings independently of global auto", async () => {
  const f = fixture();
  const s = f.add("project");
  f.index.selected = s.id;
  Object.assign(f.index.bots[0], { mode: "edit", auto: false });
  const c = client(url => url === "/send" ? { sids: ["project"], jids: ["j"] } : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("parallel").fire();
  $("panel").children.filter(n => n.tag === "button").at(-1).fire();
  $("close").fire();
  assert.match($("mode").textContent, /各自设置/);
  $("settings").fire();
  assert.match($("panel").textContent, /Bot 使用各自保存的配置/);
  $("close").fire();
  c.type("开发及检查");
  $("composer").fire("submit");
  await settle();
  const body = c.calls.find(call => call.url === "/send").body;
  assert.equal(body.auto, true);
  assert.deepEqual(body.targets[1], {
    provider: "codex", model: "selected", effort: "high", mode: "edit", botID: "review", auto: false
  });
});

test("changed or removed Bot remains bound to its draft until an explicit replacement", async () => {
  const f = fixture();
  const s = f.add("bot-thread", "codex");
  s.botID = "review";
  const b = f.index.bots[0];
  b.auto = false;
  const c = client(url => url === "/send" ? { sids: [s.id], jids: ["j"] } : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  c.type("原稿不丢失");
  b.mode = "edit";
  c.window.fire("online");
  await settle();
  assert.equal($("send").disabled, true);
  assert.match($("targetNotice").textContent, /配置已变更/);
  findButton($("targetNotice"), "重新选择").fire();
  $("close").fire();
  assert.equal($("mode").textContent, "编辑 · 手动合并");
  $("settings").fire();
  assert.equal($("panel").find(n => n.type === "checkbox"), undefined);
  $("close").fire();
  f.index.bots.length = 0;
  s.botID = "";
  c.window.fire("online");
  await settle();
  assert.match($("targetNotice").textContent, /审查 已移除/);
  assert.equal($("prompt").value, "原稿不丢失");
  assert.equal($("send").disabled, true);
  assert.equal(c.calls.filter(call => call.url === "/send").length, 0);
  findButton($("targetNotice"), "重新选择").fire();
  assert.equal($("close").disabled, true);
  $("panel").children.find(node => node.tag === "button").fire();
  $("close").fire();
  assert.equal($("send").disabled, false);
  $("composer").fire("submit");
  await settle();
  const body = c.calls.find(call => call.url === "/send").body;
  assert.equal(body.sid, "bot-thread");
  assert.equal(body.targets.length, 1);
  assert.equal(body.targets[0].provider, "claude");
  assert.equal(body.targets[0].botID, "");
});

test("a never-sent offline task can be cancelled without deleting the draft", async () => {
  const c = client(fixture().serve, { code: "test-pair" });
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.type("暂时不提交");
  c.$("composer").fire("submit");
  assert.equal(c.$("prompt").readOnly, true);
  assert.match(c.$("dispatch").textContent, /尚未发出/);
  findButton(c.$("dispatch"), "取消发送").fire();
  c.window.navigator.onLine = true;
  c.window.fire("online");
  await settle();
  assert.equal(c.$("prompt").readOnly, false);
  assert.equal(c.$("prompt").value, "暂时不提交");
  assert.equal(c.calls.filter(item => item.url === "/send").length, 0);
});

test("an offline Bot draft is not handed to a new configuration on reconnect", async () => {
  const f = fixture();
  const s = f.add("offline-bot");
  s.botID = "review";
  f.index.selected = s.id;
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  c.window.fire("offline");
  c.type("仅审查");
  c.$("composer").fire("submit");
  f.index.bots[0].mode = "agent";
  c.window.fire("online");
  await settle();
  assert.equal(c.calls.filter(item => item.url === "/send").length, 0);
  assert.equal(c.$("prompt").value, "仅审查");
  assert.equal(c.$("targetNotice").hidden, false);
  assert.equal(c.$("dispatch").hidden, true);
});

test("disabling an agent while offline keeps the draft and waits for a deliberate replacement", async () => {
  const f = fixture();
  const s = f.add("old-thread", "grok");
  const c = client(url => url === "/send" ? { sids: [s.id], jids: ["j"] } : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  c.window.fire("offline");
  c.type("保留原草稿");
  $("composer").fire("submit");
  f.index.providers = [{ id: "deepseek", title: "DeepSeek", available: true, models: [] }];
  f.index.bots = [];
  c.window.fire("online");
  await settle();
  assert.equal(c.calls.filter(item => item.url === "/send").length, 0);
  assert.equal($("prompt").value, "保留原草稿");
  assert.equal($("prompt").readOnly, false);
  assert.equal($("send").disabled, true);
  assert.match($("targetNotice").textContent, /Grok 已停用/);
  findButton($("targetNotice"), "重新选择").fire();
  assert.equal($("close").disabled, true);
  $("panel").children.find(node => node.tag === "button").fire();
  $("close").fire();
  assert.equal($("send").disabled, false);
  $("composer").fire("submit");
  await settle();
  const body = c.calls.find(item => item.url === "/send").body;
  assert.equal(body.sid, s.id);
  assert.deepEqual(body.targets.map(t => t.provider), ["deepseek"]);
});

test("with all agents disabled, history stays readable and the original Bot can be re-enabled", async () => {
  const f = fixture();
  const s = f.add("original", "codex");
  f.index.bots[0].auto = true;
  Object.assign(s, { botID: "review", model: "selected", mode: "ask", effort: "high" });
  const { providers, bots } = f.index;
  f.index.providers = [];
  f.index.bots = [];
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  assert.match($("providers").textContent, /启用智能体/);
  assert.equal($("parallel").disabled, true);
  $("sessions").children[0].fire();
  await settle();
  c.type("重新启用后继续");
  assert.equal($("send").disabled, true);
  assert.equal($("target").disabled, true);
  assert.match($("targetNotice").textContent, /启用智能体/);
  f.index.providers = providers;
  f.index.bots = bots;
  c.window.fire("online");
  await settle();
  assert.equal($("prompt").value, "重新启用后继续");
  assert.equal(c.calls.filter(item => item.url === "/send").length, 0);
  assert.match($("targetText").textContent, /审查/);
  assert.equal($("target").disabled, false);
  assert.equal($("targetNotice").hidden, true);
  assert.equal($("send").disabled, false);
});

test("activeID takes priority over creation order; older servers can send just phase", async () => {
  for (const hasID of [true, false]) {
    const f = fixture();
    const s = f.add("active");
    if (hasID) s.activeID = "executing";
    f.turns.active.push(
      { id: "old", status: "等待上一轮完成", phase: hasID ? "" : "queued", canCancel: true, running: true },
      { id: "executing", status: "执行中", phase: "run", canCancel: true, running: true }
    );
    const c = client(url => url === "/action" ? { ok: true } : f.serve(url), { code: "test-pair" });
    await settle();
    c.$("sessions").children[0].fire();
    await settle();
    assert.match(c.$("progress").textContent, /执行中/);
    if (!hasID) assert.match(c.$("turns").textContent, /取消排队/);
    await findButton(c.$("progress"), "停止").fire();
    await settle();
    assert.deepEqual(c.calls.find(item => item.url === "/action").body, { id: "executing", action: "cancel" });
  }
});

test("the Mac's local operation outlives HTTP acknowledgement in transcript and file sheet", async () => {
  const f = fixture();
  f.add("a");
  const t = { id: "job", provider: "claude", canApply: true, status: "待合并", files: [{ path: "A", plus: 1, minus: 1 }] };
  f.turns.a.push(t);
  const c = client((url, body) => {
    if (url !== "/action") return f.serve(url);
    Object.assign(t, { localOp: body.action, canApply: false, canUndo: false });
    return { ok: true };
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  findButton($("turns"), "查看文件差异").fire();
  await findButton($("panel"), "合并").fire();
  await settle();
  assert.match($("turns").textContent, /正在合并/);
  assert.match($("panel").textContent, /正在合并/);
  Object.assign(t, { localOp: "", canUndo: true, status: "已合并" });
  c.window.fire("online");
  await settle();
  await findButton($("panel"), "撤回").fire();
  await settle();
  assert.match($("turns").textContent, /正在撤回/);
  assert.match($("panel").textContent, /正在撤回/);
  Object.assign(t, { localOp: "", canApply: true, status: "已撤回" });
  c.window.fire("online");
  await settle();
  assert.match($("turns").textContent, /已撤回/);
});

test("the sheet remains usable without native dialog or Object.hasOwn", async () => {
  const c = client(fixture().serve, { code: "test-pair", legacy: true });
  await settle();
  const { $ } = c;
  $("project").fire();
  assert.equal($("shade").hidden, false);
  assert.equal($("sheet").open, true);
  findButton($("panel"), "项目").fire();
  assert.equal($("sheet").open, false);
  assert.equal($("shade").hidden, true);
  assert.equal($("folder").textContent, "项目");
  $("settings").fire();
  $("shade").fire();
  assert.equal($("sheet").open, false);
});

test("visible-height policy handles small phones, landscape keyboards and desktop widths", async () => {
  const css = source("app.css");
  assert.match(css, /#shell\.compact \.controls \{ display: contents/);
  assert.match(css, /#shell\.compact #dock \{\s*flex: 0 1 auto; min-height: 0; overflow-y: auto/);
  assert.match(css, /max-width: 760px/);
  const cases = [
    [320, 568, 568], [320, 568, 260], [375, 667, 330], [390, 844, 420],
    [430, 932, 550], [844, 390, 154], [1024, 768, 768], [1440, 900, 900]
  ];
  for (const [width, height, visible] of cases) {
    const c = client(fixture().serve, { code: "test-pair", screen: { width, height, visible } });
    await settle();
    const shell = c.$("shell");
    assert.equal(shell.classList.contains("compact"), visible < 430);
    assert.equal(shell.classList.contains("tight"), visible < 305);
    assert.equal(shell.classList.contains("short"), visible < 220);
    assert.equal(shell.classList.contains("keyboard"), height - visible > 100);
    assert.equal(shell.style.height, visible + "px");
    assert.ok(parseInt(c.$("sheet").style.maxHeight) < visible);
    c.window.visualViewport.height = height;
    c.window.visualViewport.fire("resize");
    assert.equal(shell.classList.contains("keyboard"), false);
    assert.equal(shell.style.height, height + "px");
    // Minimum composer width after desktop centering, mobile gutters, agent
    // selector, both gaps, insets and the submit control (no browser needed).
    const gutter = width >= 660 ? 32 : width < 360 ? 14 : 19;
    const inlineSpace = Math.min(760, width) - 2 * (gutter - 6) - 2 - 13;
    if (visible < 430) assert.ok(inlineSpace * .69 - 44 - 12 >= 138);
  }
});

function savedTeam(flow = "synthesis") {
  return {
    id: "team-" + flow, revision: "version-a", flow, name: "方案评议",
    summary: "并行后汇总 · Claude、Grok → 审查",
    members: ["Claude · 问答 · 独立构思", "Grok · 问答 · 核对依据", "审查 · 问答 · 模型 · 综合两方结论"]
  };
}

function chooseTeam(c, team) {
  c.$("presets").fire();
  findButton(c.$("panel"), team.name + "，" + team.summary).fire();
  c.$("close").fire();
}

function teamReceipt(f) {
  for (const [id, provider] of [["author", "claude"], ["critic", "grok"], ["final", "codex"]]) {
    Object.assign(f.add(id, provider), { groupID: "one", botID: id === "final" ? "review" : "" });
  }
  f.turns.final.push({ id: "job-3", provider: "codex", botName: "审查", phase: "waiting",
    running: true, status: "等待前序成员", assignment: "综合两方结论", canCancel: true });
  return { sids: ["author", "critic", "final"], jids: ["job-1", "job-2", "job-3"] };
}

test("Mac presets are optional and do not add fields to a manual send", async () => {
  for (const value of [undefined, [], null, [{ id: "broken" }]]) {
    const f = fixture();
    if (value !== undefined) f.index.teamPresets = value;
    const c = client(url => url !== "/send" ? f.serve(url) : { sids: [f.add("manual").id] }, { code: "test-pair" });
    await settle();
    assert.equal(c.$("presets").hidden, true);
    c.type("普通任务");
    c.$("composer").fire("submit");
    await settle();
    const body = c.calls.find(call => call.url === "/send").body;
    assert.equal("teamPreset" in body, false);
    assert.equal(body.targets.length, 1);
    assert.equal(c.history.state.sid, "manual");
  }
});

test("template preview is inert text, dispatch sends only its reference and opens the summary", async () => {
  const f = fixture();
  const team = savedTeam();
  const other = { ...savedTeam("relay"), name: "开发接力", summary: "按顺序接力 · 甲 → 乙" };
  team.members[0] += " <script>原文</script>";
  f.index.teamPresets = [other, team];
  const c = client((url, body) => url !== "/send" ? f.serve(url)
    : body.sid ? { sids: [body.sid] } : teamReceipt(f), { code: "test-pair" });
  await settle();
  const { $ } = c;
  c.type("比较备选方案");
  $("project").fire();
  findButton($("panel"), "项目").fire();
  assert.equal($("presets").hidden, false);
  $("presets").fire();
  assert.match($("panel").textContent, /按顺序接力/);
  const row = findButton($("panel"), team.name + "，" + team.summary);
  row.fire();
  assert.equal(row.getAttribute("aria-expanded"), "true");
  assert.equal($("panel").find(n => n.tag === "script"), undefined);
  const list = $("panel").find(n => n.tag === "ol" && !n.hidden);
  assert.deepEqual(list.children.map(n => n.textContent), team.members);
  $("close").fire();
  assert.equal($("targetText").textContent, team.name);
  assert.equal($("mode").textContent, "并行后汇总");
  assert.equal($("folder").textContent, "项目");
  assert.equal($("prompt").value, "比较备选方案");
  assert.equal($("providers").children.some(b => b.getAttribute("aria-pressed") === "true"), false);
  $("settings").fire();
  assert.equal($("panelTitle").textContent, "团队模板");
  assert.equal($("panel").find(n => n.tag === "select" || n.type === "checkbox"), undefined);
  $("close").fire();
  assert.doesNotMatch(c.tab.getItem("minicode.work"), /独立构思/);
  $("composer").fire("submit");
  await settle();
  const body = c.calls.find(call => call.url === "/send").body;
  assert.match(body.requestID, /^[a-f0-9]{32}$/);
  assert.deepEqual(body, {
    requestID: body.requestID, pid: "p", sid: "", prompt: "比较备选方案", auto: false, targets: [],
    teamPreset: { id: team.id, revision: team.revision }
  });
  assert.equal(c.history.state.sid, "final");
  assert.deepEqual($("team").children.map(n => n.textContent), ["Claude", "Grok", "汇总 · 审查"]);
  assert.equal($("team").children[2].getAttribute("aria-current"), "page");
  assert.match($("progress").textContent, /等待前序成员/);
  assert.match($("turns").textContent, /综合两方结论/);
  c.type("补充说明");
  $("composer").fire("submit");
  await settle();
  const followup = c.calls.filter(call => call.url === "/send")[1].body;
  assert.equal(followup.sid, "final");
  assert.equal("teamPreset" in followup, false);
  assert.deepEqual(followup.targets.map(t => t.botID), ["review"]);
});

test("switching to manual members restores the draft and quick selection also clears the preset", async () => {
  const f = fixture();
  const team = savedTeam();
  f.index.teamPresets = [team];
  const c = client(url => url !== "/send" ? f.serve(url) : { sids: [f.add("single").id] }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  c.type("草稿保留");
  $("parallel").fire();
  $("panel").children.filter(n => n.tag === "button")[1].fire();
  $("close").fire();
  chooseTeam(c, team);
  $("target").fire();
  findButton($("panel"), "手选成员").fire();
  $("close").fire();
  assert.equal($("targetText").textContent, "2 位并行");
  assert.equal($("prompt").value, "草稿保留");
  chooseTeam(c, team);
  $("providers").children[3].fire();
  assert.equal($("targetText").textContent, "Grok");
  $("composer").fire("submit");
  await settle();
  const body = c.calls.find(call => call.url === "/send").body;
  assert.equal("teamPreset" in body, false);
  assert.deepEqual(body.targets.map(t => t.provider), ["grok"]);
});

test("an offline template draft does not silently send a new revision or fall back to manual targets", async () => {
  const f = fixture();
  const team = savedTeam();
  f.index.teamPresets = [team];
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  chooseTeam(c, team);
  c.window.fire("offline");
  c.type("只交给原来的团队");
  $("composer").fire("submit");
  assert.equal($("presets").disabled, true);
  team.revision = "version-b";
  c.window.fire("online");
  await settle();
  assert.equal(c.calls.some(call => call.url === "/send"), false);
  assert.equal($("prompt").value, "只交给原来的团队");
  assert.equal($("prompt").readOnly, false);
  assert.equal($("send").disabled, true);
  assert.match($("targetNotice").textContent, /团队模板已变更/);
  findButton($("targetNotice"), "重新选择").fire();
  findButton($("panel"), team.name + "，" + team.summary).fire();
  $("close").fire();
  assert.equal($("send").disabled, false);
  delete f.index.teamPresets;
  c.window.fire("online");
  await settle();
  assert.equal($("presets").hidden, true);
  assert.equal($("send").disabled, true);
  findButton($("targetNotice"), "重新选择").fire();
  $("close").fire();
  assert.equal($("prompt").value, "只交给原来的团队");
  assert.equal($("send").disabled, false);
  assert.equal(c.calls.some(call => call.url === "/send"), false);
});

test("lost template acknowledgement retries the same envelope and opens the originally submitted flow after reload", async () => {
  for (const flow of ["relay", "synthesis", "parallel", "review", "competition"]) {
    const f = fixture();
    const team = savedTeam(flow);
    f.index.teamPresets = [team];
    const submissions = [];
    let receipt;
    const serve = (url, body) => {
      if (url !== "/send") return f.serve(url);
      submissions.push(body);
      if (submissions.length === 1) {
        receipt = teamReceipt(f);
        team.revision = "updated";
        team.flow = flow === "parallel" ? "relay" : "parallel";
        throw new Error("lost receipt");
      }
      return receipt;
    };
    const c = client(serve, { code: "test-pair" });
    await settle();
    chooseTeam(c, team);
    c.type("仅派一次");
    c.$("composer").fire("submit");
    c.$("composer").fire("submit");
    await settle();
    assert.equal(submissions.length, 1);
    const after = client(serve, { local: c.local, tab: c.tab });
    await settle();
    assert.deepEqual(submissions, [submissions[0], submissions[0]]);
    assert.equal(submissions[1].teamPreset.revision, "version-a");
    assert.equal(after.history.state.sid, ["parallel", "competition"].includes(flow) ? "author" : "final");
    const resultName = flow === "parallel" ? "审查" : flow === "competition" ? "候选 3 · 审查"
      : flow === "relay" ? "第 3 步 · 审查" : "汇总 · 审查";
    assert.equal(after.$("team").children[2].textContent, resultName);
    assert.equal(after.$("dispatch").hidden, true);
    after.window.fire("online");
    await settle();
    assert.equal(submissions.length, 2);
  }
});

test("a Mac rejecting a changed template refreshes the available choices without dropping the draft", async () => {
  const f = fixture();
  const team = savedTeam();
  f.index.teamPresets = [team];
  const c = client((url, body) => {
    if (url !== "/send") return f.serve(url);
    if (body.teamPreset.revision === "version-a") {
      team.revision = "version-b";
      team.name = "修订后的方案评议";
      return { statusCode: 400, error: "团队模板已变更，请刷新后再发送。" };
    }
    return teamReceipt(f);
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  chooseTeam(c, team);
  c.type("沿用这个任务");
  $("composer").fire("submit");
  await settle();
  assert.equal($("prompt").value, "沿用这个任务");
  assert.equal($("prompt").readOnly, false);
  assert.equal($("dispatch").hidden, true);
  assert.match($("targetNotice").textContent, /已变更/);
  assert.equal(c.calls.filter(call => call.url === "/send").length, 1);
  chooseTeam(c, team);
  assert.equal($("targetText").textContent, "修订后的方案评议");
  $("composer").fire("submit");
  await settle();
  const sent = c.calls.filter(call => call.url === "/send").map(call => call.body);
  assert.deepEqual(sent.map(body => body.teamPreset.revision), ["version-a", "version-b"]);
  assert.notEqual(sent[0].requestID, sent[1].requestID);
  assert.equal(c.history.state.sid, "final");
});

test("same Bot in two team slots keeps its role-specific options on follow-up", async () => {
  const f = fixture();
  const a = Object.assign(f.add("a", "codex"), { botID: "review", groupID: "pair", mode: "ask", model: "first-model", effort: "low", auto: false });
  const b = Object.assign(f.add("b", "codex"), { botID: "review", groupID: "pair", mode: "edit", model: "second-model", effort: "high", auto: true });
  Object.assign(f.index.bots[0], { mode: "agent", auto: true });
  const c = client(url => url === "/send" ? { sids: [a.id], jids: ["j"] } : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  assert.match($("sessions").textContent, /first-model/);
  $("sessions").children[0].fire();
  await settle();
  assert.deepEqual($("team").children.map(n => n.textContent), ["审查 · first-model", "审查 · second-model"]);
  $("settings").fire();
  assert.match($("panel").textContent, /沿用本轮分工配置.*first-model/);
  $("close").fire();
  c.type("追问分工");
  $("composer").fire("submit");
  await settle();
  const request = c.calls.find(call => call.url === "/send").body;
  assert.equal(request.auto, false);
  assert.deepEqual(request.targets, [{ provider: "codex", mode: "ask", model: "first-model", effort: "low", auto: false, botID: "review" }]);
  b.model = a.model;
  f.index.sessions.reverse();
  c.window.fire("online");
  await settle();
  assert.deepEqual($("team").children.map(n => n.textContent), ["审查 1", "审查 2"]);
});

function addQuestion(f, changes = {}) {
  const q = {
    jid: "job-A", id: "question/0", sid: "a", pid: "p", project: "项目", member: "评审", groupID: "pair",
    kind: "clarification", title: "选哪个版本？", detail: "核对显示效果", acceptsText: true,
    choices: [{ id: "v1", label: "第一个版本" }], ...changes
  };
  (f.index.questions ??= []).push(q);
  if (!f.turns[q.sid]) f.add(q.sid, "codex").groupID = q.groupID;
  let turn = f.turns[q.sid].find(t => t.id === q.jid);
  if (!turn) {
    turn = { id: q.jid, provider: "codex", prompt: "原任务", questions: [] };
    f.turns[q.sid].push(turn);
  }
  turn.questions.push(q);
  return q;
}
function resolveQuestion(f, body) {
  f.index.questions = f.index.questions.filter(q => q.id !== body.id || q.jid !== body.jid);
  return { ok: true };
}
const answerCalls = c => c.calls.filter(row => row.url === "/answer").map(row => row.body);
function writeAnswer(c, value) {
  const input = c.$("panel").find(n => n.tag === "textarea");
  assert.ok(input);
  input.value = value;
  input.fire("input");
  return input;
}

test("inbox distinguishes a Codex choice and a clarification with the same id; one tap answers only its job", async () => {
  const f = fixture();
  const a = addQuestion(f, { kind: "approval", title: "需要访问文件", detail: "<script>text</script>",
    choices: [{ id: "once/1", label: "仅本次" }, { id: "deny", label: "拒绝" }] });
  const b = addQuestion(f, { jid: "job-B", sid: "b" });
  addQuestion(f, { jid: b.jid, sid: b.sid, id: "extra", title: "还有其他限制吗？", choices: [] });
  let finish;
  const c = client((url, body) => url === "/answer"
    ? new Promise(resolve => { finish = () => resolve(resolveQuestion(f, body)); }) : f.serve(url),
    { code: "phone-fixture" });
  await settle();
  const { $ } = c;
  assert.equal($("inbox").hidden, false);
  assert.equal($("questionCount").textContent, "3");
  $("toggleQuestions").fire();
  assert.equal($("questions").hidden, true);
  $("toggleQuestions").fire();
  const [approval, ordinary] = $("questions").children;
  assert.equal(approval.find(n => n.tag === "script"), undefined);
  assert.match(approval.textContent, /<script>text<\/script>/);
  assert.doesNotMatch(approval.textContent, /写答复|标为已处理/);
  assert.doesNotMatch(ordinary.textContent, /审批|授权|Codex 请求/);
  const choose = findButton(approval, "仅本次");
  choose.fire();
  choose.fire();
  assert.equal($("sheet").open, undefined);
  const [sent] = answerCalls(c);
  assert.match(sent.requestID, /^[0-9a-f]{32}$/);
  assert.deepEqual(answerCalls(c), [{ id: a.id, jid: a.jid, requestID: sent.requestID, choice: "once/1" }]);
  finish();
  await settle();
  choose.fire();
  assert.equal($("questionCount").textContent, "2");
  findButton($("questions"), "第一个版本").fire();
  const second = answerCalls(c)[1];
  assert.deepEqual(second, { id: b.id, jid: b.jid, requestID: second.requestID, choice: "v1" });
  assert.notEqual(second.requestID, sent.requestID);
  finish();
  await settle();
  findButton($("questions"), "标为已处理").fire();
  const third = answerCalls(c)[2];
  assert.deepEqual(third, { id: "extra", jid: b.jid, requestID: third.requestID, dismiss: true });
  finish();
  await settle();
  assert.equal($("inbox").hidden, true);
  assert.equal(c.calls.some(r => r.url === "/action" || r.url === "/send"), false);
});

test("reply drafts survive refresh, tab reload and opening the source turn without replacing either composer", async () => {
  const f = fixture();
  const q = addQuestion(f);
  f.turns[q.sid].push({ id: "later", provider: "codex", prompt: "后来的另一项任务" });
  const serve = (url, body) => url === "/answer" ? resolveQuestion(f, body) : f.serve(url);
  const before = client(serve, { code: "phone-fixture" });
  await settle();
  before.type("还没发的新任务");
  findButton(before.$("questions"), "写答复").fire();
  const input = writeAnswer(before, "  第二个版本\n保留细节  ");
  before.window.fire("online");
  await settle();
  assert.equal(before.$("panel").find(n => n.tag === "textarea"), input);
  const c = client(serve, { local: before.local, tab: before.tab });
  await settle();
  const { $ } = c;
  assert.equal($("prompt").value, "还没发的新任务");
  findButton($("questions"), "查看原对话").fire();
  await settle();
  assert.equal(c.history.state.sid, q.sid);
  assert.equal($("turns").textContent.split(q.title).length, 2);
  assert.equal($("turns").children[0].find(n => n.scrolled)?.scrolled, "center");
  c.type("对话里的另一条草稿");
  findButton($("turns"), "继续答复").fire();
  assert.equal($("panel").find(n => n.tag === "textarea").value, input.value);
  findButton($("panel"), "发送答复").fire();
  await settle();
  const [body] = answerCalls(c);
  assert.deepEqual(body, { requestID: body.requestID, jid: q.jid, id: q.id, answer: "第二个版本\n保留细节" });
  assert.equal($("sheet").open, false);
  assert.equal($("prompt").value, "对话里的另一条草稿");
  // The session endpoint still has a stale question, but the live index no longer does.
  assert.doesNotMatch($("turns").textContent, /待答复/);
  $("back").fire();
  await settle();
  assert.equal($("prompt").value, "还没发的新任务");
  assert.equal($("inbox").hidden, true);
  assert.equal(c.calls.some(r => r.url === "/send"), false);
  assert.doesNotMatch(c.tab.getItem("minicode.work"), /保留细节|核对显示效果/);
});

test("an uncertain answer checks live state before retry, even after reload, and keeps its exact requestID", async () => {
  for (const accepted of [false, true]) {
    const f = fixture();
    addQuestion(f);
    const sent = [];
    const serve = (url, body) => {
      if (url !== "/answer") return f.serve(url);
      sent.push(body);
      if (sent.length === 1) {
        if (accepted) resolveQuestion(f, body);
        throw new Error("simulated reply loss");
      }
      return resolveQuestion(f, body);
    };
    const c = client(serve, { code: "phone-fixture" });
    await settle();
    findButton(c.$("questions"), "第一个版本").fire();
    await settle();
    assert.equal(sent.length, 1);
    assert.equal(c.calls.at(-1).url, "/state");
    const resumed = client(serve, { local: c.local, tab: c.tab });
    await settle();
    assert.deepEqual(sent, accepted ? [sent[0]] : [sent[0], sent[0]]);
    assert.equal(resumed.$("inbox").hidden, true);
    resumed.window.fire("online");
    await settle();
    assert.equal(sent.length, accepted ? 1 : 2);
  }
});

test("rejections leave editable text; an elsewhere-answered question retires without sending it as a chat message", async () => {
  const f = fixture();
  addQuestion(f);
  let rejected = 0;
  const c = client((url, body) => {
    if (url !== "/answer") return f.serve(url);
    if (++rejected === 1) return { statusCode: 400, error: "请补充具体版本" };
    resolveQuestion(f, body);
    return { statusCode: 409, error: "问题已处理" };
  }, { code: "phone-fixture" });
  await settle();
  const { $ } = c;
  findButton($("questions"), "写答复").fire();
  const input = writeAnswer(c, "不确定");
  findButton($("panel"), "发送答复").fire();
  await settle();
  assert.equal(input.readOnly, false);
  assert.equal(input.value, "不确定");
  assert.match($("panelMessage").textContent, /请补充具体版本/);
  writeAnswer(c, "版本 3");
  findButton($("panel"), "发送答复").fire();
  await settle();
  assert.equal(input.value, "版本 3");
  assert.equal(input.readOnly, true);
  assert.equal($("inbox").hidden, true);
  assert.notEqual(answerCalls(c)[0].requestID, answerCalls(c)[1].requestID);
  assert.equal(c.calls.some(r => r.url === "/send"), false);
});

test("an unsent offline reply can be withdrawn and is never sent when its question has already disappeared", async () => {
  const f = fixture();
  addQuestion(f);
  const c = client(f.serve, { code: "phone-fixture" });
  await settle();
  c.type("另一个任务");
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  findButton(c.$("questions"), "第一个版本").fire();
  findButton(c.$("questions"), "取消发送").fire();
  findButton(c.$("questions"), "第一个版本").fire();
  f.index.questions = [];
  c.window.navigator.onLine = true;
  c.window.fire("online");
  await settle();
  assert.equal(answerCalls(c).length, 0);
  assert.equal(c.$("prompt").value, "另一个任务");
  assert.equal(c.$("inbox").hidden, true);
});

test("older Macs without an inbox stay usable and optional per-turn questions work independently", async () => {
  const f = fixture();
  addQuestion(f);
  delete f.index.questions;
  const c = client(f.serve, { code: "phone-fixture" });
  await settle();
  assert.equal(c.$("inbox").hidden, true);
  c.$("sessions").children[0].fire();
  await settle();
  findButton(c.$("turns"), "写答复").fire();
  assert.ok(c.$("panel").find(n => n.tag === "textarea"));
  assert.equal(answerCalls(c).length, 0);
});

test("a never-sent choice is checked against the live question after reconnect", async () => {
  const f = fixture();
  const q = addQuestion(f, { kind: "approval" });
  const c = client(f.serve, { code: "phone-fixture" });
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  findButton(c.$("questions"), "第一个版本").fire();
  q.choices = [{ id: "v2", label: "第二个版本" }];
  c.window.navigator.onLine = true;
  c.window.fire("online");
  await settle();
  assert.equal(answerCalls(c).length, 0);
  findButton(c.$("questions"), "第二个版本");
  assert.match(c.$("toast").textContent, /重新选择/);
});

test("a late answer from a previously paired Mac cannot clear a new answer draft, even for matching ids", async () => {
  const f = fixture();
  const q = addQuestion(f);
  let finishOld;
  const c = client((url, body) => {
    if (url === "/answer") return new Promise(resolve => { finishOld = resolve; });
    if (url === "/pair" && body.code === "next-phone") return { token: "second-device" };
    return f.serve(url);
  }, { code: "first-phone" });
  await settle();
  const { $ } = c;
  findButton($("questions"), "写答复").fire();
  writeAnswer(c, "第一台的答复");
  findButton($("panel"), "发送答复").fire();
  q.title = "新设备的问题";
  c.location.hash = "#pair=next-phone";
  c.window.fire("hashchange");
  await settle();
  assert.match($("questions").textContent, /新设备的问题/);
  findButton($("questions"), "写答复").fire();
  const input = writeAnswer(c, "第二台的草稿");
  finishOld({ ok: true });
  await settle();
  assert.equal(answerCalls(c).length, 1);
  assert.equal($("sheet").open, true);
  assert.equal(input.value, "第二台的草稿");
  assert.doesNotMatch(c.tab.getItem("minicode.work"), /第一台的答复/);
  assert.match(c.tab.getItem("minicode.work"), /第二台的草稿/);
});

test("competition shows the Mac command as text, opens the first slot and refreshes its read-only verification details", async () => {
  const f = fixture();
  const team = { ...savedTeam("competition"), name: "三方实现", summary: "方案竞赛 · 三位候选",
    verificationCommand: "test-fixture --name '<script>fake</script>'" };
  f.index.teamPresets = [team];
  const verification = { id: "check-a", state: "running", host: "Mac", source: "version-x",
    started: 100, ended: 0, command: team.verificationCommand, output: "准备检查" };
  const c = client(url => {
    if (url !== "/send") return f.serve(url);
    const receipt = teamReceipt(f);
    f.turns.author = [{ id: receipt.jids[0], provider: "claude", prompt: "三份方案", teamFlow: "competition",
      files: [{ path: "Sample.txt", plus: 2, minus: 0 }], verification, canApply: true }];
    return receipt;
  }, { code: "phone-fixture" });
  await settle();
  const { $ } = c;
  $("presets").fire();
  findButton($("panel"), team.name + "，" + team.summary).fire();
  assert.match($("panel").textContent, /电脑验收命令/);
  assert.equal($("panel").find(n => n.tag === "pre").textContent, team.verificationCommand);
  assert.equal($("panel").find(n => n.tag === "script" || n.tag === "input" || n.tag === "textarea"), undefined);
  $("close").fire();
  assert.equal($("mode").textContent, "方案竞赛");
  c.type("三份方案");
  $("composer").fire("submit");
  await settle();
  const sent = c.calls.find(row => row.url === "/send").body;
  assert.deepEqual(sent.teamPreset, { id: team.id, revision: team.revision });
  assert.doesNotMatch(JSON.stringify(sent) + c.tab.getItem("minicode.work"), /test-fixture/);
  assert.equal(c.history.state.sid, "author");
  assert.deepEqual($("team").children.map(n => n.textContent), ["候选 1 · Claude", "候选 2 · Grok", "候选 3 · 审查"]);
  assert.match($("turns").textContent, /验收中/);
  findButton($("turns"), "合并");
  $("turns").find(n => n.tag === "button" && n.textContent.includes("验收中")).fire();
  assert.equal($("panelTitle").textContent, "验收详情");
  assert.match($("panel").textContent, /准备检查/);
  for (const [state, exitCode, label] of [
    ["failed", 1, "验收未通过"], ["error", null, "验收出错"], ["interrupted", null, "验收中断"],
    ["cancelled", null, "验收已停止"], ["passed", 12, "退出码异常"], ["passed", 0, "验收通过"]
  ]) {
    Object.assign(verification, { state, exitCode, ended: 103.5, output: "<img src=x>\n已完成" });
    c.window.fire("online");
    await settle();
    for (const host of [$("panel"), $("turns")]) assert.ok(host.textContent.includes(label));
  }
  assert.match($("panel").textContent, /Mac · 退出码 0 · 3.5 秒/);
  assert.ok($("panel").textContent.includes(team.verificationCommand));
  assert.ok($("panel").textContent.includes(verification.output));
  assert.equal($("panel").find(n => ["script", "img", "textarea", "input"].includes(n.tag)), undefined);
  assert.equal(c.calls.filter(r => r.body && r.url !== "/pair").length, 1);
});

test("the Mac recommendation follows an exact attempt across identical members and keeps drafts and later turns separate", async () => {
  const f = fixture();
  const members = ["a", "b"].map((sid, i) => {
    Object.assign(f.add(sid), { groupID: "g" });
    const id = "retry-" + sid;
    f.turns[sid] = [
      { id: "old-" + sid, provider: "claude", groupID: "g", teamFlow: "competition", answer: "旧版" },
      { id, provider: "claude", groupID: "g", teamFlow: "competition", canApply: true, answer: "",
        steps: [{ kind: "text", body: "原答复" }, { kind: "steer", body: "插话" },
          { kind: "tool", body: "命令日志" }, { kind: "text", body: "后续答复" }] },
      { id: "later-" + sid, provider: "claude", answer: "另一个话题" }
    ];
    return { sid, id, stage: "候选 " + (i + 1), name: "Claude" };
  });
  const team = { id: "g", flow: "competition", members, passed: 2, recommendedID: "retry-b",
    explanation: "同样通过且文件数相同，增删行数最少。<img src=x>" };
  // Session recency order is independent of the original slot order.
  f.index.sessions.reverse();
  const c = client(url => {
    const result = f.serve(url);
    if (url.startsWith("/session?") && url.includes("&details=1")) result.team = team;
    return result;
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children.find(row => row.rowKey === "a").fire();
  await settle();
  const [old, candidate, later] = $("turns").children;
  assert.match(candidate.textContent, /原答复\s*后续答复/);
  findButton(candidate, "复制回复");
  assert.match(candidate.textContent, /2 份有改动且通过验收/);
  assert.ok(candidate.textContent.includes(team.explanation));
  assert.equal(candidate.find(n => n.tag === "img"), undefined);
  assert.doesNotMatch(candidate.textContent, /命令日志/);
  assert.doesNotMatch(old.textContent + later.textContent, /方案比较/);
  assert.match($("team").children[0].textContent, /候选 1/);
  c.type("给第一位的草稿");
  const label = "优先查看 · 候选 2 · Claude";
  findButton(candidate, label).fire();
  await settle();
  assert.equal(c.history.state.sid, "b");
  assert.equal($("turns").children[1].scrolled, "end");
  assert.equal($("turns").children[2].scrolled, undefined);
  assert.equal($("prompt").value, "");
  assert.equal($("turns").find(n => n.tag === "strong").textContent, label);
  findButton($("turns"), "合并");
  $("team").children[0].fire();
  await settle();
  assert.equal(c.history.state.sid, "a");
  assert.equal($("prompt").value, "给第一位的草稿");
  assert.equal(c.calls.filter(r => r.body && r.url !== "/pair").length, 0);
});

// Liny 2.0. All records below are synthetic.
const hex = digit => digit.repeat(32);
function modern() {
  const f = fixture();
  f.index.liny2 = true;
  f.index.selected = f.add("main").id;
  const base = f.serve;
  f.serve = url => {
    if (!url.startsWith("/sources?")) return base(url);
    const id = new URLSearchParams(url.split("?")[1]).get("id");
    return { session: f.index.sessions.find(s => s.id === id), turns: f.turns[id],
      journal: { summary: "已确认的进展", sources: [] } };
  };
  return f;
}
const refresh = async c => { c.window.fire("online"); await settle(); };
const commandCalls = c => c.calls.filter(row => row.url === "/action").map(row => row.body);
const workCalls = c => c.calls.filter(row => row.url === "/work").map(row => row.body);
async function openMain(c) {
  c.$("sessions").children.find(row => row.rowKey === "main").fire();
  await settle();
}
function fill(c, label, value) {
  const input = c.$("panel").find(n => n.tag === "textarea" && n.getAttribute("aria-label") === label);
  assert.ok(input, "Missing field: " + label);
  input.value = value;
  input.fire("input");
  return input;
}
function crewTurn(changes = {}) {
  return { id: hex("a"), prompt: "协作任务", answer: "", provider: "claude", running: true, phase: "run",
    steps: [
      { id: "t1", kind: "text", body: "主持人先说明" },
      { id: hex("1"), kind: "subagent", body: "实现编辑器", name: "selected", provider: "codex", state: "ok",
        detail: "成员完成了<img src=x>", memberID: hex("b"), mergeState: "conflict", mergeDetail: "同一文件有不同改动",
        changedPaths: ["Editor.swift"], writeScopes: ["Sources"], dependencies: [] },
      { id: hex("2"), kind: "subagent", body: "编写用例", name: "", provider: "grok", state: "busy", detail: "",
        memberID: hex("c"), dependencies: [hex("b")], scopeWarning: "工作范围重叠" },
      { id: "s1", kind: "steer", body: "优先处理中文", state: "sent", detail: "" },
      { id: "t2", kind: "text", body: "主持人随后汇总" }
    ], ...changes };
}

test("new options stay hidden on an older Mac, and a plain message keeps the original route and shape", async () => {
  for (const enabled of [undefined, true]) {
    const f = fixture();
    if (enabled) f.index.liny2 = true;
    const s = f.add("main");
    f.index.selected = s.id;
    // An older client never displayed these fields.
    s.goal = { id: "g", objective: "x", command: "true", state: "active", detail: "", round: 1 };
    f.turns.main.push({ ...crewTurn({ running: false }), goal: s.goal });
    const c = client(url => url === "/send" ? { sids: [s.id], jids: ["j"] } : f.serve(url), { code: "test-pair" });
    await settle();
    assert.equal(c.$("extras").hidden, !enabled);
    assert.equal(/目标 ·/.test(c.$("sessions").textContent), !!enabled);
    await openMain(c);
    assert.equal(/第 1 轮|定向追问/.test(c.$("turns").textContent), !!enabled);
    assert.match(c.$("turns").textContent, /主持人先说明[\s\S]*主持人随后汇总/);
    c.type("普通续聊");
    c.$("composer").fire("submit");
    await settle();
    assert.equal(workCalls(c).length, 0);
    const body = c.calls.find(row => row.url === "/send").body;
    assert.deepEqual(Object.keys(body).sort(), ["auto", "pid", "prompt", "requestID", "sid", "targets"]);
  }
});

test("a goal with a referenced session uses /work and repeats one envelope after a lost receipt and a reload", async () => {
  const f = modern();
  Object.assign(f.add("other", "grok", "历史讨论"), { pid: "p2" });
  Object.assign(f.add("imported", "codex", "旧会话"), { imported: true });
  let lost = true;
  const serve = url => {
    if (url !== "/work") return f.serve(url);
    if (lost) { lost = false; throw new Error("lost receipt"); }
    return { sids: ["main"], jids: ["job"] };
  };
  const c = client(serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("goalOption").fire();
  fill(c, "验收命令", " ");
  assert.match($("panel").textContent, /请填写目标的验收命令/);
  fill(c, "验收命令", "check-fixture --all");
  $("close").fire();
  $("refsOption").fire();
  const row = title => $("panel").find(n => n.tag === "button" && n.getAttribute("aria-pressed") !== undefined && n.textContent.startsWith(title));
  row("历史讨论").fire();
  row("旧会话").fire();
  $("close").fire();
  assert.equal($("refsOption").textContent, "引用 2");
  c.type("完成编辑器");
  $("composer").fire("submit");
  await settle();
  assert.equal(workCalls(c).length, 1);
  assert.equal($("goalOption").disabled, true);
  const d = client(serve, { local: c.local, tab: c.tab });
  await settle();
  const [body] = workCalls(c);
  assert.deepEqual(workCalls(d), [body]);
  assert.match(body.requestID, /^[0-9a-f]{32}$/);
  assert.deepEqual(body, {
    requestID: body.requestID, pid: "p", sid: "", prompt: "完成编辑器", auto: true,
    targets: [{ provider: "claude", model: "", effort: "", mode: "agent", botID: "" }],
    goalCommand: "check-fixture --all",
    sessionRefs: [{ sid: "other", kind: "session", title: "历史讨论" }, { sid: "imported", kind: "import", title: "旧会话" }]
  });
  assert.equal(d.history.state.sid, "main");
  d.$("compose").fire();
  assert.equal(d.$("refsOption").textContent, "引用会话");
  assert.equal(d.$("goalOption").textContent, "目标");
});

test("goals need a project, write access and one host; choices are never silently dropped", async () => {
  const f = modern();
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("goalOption").fire();
  fill(c, "验收命令", "check-fixture");
  $("close").fire();
  c.type("目标内容");
  assert.equal($("send").disabled, false);
  $("project").fire();
  findButton($("panel"), "无项目对话").fire();
  assert.equal($("send").disabled, true);
  assert.match($("targetNotice").textContent, /请先选择项目/);
  $("project").fire();
  findButton($("panel"), "项目").fire();
  $("settings").fire();
  const field = $("panel").children.find(row => row.children[0]?.textContent === "工作模式").lastChild;
  field.value = "ask";
  field.fire("change");
  $("close").fire();
  assert.match($("targetNotice").textContent, /开发或编辑模式/);
  $("parallel").fire();
  $("panel").children.filter(n => n.tag === "button")[1].fire();
  $("close").fire();
  assert.match($("targetNotice").textContent, /单独一位主持人/);
  $("composer").fire("submit");
  await settle();
  assert.equal(c.calls.some(row => ["/send", "/work"].includes(row.url)), false);
  findButton($("targetNotice"), "调整").fire();
  findButton($("panel"), "取消目标").fire();
  assert.equal($("targetNotice").hidden, true);
  assert.equal($("send").disabled, false);
});

test("the source picker references exact evidence without its text; sent snapshots are inert", async () => {
  const f = modern();
  f.add("other", "grok", "历史讨论").unread = true;
  f.turns.other.push(crewTurn({ running: false, files: [{ path: "Sources/甲.swift", plus: 2, minus: 1 }],
    earlierVerifications: [{ id: "check-0", state: "failed", exitCode: 1, command: "earlier-fixture" }],
    verification: { id: "check-1", state: "passed", exitCode: 0, command: "check-fixture" } }),
  { id: "live", prompt: "尚在执行", answer: "半句", provider: "grok", running: true });
  f.turns.main.push({ id: "sent", prompt: "旧问题", answer: "好", provider: "claude",
    sessionRefs: [{ sid: "deleted", kind: "reply", title: "已删来源", excerpt: "<script>快照</script>" }] });
  const c = client(url => url === "/work" ? { sids: ["main"], jids: ["j"] } : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $ } = c;
  findButton($("turns"), "引用 · 已删来源").fire();
  assert.match($("panel").textContent, /<script>快照<\/script>[\s\S]*快照仍可阅读/);
  assert.equal($("panel").find(n => n.tag === "script"), undefined);
  $("close").fire();
  $("refsOption").fire();
  await findButton($("panel"), "选择具体内容 历史讨论").fire();
  assert.equal(c.calls.at(-1).url, "/sources?id=other");
  assert.doesNotMatch($("panel").textContent, /半句|尚在执行/);
  const pick = text => $("panel").find(n => n.tag === "button" && n.textContent.startsWith(text)).fire();
  for (const text of ["回复", "Codex · selected 的答复", "Sources/甲.swift", "验收通过", "验收未通过", "截至这一轮的会话"]) pick(text);
  $("close").fire();
  assert.equal(c.calls.some(row => row.url.startsWith("/session?id=other")), false);
  c.type("结合依据继续");
  $("composer").fire("submit");
  await settle();
  const [body] = workCalls(c);
  assert.deepEqual(body.sessionRefs.map(({ title, ...ref }) => ref), [
    { sid: "other", kind: "reply", jid: hex("a") },
    { sid: "other", kind: "member", jid: hex("a"), itemID: hex("1") },
    { sid: "other", kind: "change", jid: hex("a"), path: "Sources/甲.swift" },
    { sid: "other", kind: "check", jid: hex("a"), itemID: "check-1" },
    { sid: "other", kind: "check", jid: hex("a"), itemID: "check-0" },
    { sid: "other", kind: "session", jid: hex("a") }
  ]);
  assert.ok(body.sessionRefs.every(ref => ref.title));
  assert.equal("goalCommand" in body || "collaborators" in body, false);
});

test("members carry stable identities, roles, scopes and acyclic dependencies in one host turn", async () => {
  const f = modern();
  const c = client(url => url === "/work" ? { sids: ["main"], jids: ["j"] } : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("crewOption").fire();
  findButton($("panel"), "添加 Codex").fire();
  fill(c, "分工（可选）", "实现");
  fill(c, "工作范围（可选，每行一个）", "../外部");
  findButton($("panel"), "添加 Codex").fire();
  const toggles = () => {
    const found = [];
    $("panel").find(n => { if (n.type === "checkbox") found.push(n); return false; });
    return found;
  };
  toggles()[1].checked = true;
  toggles()[1].fire("change");
  assert.equal(toggles()[0].disabled, true);
  $("close").fire();
  c.type("一起开发");
  assert.match($("targetNotice").textContent, /相对路径/);
  assert.equal($("send").disabled, true);
  $("crewOption").fire();
  fill(c, "工作范围（可选，每行一个）", "Sources/Editor\nTests\nTests");
  $("close").fire();
  assert.equal($("crewOption").textContent, "协作 2");
  $("composer").fire("submit");
  await settle();
  const [body] = workCalls(c);
  const [a, b] = body.collaborators;
  assert.match(a.memberID, /^[0-9a-f]{32}$/);
  assert.notEqual(a.memberID, b.memberID);
  const plain = { provider: "codex", model: "", effort: "", mode: "agent", botID: "" };
  assert.deepEqual(a, { ...plain, memberID: a.memberID, assignment: "实现", writeScopes: ["Sources/Editor", "Tests"] });
  assert.deepEqual(b, { ...plain, memberID: b.memberID, dependencies: [a.memberID] });
  assert.equal(body.targets.length, 1);
});

test("member cards separate execution from merging, including older conflict records", async () => {
  const f = modern();
  const t = crewTurn();
  t.crewMessages = [{ requestID: hex("d"), memberID: hex("c"), senderID: "", text: "消息失败", state: "error", detail: "成员已结束", created: 1 }];
  t.steps.push({ id: hex("3"), kind: "subagent", body: "旧记录", name: "", provider: "agy", state: "error",
    detail: "完整答复\n\n未并入主持人的副本。" });
  f.turns.main.push(t);
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  await openMain(c);
  const cards = [];
  c.$("turns").find(n => { if (n.className === "member-card") cards.push(n); return false; });
  assert.equal(cards.length, 3);
  assert.match(cards[0].textContent, /已回复[\s\S]*合并 · 有冲突 · 同一文件有不同改动/);
  assert.match(cards[1].textContent, /进行中[\s\S]*工作范围重叠[\s\S]*消息失败[\s\S]*成员已结束/);
  assert.match(cards[2].textContent, /已回复[\s\S]*合并 · 有冲突/);
  assert.doesNotMatch(cards[2].textContent, /未完成/);
  const head = cards[0].children[0];
  const body = cards[0].children.find(n => n.className === "member-body");
  assert.equal(body.hidden, true);
  head.fire();
  assert.equal(body.hidden, false);
  assert.match(body.textContent, /<img src=x>[\s\S]*Editor\.swift/);
  assert.equal(body.find(n => n.tag === "img"), undefined);
  t.activity = "正在汇总";
  await refresh(c);
  assert.equal(c.$("turns").find(n => n.className === "member-body").hidden, false);
  const all = c.$("turns").textContent;
  assert.ok(all.indexOf("主持人先说明") < all.indexOf("实现编辑器"));
  assert.ok(all.indexOf("优先处理中文") < all.indexOf("主持人随后汇总"));
});

test("a member message retries its original request, while delivered messages and rejections settle correctly", async () => {
  const f = modern();
  const t = crewTurn();
  f.turns.main.push(t);
  let mode = "lost";
  const serve = (url, body) => {
    if (url !== "/action") return f.serve(url);
    if (mode === "lost") throw new Error("lost receipt");
    if (mode === "reject") return { statusCode: 400, error: "成员暂时不能接收" };
    return { ok: true };
  };
  const c = client(serve, { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $ } = c;
  findButton($("turns"), "发消息").fire();
  const input = $("panel").find(n => n.tag === "textarea");
  input.value = "先核对边界";
  input.fire("input");
  findButton($("panel"), "发送消息").fire();
  await settle();
  assert.equal(input.readOnly, true);
  const d = client(serve, { local: c.local, tab: c.tab, initial: { sid: "main" } });
  await settle();
  findButton(d.$("turns"), "核对消息").fire();
  mode = "reject";
  findButton(d.$("panel"), "重试原请求").fire();
  await settle();
  const [body] = commandCalls(c);
  assert.deepEqual(body, { id: t.id, action: "messageMember", requestID: body.requestID, memberID: hex("c"), text: "先核对边界" });
  assert.deepEqual(commandCalls(d), [body]);
  const draft = d.$("panel").find(n => n.tag === "textarea");
  assert.equal(draft.readOnly, false);
  assert.equal(draft.value, "先核对边界");
  mode = "lost";
  findButton(d.$("panel"), "发送消息").fire();
  await settle();
  const second = commandCalls(d)[1];
  assert.notEqual(second.requestID, body.requestID);
  t.crewMessages = [{ requestID: second.requestID, memberID: hex("c"), senderID: "", text: second.text, state: "sent", detail: "", created: 1 }];
  await refresh(d);
  assert.equal(d.$("sheet").open, false);
  findButton(d.$("turns"), "发消息");
  assert.equal(commandCalls(d).length, 2);
});

test("a member can join a running turn, and a finished member can be followed up from its card", async () => {
  const f = modern();
  f.turns.main.push(crewTurn());
  const c = client(url => url === "/action" ? { ok: true } : url === "/work" ? { sids: ["main"], jids: ["j"] } : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $ } = c;
  findButton($("turns"), "增派成员").fire();
  fill(c, "分工（可选）", "复核");
  findButton($("panel"), "加入本轮").fire();
  await settle();
  const [joined] = commandCalls(c);
  assert.deepEqual(joined, { id: hex("a"), action: "addMember", requestID: joined.requestID,
    member: { provider: "claude", model: "", effort: "", mode: "agent", botID: "", memberID: joined.member.memberID, assignment: "复核" } });
  assert.match(joined.member.memberID, /^[0-9a-f]{32}$/);
  assert.equal($("sheet").open, false);
  findButton($("turns"), "定向追问").fire();
  assert.equal($("crewOption").textContent, "追问 Codex");
  c.type("为什么这样处理？");
  $("composer").fire("submit");
  await settle();
  const [body] = workCalls(c);
  assert.equal(body.sid, "main");
  assert.deepEqual(body.collaborators, [{ provider: "codex", model: "selected", effort: "", mode: "agent", botID: "",
    memberID: hex("b"), followUpJID: hex("1") }]);
});

test("a goal pauses after its round and only a resumable goal continues, with optional guidance", async () => {
  const f = modern();
  const goal = { id: "goal", objective: "完成编辑器", command: "check-fixture", state: "active", detail: "正在实现", round: 2 };
  const t = { id: hex("a"), prompt: "完成编辑器", answer: "", provider: "claude", running: true, canCancel: true, goal };
  f.turns.main.push(t);
  const c = client((url, body) => {
    if (url !== "/action") return f.serve(url);
    goal.state = body.action === "pauseGoal" ? "pausing" : "active";
    return { ok: true };
  }, { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $ } = c;
  assert.match($("turns").textContent, /第 2 轮进行中[\s\S]*check-fixture/);
  findButton($("progress"), "停止");
  await findButton($("turns"), "本轮后暂停").fire();
  await settle();
  const [pause] = commandCalls(c);
  assert.deepEqual(pause, { id: t.id, action: "pauseGoal", requestID: pause.requestID });
  assert.match(pause.requestID, /^[0-9a-f]{32}$/);
  Object.assign(goal, { state: "blocked", detail: "缺少说明" });
  Object.assign(t, { running: false, canCancel: false });
  await refresh(c);
  assert.doesNotMatch($("turns").textContent, /继续目标/);
  goal.canResume = true;
  await refresh(c);
  findButton($("turns"), "继续目标").fire();
  fill(c, "继续目标", "保留旧格式");
  findButton($("panel"), "继续").fire();
  await settle();
  const resume = commandCalls(c)[1];
  assert.deepEqual(resume, { id: t.id, action: "resumeGoal", requestID: resume.requestID, text: "保留旧格式" });
  assert.equal($("sheet").open, false);
});

test("a suggested split starts once from the phone and disappears after the decision", async () => {
  const f = modern();
  const t = { id: hex("a"), prompt: "看看怎么拆", answer: "建议分工：改进样例", provider: "claude", running: false,
    teamProposal: { members: [{ provider: "codex", enabled: true }, { provider: "codex", enabled: true }, { provider: "grok", enabled: false }] } };
  f.turns.main.push(t);
  let reply = () => { throw Object.assign(new Error("offline"), { transient: true }); };
  const c = client((url, body) => url === "/action" ? reply(body) : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $ } = c;
  assert.match($("turns").textContent, /建议 3 位成员协作[\s\S]*Grok 已停用/);
  assert.throws(() => findButton($("turns"), "开始协作"));
  t.teamProposal.members[2].enabled = true;
  await refresh(c);
  assert.match($("turns").textContent, /Codex、Grok[\s\S]*由 Claude 汇总/);
  reply = () => ({ ok: true });
  await findButton($("turns"), "开始协作").fire();
  await settle();
  const [start] = commandCalls(c);
  assert.deepEqual(start, { id: t.id, action: "startTeam", requestID: start.requestID });
  assert.match(start.requestID, /^[0-9a-f]{32}$/);
  const waiting = findButton($("turns"), "已受理，正在同步进度…");
  assert.equal(waiting.disabled, true);
  await waiting.fire();
  await refresh(c);
  assert.equal(commandCalls(c).length, 1);
  const reopened = client(f.serve, { local: c.local, tab: c.tab, initial: { sid: "main" } });
  await settle();
  assert.equal(findButton(reopened.$("turns"), "已受理，正在同步进度…").disabled, true);
  delete t.teamProposal;
  await refresh(c);
  assert.doesNotMatch($("turns").textContent, /位成员协作/);
  assert.throws(() => findButton($("turns"), "开始协作"));
});

test("a lost proposal receipt only retries on demand and keeps its ID across reload", async () => {
  const f = modern();
  const t = { id: hex("a"), provider: "claude", running: false, teamProposal: { members: [{ provider: "codex" }] } };
  f.turns.main.push(t);
  let mode = "lost";
  const serve = url => {
    if (url !== "/action") return f.serve(url);
    if (mode === "lost") throw new Error("lost");
    if (mode === "reject") return { ok: false, error: "原分工已忽略" };
    return { ok: true };
  };
  const c = client(serve, { code: "test-pair" });
  await settle();
  await openMain(c);
  const first = findButton(c.$("turns"), "开始协作");
  await Promise.all([first.fire(), first.fire()]);
  await refresh(c);
  assert.equal(commandCalls(c).length, 1);
  assert.match(c.$("turns").textContent, /连上后.*重试开始协作/);
  const d = client(serve, { local: c.local, tab: c.tab, initial: { sid: "main" } });
  await settle();
  assert.equal(commandCalls(d).length, 0);
  mode = "reject";
  await findButton(d.$("turns"), "重试开始协作").fire();
  await settle();
  assert.deepEqual(commandCalls(d), commandCalls(c));
  assert.match(d.$("toast").textContent, /原分工已忽略/);
  mode = "ok";
  await findButton(d.$("turns"), "开始协作").fire();
  await settle();
  assert.notEqual(commandCalls(d)[1].requestID, commandCalls(c)[0].requestID);
  assert.equal(findButton(d.$("turns"), "已受理，正在同步进度…").disabled, true);
});

test("a stopped proposal drops its retry and an offline click sends nothing", async () => {
  const f = modern(), member = { provider: "codex", enabled: true };
  const t = { id: hex("a"), provider: "claude", running: false, teamProposal: { members: [member] } };
  f.turns.main.push(t);
  const c = client(url => {
    if (url === "/action") throw new Error("lost");
    return f.serve(url);
  }, { code: "test-pair" });
  await settle();
  await openMain(c);
  const start = () => findButton(c.$("turns"), "开始协作");
  c.window.navigator.onLine = false;
  await start().fire();
  assert.equal(commandCalls(c).length, 0);
  c.window.navigator.onLine = true;
  await refresh(c);
  assert.equal(commandCalls(c).length, 0);
  await start().fire();
  await settle();
  findButton(c.$("turns"), "重试开始协作");
  member.enabled = false;
  await refresh(c);
  assert.throws(start);
  assert.match(c.$("turns").textContent, /已停用/);
  member.enabled = true;
  await refresh(c);
  await start().fire();
  await settle();
  assert.notEqual(commandCalls(c)[0].requestID, commandCalls(c)[1].requestID);
});

test("unfinished, empty and legacy proposal payloads never offer to start", async () => {
  const f = modern();
  const t = { id: hex("a"), provider: "claude", running: true, teamProposal: { members: [{ provider: "codex" }] } };
  f.turns.main.push(t);
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  await openMain(c);
  const hidden = () => assert.doesNotMatch(c.$("turns").textContent, /开始协作|位成员协作/);
  hidden();
  t.running = false;
  for (const members of [null, [], undefined, [null], [{}]]) {
    t.teamProposal = { members };
    await refresh(c);
    hidden();
  }
  f.index.liny2 = false;
  t.teamProposal.members = [{ provider: "codex" }];
  await refresh(c);
  hidden();
  assert.equal(commandCalls(c).length, 0);
});

test("goal alerts skip the first index, deduplicate each state and open the conversation", async () => {
  const f = modern();
  const goal = (id, state) => ({ id, objective: id, command: "check", state, detail: "", round: 1 });
  f.index.sessions[0].goal = goal("old", "passed");
  const other = f.add("other", "grok", "编辑器目标");
  other.goal = goal("new", "active");
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  assert.equal($("goalAlerts").hidden, true);
  other.goal.state = "blocked";
  await refresh(c);
  assert.equal($("goalAlerts").children.length, 1);
  assert.match($("goalAlerts").textContent, /目标需要接手编辑器目标/);
  findButton($("goalAlerts"), "忽略提醒 编辑器目标").fire();
  await refresh(c);
  assert.equal($("goalAlerts").hidden, true);
  Object.assign(other.goal, { round: 2, state: "passed" });
  await refresh(c);
  findButton($("goalAlerts"), "目标已达成，进入 编辑器目标").fire();
  await settle();
  assert.equal(c.history.state.sid, "other");
  assert.equal($("goalAlerts").hidden, true);
  $("back").fire();
  await settle();
  assert.equal($("goalAlerts").hidden, true);
});

test("provider capabilities filter modes and a fallback never raises permissions", async () => {
  const f = modern();
  Object.assign(f.index.providers[3], { images: true, steering: false, mcp: true, quota: false, resume: true, modes: ["ask"] });
  Object.assign(f.index.providers[1], { modes: ["agent"] });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("connection").fire();
  assert.match($("panel").textContent, /支持图片、MCP、断线接续/);
  $("close").fire();
  $("providers").children[3].fire();
  assert.equal($("mode").textContent, "问答");
  $("settings").fire();
  const field = $("panel").children.find(row => row.children[0]?.textContent === "工作模式").lastChild;
  assert.deepEqual(field.children.map(n => n.value), ["ask"]);
  field.value = "ask";
  field.fire("change");
  $("close").fire();
  $("providers").children[1].fire();
  assert.equal($("mode").textContent, "问答");
});

test("a custom API source supplies its own host label, model names, default and allowed modes", async () => {
  const f = modern();
  const agent = { id: "constructor", title: "本地工作台", host: "自定义 API", available: true,
    models: [{ id: "lab/chat:v3", title: "实验对话", efforts: [] }, { id: "mini:8b", title: "小模型", efforts: [] }],
    defaultModel: "lab/chat:v3", modes: ["ask"] };
  f.index.providers = [agent];
  f.index.bots = [];
  let sent;
  const c = client((url, body) => {
    if (url !== "/send") return f.serve(url);
    sent = body;
    Object.assign(f.add("result", agent.id), body.targets[0]);
    return { sids: ["result"], jids: ["job"] };
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  assert.match($("providers").textContent, /本地工作台/);
  $("providers").children[0].fire();
  $("parallel").fire();
  assert.match($("panel").textContent, /自定义 API/);
  $("close").fire();
  $("settings").fire();
  const menu = $("panel").children.find(row => row.children[0]?.textContent === "模型").lastChild;
  assert.match(menu.textContent, /默认 · 实验对话/);
  menu.value = "mini:8b";
  menu.fire("change");
  $("close").fire();
  c.type("调用自定义服务");
  $("composer").fire("submit");
  await settle();
  assert.deepEqual(sent.targets, [{ provider: "constructor", mode: "ask", model: "mini:8b", effort: "", botID: "" }]);
});

test("session progress is shown as text and links back to its source turn", async () => {
  const f = modern();
  f.turns.main.push({ id: "first", prompt: "最初的决定", answer: "好", provider: "claude" });
  const c = client(url => {
    const reply = f.serve(url);
    return url.startsWith("/session?") ? { ...reply, journal: { summary: "决定：<b>保留</b>", sources: ["first"] } } : reply;
  }, { code: "test-pair" });
  await settle();
  await openMain(c);
  assert.equal(c.$("journal").hidden, false);
  c.$("journal").fire();
  assert.match(c.$("panel").textContent, /<b>保留<\/b>/);
  c.$("panel").find(n => n.tag === "button" && n.textContent.startsWith("最初的决定")).fire();
  assert.equal(c.$("sheet").open, false);
  assert.equal(c.$("turns").children[0].scrolled, "end");
});

test("competition refreshes while the reply is unchanged and never guesses a winner from passing checks", async () => {
  const f = fixture();
  const { sids, jids } = teamReceipt(f);
  const members = sids.map((sid, i) => ({ sid, id: jids[i], name: sid, stage: "候选 " + (i + 1) }));
  f.turns.author = [{ id: jids[0], provider: "claude", answer: "原答复", teamFlow: "competition",
    verification: { state: "passed", exitCode: 0 } }];
  let team = { id: "one", flow: "competition", members };
  const c = client(url => {
    const result = f.serve(url);
    if (url.startsWith("/session?")) result.team = team;
    return result;
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  const refresh = async () => { c.window.fire("online"); await settle(); };
  assert.doesNotMatch($("turns").textContent, /方案比较/);
  Object.assign(team, { passed: 0, explanation: "仍有候选在运行，全部结束后再比较。" });
  await refresh();
  assert.match($("turns").textContent, /0 份有改动且通过验收.*仍有候选在运行/);
  assert.doesNotMatch($("turns").textContent, /优先查看/);
  Object.assign(team, { passed: 2, recommendedID: jids[0], explanation: "改动文件最少。" });
  await refresh();
  assert.match($("turns").textContent, /优先查看 · 候选 1 · author/);
  delete team.recommendedID;
  team.explanation = "起始版本不同或未知，请分别查看改动。";
  await refresh();
  assert.match($("turns").textContent, /起始版本不同/);
  assert.doesNotMatch($("turns").textContent, /优先查看/);
  team.recommendedID = "retired-attempt";
  await refresh();
  assert.doesNotMatch($("turns").textContent, /优先查看/);
  team.recommendedID = jids[1];
  team.flow = "review";
  await refresh();
  assert.doesNotMatch($("turns").textContent, /方案比较|优先查看|起始版本/);
  team = undefined;
  await refresh();
  assert.match($("turns").textContent, /原答复.*验收通过/);
  assert.doesNotMatch($("turns").textContent, /方案比较|优先查看|起始版本/);
});

test("an unconfirmed send says it is waiting for the Mac and re-checks with the same request", async () => {
  const f = fixture();
  f.add("origin");
  const c = client((url) => url === "/send" ? { statusCode: 503, error: "电脑正忙" } : f.serve(url),
    { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  c.type("等电脑确认");
  $("composer").fire("submit");
  await settle();
  assert.match($("dispatch").textContent, /正在等电脑确认/);
  assert.match($("dispatch").textContent, /不会重复发送/);
  findButton($("dispatch"), "重新确认").fire();
  await settle();
  const sends = c.calls.filter(call => call.url === "/send");
  assert.equal(sends.length, 2);
  assert.equal(sends[0].body.requestID, sends[1].body.requestID);
});

test("a rejected send says nothing went out and leaves the text in the box", async () => {
  const f = fixture();
  f.add("origin");
  const c = client((url) => url === "/send" ? { statusCode: 400, error: "项目已被移除" } : f.serve(url),
    { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  c.type("保留这段文字");
  $("composer").fire("submit");
  await settle();
  assert.match($("toast").textContent, /项目已被移除/);
  assert.match($("toast").textContent, /任务没有发出/);
  assert.match($("toast").textContent, /还留在输入框里/);
  assert.equal($("prompt").value, "保留这段文字");
});

test("merge and undo say where the result will appear, and a conflict points back to the Mac", async () => {
  const f = fixture();
  f.add("a");
  const turn = { id: "job", provider: "claude", files: [{ path: "A", plus: 1, minus: 1 }],
    canApply: true, status: "待合并" };
  f.turns.a.push(turn);
  const actions = [];
  const c = client((url, body) => {
    if (url !== "/action") return f.serve(url);
    actions.push(body.action);
    return { ok: true };
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  findButton($("turns"), "合并").fire();
  await settle();
  assert.match($("toast").textContent, /已请求合并到电脑，合并结果会显示在这条任务上/);
  Object.assign(turn, { canApply: false, canUndo: true, status: "已合并到电脑" });
  c.window.fire("online");
  await settle();
  findButton($("turns"), "撤回").fire();
  await settle();
  assert.match($("toast").textContent, /已请求撤回，撤回后会在这条任务上显示结果/);
  // A conflict turn is named as such instead of offering a plain "merge" again.
  Object.assign(turn, { canApply: true, canUndo: false, status: "需要处理冲突" });
  c.window.fire("online");
  await settle();
  assert.match($("turns").textContent, /有冲突的文件需要先在电脑上处理/);
  findButton($("turns"), "重新合并").fire();
  await settle();
  assert.match($("toast").textContent, /有冲突的文件仍要在电脑上处理/);
  assert.deepEqual(actions, ["apply", "undo", "apply"]);
});

test("a dropped connection while watching progress says the Mac task keeps running", async () => {
  const f = fixture();
  f.add("a");
  let down = false;
  const c = client((url) => down ? { statusCode: 503, error: "连不上电脑" } : f.serve(url),
    { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  down = true;
  c.window.fire("online");
  await settle();
  assert.match($("noticeText").textContent, /连不上电脑/);
  assert.match($("noticeText").textContent, /电脑上已开始的任务不受影响/);
});

test("reopening with an unconfirmed message says it will re-check, not resend a second task", async () => {
  const f = fixture();
  f.add("origin");
  const first = client((url) => url === "/send" ? { statusCode: 503, error: "电脑正忙" } : f.serve(url),
    { code: "test-pair" });
  await settle();
  first.$("sessions").children[0].fire();
  await settle();
  first.type("等确认的任务");
  first.$("composer").fire("submit");
  await settle();
  const second = client(() => ({ statusCode: 503, error: "连不上电脑" }),
    { local: first.local, tab: first.tab });
  await settle();
  assert.match(second.$("welcomeBody").textContent, /没收到电脑的确认/);
  assert.match(second.$("welcomeBody").textContent, /不会重复发送/);
});

test("an unavailable agent is not picked and its card says what to fix first", async () => {
  const f = fixture();
  const codex = f.index.providers.find(p => p.id === "codex");
  codex.available = false;
  codex.message = "额度用完了，明早恢复";
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  const before = $("targetText").textContent;
  $("providers").children.find(card => card.textContent.includes("不可用")).fire();
  await settle();
  assert.match($("toast").textContent, /额度用完了，明早恢复/);
  assert.equal($("targetText").textContent, before);
  assert.equal($("send").disabled, true);
});

test("a desktop with basic phone support still declares its custom provider modes", async () => {
  const f = modern();
  f.index.liny2 = false;
  f.index.providers = [{id:"api",title:"本地通用服务",available:true,modes:["ask"],models:[]}];
  f.index.bots = [];
  const c = client(f.serve, {code:"test-pair"});
  await settle();
  const {$} = c;
  $("providers").children[0].fire();
  $("settings").fire();
  const field = $("panel").children.find(row => row.children[0]?.textContent === "工作模式").lastChild;
  assert.deepEqual(field.children.map(n => n.value), ["ask"]);
  assert.equal($("mode").textContent, "问答");
});
