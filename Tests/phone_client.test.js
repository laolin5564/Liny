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
  contains(node) {
    for (let current = node; current; current = current.parent) if (current === this) return true;
    return false;
  }
  get children() { return this.nodes.filter(child => child instanceof Element); }
  get childNodes() { return this.nodes; }
  removeChild(child) {
    if (child instanceof Element) child.remove();
    else this.nodes.splice(this.nodes.lastIndexOf(child), 1);
  }
  get childElementCount() { return this.children.length; }
  get firstChild() {
    return typeof this.nodes[0] === "string"
      ? {
        length: this.nodes[0].length,
        appendData: value => { this.nodes[0] += value; },
        replaceData: (start, count, value) => {
          this.nodes[0] = this.nodes[0].slice(0, start) + value + this.nodes[0].slice(start + count);
        }
      } : this.nodes[0];
  }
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
  after(child) { this.parent.insertBefore(child, this.parent.nodes[this.parent.nodes.indexOf(this) + 1]); }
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
  getBoundingClientRect() { return { top: 0, bottom: 0 }; }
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
function client(respond, { code, local = memory(), tab = memory(), initial = null, screen, legacy = false, android, androidVault, boot, androidComposer } = {}) {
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
      return { ok: status >= 200 && status < 300, status, linySource: "desktop", json: async () => structuredClone(reply) };
    }
  });
  const errors = [];
  const context = {
    document, location, history, window, NodeFilter: { SHOW_TEXT: 4 }, TextEncoder, navigator: window.navigator, URLSearchParams, AbortController, crypto: {
      getRandomValues: data => require("node:crypto").webcrypto.getRandomValues(data),
      // Resolve the real digest on the mock transport's event loop, without
      // racing setImmediate against a thread-pool job.
      subtle: { digest: async (algorithm, bytes) => require("node:crypto").createHash(algorithm).update(bytes).digest() }
    },
    setTimeout: () => 1, clearTimeout: () => {}, requestAnimationFrame: fn => fn(),
    getComputedStyle: () => ({ paddingTop: "12", paddingBottom: "8", lineHeight: "23" }),
    Option: class extends Element { constructor(label, value) { super("option"); this.textContent = label; this.value = value; } },
    console: { error: () => errors.push("unexpected log") }
  };
  context.Element = window.Element = Element;
  const app = android ? android(context)
    : boot ? boot(context, $)
    : androidComposer ? androidComposerAssets(context, nodes, tab)
    : androidVault ? androidRuntime(context, androidVault) : js;
  vm.runInNewContext((legacy ? "Object.hasOwn = undefined;\n" : "") + app,
    context, { filename: android ? "Android/app.js" : "Mobile/app.js" });
  const type = value => { $("prompt").value = value; $("prompt").fire("input"); };
  return { $, type, window, document, local, tab, calls, history, location, errors };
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

// Run the shipped browser bridge without a server. Only the relay hop is fake.
function webRelay(fetch) {
  const window = {};
  vm.runInNewContext(source("bridge.js"), {
    window, crypto: require("node:crypto").webcrypto,
    Headers, Response, TextEncoder, TextDecoder, atob, btoa, fetch
  });
  return window.miniRequest;
}

test("Web relay: routing failures keep the draft and reconcile an accepted task with one read", async () => {
  const f = fixture();
  f.index.receiptLookup = true;
  const token = Buffer.alloc(32, 43).toString("base64url");
  const local = memory([["minicode.token", token]]);
  let requestID, posts = 0, reads = 0;
  const c = client((path, body) => {
    if (path === "/send") {
      posts++;
      requestID = body.requestID;
      f.add("accepted");
      throw Error("lost receipt");
    }
    if (path.startsWith("/receipt?")) {
      assert.equal(path, "/receipt?id=" + requestID);
      reads++;
      return { found: true, requestID, hasImages: false, sids: ["accepted"], jids: ["job"] };
    }
    return f.serve(path);
  }, { local });
  await settle();
  c.type("原任务，等待电脑确认");
  c.$("composer").fire("submit");
  await settle();
  const work = c.tab.getItem("minicode.work");
  assert.ok(work?.includes(requestID));
  const connected = c.window.miniRequest;
  for (const status of [401, 400, 403, 404, 409, 429]) {
    const request = webRelay(async () => new Response(status === 401
      ? '{"error":"配对已失效","linySource":"desktop"}' : "<html>Proxy</html>",
      { status, headers: { "X-Liny-Authenticated": "yes" } }));
    let pending;
    c.window.miniRequest = (...args) => (pending = request(...args));
    c.window.fire("online");
    assert.equal((await pending).status, status, "retain the HTTP status for bridge clients");
    await settle();
    assert.equal(local.getItem("minicode.token"), token, String(status));
    assert.equal(c.tab.getItem("minicode.work"), work);
    assert.equal(c.$("home").hidden, false);
    assert.equal(c.$("prompt").value, "原任务，等待电脑确认");
    assert.match(c.$("noticeText").textContent, /中继/);
    assert.doesNotMatch(c.$("noticeText").textContent, /已失效|已撤销|Proxy/);
    assert.deepEqual({ posts, reads }, { posts: 1, reads: 0 });
  }

  c.window.miniRequest = connected;
  c.window.fire("online");
  await settle();
  assert.deepEqual({ posts, reads }, { posts: 1, reads: 1 });
  assert.equal(c.history.state.sid, "accepted");
  assert.equal(c.$("notice").hidden, true);
});

test("Web relay: an HTTP 409 on send keeps the original request pending", async () => {
  const f = fixture();
  const token = Buffer.alloc(32, 44).toString("base64url");
  const c = client(f.serve, { local: memory([["minicode.token", token]]) });
  await settle();
  const request = webRelay(async () => new Response("busy", { status: 409 }));
  let pending, id;
  c.window.miniRequest = (path, options) => {
    id = JSON.parse(options.body).requestID;
    return pending = request(path, options);
  };
  c.type("等待原始回执");
  c.$("composer").fire("submit");
  await pending;
  await settle();
  assert.match(id, /^[a-f0-9]{32}$/);
  const work = JSON.parse(c.tab.getItem("minicode.work").replace(/^[a-f0-9]{64}:/, ""));
  assert.equal(work[2][0]?.[1].requestID, id);
  assert.match(c.$("noticeText").textContent, /中继繁忙/);
  assert.doesNotMatch(c.$("toast").textContent, /没有发出/);
});

test("Web relay: only a current, verified 401 with an error can retire the pairing", async () => {
  const f = fixture();
  const crypto = require("node:crypto"), key = crypto.randomBytes(32), token = key.toString("base64url");
  const c = client(f.serve, { local: memory([["minicode.token", token]]) });
  await settle();
  c.type("仍属于原电脑的草稿");
  const work = c.tab.getItem("minicode.work");
  const held = Promise.withResolvers();
  let release, pending, body = { error: "设备已移除" };
  const request = webRelay(async (_path, options) => {
    const { channel, id } = JSON.parse(options.body);
    const iv = crypto.randomBytes(12), writer = crypto.createCipheriv("aes-256-gcm", key, iv);
    writer.setAAD(Buffer.from(["minicode1", "out", channel, id].join("|")));
    const packet = Buffer.concat([iv, writer.update(JSON.stringify({ status: 401, body })),
      writer.final(), writer.getAuthTag()]).toString("base64url");
    return new Response(JSON.stringify({ channel, id, packet }));
  });
  c.window.miniRequest = (...args) => (pending = request(...args).then(async response => {
    if (!release) {
      held.resolve();
      await new Promise(resolve => { release = resolve; });
    }
    return response;
  }));
  c.window.fire("online");
  await held.promise;
  c.window.fire("offline");
  release();
  await pending;
  await settle();
  assert.equal(c.local.getItem("minicode.token"), token, "the cancelled read arrived late");
  assert.equal(c.tab.getItem("minicode.work"), work);
  body = {};
  c.window.fire("online");
  await pending;
  await settle();
  assert.equal(c.local.getItem("minicode.token"), token, "malformed reply");
  assert.equal(c.tab.getItem("minicode.work"), work);
  body = { error: "设备已移除" };
  c.window.fire("online");
  await pending;
  await settle();
  assert.equal(c.local.getItem("minicode.token"), null);
  assert.equal(c.tab.getItem("minicode.work"), null);
  assert.match(c.$("welcomeBody").textContent, /配对已失效/);
});

test("Web relay: an old receipt read cannot block reconnection or clear a newer draft", async () => {
  const f = fixture();
  f.index.receiptLookup = true;
  f.add("accepted");
  const held = Promise.withResolvers();
  let reads = 0, writes = 0, requestID;
  const c = client((url, body) => {
    if (url === "/send") {
      writes++;
      requestID = body.requestID;
      throw Error("lost receipt");
    }
    if (url.startsWith("/receipt?")) {
      assert.equal(url, "/receipt?id=" + requestID);
      if (++reads === 1) return held.promise;
      return { requestID, found: true, hasImages: false, sids: ["accepted"], jids: ["accepted-job"] };
    }
    return f.serve(url);
  }, { code: "test-pair" });
  await settle();
  c.type("断网前的任务");
  c.$("composer").fire("submit");
  await settle();
  c.window.fire("online");
  await settle();
  assert.equal(reads, 1);
  c.window.fire("offline");
  c.window.fire("online");
  await settle();
  assert.equal(reads, 2);
  assert.equal(c.history.state.sid, "accepted");
  c.type("刚开始写下一条");
  held.resolve({ statusCode: 401, error: "设备已移除" });
  await settle();
  assert.equal(c.local.getItem("minicode.token"), "test-device");
  assert.equal(c.$("prompt").value, "刚开始写下一条");
  assert.equal(writes, 1);
});

test("Web relay: an old revocation cannot delete the next pairing before the storage event", async () => {
  for (const path of ["/state", "/revoke"]) {
    const f = fixture(), held = Promise.withResolvers();
    let pause = false;
    const c = client(url => pause && url === path ? held.promise : f.serve(url), { code: "test-pair" });
    await settle();
    pause = true;
    if (path === "/state") c.window.fire("online");
    else {
      c.$("connection").fire();
      findButton(c.$("panel"), "断开本机配对").fire();
    }
    assert.equal(c.calls.at(-1).url, path);
    // The second tab has already persisted its credential. The first tab's
    // corresponding storage event is still queued behind this response.
    c.local.setItem("minicode.token", "new-device");
    held.resolve(path === "/state" ? { statusCode: 401, error: "已移除" } : { ok: true });
    await settle();
    assert.equal(c.local.getItem("minicode.token"), "new-device");
    pause = false;
    c.window.fire("storage", { key: "minicode.token", newValue: "new-device" });
    await settle();
    assert.equal(c.calls.at(-1).auth, "Bearer new-device");
  }
});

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
  assert.equal(submissions.length, 1, "a refresh alone cannot send an unconfirmed task");
  findButton(d.$("dispatch"), "按原编号重试").fire();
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

test("polling a long transcript preserves history, completed markdown and the reader's position", async () => {
  const f = fixture();
  f.add("stream");
  const history = Array.from({ length: 120 }, (_, i) => ({
    id: "j" + i, provider: "codex", prompt: "任务 " + i, answer: "内容 " + i, files: [{ path: "story.md", plus: 1, minus: 0 }]
  }));
  const live = { id: "now", provider: "codex", running: true,
    answer: "# 标题\r\n```js\r\nconst ok = true\r\n```\r\n**未完成" };
  f.turns.stream.push(...history, live);
  const { $, window } = client(f.serve, { local: memory([["minicode.token", "test-device"]]), initial: { sid: "stream" } });
  await settle();
  const view = $("main"), rows = $("turns");
  const initial = rows.children;
  const article = rows.lastChild, snippet = article.find(n => n.tag === "pre");
  snippet.scrollLeft = 72;
  Object.assign(view, { scrollHeight: 12200, clientHeight: 500, scrollTop: 5030 });
  view.getBoundingClientRect = () => ({ top: 30 });
  for (const [i, row] of initial.entries()) row.getBoundingClientRect = () => {
    const top = 30 + 100 * i - view.scrollTop + (i > 0 && rows.children[0].textContent.includes("上方新增") ? 60 : 0);
    return { top, bottom: top + 100 };
  };
  view.fire("scroll");
  const poll = async () => { window.fire("online"); await settle(); };
  // Swift dictionaries do not guarantee a stable field order between polls.
  f.turns.stream = history.map(turn => ({ files: [{ minus: 0, plus: 1, path: "story.md" }],
    answer: turn.answer, prompt: turn.prompt, provider: turn.provider, id: turn.id })).concat(live);
  live.answer += "**\n新段落";
  await poll();
  assert.ok(initial.every((row, i) => rows.children[i] === row));
  assert.ok(rows.lastChild.find(n => n.tag === "pre") === snippet);
  assert.equal(snippet.scrollLeft, 72);
  assert.equal(article.find(n => n.tag === "strong").textContent, "未完成");
  assert.equal(view.scrollTop, 5030);
  assert.equal($("latest").hidden, false);
  let copied;
  window.navigator.clipboard = { writeText: async text => { copied = text; } };
  await findButton(article, "复制回复").fire();
  assert.equal(copied, live.answer);
  f.turns.stream[0].answer += "\n上方新增两行\n说明";
  live.answer += "\n```txt\n<em>文本";
  await poll();
  assert.equal(view.scrollTop, 5090);
  assert.equal(rows.children[50].getBoundingClientRect().top, 0);
  assert.ok(rows.lastChild.find(n => n.tag === "pre") === snippet);
  assert.equal(article.find(n => n.tag === "em"), undefined);
  const openCode = article.find(n => n.className === "snippet" && n.textContent.includes("<em>"));
  openCode.lastChild.scrollLeft = 34;
  live.answer += "续写\n```\n结束";
  await poll();
  assert.match(article.textContent, /<em>文本续写结束/);
  assert.ok(article.find(n => n === openCode));
  assert.equal(openCode.lastChild.scrollLeft, 34);
  await findButton(openCode, "复制代码").fire();
  assert.equal(copied, "<em>文本续写");
  $("latest").fire();
  assert.equal($("latest").hidden, true);
  view.scrollHeight += 100;
  live.answer = "更正后的内容";
  await poll();
  assert.equal(view.scrollTop, view.scrollHeight);
  assert.equal(rows.lastChild.find(n => n.className === "answer").textContent, live.answer);
});

test("streaming long and tilde fences keeps code scrolling, copy boundaries and following prose", async () => {
  const f = fixture();
  f.add("fences");
  const code = "```js\nx\n```\n~~~~\n````tail";
  const live = { id: "j", provider: "codex", running: true, answer: "````markdown\r\n" + code + "\r\n```" };
  f.turns.fences.push(live);
  const { $, window } = client(f.serve, { local: memory([["minicode.token", "test-device"]]), initial: { sid: "fences" } });
  let copied;
  window.navigator.clipboard = { writeText: async text => { copied = text; } };
  await settle();
  const answer = () => $("turns").find(n => n.className === "answer");
  const first = answer().children[0];
  assert.equal(first.children[0].textContent, "markdown");
  assert.equal(first.lastChild.textContent, code + "\n```");
  first.lastChild.scrollLeft = 52;
  live.answer += "`";
  window.fire("online");
  await settle();
  assert.equal(first.lastChild.textContent, code);
  live.answer += "` \t\r\n# 后文\r\n~~~txt\n内容";
  window.fire("online");
  await settle();
  assert.ok(answer().children[0] === first);
  assert.equal(first.lastChild.scrollLeft, 52);
  await findButton(first, "复制代码").fire();
  assert.equal(copied, code);
  assert.equal(answer().find(n => n.tag === "h3").textContent, "后文");
  const second = answer().lastChild;
  assert.equal(second.lastChild.textContent, "内容");
  second.lastChild.scrollLeft = 36;
  live.answer += "\n```\n~~~\n**结束**";
  live.running = false;
  window.fire("online");
  await settle();
  assert.ok(answer().find(n => n === second));
  assert.equal(second.lastChild.scrollLeft, 36);
  await findButton(second, "复制代码").fire();
  assert.equal(copied, "内容\n```");
  assert.equal(answer().find(n => n.tag === "strong").textContent, "结束");
});

test("ordered answer steps stream in place, keeping member controls and copying the latest text", async () => {
  const f = fixture();
  f.add("steps");
  f.index.liny2 = true;
  const live = { id: "j", running: true, provider: "codex", steps: [
    { id: "p", kind: "text", body: "开头" },
    { id: "m", kind: "subagent", provider: "claude", memberID: "m", state: "busy", detail: "处理中" },
    { id: "q", kind: "text", body: "末段" }
  ] };
  f.turns.steps.push(live);
  const { $, window } = client(f.serve, { local: memory([["minicode.token", "test-device"]]), initial: { sid: "steps" } });
  await settle();
  const article = $("turns").lastChild;
  const member = article.find(n => n.className === "member-head");
  member.fire();
  live.steps[2].body += "继续";
  window.fire("online");
  await settle();
  assert.ok($("turns").lastChild.find(n => n.className === "member-head") === member);
  assert.equal(member.getAttribute("aria-expanded"), "true");
  assert.match(article.textContent, /开头.*处理中.*末段继续/s);
  let copied;
  window.navigator.clipboard = { writeText: async text => { copied = text; } };
  await findButton(article, "复制回复").fire();
  assert.equal(copied, "开头\n\n末段继续");
  live.steps[1].detail = "工作完成";
  live.running = false;
  window.fire("online");
  await settle();
  assert.match($("turns").textContent, /工作完成/);
  assert.doesNotMatch($("turns").textContent, /处理中/);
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

test("the old phone pairing cannot unlock a new in-flight send on the shared home route", async () => {
  const f = fixture(), pending = [];
  const c = client((url, body) => {
    if (url === "/send") return new Promise(resolve => pending.push(resolve));
    if (url === "/pair" && body.code === "second-pair") return { token: "second-device" };
    return f.serve(url);
  }, { code: "test-pair" });
  await settle();
  c.type("旧任务");
  c.$("composer").fire("submit");
  c.location.hash = "#pair=second-pair";
  c.window.fire("hashchange");
  await settle();
  c.type("新任务");
  c.$("composer").fire("submit");
  assert.equal(pending.length, 2);
  pending[0]({ sids: ["old"] });
  await settle();
  await refresh(c);
  assert.equal(pending.length, 2);
  assert.equal(c.$("prompt").value, "新任务");
  assert.equal(c.$("send").disabled, true);
  f.add("new");
  pending[1]({ sids: ["new"] });
  await settle();
  assert.equal(c.history.state.sid, "new");
});

test("a late receipt consumes only the submitted text, even if blur committed more input before switching tabs", async () => {
  const f = fixture();
  f.add("origin");
  f.add("other");
  let accept;
  const c = client(url => url === "/send" ? new Promise(resolve => { accept = resolve; }) : f.serve(url),
    { code: "test-pair" });
  await settle();
  const { $ } = c;
  const open = async sid => {
    $("sessions").children.find(row => row.rowKey === sid).fire();
    await settle();
  };
  await open("origin");
  c.type("已发内容");
  $("prompt").blur = () => {
    $("prompt").blur = () => {};
    c.type("输入法刚提交的文字");
  };
  $("composer").fire("submit");
  $("back").fire();
  await open("other");
  c.type("另一段草稿");
  accept({ sids: ["origin"], jids: ["j1"] });
  await settle();
  assert.equal($("prompt").value, "另一段草稿");
  $("back").fire();
  await open("origin");
  assert.equal($("prompt").value, "输入法刚提交的文字");
  assert.equal($("prompt").readOnly, false);
  assert.deepEqual(c.calls.filter(row => row.url === "/send").map(row => row.body.prompt), ["已发内容"]);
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

test("settings restores the keyboard opener with native and fallback dialogs", async () => {
  for (const legacy of [false, true]) {
    const { $, document } = client(fixture().serve, { code: "test-pair", legacy });
    await settle();
    const opener = $("settings"), close = $("close"), sheet = $("sheet");
    opener.focus = () => { document.activeElement = opener; };
    opener.blur = () => { document.activeElement = null; };
    close.focus = () => {
      assert.equal($("shell").getAttribute("aria-hidden"), undefined);
      document.activeElement = close;
    };
    if (!legacy) {
      // Native dialog captures the active element at showModal time.
      sheet.showModal = () => {
        sheet.open = true;
        const previous = document.activeElement;
        close.focus();
        sheet.close = () => { sheet.open = false; previous?.focus(); };
      };
    }
    opener.focus();
    opener.fire();
    assert.equal(document.activeElement, close);
    if (legacy) document.fire("keydown", { key: "Escape" });
    else sheet.fire("cancel");
    assert.equal(document.activeElement, opener);
  }
});

test("visible-height policy handles small phones, landscape keyboards and desktop widths", async () => {
  const css = source("app.css");
  assert.match(css, /\.row > \.info \{[^}]*grid-template-columns: minmax\(0, 1fr\)/);
  assert.match(css, /#shell\.tight #extras button\[aria-pressed="false"\] \{[^}]*min-width: 44px/);
  assert.match(css, /\.field > span \{[^}]*min-width: 0;[^}]*overflow-wrap: anywhere/);
  assert.match(css, /\.field\.choice \{[^}]*flex-wrap: wrap/);
  assert.match(css, /#shell\.compact \.controls \{ display: contents/);
  assert.match(css, /#shell\.compact #dock \{\s*flex: 0 1 auto; min-height: 0; overflow-y: auto/);
  assert.match(css, /max-width: 760px/);
  assert.match(css, /#send \{\s*width: 48px; height: 48px/);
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
    const editorSpace = inlineSpace - (visible < 220 ? 44 : 0);
    if (visible < 430) assert.ok(editorSpace * .69 - 48 - 12 >= 138);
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
    assert.equal(submissions.length, 1, "a refresh alone cannot send an unconfirmed task");
    findButton(after.$("dispatch"), "按原编号重试").fire();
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

test("a code hit that starts in view but ends beyond the edge scrolls horizontally", async () => {
  const f = modern();
  f.turns.main.push({ id: "wide", prompt: "示例", answer: "```txt\nİ path/to/file\n```", provider: "codex" });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $, document } = c;
  const row = $("turns").lastChild, answer = row.find(node => node.className === "answer");
  const pre = { scrollLeft: 0, getBoundingClientRect: () => ({ left: 0, right: 320 }) };
  answer.querySelector = selector => selector === "pre" ? pre : null;
  const text = { data: "İ path/to/file", parentElement: { closest: () => pre } };
  document.createTreeWalker = () => {
    const nodes = [{ data: answer.textContent.slice(0, -text.data.length) }, text];
    return { nextNode: () => nodes.shift() };
  };
  document.createRange = () => ({
    setStart(node, offset) { assert.equal(node, text); assert.equal(offset, 2); },
    setEnd(node, offset) { assert.equal(node, text); assert.equal(offset, text.data.length); },
    getClientRects() { return [{ left: 280, right: 390, height: 18 }]; }
  });
  $("findTurn").fire();
  $("turnQuery").value = "path/to/file";
  $("turnQuery").fire("input");
  assert.equal(pre.scrollLeft, 266);
});

test("thread search counts occurrences, respects composition and can reveal folded member replies", async () => {
  const f = modern();
  f.turns.main.push(
    { id: "a", prompt: "Needle Needle", answer: "**NEEDLE**", provider: "codex" },
    crewTurn({ id: "b" }),
    { id: "c", provider: "codex", files: [{ path: "Sources/Needle.swift", plus: 2, minus: 0 }] });
  addQuestion(f, { sid: "main", jid: "d" });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $ } = c, rows = $("turns").children, query = $("turnQuery");
  const type = value => { query.value = value; query.fire("input"); };
  const count = () => $("turnCount").textContent;
  const marked = () => rows.filter(row => row.classList.contains("find-current")).map(row => row.rowKey);
  const requests = c.calls.length;
  c.type("保留草稿");
  const work = c.tab.getItem("minicode.work");
  $("findTurn").fire();
  assert.equal($("turnSearch").hidden, false);
  assert.equal($("findTurn").getAttribute("aria-expanded"), "true");
  assert.equal($("turnNext").disabled, true);
  type("  needle ");
  assert.equal(count(), "1/4");
  assert.deepEqual(marked(), ["a"]);
  $("turnPrevious").fire();
  assert.deepEqual(marked(), ["c"]);
  assert.equal(rows[2].scrolled, "start");
  $("turnNext").fire();
  query.fire("keydown", { key: "Enter" });
  assert.equal(count(), "2/4");
  assert.deepEqual(marked(), ["a"]);
  query.fire("keydown", { key: "Enter", shiftKey: true });
  assert.equal(count(), "1/4");
  query.fire("compositionstart");
  type("zhong");
  query.fire("keydown", { key: "Enter", isComposing: true });
  assert.equal(count(), "1/4");
  query.value = "中文";
  query.fire("compositionend");
  assert.deepEqual(marked(), ["b"]);
  for (const term of ["主持人随后", "实现编辑器", "同一文件"]) {
    type(term);
    assert.deepEqual(marked(), ["b"]);
  }
  type("选哪个版本");
  assert.deepEqual(marked(), ["d"]);
  type("查不到的关键词");
  assert.match(count(), /无匹配|没有匹配|未找到/);
  assert.equal($("turnNext").disabled, true);
  const head = rows[1].find(n => n.className === "member-head");
  type("<img src=x>");
  assert.equal(count(), "1/1");
  assert.equal(head.getAttribute("aria-expanded"), "true");
  assert.equal(rows[1].find(n => n.tag === "img"), undefined);
  head.fire();
  assert.equal(count(), "1/1");
  assert.equal(head.getAttribute("aria-expanded"), "false");
  $("turnNext").fire();
  assert.equal(head.getAttribute("aria-expanded"), "true");
  type("Sources/Needle.swift");
  assert.deepEqual(marked(), ["c"]);
  type("needle");
  assert.deepEqual(marked(), ["a"]);
  type("Ｓｏｕｒｃｅｓ／Ｎｅｅｄｌｅ．ｓｗｉｆｔ");
  assert.deepEqual(marked(), ["c"]);
  type(" ");
  assert.equal(count(), "");
  assert.deepEqual(marked(), []);
  query.fire("keydown", { key: "Escape" });
  assert.equal($("turnSearch").hidden, true);
  assert.equal($("prompt").value, "保留草稿");
  assert.equal(c.tab.getItem("minicode.work"), work);
  assert.equal(c.calls.length, requests);
  assert.ok(rows.every((row, i) => $("turns").children[i] === row));
});

test("thread search jumps to each exact occurrence within one answer and wraps in both directions", async () => {
  const f = modern(), answer = "İ🙂 甲定位，乙定位，丙定位";
  f.turns.main.push({ id: "one-answer", provider: "codex", answer });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $, document } = c, row = $("turns").lastChild;
  // Make the row taller than the viewport. Verify actual UTF-16 ranges, not just a changing counter.
  Object.assign($("main"), { clientHeight: 240, scrollHeight: 1200 });
  row.getBoundingClientRect = () => ({ top: 0, bottom: 1000, height: 1000 });
  const ranges = [];
  document.createTreeWalker = root => {
    const nodes = [{ data: root.textContent, parentElement: { closest: () => null } }];
    return { nextNode: () => nodes.shift() };
  };
  document.createRange = () => ({
    setStart(node, start) { assert.equal(node.data, answer); this.start = start; },
    setEnd(node, end) { assert.equal(node.data.slice(this.start, end), "定位"); this.end = end; },
    getClientRects() {
      ranges.push([this.start, this.end]);
      return [{ top: 340, height: 20 }];
    }
  });
  $("findTurn").fire();
  $("turnQuery").value = "定位";
  $("turnQuery").fire("input");
  const hits = [...answer.matchAll(/定位/g)].map(m => [m.index, m.index + m[0].length]);
  for (const [action, index] of [[null, 0], ["turnNext", 1], ["turnNext", 2], ["turnNext", 0], ["turnPrevious", 2]]) {
    if (action) $(action).fire();
    assert.equal($("turnCount").textContent, (index + 1) + "/3");
    assert.deepEqual(ranges.shift(), hits[index]);
  }
  assert.deepEqual(ranges, []);
  assert.equal(row.find(node => node.className === "answer").textContent, answer);
});

test("thread search preserves the second occurrence during append and equal-length tail revisions", async () => {
  const f = modern(), tail = { id: "tail", prompt: "最新问题", provider: "codex", answer: "甲复查，乙复查" };
  f.turns.main.push({ id: "history", provider: "codex", answer: "已完成" }, tail);
  const c = streamingClient(f);
  await settle();
  await openMain(c);
  const { $ } = c, row = $("turns").lastChild;
  $("findTurn").fire();
  $("turnQuery").value = "复查";
  $("turnQuery").fire("input");
  $("turnNext").fire();
  assert.equal($("turnCount").textContent, "2/2");
  row.scrolled = null;
  for (const [suffix, count] of [["，丙复查", "2/3"], ["，丙通过", "2/2"]]) {
    tail.answer = "甲复查，乙复查" + suffix;
    await refresh(c);
    assert.equal($("turnCount").textContent, count);
    assert.equal($("turns").lastChild, row);
    assert.equal(row.scrolled, null);
  }
  $("turnNext").fire();
  assert.equal($("turnCount").textContent, "1/2");
});

test("thread search finds both member originals, preserves manual expansion and closes temporary cards", async () => {
  const f = modern(), t = crewTurn();
  t.steps[1].detail = "甲方核对，复核后再核对";
  Object.assign(t.steps[2], { provider: "codex", state: "ok", detail: "乙方核对 **最终输出**" });
  f.turns.main.push(t);
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $ } = c, requests = c.calls.length;
  const [first, second] = $("turns").lastChild.children.filter(n => n.className === "member-card");
  const head = card => card.find(n => n.className === "member-head");
  const body = card => card.find(n => n.className === "member-body");
  head(first).fire();
  assert.equal(body(second).hidden, true);
  $("findTurn").fire();
  $("turnQuery").value = "核对";
  $("turnQuery").fire("input");
  assert.equal($("turnCount").textContent, "1/3");
  $("turnNext").fire();
  assert.equal($("turnCount").textContent, "2/3");
  $("turnNext").fire();
  assert.equal($("turnCount").textContent, "3/3");
  assert.equal(body(second).hidden, false);
  assert.equal(head(second).getAttribute("aria-expanded"), "true");
  let copied;
  c.window.navigator.clipboard = { writeText: async value => { copied = value; } };
  await findButton(body(second), "复制成员答复").fire();
  assert.equal(copied, t.steps[2].detail);
  $("back").fire();
  assert.equal($("turnSearch").hidden, true);
  assert.equal($("thread").hidden, false);
  assert.equal(body(first).hidden, false);
  assert.equal(body(second).hidden, true);
  assert.equal(head(second).getAttribute("aria-expanded"), "false");
  assert.equal(c.calls.length, requests);
});

test("thread search isolates same-title conversations across projects even with repeated turn and member IDs", async () => {
  const f = modern(), title = "同名复核";
  f.index.projects[0].name = "甲项目";
  f.index.projects.push({ id: "p2", name: "乙项目" });
  f.index.sessions[0].title = title;
  f.add("other", "claude", title).pid = "p2";
  for (const [sid, label] of [["main", "甲"], ["other", "乙"]]) {
    const t = crewTurn({ prompt: label + "项目正文" });
    t.steps[1].detail = label + "项目原答";
    f.turns[sid].push(t);
  }
  let delayMain = false, releaseMain;
  const c = client(url => {
    const reply = f.serve(url);
    if (!delayMain || reply.session?.id !== "main") return reply;
    delayMain = false;
    return new Promise(resolve => {
      releaseMain = () => resolve({ ...reply, turns: [{ id: hex("a"), provider: "claude", answer: "甲项目迟到的正文" }] });
    });
  }, { code: "test-pair" });
  await settle();
  const { $ } = c;
  const enter = async (sid, project) => {
    const row = $("sessions").children.find(n => n.textContent.includes(project) && n.textContent.includes(title));
    assert.equal(row.rowKey, sid);
    row.fire();
    await settle();
    assert.equal(c.history.state.sid, sid);
    assert.equal($("subject").textContent, title);
    assert.ok($("subtitle").textContent.includes(project));
    assert.equal($("turnSearch").hidden, true);
    assert.equal($("turnQuery").value, "");
    assert.equal($("turnCount").textContent, "");
    assert.equal($("turns").lastChild.classList.contains("find-current"), false);
  };
  const query = value => { $("turnQuery").value = value; $("turnQuery").fire("input"); };
  const member = () => $("turns").find(n => n.className === "member-body");
  await enter("main", "甲项目");
  c.type("留给甲的草稿");
  $("turns").find(n => n.className === "member-head").fire();
  $("findTurn").fire();
  query("甲项目原答");
  assert.equal($("turnCount").textContent, "1/1");
  delayMain = true;
  c.window.fire("online");
  await settle();
  assert.equal(typeof releaseMain, "function");
  c.history.back(); // Direct navigation while search is active must also clear its state.
  const other = enter("other", "乙项目");
  releaseMain(); // Deliver the stale response only after switching routes.
  await other;
  assert.equal($("prompt").value, "");
  assert.equal(member().hidden, true, "甲项目展开的成员不应在乙项目自动展开");
  c.type("留给乙的草稿");
  $("findTurn").fire();
  query("甲项目原答");
  assert.equal($("turnNext").disabled, true);
  assert.doesNotMatch($("turns").textContent, /甲项目/);
  query("乙项目正文");
  assert.equal($("turnCount").textContent, "1/1");
  $("back").fire();
  $("back").fire();
  await settle();
  await enter("main", "甲项目");
  assert.equal($("prompt").value, "留给甲的草稿");
  assert.doesNotMatch($("turns").textContent, /乙项目/);
  assert.deepEqual(c.calls.filter(r => r.url.startsWith("/session?")).map(r =>
    new URLSearchParams(r.url.split("?")[1]).get("id")), ["main", "main", "other", "main"]);
  assert.equal(c.calls.filter(r => r.body && r.url !== "/pair").length, 0);
  assert.deepEqual(c.errors, []);
});

test("thread search defers an inbox jump until search closes even when the thread arrives late", async () => {
  const f = fixture(), q = addQuestion(f);
  f.turns[q.sid].push({ id: "later", provider: "codex", prompt: "另一项任务" });
  const { $ } = client(f.serve, { code: "test-pair" });
  await settle();
  Object.assign($("main"), { scrollHeight: 900, clientHeight: 200 });
  findButton($("questions"), "查看原对话").fire();
  $("findTurn").fire();
  $("turnQuery").value = "另一项";
  $("turnQuery").fire("input");
  await settle();
  const [source, match] = $("turns").children;
  assert.equal(match.scrolled, "start");
  assert.equal(source.find(n => n.scrolled)?.scrolled, undefined);
  assert.equal($("latest").hidden, true);
  $("turnClose").fire();
  assert.equal(source.find(n => n.scrolled)?.scrolled, "center");
  assert.equal($("latest").hidden, false);
});

test("a follow-up from a search result reveals the compact composer before focusing it", async () => {
  const f = modern();
  f.turns.main.push(crewTurn());
  const c = client(f.serve, { code: "test-pair", screen: { width: 320, height: 568, visible: 260 } });
  await settle();
  await openMain(c);
  const { $ } = c, view = $("main");
  Object.assign(view, { scrollHeight: 900, clientHeight: 200, scrollTop: 345 });
  view.fire("scroll");
  c.type("保留草稿");
  $("findTurn").fire();
  $("turnQuery").value = "实现编辑器";
  $("turnQuery").fire("input");
  view.scrollTop = 0;
  let focused = false;
  $("prompt").focus = () => { focused = !$("shell").classList.contains("finding"); };
  findButton($("turns"), "定向追问").fire();
  assert.ok(focused);
  assert.equal($("turnSearch").hidden, true);
  assert.equal($("prompt").value, "保留草稿");
  assert.equal($("crewOption").textContent, "追问 Codex");
  assert.equal(view.scrollTop, 345);
});

test("thread search keeps streamed matches and idle tags, then restores the original reading anchor", async () => {
  const f = modern();
  let tag = hex("a");
  f.turns.main.push(...["有匹配", "原位置", "末尾匹配"].map((body, i) =>
    ({ id: "j" + i, provider: "codex", steps: [{ kind: "text", body }] })));
  const c = client(url => {
    if (!url.startsWith("/session?")) return f.serve(url);
    if (url.endsWith("&knownTurns=" + tag)) return { session: f.index.sessions[0], turnsTag: tag, turnsUnchanged: true };
    return { ...f.serve(url), turnsTag: tag };
  }, { code: "test-pair", screen: { width: 320, height: 568 } });
  await settle();
  await openMain(c);
  const { $ } = c, host = $("turns"), rows = host.children, view = $("main");
  Object.assign(view, { scrollHeight: 900, clientHeight: 200, scrollTop: 345 });
  view.getBoundingClientRect = () => ({ top: $("turnSearch").hidden ? 56 : 114 });
  for (const [i, row] of rows.entries()) row.getBoundingClientRect = () => {
    const extra = rows[0].textContent.includes("变高") ? 60 : 0;
    const top = view.getBoundingClientRect().top + 300 * i + (i ? extra : 0) - view.scrollTop;
    return { top, bottom: top + 300 + (i ? 0 : extra) };
  };
  view.fire("scroll");
  $("findTurn").fire();
  $("turnQuery").value = "匹配";
  $("turnQuery").fire("input");
  $("turnNext").fire();
  rows[2].scrolled = null;
  view.scrollTop = 690;
  view.fire("scroll");
  c.window.visualViewport.height = 260;
  c.window.visualViewport.fire("resize");
  assert.equal(view.scrollTop, 690);
  let reads = 0;
  Object.defineProperty(host, "children", { get() { reads++; return this.nodes.filter(n => n instanceof Element); } });
  await refresh(c);
  assert.equal(reads, 0);
  tag = hex("b");
  f.turns.main[0].steps[0].body += "变高";
  f.turns.main[1].steps[0].body += "增加匹配";
  await refresh(c);
  assert.equal($("turnCount").textContent, "3/3");
  assert.equal(rows[2].scrolled, null);
  assert.ok(rows.every((row, i) => host.children[i] === row));
  $("turnClose").fire();
  assert.equal(view.scrollTop, 405);
  assert.equal($("latest").hidden, false);
  assert.equal(rows[2].classList.contains("find-current"), false);
  $("latest").fire();
  $("findTurn").fire();
  $("turnQuery").value = "原位置";
  $("turnQuery").fire("input");
  view.scrollTop = 360;
  view.scrollHeight += 100;
  $("back").fire(); // Also used by the Android back bridge.
  assert.equal($("thread").hidden, false);
  assert.equal($("turnSearch").hidden, true);
  assert.equal(view.scrollTop, view.scrollHeight);
});

test("legacy thread search remains local across disconnects and clears on navigation or re-pairing", async () => {
  const f = fixture();
  f.add("main");
  f.turns.main.push({ id: "j", provider: "claude", answer: "旧版回复", activity: "正在处理" });
  const c = client(f.serve, { code: "test-pair", legacy: true });
  await settle();
  const { $ } = c;
  $("find").fire();
  $("query").value = "main";
  $("query").fire("input");
  for (const term of ["旧版回复", "正在处理"]) {
    await openMain(c);
    $("findTurn").fire();
    $("turnQuery").value = term;
    $("turnQuery").fire("input");
    c.window.fire("offline");
    assert.equal($("turnCount").textContent, "1/1");
    assert.equal($("notice").hidden, false);
    if (term === "旧版回复") {
      c.history.back();
      assert.equal($("query").value, "main");
    } else c.window.fire("storage", { key: "minicode.token", newValue: null });
    await settle();
    assert.equal($("turnSearch").hidden, true);
    assert.equal($("turnQuery").value, "");
    assert.equal($("turnCount").textContent, "");
  }
});

test("provider deltas keep a live inbox, recover from stale tags and survive a downgrade", async () => {
  const f = modern();
  let tag = hex("a"), reply;
  const c = client(url => {
    if (url === "/state") return { ...f.index, providersTag: tag };
    if (url.startsWith("/state?knownProviders=")) return reply || { ...f.index,
      providersTag: tag, providers: [], providersUnchanged: true };
    return f.serve(url);
  }, { code: "test-pair" });
  await settle();
  f.index.sessions[0].title = "更新的标题";
  await refresh(c);
  assert.equal(c.calls.at(-1).url, "/state?knownProviders=" + tag);
  assert.match(c.$("sessions").textContent, /更新的标题/);
  assert.equal(c.$("providers").childElementCount, 4);
  f.index.providers.pop();
  tag = hex("b");
  await refresh(c);
  assert.deepEqual(c.calls.slice(-2).map(r => r.url), ["/state?knownProviders=" + hex("a"), "/state"]);
  assert.equal(c.$("providers").childElementCount, 3);
  for (const broken of [{ providers: null }, { providers: f.index.providers }, { providersUnchanged: "true" },
    { sessions: null }, { projects: null }, { bots: null }, { providersUnchanged: false, bots: null },
    { statusCode: 400, error: "未知参数" }]) {
    reply = { ...f.index, providers: [], providersTag: tag, providersUnchanged: true, ...broken };
    await refresh(c);
    assert.deepEqual(c.calls.slice(-2).map(r => r.url), ["/state?knownProviders=" + tag, "/state"]);
    assert.equal(c.$("providers").childElementCount, 3);
  }
  reply = { ...f.index, providers: [f.index.providers[0]] };
  await refresh(c);
  assert.equal(c.$("providers").childElementCount, 1);
  await refresh(c);
  assert.equal(c.calls.at(-1).url, "/state");
});

test("tagged history skips idle row work but keeps live session, team, journal and questions", async () => {
  const f = modern(), session = f.index.sessions[0], path = "/session?id=main&details=1";
  const team = { id: "group", flow: "competition", members: [{ id: "job", sid: "main" }] };
  session.groupID = team.id;
  f.turns.main.push({ id: "job", provider: "codex", steps: [{ kind: "text", body: "原答复" }], canApply: true });
  let tag = hex("a"), journal;
  const c = client(url => {
    if (url === "/action") return { ok: true };
    if (!url.startsWith("/session?")) return f.serve(url);
    const history = url === path + "&knownTurns=" + tag ? { turnsUnchanged: true } : { turns: f.turns.main };
    return { session, team, journal, turnsTag: tag, ...history };
  }, { code: "test-pair" });
  await settle();
  await openMain(c);
  assert.equal(c.calls.at(-1).url, path);
  const { $ } = c, rows = $("turns");
  let reads = 0;
  Object.defineProperty(rows, "children", { get() { reads++; return this.nodes.filter(n => n instanceof Element); } });
  session.title = "新标题";
  journal = { summary: "新进度", sources: ["job"] };
  await refresh(c);
  assert.equal(c.calls.at(-1).url, path + "&knownTurns=" + tag);
  assert.equal(reads, 0);
  assert.equal($("subject").textContent, "新标题");
  $("journal").fire();
  assert.match($("panel").textContent, /新进度/);
  findButton($("panel"), "本轮任务").fire();
  assert.equal(rows.lastChild.scrolled, "end");
  team.explanation = "正在比较";
  f.index.questions = [{ id: "q", jid: "job", sid: "main", kind: "clarification", title: "待确认" }];
  await refresh(c);
  assert.match(rows.textContent, /原答复.*待确认.*正在比较/);
  f.index.questions = [];
  delete team.explanation;
  journal = undefined;
  await refresh(c);
  assert.doesNotMatch(rows.textContent, /待确认|正在比较/);
  assert.equal($("journal").hidden, true);
  const action = findButton(rows, "合并").fire();
  assert.match(rows.textContent, /正在合并/);
  await action;
  await settle();
  assert.equal(findButton(rows, "合并").disabled, false);
  tag = hex("b");
  f.turns.main[0].steps[0].body = "更新后的答复";
  await refresh(c);
  assert.equal(c.calls.at(-1).url, path + "&knownTurns=" + hex("a"));
  assert.match(rows.textContent, /更新后的答复/);
  await refresh(c);
  assert.equal(c.calls.at(-1).url, path + "&knownTurns=" + tag);
});

test("tagged turns reuse counts while the host changes the active task and question source", async () => {
  const f = modern(), session = f.index.sessions[0];
  let tag = hex("a");
  f.turns.main.push(
    { id: "a", provider: "codex", running: true, phase: "queued", activity: "准备检查" },
    { id: "b", provider: "codex", running: true, phase: "run", activity: "运行测试", questions: [
      { jid: "b", sid: "main", id: "choice", kind: "clarification", title: "选择环境" },
      { jid: "b", sid: "other", id: "other", kind: "clarification", title: "其他问题" }
    ] });
  const c = client(url => {
    if (!url.startsWith("/session?")) return f.serve(url);
    const history = url.endsWith("knownTurns=" + tag) ? { turnsUnchanged: true } : { turns: f.turns.main };
    return { session, turnsTag: tag, ...history };
  }, { code: "test-pair" });
  await settle();
  await openMain(c);
  assert.match(c.$("progress").textContent, /2 条任务 · 运行测试/);
  assert.match(c.$("turns").textContent, /选择环境/);
  assert.doesNotMatch(c.$("turns").textContent, /其他问题/);
  session.activeID = "a";
  f.index.questions = [];
  await refresh(c);
  assert.match(c.$("progress").textContent, /准备检查/);
  assert.doesNotMatch(c.$("turns").textContent, /选择环境/);
  session.activeID = "missing";
  await refresh(c);
  assert.match(c.$("progress").textContent, /运行测试/);
  tag = hex("b");
  f.turns.main.length = 0;
  await refresh(c);
  assert.equal(c.$("progress").hidden, true);
  assert.equal(c.$("turns").childElementCount, 0);
});

test("a streaming tail replaces one turn, keeps history and recovers once from an unrelated prefix", async () => {
  const f = modern(), full = "/session?id=main&details=1", prefixTag = hex("f");
  f.turns.main.push({ id: "a", provider: "codex", answer: "历史答复" },
    { id: "b", provider: "codex", answer: "原答复" });
  let version = hex("a"), next;
  const session = f.index.sessions[0];
  const c = client(url => {
    if (url === full) return { ...f.serve(url), turnsTag: version, prefixTag };
    if (url.startsWith(full + "&knownTurns=")) return next;
    return f.serve(url);
  }, { code: "test-pair" });
  await settle();
  await openMain(c);
  const rows = c.$("turns"), original = rows.children[0];
  const delta = v => full + "&knownTurns=" + v + "&knownPrefix=" + prefixTag;
  const lastTurn = { id: "b", prompt: "当前问题", provider: "codex", answer: "更新答复" };
  next = { session, turnsTag: hex("b"), prefixTag, turnCount: 2, lastTurn };
  await refresh(c);
  assert.equal(c.calls.at(-1).url, delta(version));
  assert.equal(rows.children[0], original);
  assert.match(rows.textContent, /历史答复/);
  assert.match(rows.textContent, /更新答复/);
  assert.doesNotMatch(rows.textContent, /原答复/);
  version = hex("b");
  next = { session, turnsTag: version, turnsUnchanged: true };
  await refresh(c);
  assert.equal(c.calls.at(-1).url, delta(version));
  assert.match(rows.textContent, /更新答复/);
  f.turns.main[1].answer = "完整同步";
  for (const broken of [{ prefixTag: hex("0") }, { turnCount: 1 }, { turnsTag: version }, { turns: [] },
    { turnsUnchanged: true }, { lastTurn: { ...lastTurn, id: "wrong", answer: "串线" } },
    { lastTurn: { id: "b" } }, { session: { id: "other" } }]) {
    next = { session, turnsTag: hex("c"), prefixTag, turnCount: 2, lastTurn, ...broken };
    await refresh(c);
    assert.deepEqual(c.calls.slice(-2).map(row => row.url), [delta(version), full]);
    assert.match(rows.textContent, /完整同步/);
    assert.doesNotMatch(rows.textContent, /串线/);
  }
});

function streamingClient(f) {
  const session = f.index.sessions[0], prefixTag = hex("f");
  let version = 0;
  return client(url => {
    if (!url.startsWith("/session?")) return f.serve(url);
    const turnsTag = (++version).toString(16).padStart(32, "0");
    const turns = f.turns.main;
    const content = url.includes("knownPrefix=") ? { turnCount: turns.length, lastTurn: turns.at(-1) } : { turns };
    return { session, prefixTag, turnsTag, ...content };
  }, { code: "test-pair" });
}

test("tail updates keep search in sync without revisiting older rows or moving the current hit", async () => {
  const f = modern();
  for (let i = 0; i < 150; i++) f.turns.main.push({
    id: "old-" + i, prompt: "记录 " + i, answer: i ? "结束" : "命中历史", provider: "codex"
  });
  const tail = { id: "last", prompt: "最新提问", answer: "开始", provider: "codex" };
  f.turns.main.push(tail);
  const c = streamingClient(f);
  await settle();
  await openMain(c);
  const { $ } = c, rows = $("turns"), first = rows.children[0], snapshot = first.snapshot;
  let visits = 0;
  Object.defineProperty(first, "snapshot", { get() { visits++; return snapshot; } });
  $("findTurn").fire();
  $("turnQuery").value = "命中";
  $("turnQuery").fire("input");
  assert.equal($("turnCount").textContent, "1/1");
  first.scrolled = null;
  tail.answer = "命中末轮";
  await refresh(c);
  assert.equal($("turnCount").textContent, "1/2");
  assert.equal(first.scrolled, null);
  $("turnNext").fire();
  assert.equal($("turnCount").textContent, "2/2");
  const original = rows.lastChild;
  tail.status = "已完成";
  tail.answer += "，已补充";
  await refresh(c);
  assert.notEqual(rows.lastChild, original);
  assert.equal(rows.lastChild.classList.contains("find-current"), true);
  assert.equal(rows.lastChild.scrolled, undefined);
  tail.answer = "结束";
  await refresh(c);
  assert.equal($("turnCount").textContent, "1/1");
  assert.equal(first.scrolled, "start");
  assert.equal(visits, 0);
  assert.deepEqual(c.errors, []);
});

test("a changed tail replaces its own questions and running state while keeping earlier queued work live", async () => {
  const f = modern(), { index } = f;
  const question = (jid, title) => ({ jid, sid: "main", id: "q", kind: "clarification", title });
  const queued = { id: "old", prompt: "之前", answer: "", provider: "codex", phase: "queued",
    running: true, activity: "等待资源", questions: [question("old", "旧问题")] };
  const tail = { id: "new", prompt: "本轮", answer: "", provider: "codex", phase: "run",
    running: true, activity: "编辑中", questions: [question("new", "当前问题")] };
  f.turns.main.push(queued, tail);
  const c = streamingClient(f);
  await settle();
  await openMain(c);
  const { $ } = c, rows = $("turns");
  assert.match($("progress").textContent, /2 条任务 · 编辑中/);
  assert.match(rows.textContent, /旧问题.*当前问题/);
  Object.assign(tail, { running: false, phase: "done", activity: "", answer: "完成", questions: [] });
  await refresh(c);
  assert.match($("progress").textContent, /等待资源/);
  assert.doesNotMatch($("progress").textContent, /2 条任务/);
  assert.match(rows.textContent, /旧问题.*完成/);
  assert.doesNotMatch(rows.textContent, /当前问题/);
  index.questions = [question("old", "更新的旧问题")];
  await refresh(c);
  assert.match(rows.textContent, /更新的旧问题/);
  index.questions = [];
  await refresh(c);
  assert.doesNotMatch(rows.textContent, /旧问题/);
  delete index.questions;
  Object.assign(tail, { running: true, phase: "run", activity: "继续", questions: [question("new", "新问题")] });
  await refresh(c);
  assert.match($("progress").textContent, /2 条任务 · 继续/);
  assert.match(rows.textContent, /旧问题.*新问题/);
  assert.doesNotMatch(rows.textContent, /当前问题|更新的旧问题/);
});

test("only valid matching tags survive refresh and malformed deltas get one full retry", async () => {
  const f = modern(), full = "/session?id=main&details=1", tag = hex("a");
  const delta = full + "&knownTurns=" + tag;
  const session = f.index.sessions[0];
  let next, broken = false;
  const c = client(url => {
    if (url === delta) return next;
    if (url !== full) return f.serve(url);
    if (broken) return { session, turnsTag: tag, turnsUnchanged: true };
    return { ...f.serve(url), turnsTag: tag };
  }, { code: "test-pair" });
  await settle();
  await openMain(c);
  for (const invalid of [{ turnsTag: hex("b") }, { session: { id: "other" } }, { turns: [] },
    { turnCount: 999 }, { turnCount: "4" },
    { turnsUnchanged: false }, { turnsUnchanged: "true" }, { statusCode: 400 }]) {
    next = { session, turnsTag: tag, turnsUnchanged: true, ...invalid };
    f.turns.main.push({ id: "job" + f.turns.main.length, provider: "codex", answer: "新内容" });
    const before = c.calls.length;
    await refresh(c);
    assert.deepEqual(c.calls.slice(before).map(r => r.url), ["/state", delta, full]);
    assert.equal(c.$("turns").childElementCount, f.turns.main.length);
    assert.equal(c.$("notice").hidden, true);
  }
  broken = true;
  next = { session, turnsTag: tag, turnsUnchanged: true, turns: null };
  await refresh(c);
  assert.equal(c.$("notice").hidden, false);
  assert.equal(c.$("turns").childElementCount, f.turns.main.length);
  broken = false;
  f.turns.main = [];
  await refresh(c);
  assert.equal(c.calls.at(-1).url, full);
  assert.equal(c.$("turns").childElementCount, 0);
  assert.equal(c.$("notice").hidden, true);
});

test("plain polls keep legacy full replies and never send a tag across modes, routes or devices", async () => {
  const f = fixture(), plain = "/session?id=main", detailed = plain + "&details=1", valid = hex("1");
  f.add("main");
  let tag;
  const c = client(url => {
    const data = f.serve(url);
    if (url.startsWith("/session?")) data.turnsTag = tag;
    return data;
  }, { code: "test-pair" });
  await settle();
  await openMain(c);
  for (tag of [hex("A"), "abcd", [valid], valid + "&extra=1", undefined, valid]) {
    await refresh(c);
    assert.equal(c.calls.at(-1).url, plain);
  }
  f.index.liny2 = true;
  await refresh(c);
  assert.equal(c.calls.at(-1).url, plain + "&knownTurns=" + valid);
  await refresh(c);
  assert.equal(c.calls.at(-1).url, detailed);
  c.window.fire("offline");
  await refresh(c);
  assert.equal(c.calls.at(-1).url, detailed);
  c.$("back").fire();
  await settle();
  await openMain(c);
  assert.equal(c.calls.at(-1).url, detailed);
  c.local.setItem("minicode.token", "second-device");
  c.window.fire("storage", { key: "minicode.token", newValue: "second-device" });
  await settle();
  await openMain(c);
  assert.equal(c.calls.at(-1).auth, "Bearer second-device");
  assert.equal(c.calls.at(-1).url, detailed);
  tag = undefined;
  await refresh(c);
  assert.equal(c.calls.at(-1).url, detailed + "&knownTurns=" + valid);
  await refresh(c);
  assert.equal(c.calls.at(-1).url, detailed);
});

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
    assert.equal(c.$("promptOption").hidden, true);
    c.$("promptOption").fire();
    assert.ok(!c.calls.some(row => row.url === "/prompts"));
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

function phoneTemplateFixture() {
  const f = modern();
  f.index.promptTemplates = true;
  f.items = [
    { id: "prompt-id", version: "one", command: "/review", kind: "prompt", description: "审查修改",
      hint: "<文件>", source: "项目 · .liny/prompts/review.md" },
    { id: "skill-id", version: "two", command: "/skill:triage", kind: "skill", description: "排查问题",
      hint: "", source: "个人 · .liny/skills/triage" }
  ];
  const serve = f.serve;
  f.serve = (url, body) => url === "/prompts" ? { items: f.items }
    : url === "/prompt" ? { text: "展开内容\n" + body.args }
    : ["/send", "/work"].includes(url) ? { sids: ["main"], jids: ["j"] } : serve(url);
  return f;
}
function selectPhoneTemplate(c, command) {
  const row = c.$("panel").find(node => node.tag === "button" &&
    node.find(el => el.className === "title" && el.textContent === command));
  assert.ok(row, "Missing template " + command);
  row.fire();
}
const fillPhoneTemplate = c => findButton(c.$("panel"), "填入草稿").fire();

test("project template lookup appends editable text without dispatching, preserving hosts and members", async () => {
  const f = phoneTemplateFixture(), c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  assert.equal($("promptOption").hidden, false);
  const draft = "/review 这行是正文\n保留第二行  ";
  c.type(draft);
  $("crewOption").fire();
  findButton($("panel"), "添加 Codex").fire();
  fill(c, "分工（可选）", "写测试");
  $("close").fire();
  $("promptOption").fire();
  await settle();
  assert.deepEqual(c.calls.at(-1), { url: "/prompts", auth: "Bearer test-device", body: { pid: "p", sid: "" } });
  assert.match($("panel").textContent, /审查修改.*项目 · .liny\/prompts\/review.md.*排查问题.*个人/);
  selectPhoneTemplate(c, "/review");
  assert.match($("panel").textContent, /<文件>/);
  const args = '  "文件 A"  \n<文件 B> ';
  fill(c, "参数", args);
  await refresh(c);
  fillPhoneTemplate(c);
  await settle();
  assert.deepEqual(c.calls.at(-1), { url: "/prompt", auth: "Bearer test-device",
    body: { pid: "p", sid: "", id: "prompt-id", version: "one", args } });
  assert.equal($("sheet").open, false);
  assert.equal($("prompt").value, draft + "\n\n展开内容\n" + args);
  assert.equal($("prompt").readOnly, false);
  assert.equal(workCalls(c).length, 0);
  c.type($("prompt").value + "再改一下");
  $("composer").fire("submit");
  await settle();
  const [body] = workCalls(c);
  assert.equal(body.prompt, draft + "\n\n展开内容\n" + args + "再改一下");
  assert.equal(body.targets[0].provider, "claude");
  assert.equal(body.collaborators[0].assignment, "写测试");
});

test("a continuation recognizes a single slash command, retains raw arguments and sends through /send", async () => {
  const f = phoneTemplateFixture(), c = client(f.serve, { code: "test-pair" });
  await settle();
  c.type("新任务");
  await openMain(c);
  const args = '"中文 参数"   末尾  ';
  c.type("/skill:triage " + args);
  c.$("promptOption").fire();
  await settle();
  assert.equal(c.$("panelTitle").textContent, "/skill:triage");
  assert.equal(c.$("panel").find(n => n.tag === "textarea").value, args);
  assert.deepEqual(c.calls.at(-1).body, { pid: "p", sid: "main" });
  fillPhoneTemplate(c);
  await settle();
  assert.deepEqual(c.calls.at(-1).body, { id: "skill-id", version: "two", pid: "p", sid: "main", args });
  assert.equal(c.$("prompt").value, "展开内容\n" + args);
  assert.equal(c.calls.some(r => r.url === "/send"), false);
  c.$("composer").fire("submit");
  await settle();
  const message = c.calls.find(r => r.url === "/send").body;
  assert.equal(message.sid, "main");
  assert.equal(message.prompt, ("展开内容\n" + args).trim());
  c.$("back").fire();
  await settle();
  assert.equal(c.$("prompt").value, "新任务");
});

test("template catalog pages, searches beyond the first page, keeps arguments on return and refreshes a changed source", async () => {
  const f = phoneTemplateFixture(), c = client(f.serve, { code: "test-pair" });
  f.items.unshift(...Array.from({ length: 62 }, (_, i) => ({ ...f.items[0], command: "/n" + i, id: String(i) })));
  await settle();
  const { $ } = c;
  c.type("/path/to/file");
  $("promptOption").fire();
  await settle();
  assert.doesNotMatch($("panel").textContent, /triage/);
  findButton($("panel"), "显示更多").fire();
  selectPhoneTemplate(c, "/skill:triage");
  fill(c, "参数", "输入");
  $("panelBack").fire();
  assert.match($("panel").textContent, /triage/);
  const search = $("panel").find(node => node.type === "search");
  search.value = "个人";
  search.fire("input");
  assert.doesNotMatch($("panel").textContent, /review/);
  selectPhoneTemplate(c, "/skill:triage");
  const normal = c.window.miniRequest;
  c.window.miniRequest = async () => ({ ok: false, status: 409, json: async () => ({ error: "技能已变更" }) });
  fillPhoneTemplate(c);
  await settle();
  assert.equal($("prompt").value, "/path/to/file");
  assert.match($("panel").textContent, /技能已变更/);
  c.window.miniRequest = normal;
  f.items.at(-1).version = "new";
  findButton($("panel"), "刷新目录").fire();
  await settle();
  selectPhoneTemplate(c, "/skill:triage");
  assert.equal($("panel").find(n => n.tag === "textarea").value, "输入");
  fillPhoneTemplate(c);
  await settle();
  assert.equal(c.calls.at(-1).body.version, "new");
  assert.equal($("prompt").value, "/path/to/file\n\n展开内容\n输入");
});

test("delayed catalog replies cannot override a refresh, and an offline read can be retried without a send receipt", async () => {
  const f = phoneTemplateFixture(), old = Promise.withResolvers();
  let reads = 0;
  const c = client((url, body) => url === "/prompts" && !reads++ ? old.promise : f.serve(url, body), { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("project").fire();
  findButton($("panel"), "无项目对话").fire();
  c.type("原文");
  $("promptOption").fire();
  findButton($("panel"), "刷新目录").fire();
  await settle();
  assert.deepEqual(c.calls.at(-1).body, { pid: "scratch", sid: "" });
  old.resolve({ items: [] });
  await settle();
  selectPhoneTemplate(c, "/review");
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  fillPhoneTemplate(c);
  await settle();
  assert.match($("panel").textContent, /离线/);
  assert.equal(c.calls.some(r => r.url === "/prompt"), false);
  assert.equal($("prompt").value, "原文");
  c.window.navigator.onLine = true;
  await refresh(c);
  fillPhoneTemplate(c);
  await settle();
  assert.equal(c.calls.at(-1).body.pid, "scratch");
  assert.match($("prompt").value, /原文\n\n展开内容/);
  assert.ok(!c.calls.some(r => r.body?.requestID || r.url.startsWith("/receipt")));
});

test("old expansions cannot write after cancel, edits, route, project, pairing, capability or network changes", async () => {
  for (const change of ["cancel", "edits", "route", "project", "peer", "legacy", "offline", "sessionMoved"]) {
    const f = phoneTemplateFixture(), held = Promise.withResolvers();
    const c = client((url, body) => url === "/prompt" ? held.promise : f.serve(url, body), { code: "test-pair" });
    await settle();
    if (change === "sessionMoved") await openMain(c);
    const { $ } = c;
    c.type("/review 原稿");
    $("promptOption").fire();
    await settle();
    fillPhoneTemplate(c);
    assert.equal(c.calls.at(-1).url, "/prompt");
    if (change === "cancel") $("close").fire();
    if (change === "edits") { c.type("改动"); c.type("/review 原稿"); }
    if (change === "route") { await openMain(c); c.type("/review 原稿"); }
    if (change === "project") { $("project").fire(); findButton($("panel"), "无项目对话").fire(); }
    if (change === "peer") {
      c.local.setItem("minicode.token", "second-device");
      c.window.fire("storage", { key: "minicode.token", newValue: "second-device" });
      await settle();
      c.type("/review 原稿");
    }
    if (change === "legacy") { delete f.index.promptTemplates; await refresh(c); assert.ok($("promptOption").hidden); }
    if (change === "offline") c.window.fire("offline");
    if (change === "sessionMoved") { f.index.sessions[0].pid = "scratch"; await refresh(c); }
    held.resolve({ text: "过期内容" });
    await settle();
    assert.equal($("prompt").value, "/review 原稿", change);
  }
});

test("a prompt reply cannot edit a parked draft while the pairing change event is delayed", async () => {
  const f = phoneTemplateFixture(), held = Promise.withResolvers();
  const c = client((url, body) => url === "/prompt" ? held.promise : f.serve(url, body), { code: "test-pair" });
  await settle();
  c.type("/review 原稿");
  c.$("promptOption").fire();
  await settle();
  fillPhoneTemplate(c);
  c.local.setItem("minicode.token", "second-device");
  held.resolve({ text: "过期内容" });
  await settle();
  assert.equal(c.$("sheet").open, false);
  assert.equal(c.$("prompt").value, "");
  assert.equal(c.calls.at(-1).auth, "Bearer second-device");
  c.local.setItem("minicode.token", "test-device");
  c.window.fire("storage", { key: "minicode.token", newValue: "test-device" });
  await settle();
  assert.equal(c.$("prompt").value, "/review 原稿");
});

test("an empty or malformed template reply never clears the draft or triggers a fallback send", async () => {
  const f = phoneTemplateFixture();
  let list = { items: [] }, result = {};
  const c = client((url, body) => url === "/prompts" ? list : url === "/prompt" ? result : f.serve(url, body),
    { code: "test-pair" });
  await settle();
  c.type("保留原文");
  const panel = c.$("panel");
  c.$("promptOption").fire();
  await settle();
  assert.match(panel.textContent, /没有可用/);
  list = { items: [{ kind: "prompt", command: "/bad" }] };
  findButton(panel, "刷新目录").fire();
  await settle();
  assert.match(panel.textContent, /目录不完整/);
  list = { items: f.items };
  findButton(panel, "刷新目录").fire();
  await settle();
  selectPhoneTemplate(c, "/review");
  for (result of [{}, { text: "   " }, { text: 42 }]) {
    fillPhoneTemplate(c);
    await settle();
    assert.match(panel.textContent, /未收到展开内容/);
    assert.equal(c.$("prompt").value, "保留原文");
  }
  assert.ok(!c.calls.some(row => row.url === "/send" || row.body?.requestID));
});

test("bundled Android prompt requests can be cancelled by back and parameter edits, with only the newest expansion used", async () => {
  const f = phoneTemplateFixture(), requests = [];
  const c = client((url, body) => {
    if (url !== "/prompt") return f.serve(url, body);
    const pending = Promise.withResolvers();
    requests.push(pending);
    return pending.promise;
  }, { androidComposer: true });
  await settle();
  const { $, window } = c;
  c.type("/skill:triage 参数");
  $("promptOption").fire();
  await settle();
  let discarded = 0;
  const discard = window.LinyPhone.discard;
  window.LinyPhone.discard = id => { discarded++; discard(id); };
  fillPhoneTemplate(c);
  window.androidBack();
  await settle();
  assert.equal(discarded, 1);
  selectPhoneTemplate(c, "/skill:triage");
  fillPhoneTemplate(c);
  fill(c, "参数", "修正参数");
  await settle();
  assert.equal(discarded, 2);
  fillPhoneTemplate(c);
  assert.equal(c.calls.at(-1).body.args, "修正参数");
  requests[2].resolve({ text: "最新结果" });
  await settle();
  for (const request of requests.slice(0, 2)) request.resolve({ text: "过期" });
  await settle();
  assert.equal($("prompt").value, "最新结果");
  assert.equal(discarded, 3);
});

test("Android template expansion preserves attached images and saved text across relaunch", async () => {
  const p = nativeImageFixture();
  p.f.index.promptTemplates = true;
  const c = await p.launch(phoneTemplateFixture().serve);
  c.type("保留附件");
  const id = p.select(c);
  c.$("promptOption").fire();
  await settle();
  selectPhoneTemplate(c, "/review");
  fill(c, "参数", "图像");
  fillPhoneTemplate(c);
  await settle();
  assert.deepEqual(p.writes.map(row => row.url), ["/prompts", "/prompt"]);
  assert.deepEqual(p.writes[0].body, { pid: "p", sid: "A" });
  const fresh = await p.launch(() => ({ sids: ["A"], jids: ["photo"] }));
  assert.equal(fresh.$("prompt").value, "保留附件\n\n展开内容\n图像");
  fresh.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes.at(-1).url, "/send-images");
  assert.deepEqual(p.writes.at(-1).body.imageRefs, [id]);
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
  assert.equal(workCalls(d).length, 0, "a refresh alone cannot send an unconfirmed task");
  findButton(d.$("dispatch"), "按原编号重试").fire();
  await settle();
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

test("the reference picker restores its second page and ignores a late source removed during loading", async () => {
  const f = modern();
  for (let i = 1; i <= 61; i++) f.add("ref" + i, "codex", "备选 " + i);
  let release;
  const c = client(url => url === "/sources?id=ref61" && release === undefined
    ? new Promise(resolve => { release = resolve; }) : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $ } = c, panel = $("panel");
  $("refsOption").fire();
  const search = panel.find(node => node.getAttribute("aria-label") === "搜索要引用的会话");
  search.value = "备选";
  search.fire("input");
  assert.equal(panel.find(node => node.rowKey === "ref61"), undefined);
  findButton(panel, "显示更多会话").fire();
  await findButton(panel, "选择具体内容 备选 60").fire();
  $("panelBack").fire();
  assert.equal(panel.find(node => node.getAttribute("aria-label") === "搜索要引用的会话").value, "备选");
  assert.equal(panel.find(node => node.rowKey === "ref60").scrolled, "nearest");
  const pending = findButton(panel, "选择具体内容 备选 61").fire();
  const stale = f.serve("/sources?id=ref61");
  f.index.sessions.pop();
  await refresh(c);
  release(stale);
  await pending;
  assert.equal($("panelTitle").textContent, "引用其他会话");
  assert.equal(panel.find(node => node.rowKey === "ref61"), undefined);
  assert.doesNotMatch(panel.textContent, /已确认的进展/);
  assert.ok(panel.find(node => node.rowKey === "ref60"));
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
  const c = client(url => {
    if (url === "/work") return { sids: ["main"], jids: ["j"] };
    const data = f.serve(url);
    if (url.startsWith("/session?")) data.turnsTag = hex("c");
    return data;
  }, { code: "test-pair" });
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

test("changing a member model or dependency keeps other inputs and updates indirect cycle checks in place", async () => {
  const f = modern();
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("crewOption").fire();
  const panel = $("panel");
  for (const name of ["Codex", "Claude", "Grok"]) findButton(panel, "添加 " + name).fire();
  const assignment = fill(c, "分工（可选）", "先写测试");
  const fields = label => panel.children.flatMap(row => row.children)
    .filter(n => n.tag === "label" && n.firstChild.textContent === label).map(n => n.lastChild);
  const models = fields("模型");
  const choose = (input, value) => { input.value = value; input.fire("change"); };
  choose(models[0], "selected");
  const [effort] = fields("思考强度");
  choose(effort, "high");
  choose(models[1], "selected");
  assert.ok(models.every(field => panel.find(n => n === field)));
  assert.ok(fields("思考强度")[0] === effort);
  const toggles = [];
  panel.find(n => { if (n.type === "checkbox") toggles.push(n); return false; });
  const [ab, ac, ba, bc, ca, cb] = toggles;
  const check = (input, value) => { input.checked = value; input.fire("change"); };
  check(ba, true);
  check(cb, true);
  assert.ok(ab.disabled && ac.disabled && bc.disabled && !ca.disabled);
  check(ba, false);
  assert.ok(!ab.disabled && !ac.disabled && bc.disabled);
  assert.ok(panel.find(n => n === cb) && panel.find(n => n === assignment));
  assert.ok(models.every(field => panel.find(n => n === field)));
  assert.equal(effort.value, "high");
  choose(models[1], "");
  assert.equal(fields("思考强度").length, 1);
  assert.ok(fields("思考强度")[0] === effort);
  assert.equal(assignment.value, "先写测试");
});

test("an open invitation checks the live provider and keeps the existing member draft while offline", async () => {
  const f = modern();
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("crewOption").fire();
  findButton($("panel"), "添加 Codex").fire();
  const draft = fill(c, "分工（可选）", "保留分工");
  const invite = findButton($("panel"), "添加 Codex");
  Object.assign(f.index.providers[1], { available: false, message: "暂时离线" });
  await refresh(c);
  invite.fire();
  assert.equal($("panelMessage").textContent, "暂时离线");
  assert.equal($("crewOption").textContent, "协作 1");
  assert.ok($("panel").find(n => n === draft));
  f.index.providers[1].available = true;
  await refresh(c);
  invite.fire();
  assert.equal($("crewOption").textContent, "协作 2");
  assert.equal($("panel").find(n => n.tag === "textarea").value, "保留分工");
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
  assert.equal(body.childElementCount, 0);
  head.fire();
  assert.equal(body.hidden, false);
  assert.match(body.textContent, /<img src=x>[\s\S]*Editor\.swift/);
  assert.equal(body.find(n => n.tag === "img"), undefined);
  const answer = body.find(n => n.className === "answer");
  let copied;
  c.window.navigator.clipboard = { writeText: async value => { copied = value; } };
  head.fire();
  head.fire();
  assert.ok(answer && body.find(n => n.className === "answer") === answer);
  await findButton(body, "复制成员答复").fire();
  assert.match(copied, /<img src=x>/);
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

function phoneSetting($, label, value) {
  const field = $("panel").children.find(row => row.children[0]?.textContent === label).lastChild;
  if (value !== undefined) {
    field.value = value;
    field.fire("change");
  }
  return field;
}

test("Codex speed follows the current conversation, independently of effort and new drafts", async () => {
  const f = modern();
  f.index.providers[1].supportsCodexFast = true;
  const s = Object.assign(f.index.sessions[0], { provider: "codex", model: "selected", effort: "high", codexFast: true });
  const serve = (url, body) => {
    if (url !== "/send") return f.serve(url);
    Object.assign(s, body.targets[0]);
    return { sids: ["main"] };
  };
  const c = client(serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  assert.doesNotMatch($("targetText").textContent, /快速/);
  await openMain(c);
  assert.match($("targetText").textContent, /快速/);
  $("compose").fire();
  await settle();
  assert.doesNotMatch($("targetText").textContent, /快速/);
  await openMain(c);
  $("settings").fire();
  assert.match($("panel").textContent, /快速模式.*消耗更多额度/);
  const toggle = phoneSetting($, "快速模式");
  assert.equal(toggle.checked, true);
  toggle.checked = false;
  toggle.fire("change");
  assert.equal(phoneSetting($, "思考强度").value, "high");
  $("close").fire();
  c.type("用标准速度继续");
  $("composer").fire("submit");
  await settle();
  assert.deepEqual(c.calls.find(row => row.url === "/send").body.targets,
    [{ provider: "codex", mode: "agent", model: "selected", effort: "high", botID: "", codexFast: false }]);

  $("back").fire();
  await settle();
  c.type("草稿保留开关");
  $("settings").fire();
  const fast = phoneSetting($, "快速模式");
  fast.checked = true;
  fast.fire("change");
  $("close").fire();
  $("providers").children[0].fire();
  assert.doesNotMatch($("targetText").textContent, /快速/);
  const d = client(serve, { local: c.local, tab: c.tab });
  await settle();
  d.$("providers").children[1].fire();
  assert.match(d.$("targetText").textContent, /快速/);
  d.$("composer").fire("submit");
  await settle();
  assert.equal(d.calls.find(row => row.url === "/send").body.targets[0].codexFast, true);
  d.$("back").fire();
  await settle();
  assert.doesNotMatch(d.$("targetText").textContent, /快速/);
});

test("only direct Codex on a compatible host and model offers Fast", async () => {
  const f = modern();
  const codex = f.index.providers[1];
  codex.models.push({ id: "basic", title: "标准", supportsFast: false });
  codex.defaultModel = "basic";
  const c = client(url => url === "/send" ? { sids: ["main"] } : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("parallel").fire();
  const rows = $("panel").children.filter(n => n.tag === "button");
  rows[1].fire();
  rows.at(-1).fire();
  $("close").fire();
  $("settings").fire();
  const models = $("panel").children.filter(n => n.children[0]?.textContent === "模型");
  models[1].lastChild.value = "selected";
  models[1].lastChild.fire("change");
  assert.doesNotMatch($("panel").textContent, /快速模式/);
  $("close").fire();
  codex.supportsCodexFast = true;
  await refresh(c);
  $("settings").fire();
  const toggle = phoneSetting($, "快速模式");
  toggle.checked = true;
  toggle.fire("change");
  const model = $("panel").children.filter(n => n.children[0]?.textContent === "模型")[1].lastChild;
  model.value = "";
  model.fire("change");
  assert.doesNotMatch($("panel").textContent, /快速模式/);
  $("close").fire();
  c.type("各自使用所选配置");
  $("composer").fire("submit");
  await settle();
  const [claude, direct, bot] = c.calls.find(row => row.url === "/send").body.targets;
  assert.equal(direct.codexFast, false);
  assert.ok(!("codexFast" in claude) && !("codexFast" in bot));
});

test("two Codex collaborators can select different speeds without changing the host", async () => {
  const f = modern();
  f.index.providers[1].supportsCodexFast = true;
  const c = client(url => url === "/work" ? { sids: ["main"] } : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("crewOption").fire();
  findButton($("panel"), "添加 Codex").fire();
  const fast = $("panel").find(row => row.className === "field fast-mode").lastChild;
  fast.checked = true;
  fast.fire("change");
  findButton($("panel"), "添加 Codex").fire();
  $("close").fire();
  c.type("一起复核");
  $("composer").fire("submit");
  await settle();
  const [body] = workCalls(c);
  assert.deepEqual(body.collaborators.map(m => m.codexFast), [true, false]);
  assert.ok(!("codexFast" in body.targets[0]));
});

test("large phone menus defer rows, search exact IDs first and keep IME edits out of selections", async () => {
  const f = modern(), rows = Array.from({ length: 6000 }, (_, i) =>
    ({ id: "org/" + i, title: "模型 " + i, efforts: [] }));
  rows[0] = { id: "org/5999-beta", title: "同名" };
  rows[5999] = { id: "org/5999", title: "同名", efforts: ["high"] };
  Object.assign(f.index.providers[0], { defaultModel: "org/1", models: rows });
  const c = client(f.serve, { code: "test-pair", screen: { width: 320, height: 568 } });
  await settle();
  const { $ } = c;
  $("settings").fire();
  const byClass = name => $("panel").find(n => n.className === name);
  const toggle = byClass("field model-toggle"), list = byClass("model-results");
  assert.equal(list.childElementCount, 0);
  assert.match(toggle.textContent, /默认 · 模型 1/);
  toggle.fire();
  assert.equal(list.childElementCount, 32);
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  Object.assign(list, { scrollTop: 200, clientHeight: 300, scrollHeight: 500 });
  list.fire("scroll");
  assert.equal(list.childElementCount, 64);
  const input = byClass("model-directory").find(n => n.type === "search");
  input.value = "同名";
  input.fire("input");
  assert.equal(list.childElementCount, 2);
  assert.match(list.children[0].textContent, /org\/5999-beta/);
  input.value = "org/5999";
  input.fire("compositionstart");
  input.fire("input");
  input.fire("keydown", { key: "Enter" });
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  input.fire("compositionend");
  assert.equal(list.children[0].textContent, "同名org/5999");
  input.fire("keydown", { key: "Enter" });
  assert.equal(toggle.getAttribute("aria-expanded"), "false");
  assert.equal(list.childElementCount, 0);
  assert.match(toggle.textContent, /同名（org\/5999）/);
  phoneSetting($, "思考强度", "high");
  toggle.fire();
  input.value = "无此模型";
  input.fire("input");
  assert.equal(list.childElementCount, 0);
  input.fire("keydown", { key: "Escape", stopPropagation() {} });
  assert.equal(phoneSetting($, "思考强度").value, "high");
  assert.equal($("sheet").open, true);
  toggle.fire();
  list.firstChild.fire();
  assert.match(toggle.textContent, /默认 · 模型 1/);
  assert.doesNotMatch($("panel").textContent, /思考强度/);
});

test("same-name models display their IDs in the default, menu, Bot and composer without rebuilding the menu on mode changes", async () => {
  const f = modern();
  Object.assign(f.index.providers[0], { defaultModel: "org/A", models: [
    { id: "org/A", title: "同名" }, { id: "org/B", title: "同名" }, { id: "other", title: "独立模型" }
  ] });
  Object.assign(f.index.bots[0], { provider: "claude", model: "org/A" });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("settings").fire();
  const names = phoneSetting($, "模型").children.map(n => n.textContent);
  assert.deepEqual(names, ["默认 · 同名（org/A）", "同名（org/A）", "同名（org/B）", "独立模型"]);
  const menu = phoneSetting($, "模型");
  phoneSetting($, "模型", "org/B");
  assert.ok(phoneSetting($, "模型") === menu);
  phoneSetting($, "工作模式", "ask");
  assert.equal($("panel").find(n => n.type === "checkbox"), undefined);
  phoneSetting($, "工作模式", "edit");
  assert.equal(phoneSetting($, "模型"), menu);
  assert.equal($("panel").find(n => n.type === "checkbox").checked, true);
  $("close").fire();
  assert.equal($("targetText").textContent, "Claude · 同名（org/B）");
  $("parallel").fire();
  assert.match($("panel").textContent, /审查.*同名（org\/A）/);
});

test("a draft restores manual model, effort and explicit mode across temporary fallback, reload and conversation changes", async () => {
  const f = modern();
  Object.assign(f.index.sessions[0], { model: "manual-CLI", effort: "high" });
  f.index.providers[3].modes = ["ask"];
  const serve = url => url === "/send" ? { sids: ["main"] } : f.serve(url);
  const c = client(serve, { code: "test-pair" });
  await settle();
  c.type("保留这份草稿");
  c.$("settings").fire();
  phoneSetting(c.$, "工作模式", "edit");
  c.$("close").fire();
  c.$("providers").children[3].fire();
  assert.equal(c.$("targetText").textContent, "Grok");
  assert.equal(c.$("mode").textContent, "问答");
  const d = client(serve, { local: c.local, tab: c.tab });
  await settle();
  const { $ } = d;
  await openMain(d);
  assert.equal($("mode").textContent, "开发 · 自动合并");
  $("settings").fire();
  const model = phoneSetting($, "模型", "selected");
  assert.deepEqual(model.children.map(n => n.value), ["", "selected"]);
  assert.equal(phoneSetting($, "思考强度").value, "");
  $("close").fire();
  $("back").fire();
  await settle();
  assert.equal($("prompt").value, "保留这份草稿");
  $("providers").children[0].fire();
  assert.equal($("targetText").textContent, "Claude · manual-CLI · 高");
  assert.equal($("mode").textContent, "编辑 · 自动合并");
  $("composer").fire("submit");
  await settle();
  assert.deepEqual(d.calls.find(row => row.url === "/send").body.targets,
    [{ provider: "claude", mode: "edit", model: "manual-CLI", effort: "high", botID: "" }]);
  assert.equal($("targetText").textContent, "Claude · 模型");
});

test("inactive models and temporary mode overrides stop at the draft's receipt", async () => {
  const f = modern();
  Object.assign(f.index.sessions[0], { model: "manual-CLI", mode: "edit" });
  f.index.providers[3].modes = ["ask"];
  const c = client(url => url === "/send" ? { sids: ["main"] } : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  c.type("这次只问答");
  $("parallel").fire();
  const rows = $("panel").children.filter(n => n.tag === "button");
  rows[0].fire();
  rows[3].fire();
  $("close").fire();
  $("composer").fire("submit");
  await settle();
  assert.deepEqual(c.calls.find(row => row.url === "/send").body.targets,
    [{ provider: "grok", mode: "ask", model: "", effort: "", botID: "" }]);
  $("back").fire();
  await settle();
  $("providers").children[0].fire();
  assert.equal($("targetText").textContent, "Claude");
  assert.equal($("mode").textContent, "问答");
});

test("an unavailable member can be deselected but cannot be added again until available", async () => {
  const f = modern();
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  const rows = () => $("panel").children.filter(n => n.tag === "button");
  $("parallel").fire();
  rows()[1].fire();
  $("close").fire();
  assert.equal($("targetText").textContent, "2 位并行");
  Object.assign(f.index.providers[1], { available: false, message: "暂时离线" });
  await refresh(c);
  $("parallel").fire();
  rows()[1].fire();
  assert.equal(rows()[1].getAttribute("aria-pressed"), "false");
  assert.equal($("panelMessage").hidden, true);
  rows()[1].fire();
  assert.equal(rows()[1].getAttribute("aria-pressed"), "false");
  assert.equal($("panelMessage").textContent, "暂时离线");
  $("close").fire();
  assert.equal($("targetText").textContent, "Claude");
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
  assert.match($("dispatch").textContent, /重试时未收到才执行/);
  findButton($("dispatch"), "按原编号重试").fire();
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

test("a dropped connection defers progress claims until the host replies", async () => {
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
  assert.match($("noticeText").textContent, /连上后可查看最新进度/);
  assert.doesNotMatch($("noticeText").textContent, /任务不受影响/);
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

test("narrow phone keeps long links searchable and copies only the full code after a clipboard denial", async () => {
  const f = modern();
  const link = "https://example.invalid/" + "a".repeat(1024) + "?q=%E4%B8%AD&part=尾页#终点";
  const code = '  const url = "' + link + '";\n\tshow(url);';
  const turn = { id: "wide", provider: "codex", prompt: "对照 " + link,
    answer: "链接 " + link + "\n```js\n" + code + "\n```\n说明", running: true };
  f.turns.main.push(turn);
  const c = client(f.serve, { code: "test-pair", screen: { width: 320, height: 568 } });
  await settle();
  await openMain(c);
  const { $, window } = c;
  assert.equal($("turns").find(n => n.className === "question").textContent, turn.prompt);
  assert.ok($("turns").find(n => n.className === "answer").textContent.startsWith("链接 " + link));
  const pre = $("turns").find(n => n.tag === "pre");
  pre.scrollLeft = 438;
  window.navigator.clipboard = { writeText: async () => { throw new Error("denied"); } };
  await findButton($("turns"), "复制代码").fire();
  assert.match($("toast").textContent, /长按|选中/);
  assert.equal(pre.textContent, code);
  $("findTurn").fire();
  window.visualViewport.height = 260;
  window.visualViewport.fire("resize");
  $("turnQuery").value = "尾页#终点";
  $("turnQuery").fire("input");
  // Prompt, prose and code are independently navigable matches in the same turn.
  assert.equal($("turnCount").textContent, "1/3");
  turn.answer += "已补齐";
  turn.running = false;
  await refresh(c);
  $("back").fire();
  assert.equal($("turns").find(n => n.tag === "pre").scrollLeft, 438);
  const copied = [];
  window.navigator.clipboard = { writeText: async value => copied.push(value) };
  await findButton($("turns"), "复制代码").fire();
  await findButton($("turns"), "复制回复").fire();
  assert.deepEqual(copied, [code, turn.answer]);
});

test("two quick backs leave search then thread; a multiline IME draft sends once after reopening", async () => {
  const f = modern();
  f.turns.main.push({ id: "j", provider: "claude", prompt: "旧问题", answer: "可查找" });
  const c = client(url => url === "/send" ? { sids: ["main"], jids: ["new"] } : f.serve(url),
    { code: "test-pair", screen: { width: 320, height: 568, visible: 260 } });
  await settle();
  const { $, window, history } = c, field = $("prompt");
  c.type("首页草稿");
  await openMain(c);
  const draft = "第一行\n\n  保留缩进 📝\n" + "继续输入\n".repeat(8) + "末行";
  field.scrollHeight = 20 + 23 * draft.split("\n").length;
  c.type(draft);
  field.fire("keydown", { key: "Enter", preventDefault: () => assert.fail("plain Enter must insert a newline") });
  field.fire("keydown", { key: "Enter", ctrlKey: true, isComposing: true });
  field.fire("keydown", { key: "Enter", metaKey: true, keyCode: 229 });
  assert.ok(field.rows > 1);
  assert.equal($("send").disabled, false);
  window.visualViewport.height = 568;
  window.visualViewport.fire("resize");
  $("findTurn").fire();
  $("turnQuery").value = "可查找";
  $("turnQuery").fire("input");
  assert.equal($("turnCount").textContent, "1/1");
  $("back").fire();
  assert.equal($("turnSearch").hidden, true);
  assert.equal(history.state.sid, "main");
  assert.equal(field.value, draft);
  $("back").fire();
  await settle();
  assert.equal($("home").hidden, false);
  assert.equal(field.value, "首页草稿");
  await openMain(c);
  assert.equal(field.value, draft);
  assert.equal(field.readOnly, false);
  const sends = () => c.calls.filter(call => call.url === "/send" || call.url === "/work");
  assert.equal(sends().length, 0);
  $("composer").fire("submit");
  $("composer").fire("submit");
  await settle();
  assert.deepEqual(sends().map(({ url, body }) => [url, body.sid, body.prompt]), [["/send", "main", draft]]);
  assert.equal(field.value, "");
  assert.equal(field.readOnly, false);
  history.back();
  await settle();
  assert.equal(field.value, "首页草稿");
});

// Run the APK's generated scripts against a synthetic Java endpoint and DOM.
// A new page gets a fresh VM, history and browser stores. Only vault survives.
let androidScripts;
function androidPage(respond, vault, configure) {
  if (!androidScripts) {
    const dir = fs.mkdtempSync(path.join(require("node:os").tmpdir(), "liny-webview-"));
    try {
      require("node:child_process").execFileSync(process.execPath,
        [path.resolve(__dirname, "../Android/web/prepare.mjs"), dir]);
      androidScripts = ["bridge.js", "app.js"].map(file => fs.readFileSync(path.join(dir, file), "utf8"));
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
  }
  const staged = new Map();
  const page = client(respond, {
    screen: { width: 390, height: 844 },
    android(context) {
      const { window, document } = context, send = window.miniRequest;
      document.getElementById("welcome").append(document.getElementById("pairRetry"));
      window.LinyPhone = {
        readWork: () => vault.work || null,
        writeWork(value) { vault.work = value; return true; },
        settings() { vault.settings = true; },
        disconnected() { vault.disconnected = true; },
        prepare(id, method, url, body) {
          if (staged.has(id) || !/^[a-f0-9]{32}$/.test(id)) return false;
          staged.set(id, { method, url, body });
          return true;
        },
        discard(id) { staged.delete(id); }
      };
      context.fetch = (resource, options) => {
        assert.match(resource, /^\/native\/[a-f0-9]{32}$/);
        assert.equal(options.redirect, "error");
        assert.equal(options.headers, undefined);
        const { method, url, body } = staged.get(resource.slice(8));
        return send(url, { ...options, method, headers: {}, body: method === "POST" ? body : undefined });
      };
      configure?.(context);
      vm.runInNewContext(androidScripts[0], context, { filename: "Android/web/bridge.js" });
      return androidScripts[1];
    }
  });
  return { ...page, staged };
}

test("Android WebView keeps the thread and draft through rotation, offline and foreground sync", async () => {
  const f = fixture(), vault = {};
  f.add("trip");
  const turn = { id: "one", prompt: "路线", answer: "出发", files: [] };
  f.turns.trip.push(turn);
  const c = androidPage(f.serve, vault);
  await settle();
  assert.deepEqual(c.calls.map(call => call.url), ["/state"]);
  c.$("sessions").children[0].fire();
  await settle();
  c.type("继续往南");
  const before = c.calls.length;
  Object.assign(c.window, { innerWidth: 844, innerHeight: 390 });
  Object.assign(c.window.visualViewport, { width: 844, height: 390 });
  c.window.fire("resize");
  c.window.visualViewport.fire("resize");
  assert.equal(c.$("shell").style.height, "390px");
  assert.equal(c.calls.length, before);
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  assert.equal(c.$("connection").dataset.state, "offline");
  assert.equal(c.$("notice").hidden, false);
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  turn.answer = "已到海边";
  c.window.navigator.onLine = true;
  c.window.fire("online");
  await settle();
  assert.equal(c.calls.length, before);
  c.document.hidden = false;
  c.document.fire("visibilitychange");
  await settle();
  assert.equal(c.$("connection").dataset.state, "ok");
  assert.equal(c.$("notice").hidden, true);
  assert.equal(c.history.state.sid, "trip");
  assert.match(c.$("turns").textContent, /已到海边/);
  assert.equal(c.$("prompt").value, "继续往南");
  assert.equal(c.staged.size, 0);
  assert.equal(c.tab.getItem("minicode.work"), null);
  assert.equal(c.local.getItem("minicode.token"), null);
  const restored = androidPage(f.serve, vault);
  await settle();
  if (restored.$("thread").hidden) {
    assert.equal(restored.$("prompt").value, "");
    restored.$("sessions").children[0].fire();
    await settle();
  }
  assert.equal(restored.history.state.sid, "trip");
  assert.equal(restored.$("prompt").value, "继续往南");
});

test("Android WebView reload after a lost receipt waits for a legacy retry after reconnect", async () => {
  const f = fixture(), vault = {}, sent = [];
  let down = false;
  function serve(url, body) {
    if (down) return { statusCode: 503, error: "连接已更新。" };
    if (url !== "/send") return f.serve(url);
    sent.push(body);
    if (sent.length === 1) {
      f.add("accepted");
      throw Error("response lost");
    }
    return { sids: ["accepted"] };
  }
  const first = androidPage(serve, vault);
  await settle();
  first.type("只发送一次");
  first.$("composer").fire("submit");
  await settle();
  assert.equal(sent.length, 1);
  assert.match(sent[0].requestID, /^[a-f0-9]{32}$/);
  assert.ok(vault.work.includes(sent[0].requestID));
  assert.equal(first.staged.size, 0);
  down = true;
  const next = androidPage(serve, vault);
  await settle();
  assert.match(next.$("welcomeBody").textContent, /没收到电脑的确认/);
  assert.equal(sent.length, 1);
  findButton(next.$("welcome"), "连接地址与配对").fire();
  assert.equal(vault.settings, true);
  down = false;
  next.window.fire("online");
  await settle();
  assert.equal(sent.length, 1, "a refresh alone cannot send an unconfirmed task");
  findButton(next.$("dispatch"), "按原编号重试").fire();
  await settle();
  assert.deepEqual(sent, [sent[0], sent[0]]);
  assert.equal(next.history.state.sid, "accepted");
  assert.equal(next.$("prompt").value, "");
  assert.equal(next.$("thread").hidden, false);
  const work = JSON.parse(vault.work);
  assert.deepEqual(work[2], [], "no dispatch envelope left to retry");
  assert.equal(work.find(part => part.deliveries)?.deliveries.find(row => row.id === sent[0].requestID)?.state,
    "accepted", "only the compact receipt remains");
  await refresh(next);
  assert.equal(sent.length, 2);
  assert.equal(next.staged.size, 0);
});

test("Android WebView preserves pairing on failed revoke and ignores late state after confirmed revoke", async () => {
  const f = fixture(), vault = {};
  f.add("old");
  let fail = true, hold = false, release;
  const c = androidPage(url => {
    if (url === "/revoke") return fail ? { statusCode: 503, error: "暂时无法连接。" } : { ok: true };
    if (hold && url === "/state") return new Promise(resolve => { release = () => resolve(f.index); });
    return f.serve(url);
  }, vault);
  await settle();
  c.type("未发草稿");
  c.$("connection").fire();
  const revoke = findButton(c.$("panel"), "断开本机配对");
  await revoke.fire();
  assert.equal(revoke.disabled, false);
  assert.ok(!vault.disconnected);
  assert.match(vault.work, /未发草稿/);
  fail = false;
  hold = true;
  c.window.fire("online");
  await revoke.fire();
  assert.equal(vault.disconnected, true);
  assert.equal(vault.work, "");
  release();
  await refresh(c);
  assert.equal(c.calls.at(-1).url, "/revoke");
  assert.equal(c.$("sessions").childElementCount, 0);
  assert.equal(c.$("prompt").value, "");
  assert.equal(c.$("dock").hidden, true);
  assert.match(c.$("welcomeBody").textContent, /已断开/);
  assert.equal(c.staged.size, 0);
});

test("old receipt timeouts and 503 keep the original member message after a reload", async () => {
  for (const statusCode of [400, 503]) {
    const f = modern();
    f.turns.main.push(crewTurn());
    const sent = [];
    const serve = (url, body) => {
      if (url !== "/action") return f.serve(url);
      sent.push(body);
      return sent.length === 1 ? { statusCode, error: "尚未收到处理回执，请刷新后查看。" } : { ok: true };
    };
    const c = client(serve, { code: "test-pair" });
    await settle();
    await openMain(c);
    findButton(c.$("turns"), "发消息").fire();
    const input = c.$("panel").find(node => node.tag === "textarea");
    input.value = "继续甲";
    input.fire("input");
    findButton(c.$("panel"), "发送消息").fire();
    await settle();
    const d = client(serve, { local: c.local, tab: c.tab, initial: { sid: "main" } });
    await settle();
    findButton(d.$("turns"), "核对消息").fire();
    findButton(d.$("panel"), "重试原请求").fire();
    await settle();
    assert.deepEqual(sent, [sent[0], sent[0]]);
  }
});

test("a session-only question retains its unconfirmed answer while away from its job", async () => {
  for (const statusCode of [400, 503]) {
    const f = fixture();
    addQuestion(f);
    delete f.index.questions;
    const sent = [];
    const c = client((url, body) => {
      if (url !== "/answer") return f.serve(url);
      sent.push(body);
      return sent.length === 1 ? { statusCode, error: "暂未收到处理回执。刷新后可用原请求重试。" } : { ok: true };
    }, { code: "test-pair" });
    await settle();
    c.$("sessions").children[0].fire();
    await settle();
    findButton(c.$("turns"), "第一个版本").fire();
    await settle();
    c.$("back").fire();
    await settle();
    assert.equal(sent.length, 1);
    c.$("sessions").children[0].fire();
    await settle();
    assert.deepEqual(sent, [sent[0], sent[0]]);
  }
});

// In the fake DOM textContent normally delegates to replaceChildren. Keep
// the independent native setter available while testing an older WebView.
test("Android without replaceChildren can open and rewrite a Chinese reply after recovery", async () => {
  const proto = Element.prototype;
  const replace = Object.getOwnPropertyDescriptor(proto, "replaceChildren");
  const text = Object.getOwnPropertyDescriptor(proto, "textContent");
  try {
    Object.defineProperty(proto, "textContent", { ...text,
      set(value) { replace.value.call(this, ...(value === "" ? [] : [value])); } });
    delete proto.replaceChildren;
    const f = fixture();
    f.add("trip");
    const turn = { id: "j", provider: "codex", answer: "第一段中文", prompt: "原任务", running: true, canCancel: true };
    f.turns.trip.push(turn);
    const c = androidPage(f.serve, {});
    await settle();
    assert.equal(c.$("noticeText").textContent, "");
    c.$("sessions").children[0].fire();
    await settle();
    const reply = () => c.$("turns").find(node => node.className === "answer").textContent;
    assert.equal(reply(), "第一段中文");
    c.type("未发送的中文");
    c.window.navigator.onLine = false;
    c.window.fire("offline");
    turn.answer = "替换后的中文";
    c.window.navigator.onLine = true;
    c.window.fire("online");
    await settle();
    assert.equal(reply(), "替换后的中文");
    assert.equal(c.$("prompt").value, "未发送的中文");
    assert.equal(c.$("notice").hidden, true);
    assert.equal(c.staged.size, 0);
  } finally {
    Object.defineProperty(proto, "replaceChildren", replace);
    Object.defineProperty(proto, "textContent", text);
  }
});

test("Android recovers Chinese text and queued reply after stale reads, 503 and a foreground return", async () => {
  const f = fixture(), sent = [], vault = {};
  f.add("trip");
  const turn = { id: "j", provider: "codex", prompt: "原任务", answer: "第一段 **中文**", running: true, canCancel: true };
  f.turns.trip.push(turn);
  let hold = false, release, down = false;
  const c = androidPage((url, body) => {
    if (down) return { statusCode: 503, error: "电脑正在恢复。" };
    if (hold && url.startsWith("/session?")) {
      const previous = structuredClone(f.serve(url));
      return new Promise(resolve => { release = () => resolve(previous); });
    }
    if (url === "/send") {
      sent.push(body);
      return sent.length === 1 ? { statusCode: 503, error: "回执待确认。" } : { sids: ["trip"] };
    }
    return f.serve(url);
  }, vault, context => {
    context.window.visualViewport = undefined;
    context.document.getElementById("sheet").showModal = undefined;
    context.document.getElementById("sheet").close = undefined;
    vm.runInNewContext("Object.hasOwn=Array.prototype.at=String.prototype.replaceAll=globalThis.structuredClone=undefined", context);
  });
  await settle();
  c.$("sessions").children[0].fire();
  await settle();
  const reply = () => c.$("turns").find(node => node.className === "answer").textContent;
  assert.equal(reply(), "第一段 中文");
  assert.equal(c.$("thread").hidden, false);
  hold = true;
  c.window.fire("online");
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.type("续聊草稿");
  c.$("composer").fire("submit");
  assert.equal(sent.length, 0);
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  release();
  await settle();
  assert.equal(reply(), "第一段 中文");
  assert.equal(c.$("connection").dataset.state, "offline");
  hold = false;
  down = true;
  c.window.navigator.onLine = true;
  c.document.hidden = false;
  c.document.fire("visibilitychange");
  await settle();
  assert.equal(sent.length, 0);
  assert.match(c.$("noticeText").textContent, /电脑正在恢复/);
  assert.equal(c.$("prompt").value, "续聊草稿");
  down = false;
  turn.answer = "重连后正文";
  c.window.fire("online");
  await settle();
  assert.equal(reply(), "重连后正文");
  assert.equal(sent.length, 1);
  assert.equal(sent[0].sid, "trip");
  assert.equal(sent[0].prompt, "续聊草稿");
  assert.ok(vault.work.includes(sent[0].requestID));
  c.window.fire("online");
  await settle();
  // A legacy host cannot confirm a missing receipt. Preserve the draft and
  // wait for an explicit retry, even when a later state read succeeds.
  assert.equal(sent.length, 1);
  assert.equal(c.$("prompt").value, "续聊草稿");
  findButton(c.$("dispatch"), "按原编号重试").fire();
  await settle();
  assert.deepEqual(sent, [sent[0], sent[0]]);
  assert.equal(c.$("prompt").value, "");
  assert.equal(c.$("notice").hidden, true);
  assert.equal(c.staged.size, 0);
});

test("Android drains an offline message when the native link recovers ahead of navigator.onLine", async () => {
  const f = fixture(), sent = [], answered = [];
  f.add("trip");
  const turn = { id: "j", provider: "codex", answer: "断开前", questions: [] };
  f.turns.trip.push(turn);
  addQuestion(f, { sid: "trip", jid: "j" });
  const c = androidPage((url, body) => {
    if (url === "/answer") {
      answered.push(body);
      return resolveQuestion(f, body);
    }
    if (url !== "/send") return f.serve(url);
    sent.push(body);
    return { sids: ["trip"] };
  }, {});
  await settle();
  c.$("sessions").children[0].fire();
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  findButton(c.$("turns"), "第一个版本").fire();
  assert.equal(answered.length, 0);
  c.type("局域网已恢复");
  c.$("composer").fire("submit");
  assert.equal(sent.length, 0);
  turn.answer = "本机桥已恢复";
  c.window.fire("online");
  await settle();
  assert.match(c.$("turns").textContent, /本机桥已恢复/);
  assert.equal(c.$("connection").dataset.state, "ok");
  assert.equal(sent.length, 1);
  assert.equal(sent[0].prompt, "局域网已恢复");
  assert.equal(answered.length, 1);
  assert.equal(answered[0].jid, "j");
  c.window.navigator.onLine = true;
  c.window.fire("online");
  await settle();
  assert.equal(sent.length, 1);
  assert.equal(answered.length, 1);
  assert.equal(c.staged.size, 0);
});


test("phone summary keeps unread when a different turn or phase shares the read timestamp", async () => {
  const done = { lastTurnID: "result", lastPhase: "done" };
  for (const [listed, opened, unread] of [
    [done, { ...done, lastTurnID: "earlier" }, true],
    [done, { ...done, lastPhase: "run" }, true],
    [done, {}, true],
    [{ activeID: "new" }, { activeID: "old" }, true],
    [done, done, false],
    [{}, {}, false]
  ]) {
    const f = modern();
    Object.assign(f.index.sessions[0], listed, { unread: true });
    const c = client(url => {
      const data = f.serve(url);
      if (!url.startsWith("/session?")) return data;
      const { lastTurnID, lastPhase, ...common } = data.session;
      return { session: { ...common, ...opened, unread: false },
        turns: [{ id: opened.lastTurnID || "legacy", phase: opened.lastPhase, prompt: "示例", answer: "示例" }] };
    }, { code: "test-pair" });
    await settle();
    await openMain(c);
    assert.equal(c.calls.filter(row => row.url.startsWith("/session?")).length, 1);
    // Return to the cached list before the next network response.
    c.history.back();
    const row = c.$("sessions").children.find(row => row.rowKey === "main");
    assert.equal(row.getAttribute("aria-label").includes("未读"), unread, JSON.stringify({ listed, opened }));
    await settle();
  }
});


test("phone history restores equal-length edits, stale prefixes, missing middle rows and explicit clears", async () => {
  const f = modern(), full = "/session?id=main&details=1", session = f.index.sessions[0];
  const row = (id, answer) => ({ id, answer, prompt: "问题", provider: "codex" });
  const a = row("a", "开头"), b = row("b", "中间"), z = row("z", "旧稿");
  const prefixTag = hex("f");
  let complete = { session, turnsTag: hex("1"), prefixTag, turns: [a, b, z] }, hinted;
  const c = client(url => url === full ? complete : url.startsWith(full + "&") ? hinted : f.serve(url),
    { code: "test-pair" });
  await settle();
  await openMain(c);
  const rows = c.$("turns");
  const actual = () => rows.children.map(node => [node.rowKey, node.find(n => n.className === "answer")?.textContent]);
  const expected = turns => turns.map(t => [t.id, t.answer]);
  const corrected = row("z", "新稿");
  hinted = { session, turnsTag: hex("2"), prefixTag, lastTurn: corrected, turnCount: 3 };
  await refresh(c);
  assert.deepEqual(actual(), expected([a, b, corrected]));
  assert.ok(c.calls.at(-1).url.endsWith("&knownPrefix=" + prefixTag));

  // A new prefix cannot be put in front of a cached tail, even at the same count.
  complete = { session, turnsTag: hex("3"), prefixTag: hex("e"), turns: [b, a, corrected] };
  hinted = { session, turnsTag: hex("3"), prefixTag: hex("e"), turnCount: 3, lastTurn: row("z", "误用") };
  await refresh(c);
  assert.equal(c.calls.at(-1).url, full);
  assert.deepEqual(actual(), expected(complete.turns));

  hinted = { session, turnsTag: hex("4"), prefixTag: hex("d"), turns: [b, corrected], turnCount: 2 };
  await refresh(c);
  assert.deepEqual(actual(), expected(hinted.turns));
  hinted = { session, turnsTag: hex("4"), turnsUnchanged: true };
  await refresh(c);
  assert.deepEqual(actual(), expected([b, corrected]));
  hinted = { session, turnsTag: hex("5"), turns: [], turnCount: 0 };
  await refresh(c);
  assert.deepEqual(actual(), []);
  assert.equal(c.$("progress").hidden, true);
  assert.deepEqual(c.errors, []);
});

test("phone history rejects counted but truncated full replies and retries without hints once", async () => {
  const f = modern(), full = "/session?id=main&details=1", session = f.index.sessions[0];
  const a = { id: "a", prompt: "合成提问", answer: "保留回答", provider: "codex" };
  const b = { ...a, id: "b", answer: "结尾回答", activity: "检查示例", running: true, phase: "run" };
  let complete = { session, turnsTag: hex("1"), prefixTag: hex("e"), turns: [a, b] }, hinted;
  const c = client(url => url === full ? complete : url.startsWith(full + "&") ? hinted : f.serve(url),
    { code: "test-pair" });
  await settle();
  await openMain(c);
  const rows = c.$("turns");
  const answers = () => rows.children.map(node => node.find(n => n.className === "answer")?.textContent);
  for (const partial of [{ turns: [] }, { turns: [b] }, { turns: [], turnCount: null }, {}]) {
    hinted = { session, turnsTag: hex("2"), turnCount: 2, ...partial };
    const before = c.calls.length;
    await refresh(c);
    const paths = c.calls.slice(before).map(r => r.url).filter(url => url.startsWith("/session?"));
    assert.deepEqual(answers(), [a.answer, b.answer]);
    assert.match(c.$("progress").textContent, /检查示例/);
    assert.deepEqual(paths, [full + "&knownTurns=" + hex("1") + "&knownPrefix=" + hex("e"), full]);
  }

  // A broken fallback cannot replace a good snapshot, even if its array is empty.
  complete = { session, turns: [], turnCount: 2 };
  await refresh(c);
  assert.equal(c.$("notice").hidden, false);
  assert.deepEqual(answers(), [a.answer, b.answer]);
  assert.match(c.$("progress").textContent, /检查示例/);
  complete = { session, turns: [] };
  await refresh(c);
  assert.equal(c.calls.at(-1).url, full);
  assert.equal(rows.childElementCount, 0);
  assert.equal(c.$("notice").hidden, true);
});


test("receipt integrity: a mismatched continuation never consumes text or changes the request on recheck", async () => {
  for (const receipt of [
    { sids: ["wrong"], jids: ["job"] },
    { sids: ["origin"], jids: [] },
    { sids: ["origin"], jids: [null] },
    { sids: ["origin"], jids: ["  "] },
    { sids: ["origin", "other"], jids: ["one", "two"] }
  ]) {
    const f = fixture();
    f.add("origin");
    f.add("wrong");
    const sends = [];
    const c = client((url, body) => {
      if (url !== "/send") return f.serve(url);
      sends.push(body);
      return sends.length === 1 ? receipt : { sids: ["origin"], jids: ["job"] };
    }, { code: "test-pair" });
    await settle();
    c.$("sessions").children[0].fire();
    await settle();
    c.type("保留原话");
    c.$("composer").fire("submit");
    await settle();
    assert.equal(c.$("prompt").value, "保留原话");
    assert.equal(sends.length, 1);
    findButton(c.$("dispatch"), "按原编号重试").fire();
    await settle();
    assert.deepEqual(sends, [sends[0], sends[0]]);
    assert.equal(c.$("prompt").value, "");
    assert.equal(c.history.state.sid, "origin");
  }
});

test("receipt integrity: team receipt must match the submitted member count and have distinct IDs", async () => {
  for (const receipt of [
    { sids: ["one", "two"], jids: ["j1", "j2"] },
    { sids: ["one", "one", "three"], jids: ["j1", "j2", "j3"] },
    { sids: ["one", "two", "three"], jids: ["j1", "j2", "j2"] }
  ]) {
    const f = fixture();
    const team = savedTeam();
    f.index.teamPresets = [team];
    const c = client(url => url === "/send" ? receipt : f.serve(url), { code: "test-pair" });
    await settle();
    c.$("project").fire();
    findButton(c.$("panel"), "项目").fire();
    chooseTeam(c, team);
    c.type("核对三人协作");
    c.$("composer").fire("submit");
    await settle();
    assert.equal(c.calls.filter(({ url }) => url === "/send").length, 1);
    assert.equal(c.$("prompt").value, "核对三人协作");
    assert.equal(c.$("send").disabled, true);
    assert.ok(!c.history.state?.sid);
  }
});

test("receipt integrity: malformed command response preserves its exact member message across reload", async () => {
  const f = modern();
  f.turns.main.push(crewTurn());
  let count = 0;
  const serve = url => {
    if (url !== "/action") return f.serve(url);
    if (++count === 1) return {};
    if (count === 2) return { statusCode: 504, error: "等待电脑确认" };
    return { ok: true };
  };
  const c = client(serve, { code: "test-pair" });
  await settle();
  await openMain(c);
  findButton(c.$("turns"), "发消息").fire();
  const input = c.$("panel").find(n => n.tag === "textarea");
  input.value = "只给原成员发一次";
  input.fire("input");
  findButton(c.$("panel"), "发送消息").fire();
  await settle();
  assert.equal(input.readOnly, true);
  const d = client(serve, { local: c.local, tab: c.tab, initial: { sid: "main" } });
  await settle();
  assert.equal(commandCalls(d).length, 0);
  findButton(d.$("turns"), "核对消息").fire();
  for (let i = 0; i < 2; i++) {
    findButton(d.$("panel"), "重试原请求").fire();
    await settle();
  }
  const [request] = commandCalls(c);
  assert.deepEqual(commandCalls(d), [request, request]);
});

test("receipt integrity: a string-valued merge acknowledgment does not report acceptance or replay", async () => {
  const f = fixture();
  f.add("main");
  f.turns.main.push({ id: "job", provider: "claude", files: [{ path: "A", plus: 1, minus: 1 }],
    canApply: true, status: "待合并" });
  const c = client(url => url === "/action" ? { ok: "false" } : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  findButton(c.$("turns"), "合并").fire();
  await settle();
  assert.doesNotMatch(c.$("toast").textContent, /已请求合并/);
  assert.match(c.$("toast").textContent, /确认/);
  await refresh(c);
  assert.equal(commandCalls(c).length, 1);
});

test("receipt integrity: missing engine answer receipt keeps the original question and checks before retry", async () => {
  for (const accepted of [false, true]) {
    const f = fixture();
    addQuestion(f);
    const sent = [];
    const serve = (url, body) => {
      if (url !== "/answer") return f.serve(url);
      sent.push(body);
      if (sent.length !== 1) return resolveQuestion(f, body);
      if (accepted) resolveQuestion(f, body);
      return { statusCode: 504, pending: true };
    };
    const c = client(serve, { code: "test-pair" });
    await settle();
    findButton(c.$("questions"), "第一个版本").fire();
    await settle();
    assert.equal(sent.length, 1);
    assert.equal(c.calls.at(-1).url, "/state");
    assert.doesNotMatch(c.$("toast").textContent, /未接受|已提交答复/);
    const d = client(serve, { local: c.local, tab: c.tab });
    await settle();
    assert.deepEqual(sent, accepted ? [sent[0]] : [sent[0], sent[0]]);
    assert.equal(d.$("inbox").hidden, true);
  }
});

test("receipt integrity: a legacy send can omit job IDs while a later intentional send gets a new ID", async () => {
  const f = fixture();
  f.add("main");
  const c = client(url => url === "/send" ? { sids: ["main"] } : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  for (let i = 0; i < 2; i++) {
    c.type("再问一次");
    c.$("composer").fire("submit");
    await settle();
    assert.equal(c.$("prompt").value, "");
  }
  const sends = c.calls.filter(call => call.url === "/send");
  assert.equal(sends.length, 2);
  assert.notEqual(sends[0].body.requestID, sends[1].body.requestID);
});


// Run the packaged Android scripts, including the real one-shot request bridge.
// A new VM gets fresh Web storage. Only the fake native vault survives a restart.
let androidHomeAssets;
function androidHomeScript(context, vault) {
  if (!androidHomeAssets) {
    const dir = fs.mkdtempSync(path.join(require("node:os").tmpdir(), "liny-home-"));
    try {
      require("node:child_process").execFileSync(process.execPath, [
        path.join(__dirname, "../Android/web/prepare.mjs"), dir
      ]);
      androidHomeAssets = ["bridge.js", "app.js"].map(name => fs.readFileSync(path.join(dir, name), "utf8")).join("\n");
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
  }
  const { window, document } = context;
  document.getElementById("welcome").append(document.getElementById("pairRetry"));
  const back = document.getElementById("back");
  back.click = () => back.fire();
  const staged = new Map(), serve = window.miniRequest;
  window.LinyPhone = {
    readWork: () => vault.work || "",
    writeWork: value => { vault.work = value; return true; },
    prepare(id, method, url, body) {
      staged.set(id, { method, url, body });
      return true;
    },
    discard: id => staged.delete(id)
  };
  context.fetch = async (path, options) => {
    const id = /^\/native\/([a-f0-9]{32})$/.exec(path)?.[1];
    const { method, url, body } = staged.get(id);
    staged.delete(id);
    // Deliver even aborted responses to exercise late completion handling.
    return serve(url, { ...options, method, headers: {}, body: method === "POST" ? body : undefined });
  };
  return androidHomeAssets;
}

test("Android home ignores a late pre-background poll while the fresh snapshot is pending", async () => {
  const f = modern();
  const item = f.index.sessions[0];
  item.unread = true;
  item.goal = { id: "g", round: 1, state: "active", objective: "校验" };
  const pending = [];
  const c = client(url => pending.length ? pending.shift() : f.serve(url), { androidVault: {} });
  await settle();
  assert.equal(c.$("home").hidden, false);
  const old = Promise.withResolvers(), fresh = Promise.withResolvers();
  pending.push(old.promise, fresh.promise);
  await refresh(c);
  const stale = structuredClone(f.index);
  stale.sessions[0].goal.state = "blocked";
  stale.questions = [{ sid: item.id, jid: "stale", id: "q", kind: "clarification", title: "旧问题" }];
  // Simulate WebView pause, a desktop answer, then onResume's online event.
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  c.document.hidden = false;
  c.document.fire("visibilitychange");
  c.window.fire("online");
  old.resolve(stale);
  await settle();
  assert.equal(c.$("inbox").hidden, true, "电脑已经答完的旧问题不应在前台闪回");
  assert.equal(c.$("goalAlerts").hidden, true);
  assert.equal(pending.length, 0);
  item.goal.state = "passed";
  fresh.resolve(f.index);
  await settle();
  assert.match(c.$("goalAlerts").textContent, /目标已达成/);
  assert.equal(c.$("goalAlerts").childElementCount, 1);
  assert.ok(c.calls.every(r => r.url === "/state"));
});

test("Android home coalesces repeated questions and dismissed goal reports across WebView restarts", async () => {
  const f = modern(), vault = {};
  const main = f.index.sessions[0];
  main.unread = true;
  main.goal = { id: "g", round: 1, state: "active", objective: "校验" };
  const q = addQuestion(f, { sid: main.id });
  f.index.questions.push({ ...q });
  f.add("other");
  const boot = () => client(f.serve, { androidVault: vault });
  const first = boot();
  await settle();
  assert.equal(first.$("questionCount").textContent, "1");
  main.goal.state = "waiting";
  await refresh(first);
  assert.equal(first.$("goalAlerts").childElementCount, 1);
  findButton(first.$("goalAlerts"), "忽略提醒 main").fire();
  first.type("保留这份新任务草稿");
  first.document.hidden = true;
  first.document.fire("visibilitychange");
  const next = boot();
  await settle();
  assert.equal(next.$("prompt").value, "保留这份新任务草稿");
  for (let i = 0; i < 3; i++) {
    f.index.sessions.reverse();
    f.index.revision++;
    main.updated++;
    await refresh(next);
    assert.equal(next.$("goalAlerts").hidden, true);
    assert.equal(next.$("questionCount").textContent, "1");
    assert.equal(next.$("questions").childElementCount, 1);
  }
  assert.ok([...first.calls, ...next.calls].every(r => r.url === "/state"));
  assert.match(next.$("sessions").children.find(n => n.rowKey === main.id).getAttribute("aria-label"), /未读/);
  main.goal.round++;
  await refresh(next);
  assert.equal(next.$("goalAlerts").childElementCount, 1, "同一状态的新一轮仍应提醒");
});

test("Android home digest compares restart snapshots by event and clears only a successfully read session", async () => {
  const f = modern(), vault = {};
  const prior = Object.assign(f.index.sessions[0], {
    title: "原有失败", unread: true, status: "任务失败", attentionReason: "任务失败", attentionID: "j1"
  });
  const review = Object.assign(f.add("review", "codex", "等待审阅"), {
    unread: true, status: "待合并", attentionReason: "待合并", attentionID: "j2"
  });
  let rejectRead = false;
  const boot = () => client(url => rejectRead && url.startsWith("/session?")
    ? { statusCode: 503, error: "临时失联" } : f.serve(url), { androidVault: vault });
  const rows = c => c.$("digestRows").children;
  const badges = c => rows(c).filter(row => row.textContent.includes("新增"));
  const first = boot();
  await settle();
  assert.equal(first.$("homeDigest").hidden, false);
  assert.equal(rows(first).length, 2);
  assert.equal(badges(first).length, 0, "首配已有待办不能算作新增");
  assert.ok(first.$("syncStamp").textContent.trim());
  first.document.hidden = true;
  first.document.fire("visibilitychange");

  // Same title and status on the next task. The other task merely changed its timestamp.
  prior.attentionID = "j3";
  prior.updated++;
  review.updated++;
  f.index.sessions.reverse();
  f.index.revision++;
  const q = addQuestion(f, { sid: "another", jid: "j4", title: "选择目标" });
  Object.assign(f.index.sessions.find(s => s.id === q.sid), {
    status: "等我回答", attentionReason: "等我回答", attentionID: q.jid, unread: true
  });
  f.turns[prior.id].push({ id: "j3", provider: "claude", prompt: "检查", phase: "error", status: "任务失败" });
  const next = boot();
  await settle();
  assert.equal(rows(next).length, 3, "问题和同一任务的待答状态应合并");
  assert.match(rows(next)[0].textContent, /待答/);
  assert.match(rows(next)[1].textContent, /失败/);
  assert.match(rows(next)[2].textContent, /待审/);
  assert.equal(badges(next).length, 2);
  assert.ok(badges(next).some(row => row.textContent.includes(prior.title)));
  assert.ok(badges(next).some(row => row.textContent.includes(q.title)));
  assert.ok([...first.calls, ...next.calls].every(r => r.url === "/state"));
  async function visitFailure() {
    const failure = rows(next).find(row => row.textContent.includes(prior.title)).find(n => n.tag === "button");
    assert.ok(failure, "首页应可直达原任务");
    failure.fire();
    await settle();
    assert.equal(next.history.state.sid, prior.id);
    assert.ok(next.calls.some(r => r.url.startsWith("/session?id=main")));
    assert.equal(next.window.androidBack(), true);
    await settle();
  }
  rejectRead = true;
  await visitFailure();
  assert.equal(badges(next).length, 2, "查看失败时不得抹掉新增标记");
  rejectRead = false;
  prior.unread = false;
  await visitFailure();
  for (let i = 0; i < 2; i++) {
    f.index.revision++;
    f.index.sessions.reverse();
    prior.updated++;
    await refresh(next);
    assert.equal(badges(next).length, 1);
    assert.match(badges(next)[0].textContent, /选择目标/);
  }
  assert.ok(next.calls.filter(r => !r.url.startsWith("/state")).every(r => r.url.startsWith("/session?id=main")));
  next.document.hidden = true;
  next.document.fire("visibilitychange");
  const reopened = boot();
  await settle();
  assert.equal(badges(reopened).length, 1);
  assert.match(badges(reopened)[0].textContent, /选择目标/);
});

test("Android home suspends the index without losing an in-flight send receipt", async () => {
  const f = modern(), posted = Promise.withResolvers(), poll = Promise.withResolvers();
  let hold = false;
  const c = client(url => {
    if (url === "/send") return posted.promise;
    if (hold && url === "/state") return poll.promise;
    return f.serve(url);
  }, { androidVault: {} });
  await settle();
  c.type("生成一份合成报告");
  c.$("composer").fire("submit");
  hold = true;
  await refresh(c);
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  posted.resolve({ sids: ["main"], jids: ["synthetic"] });
  poll.resolve(f.index);
  await settle();
  hold = false;
  c.document.hidden = false;
  c.document.fire("visibilitychange");
  await settle();
  assert.equal(c.history.state.sid, "main");
  assert.equal(c.$("prompt").value, "");
  assert.equal(c.calls.filter(r => r.url === "/send").length, 1);
  assert.equal(c.$("thread").hidden, false);
});


test("answer sequence keeps the active card, returns from the original turn and advances through mixed projects", async () => {
  const f = fixture();
  f.index.projects = [{ id: "sharedA", name: "同名" }, { id: "sharedB", name: "同名" }, { id: "third", name: "第三项" }];
  const a = addQuestion(f, { project: "同名", pid: "sharedA", title: "左栏位置" });
  const b = addQuestion(f, { jid: "job-B", sid: "b", project: "同名", pid: "sharedB", title: "右栏位置" });
  const approval = addQuestion(f, { jid: "job-C", sid: "c", kind: "approval", project: "第三项", pid: "third",
    title: "访问内容", acceptsText: false, choices: [{ id: "deny/once", label: "本次拒绝" }] });
  f.index.sessions.forEach(s => { s.pid = f.index.questions.find(q => q.sid === s.id).pid; });
  const c = client((url, body) => url === "/answer" ? resolveQuestion(f, body) : f.serve(url), { code: "inbox-test" });
  await settle();
  const { $ } = c;
  const make = c.document.createElement;
  c.document.createElement = tag => {
    const node = make(tag);
    if (tag === "textarea") node.setSelectionRange = (start, end) => { node.restored = [start, end]; };
    return node;
  };
  const panel = $("panel"), first = $("questions").children[0];
  const editor = () => panel.find(n => n.tag === "textarea");
  assert.match(first.textContent, /sharedA/);
  assert.match($("questions").children[1].textContent, /sharedB/);
  findButton(first, "写答复").fire();
  const input = writeAnswer(c, "先保留左侧");
  input.selectionStart = 1;
  input.selectionEnd = 3;
  f.index.questions.reverse();
  c.window.fire("online");
  await settle();
  assert.ok(editor() === input && $("questions").children[0] === first);
  findButton(panel, "稍后处理").fire();
  assert.equal(editor().value, "");
  assert.match(panel.textContent, /右栏位置/);
  assert.equal(answerCalls(c).length, 0);
  assert.equal(c.calls.some(r => r.url.startsWith("/session?")), false);
  writeAnswer(c, "右侧再改");
  findButton(panel, "查看原对话").fire();
  await settle();
  assert.equal(c.history.state.sid, b.sid);
  $("back").fire();
  await settle();
  assert.equal(editor().value, "右侧再改");
  findButton(panel, "发送答复").fire();
  await settle();
  assert.equal(editor(), undefined);
  assert.match(panel.textContent, /访问内容/);
  assert.doesNotMatch(panel.textContent, /标为已处理|发送答复/);
  assert.equal(answerCalls(c).length, 1);
  findButton(panel, "本次拒绝").fire();
  await settle();
  assert.equal(editor().value, "先保留左侧");
  assert.deepEqual(editor().restored, [1, 3]);
  findButton(panel, "发送答复").fire();
  await settle();
  assert.deepEqual(answerCalls(c).map(({ requestID, ...body }) => body), [
    { id: b.id, jid: b.jid, answer: "右侧再改" }, { id: approval.id, jid: approval.jid, choice: "deny/once" },
    { id: a.id, jid: a.jid, answer: "先保留左侧" }
  ]);
  assert.equal($("sheet").open, false);
  assert.equal($("inbox").hidden, true);
  assert.equal($("answerRecovery").hidden, true);
});

test("answer sequence recovers an interrupted composition after the Mac closes the question", async () => {
  const f = fixture(), a = addQuestion(f);
  const c = client(f.serve, { code: "inbox-test" });
  await settle();
  findButton(c.$("questions"), "写答复").fire();
  const input = writeAnswer(c, "保留");
  input.fire("compositionstart");
  resolveQuestion(f, a);
  c.window.fire("online");
  await settle();
  input.value = "保留原图";
  input.fire("compositionend");
  assert.equal(input.readOnly, true);
  assert.match(c.$("panel").textContent, /核对显示效果/);
  c.$("close").fire();
  const resumed = client(f.serve, { local: c.local, tab: c.tab });
  await settle();
  const { $ } = resumed;
  assert.ok($("inbox").hidden && !$("answerRecovery").hidden);
  let copied;
  resumed.window.navigator.clipboard = { writeText: async text => { copied = text; } };
  findButton($("savedAnswers"), "复制草稿").fire();
  await settle();
  assert.equal(copied, "保留原图");
  findButton($("savedAnswers"), "删除草稿").fire();
  assert.equal($("answerRecovery").hidden, true);
  assert.doesNotMatch(resumed.tab.getItem("minicode.work"), /保留原图/);
  assert.deepEqual([...answerCalls(c), ...answerCalls(resumed)], []);
});


// Run the APK's prepared scripts (including androidBack and androidStorage).
// Only the Java object and the intercepted local fetch are fakes. Each new
// client gets a fresh JS context and shares only its synthetic vault.
let androidProgram;
function androidRuntime(context, vault) {
  if (!androidProgram) {
    const out = fs.mkdtempSync(path.join(require("node:os").tmpdir(), "liny-android-"));
    try {
      require("node:child_process").execFileSync(process.execPath,
        [path.join(__dirname, "../Android/web/prepare.mjs"), out]);
      androidProgram = ["bridge.js", "app.js"].map(file => fs.readFileSync(path.join(out, file), "utf8")).join("\n");
    } finally {
      fs.rmSync(out, { recursive: true, force: true });
    }
  }
  const { window, document } = context, $ = document.getElementById;
  $("welcome").append($("pairRetry"));
  for (const id of ["shade", "panelBack", "back", "clear"]) $(id).click = () => $(id).fire();
  const request = window.miniRequest, staged = new Map();
  window.LinyPhone = {
    readWork: () => vault.work ?? null,
    writeWork(value) { vault.work = value; return true; },
    prepare(id, method, url, body) {
      if (staged.has(id)) return false;
      staged.set(id, { method, url, body });
      return true;
    },
    discard: id => staged.delete(id)
  };
  context.fetch = (url, options) => {
    const [, id] = /^\/native\/([0-9a-f]{32})$/.exec(url);
    const { method, url: route, body } = staged.get(id);
    staged.delete(id);
    return request(route, { ...options, method, headers: {}, body: method === "POST" ? body : undefined });
  };
  return androidProgram;
}

function openReply(c, q, label = "写答复") {
  const card = c.$("questions").find(n => n.questionKey === JSON.stringify([q.jid, q.id]));
  assert.ok(card, "Missing question " + q.jid);
  findButton(card, label).fire();
  assert.equal(c.$("sheet").open, true);
  const editor = c.$("panel").find(n => n.tag === "textarea");
  assert.ok(editor);
  return editor;
}

test("Android answer: offline edits survive Back, closing the sheet and a new renderer without submitting", async () => {
  const f = fixture(), q = addQuestion(f), androidVault = {};
  const before = client(f.serve, { androidVault });
  await settle();
  before.window.navigator.onLine = false;
  before.window.fire("offline");
  openReply(before, q);
  writeAnswer(before, "保留第一段");
  assert.equal(before.window.androidBack(), true);
  assert.equal(before.$("sheet").open, false);
  assert.equal(openReply(before, q, "继续答复").value, "保留第一段");
  const final = "  保留第一段\n第二段换成中文。✅  ";
  writeAnswer(before, final);
  before.$("close").fire();
  assert.equal(before.$("sheet").open, false);
  before.document.hidden = true;
  before.document.fire("visibilitychange");
  before.window.fire("pagehide");
  assert.ok(androidVault.work);
  assert.equal(before.tab.getItem("minicode.work"), null);
  const after = client(f.serve, { androidVault });
  await settle();
  const draft = openReply(after, q, "继续答复");
  assert.equal(draft.value, final);
  assert.equal(draft.readOnly, false);
  assert.deepEqual([...before.calls, ...after.calls].filter(r => r.body), []);
});

test("Android answer: confirming a Chinese candidate and polling never send, two taps send one committed answer", async () => {
  const f = fixture(), q = addQuestion(f);
  let finish;
  const c = client((url, body) => url === "/answer"
    ? new Promise(resolve => { finish = () => resolve(resolveQuestion(f, body)); }) : f.serve(url),
    { androidVault: {} });
  await settle();
  const input = openReply(c, q);
  input.fire("compositionstart");
  input.value = "第一段\nbao";
  input.fire("input", { isComposing: true, inputType: "insertCompositionText" });
  c.window.fire("online");
  await settle();
  assert.ok(c.$("panel").find(n => n === input));
  const enter = { target: input, key: "Enter", keyCode: 229, isComposing: true };
  input.fire("keydown", enter);
  c.document.fire("keydown", enter);
  input.value = "第一段\n保留";
  input.fire("compositionend", { data: "保留" });
  input.fire("input", { isComposing: false, inputType: "insertText" });
  await settle();
  assert.deepEqual(c.calls.filter(r => r.body), []);
  const submit = findButton(c.$("panel"), "发送答复");
  assert.equal(submit.disabled, false);
  submit.fire();
  submit.fire();
  const [sent] = answerCalls(c);
  assert.match(sent.requestID, /^[a-f0-9]{32}$/);
  assert.deepEqual(answerCalls(c), [{ requestID: sent.requestID, jid: q.jid, id: q.id, answer: "第一段\n保留" }]);
  finish();
  await settle();
  assert.equal(c.$("inbox").hidden, true);
  assert.equal(c.calls.filter(r => r.body).length, 1);
});

test("Android answer: a late receipt for A cannot change the active editor for the same question id in B", async () => {
  const f = fixture(), androidVault = {};
  const a = addQuestion(f);
  f.index.projects.push({ id: "other", name: "第二项目" });
  const b = addQuestion(f, { sid: "b", jid: "job-B", pid: "other", project: "第二项目", member: "设计" });
  f.index.sessions.find(s => s.id === b.sid).pid = b.pid;
  let finish;
  const c = client((url, body) => url === "/answer"
    ? new Promise(resolve => { finish = () => resolve(resolveQuestion(f, body)); }) : f.serve(url),
    { androidVault });
  await settle();
  openReply(c, a);
  writeAnswer(c, "同意第一项目");
  findButton(c.$("panel"), "发送答复").fire();
  if (c.$("sheet").open) c.window.androidBack();
  const editor = openReply(c, b);
  writeAnswer(c, "第二项目等我再确认");
  editor.selectionStart = editor.selectionEnd = 4;
  f.index.questions.reverse();
  c.window.fire("online");
  await settle();
  finish();
  await settle();
  assert.equal(c.$("sheet").open, true);
  assert.ok(c.$("panel").find(n => n === editor));
  assert.equal(editor.value, "第二项目等我再确认");
  assert.equal(editor.selectionStart, 4);
  assert.equal(editor.readOnly, false);
  assert.equal(answerCalls(c).length, 1);
  assert.equal(answerCalls(c)[0].jid, a.jid);
  assert.equal(c.$("questionCount").textContent, "1");
  const message = c.$("panelMessage").hidden ? "" : c.$("panelMessage").textContent;
  const resumed = client(f.serve, { androidVault });
  await settle();
  assert.equal(openReply(resumed, b, "继续答复").value, "第二项目等我再确认");
  assert.deepEqual(resumed.calls.filter(r => r.body), []);
  assert.notEqual(message, "已提交答复", "The older answer is not a receipt for the active question");
});

test("Android answer: withdrawing an offline text reply unlocks its draft and reconnect never revives it", async () => {
  const f = fixture(), q = addQuestion(f);
  const c = client((url, body) => url === "/answer" ? resolveQuestion(f, body) : f.serve(url),
    { androidVault: {} });
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  openReply(c, q);
  writeAnswer(c, "原答复");
  const submit = findButton(c.$("panel"), "发送答复");
  submit.fire();
  submit.fire();
  if (c.$("sheet").open) c.window.androidBack();
  findButton(c.$("questions"), "取消发送").fire();
  const input = openReply(c, q, "继续答复");
  assert.equal(input.value, "原答复");
  assert.equal(input.readOnly, false);
  writeAnswer(c, "更新后的答复");
  c.window.navigator.onLine = true;
  c.window.fire("online");
  await settle();
  assert.deepEqual(c.calls.filter(r => r.body), []);
  assert.equal(c.$("panel").find(n => n.tag === "textarea").value, "更新后的答复");
  findButton(c.$("panel"), "发送答复").fire();
  await settle();
  const [sent] = answerCalls(c);
  assert.deepEqual(answerCalls(c), [{ jid: q.jid, id: q.id, answer: "更新后的答复", requestID: sent.requestID }]);
  assert.equal(c.calls.filter(r => r.body).length, 1);
});

test("Android answer: late success never overwrites the next question's rejection in the same job", async () => {
  const f = fixture(), a = addQuestion(f), b = addQuestion(f, { id: "question/1", title: "保留哪几段？" });
  let finish;
  const reason = "请写出需要保留的段落编号";
  const c = client((url, body) => {
    if (url !== "/answer") return f.serve(url);
    if (body.id === a.id) return new Promise(resolve => { finish = () => resolve(resolveQuestion(f, body)); });
    return { statusCode: 400, error: reason };
  }, { androidVault: {} });
  await settle();
  openReply(c, a);
  writeAnswer(c, "第二版");
  findButton(c.$("panel"), "发送答复").fire();
  // Older clients go via Back. Exercise the direct action when available.
  const next = c.$("panel").find(n => n.tag === "button" && n.textContent === "下一条" && !n.hidden);
  if (next) next.fire();
  else {
    if (c.$("sheet").open) c.window.androidBack();
    openReply(c, b);
  }
  assert.ok(c.$("panel").textContent.includes(b.title));
  const input = writeAnswer(c, "中间几段");
  findButton(c.$("panel"), "发送答复").fire();
  await settle();
  const replies = answerCalls(c);
  assert.deepEqual(replies.map(r => [r.jid, r.id, r.answer]), [[a.jid, a.id, "第二版"], [b.jid, b.id, "中间几段"]]);
  assert.notEqual(replies[0].requestID, replies[1].requestID);
  const rejection = c.$("panelMessage").textContent;
  assert.ok(rejection.includes(reason));
  finish();
  await settle();
  assert.equal(c.$("sheet").open, true);
  assert.ok(c.$("panel").find(n => n === input));
  assert.equal(input.value, "中间几段");
  assert.equal(input.readOnly, false);
  assert.equal(c.$("panelMessage").hidden, false);
  assert.equal(c.$("panelMessage").textContent, rejection);
  assert.equal(c.calls.filter(r => r.body).length, 2);
});


test("composer treats WebView adjustResize as a keyboard without shrinking the visible area twice", async () => {
  const c = client(fixture().serve, { code: "test-pair", screen: { width: 720, height: 360 } });
  await settle();
  const { $, document, window } = c;
  const shell = $("shell"), field = $("prompt");
  document.activeElement = field;
  field.fire("focus");
  for (const height of [173, 360, 162, 360]) {
    window.innerHeight = window.visualViewport.height = height;
    window.fire("resize");
    assert.equal(shell.style.height, height + "px");
    assert.equal(shell.classList.contains("keyboard"), height < 360);
    assert.equal(shell.classList.contains("short"), height < 220);
  }
  window.innerWidth = 320;
  window.innerHeight = window.visualViewport.height = 568;
  window.fire("resize");
  assert.equal(shell.classList.contains("keyboard"), false);
});

test("WebView search keeps space for results after adjustResize and releases the composer on exit", async () => {
  const c = client(modern().serve, { androidComposer: true, screen: { width: 568, height: 320 } });
  await settle();
  const { $, window } = c, shell = $("shell");
  c.type("首页草稿");
  $("find").click();
  $("query").value = "main";
  $("query").fire("input");
  composerViewport(c, 568, 148);
  assert.ok(shell.classList.contains("keyboard"));
  assert.ok(shell.classList.contains("list-search"));
  composerViewport(c, 568, 320);
  $("prompt").focus();
  composerViewport(c, 568, 148);
  assert.ok(!shell.classList.contains("list-search"), "editing a filtered list draft must leave the composer visible");
  composerViewport(c, 568, 320);
  $("query").focus();
  await openMain(c);
  assert.ok(!shell.classList.contains("list-search"), "a retained home filter must not hide the thread composer");
  composerViewport(c, 568, 320);
  $("findTurn").click();
  composerViewport(c, 568, 148);
  assert.ok(shell.classList.contains("keyboard"));
  window.androidBack();
  composerViewport(c, 568, 320);
  window.androidBack();
  await settle();
  assert.equal($("query").value, "main");
  $("query").focus();
  assert.ok(shell.classList.contains("list-search"));
  window.androidBack();
  assert.ok(!shell.classList.contains("list-search"));
  assert.equal($("prompt").value, "首页草稿");
  assert.equal(c.calls.filter(call => call.body).length, 0);
});

test("WebView keeps jump-to-latest outside the scrollable dock above a tall keyboard viewport", async () => {
  const c = client(modern().serve, { androidComposer: true, screen: { width: 400, height: 850 } });
  await settle();
  await openMain(c);
  const { $ } = c;
  Object.assign($("main"), { scrollHeight: 1900, clientHeight: 360, scrollTop: 140 });
  $("main").fire("scroll");
  $("prompt").focus();
  for (const height of [480, 298, 455, 850]) {
    composerViewport(c, 400, height);
    assert.equal($("latest").hidden, false);
    assert.ok($(height < 850 ? "navigation" : "dock").children.includes($("latest")));
  }
});

test("WebView question actions distinguish matching buttons by the current project, member and question", async () => {
  const f = fixture();
  const first = addQuestion(f, { member: "审阅甲", title: "保留文案吗？" });
  const second = addQuestion(f, { sid: "b", jid: "job-B", member: "审阅乙", title: "保留图片吗？" });
  const c = client(f.serve, { androidComposer: true });
  await settle();
  const { $ } = c;
  function description(root, button) {
    const refs = button.getAttribute("aria-describedby");
    assert.ok(refs);
    return refs.split(" ").map(id => root.find(node => node.id === id)?.textContent).join(" ");
  }
  const cards = $("questions").children;
  for (const [index, question] of [first, second].entries()) {
    for (const label of ["第一个版本", "写答复", "标为已处理"]) {
      assert.equal(description(cards[index], findButton(cards[index], label)), "项目 · " + question.member + " " + question.title);
    }
  }
  findButton(cards[1], "写答复").fire();
  const panel = $("panel"), editor = panel.find(node => node.tag === "textarea");
  assert.equal(description(panel, editor), "项目 · 审阅乙 保留图片吗？");
  second.title = "保留两张图片吗？";
  await refresh(c);
  assert.equal(description(panel, findButton(panel, "发送答复")), "项目 · 审阅乙 保留两张图片吗？");
  assert.equal(description(panel, editor), "项目 · 审阅乙 保留两张图片吗？");
  assert.equal(answerCalls(c).length, 0);
});

test("composer expands in place, preserves selection and releases the conversation on collapse", async () => {
  const f = fixture();
  f.add("other", "codex");
  const c = client(f.serve, { code: "test-pair", screen: { width: 320, height: 568 } });
  await settle();
  const { $, document, window } = c;
  const button = $("expandPrompt"), field = $("prompt"), shell = $("shell");
  const draft = "语音输入后改字🙂\n".repeat(60);
  c.type(draft);
  const target = $("targetText").textContent;
  field.selectionStart = 2;
  field.selectionEnd = 5;
  field.focus = () => { document.activeElement = field; field.fire("focus"); };
  button.fire();
  assert.equal(document.activeElement, field);
  assert.equal(button.getAttribute("aria-expanded"), "true");
  assert.equal(button.getAttribute("aria-label"), "收起输入框");
  assert.ok(shell.classList.contains("prompt-expanded"));
  window.visualViewport.height = 260;
  window.visualViewport.fire("resize");
  assert.equal(field.value, draft);
  assert.deepEqual([field.selectionStart, field.selectionEnd], [2, 5]);
  assert.equal($("targetText").textContent, target);
  document.fire("keydown", { key: "Escape" });
  assert.equal(button.getAttribute("aria-expanded"), "false");
  assert.equal(button.getAttribute("aria-label"), "展开输入框");
  button.fire();
  $("sessions").children[0].fire();
  await settle();
  assert.ok(!shell.classList.contains("prompt-expanded"));
  $("back").fire();
  await settle();
  assert.equal(field.value, draft);
  assert.equal(c.calls.some(call => ["/send", "/work"].includes(call.url)), false);
});

test("composer ignores shortcut Enter throughout IME composition even with missing event flags", async () => {
  const f = fixture();
  const c = client(url => url === "/send" ? new Promise(() => {}) : f.serve(url), { code: "test-pair" });
  await settle();
  const field = c.$("prompt");
  const shortcut = { key: "Enter", ctrlKey: true, keyCode: 13, isComposing: false };
  field.fire("compositionstart");
  c.type("中文pin");
  field.fire("keydown", shortcut);
  assert.equal(c.calls.filter(row => row.url === "/send").length, 0);
  field.fire("compositionend");
  c.type("中文拼写");
  field.fire("keydown", { key: "Enter" });
  field.fire("keydown", shortcut);
  assert.deepEqual(c.calls.filter(row => row.url === "/send").map(row => row.body.prompt), ["中文拼写"]);
});

test("composer focuses a quick target only on a deliberate available pick", async () => {
  const f = fixture();
  f.index.providers[0].available = false;
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  let focuses = 0;
  $("prompt").focus = () => { focuses++; };
  c.type("继续写我的任务");
  $("providers").children[0].fire();
  assert.equal(focuses, 0);
  $("providers").children[1].fire();
  assert.equal(focuses, 1);
  c.window.fire("online");
  await settle();
  assert.equal(focuses, 1);
  assert.equal($("prompt").value, "继续写我的任务");
  assert.equal(c.calls.some(row => row.url === "/send" || row.url === "/work"), false);
});


// Simulate WebView layout without depending on browser text metrics. The first
// turn can change height while another conversation is in the foreground.
function readingLayout(c, first = 300) {
  const main = c.$("main"), host = c.$("turns");
  Object.assign(main, { scrollHeight: first + 900, clientHeight: 200 });
  const create = c.document.createElement;
  c.document.createElement = tag => {
    const node = create(tag);
    if (tag === "article") node.getBoundingClientRect = () => {
      const index = host.children.indexOf(node);
      const top = (index ? first + (index - 1) * 300 : 0) - main.scrollTop;
      return { top, bottom: top + (index ? 300 : first) };
    };
    return node;
  };
  return main;
}

test("M051 reading returns to the same turn after team switches, hiding in search and tab reload", async () => {
  const f = modern();
  f.index.sessions[0].groupID = f.add("peer").groupID = "group";
  for (const sid of ["main", "peer"]) f.turns[sid] = [0, 1, 2, 3].map(i =>
    ({ id: "turn-" + i, answer: "同名 " + i, provider: "codex" }));
  const c = client(f.serve, { code: "test-pair" });
  const view = readingLayout(c);
  await settle();
  await openMain(c);
  const { $ } = c;
  view.scrollTop = 345;
  view.fire("scroll");
  $("findTurn").fire();
  $("turnQuery").value = "同名 3";
  $("turnQuery").fire("input");
  view.scrollTop = 800;
  $("team").children[1].fire();
  await settle();
  assert.equal(c.history.state.sid, "peer");
  assert.equal(view.scrollTop, view.scrollHeight);
  view.scrollTop = 125;
  view.fire("scroll");
  $("team").children[0].fire();
  await settle();
  assert.equal(view.scrollTop, 345);
  assert.equal($("latest").hidden, false);
  view.scrollTop = 380;
  view.fire("scroll");
  $("findTurn").fire();
  $("turnQuery").value = "同名 0";
  $("turnQuery").fire("input");
  view.scrollTop = 0;
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  assert.doesNotMatch(c.tab.getItem("minicode.work"), /同名/);
  const other = client(f.serve, { local: c.local, tab: c.tab, initial: { sid: "main" } });
  const resumed = readingLayout(other, 420);
  await settle();
  assert.equal(resumed.scrollTop, 500);
  assert.equal(other.$("latest").hidden, false);
  await refresh(other);
  assert.equal(resumed.scrollTop, 500);
  other.$("latest").fire();
  other.window.fire("pagehide");
  const after = client(f.serve, { local: c.local, tab: c.tab, initial: { sid: "main" } });
  const bottom = readingLayout(after);
  await settle();
  assert.equal(bottom.scrollTop, bottom.scrollHeight);
});

test("M051 reading applies only to the original project and pairing and never overrides an explicit source", async () => {
  const f = modern();
  const q = addQuestion(f, { sid: "main", jid: "source" });
  f.turns.main.push(...[1, 2, 3].map(i => ({ id: "turn-" + i, answer: "第" + i + "条", provider: "codex" })));
  const c = client(f.serve, { code: "test-pair" });
  const view = readingLayout(c);
  await settle();
  await openMain(c);
  view.scrollTop = 445;
  view.fire("scroll");
  c.$("back").fire();
  await settle();
  findButton(c.$("questions"), "查看原对话").fire();
  await settle();
  assert.equal(c.$("turns").find(n => n.questionKey && n.scrolled === "center")?.scrolled, "center");
  assert.notEqual(view.scrollTop, 445);
  const reload = async () => {
    const d = client(f.serve, { local: c.local, tab: c.tab, initial: { sid: q.sid } });
    const v = readingLayout(d);
    await settle();
    return v;
  };
  assert.equal((await reload()).scrollTop, 445);
  f.index.sessions.find(s => s.id === q.sid).pid = "other";
  const other = await reload();
  assert.equal(other.scrollTop, other.scrollHeight);
  f.index.sessions.find(s => s.id === q.sid).pid = "p";
  c.window.fire("storage", { key: "minicode.token", newValue: null });
  c.window.fire("pagehide");
  const changed = await reload();
  assert.equal(changed.scrollTop, changed.scrollHeight);
});


test("a rewritten tail keeps horizontal code positions and copies only the latest text", async () => {
  const f = modern();
  const code = "  a\t" + "内容".repeat(60) + " 👩🏽‍💻";
  const prefix = "~~~js\r\n" + code + "\r\n~~~\r\n";
  const tail = { id: "current", prompt: "示例", provider: "codex", answer: prefix + "初稿", running: true };
  f.turns.main.push({ id: "history", answer: "历史", provider: "codex" }, tail);
  const c = streamingClient(f);
  await settle();
  await openMain(c);
  const rows = c.$("turns"), old = rows.children[0], pre = rows.lastChild.find(n => n.tag === "pre");
  let copied;
  c.window.navigator.clipboard = { writeText: async value => { copied = value; } };
  pre.scrollLeft = 86;
  tail.answer = prefix + "终稿";
  await refresh(c);
  assert.ok(rows.children[0] === old);
  assert.ok(rows.lastChild.find(n => n.tag === "pre") === pre);
  assert.equal(pre.scrollLeft, 86);
  assert.match(rows.lastChild.textContent, /终稿$/);
  await findButton(rows.lastChild, "复制代码").fire();
  assert.equal(copied, code);
  tail.answer += "\n~~~txt\n" + code + "\n甲";
  await refresh(c);
  const open = rows.lastChild.find(n => n.tag === "pre" && n !== pre);
  open.scrollLeft = 53;
  tail.answer = tail.answer.slice(0, -1) + "乙\n~~~\n结束";
  tail.running = false;
  await refresh(c);
  assert.ok(rows.lastChild.find(n => n === open));
  assert.equal(open.scrollLeft, 53);
  await findButton(open.parent, "复制代码").fire();
  assert.equal(copied, code + "\n乙");
  await findButton(rows.lastChild, "复制回复").fire();
  assert.equal(copied, tail.answer);
  assert.deepEqual(c.errors, []);
});

test("an open code fence streams without rereading its DOM and can reinterpret a split closing line", async () => {
  const f = modern();
  const code = "旧行\n".repeat(200) + "最后";
  const tail = { id: "current", prompt: "示例", provider: "codex", answer: "~~~~txt\n" + code };
  f.turns.main.push({ id: "history", answer: "历史", provider: "codex" }, tail);
  const c = streamingClient(f);
  await settle();
  await openMain(c);
  const pre = c.$("turns").lastChild.find(n => n.tag === "pre");
  let reads = 0;
  const text = Object.getOwnPropertyDescriptor(Element.prototype, "textContent");
  Object.defineProperty(pre, "textContent", {
    get() { reads++; return text.get.call(this); }, set(value) { text.set.call(this, value); }
  });
  for (const [chunk, suffix] of [
    ["一行\r\n", "一行\n"], ["~~~", "一行\n~~~"], ["~", "一行"],
    ["more\r", "一行\n~~~~more\r"], ["\n\n~~~~", "一行\n~~~~more\n"], ["\n正文", "一行\n~~~~more\n"]
  ]) {
    tail.answer += chunk;
    await refresh(c);
    assert.equal(text.get.call(pre), code + suffix);
  }
  assert.equal(reads, 0);
  assert.match(c.$("turns").textContent, /正文$/);
  assert.deepEqual(c.errors, []);
});

test("a selection in a reused answer survives a control rebuild and pauses following", async () => {
  const f = modern();
  const tail = { id: "current", prompt: "示例", provider: "codex", running: true, answer: "~~~txt\n选中这部分\n~~~\n原文" };
  f.turns.main.push({ id: "history", answer: "历史", provider: "codex" }, tail);
  const c = streamingClient(f);
  await settle();
  await openMain(c);
  const rows = c.$("turns"), view = c.$("main"), block = rows.lastChild.find(n => n.className === "answer");
  Object.assign(view, { scrollHeight: 1020, clientHeight: 320, scrollTop: 700 });
  const node = { nodeType: 3, data: "选中这部分" };
  rows.contains = value => value === node && !!rows.find(n => n === block);
  const selection = {
    setBaseAndExtent(anchorNode, anchorOffset, focusNode, focusOffset) {
      Object.assign(this, { anchorNode, anchorOffset, focusNode, focusOffset, isCollapsed: false });
    }
  };
  selection.setBaseAndExtent(node, 4, node, 1);
  c.window.getSelection = () => selection;
  // Moving a block to the rebuilt article collapses its live range in the old parent.
  const remove = block.remove.bind(block);
  block.remove = () => {
    Object.assign(selection, { anchorNode: rows, focusNode: rows, anchorOffset: 0, focusOffset: 0, isCollapsed: true });
    remove();
  };
  tail.running = false;
  tail.status = "已完成";
  tail.answer += "\n补充";
  view.scrollHeight += 100;
  await refresh(c);
  assert.ok(rows.contains(node));
  assert.ok(selection.anchorNode === node && selection.focusNode === node);
  assert.deepEqual([selection.anchorOffset, selection.focusOffset], [4, 1]);
  assert.equal(view.scrollTop, 700);
  assert.equal(c.$("latest").hidden, false);
  selection.isCollapsed = true;
  c.$("latest").fire();
  assert.equal(view.scrollTop, view.scrollHeight);
  assert.deepEqual(c.errors, []);
});


test("a short upward read stays put during streaming until the end is actually reached", async () => {
  const f = fixture();
  f.add("read").running = true;
  const live = { id: "job", provider: "codex", running: true, answer: "正文" };
  f.turns.read.push(live);
  const { $, window } = client(f.serve, { local: memory([["minicode.token", "test-device"]]), initial: { sid: "read" } });
  await settle();
  const view = $("main");
  Object.assign(view, { scrollHeight: 2400, clientHeight: 500, scrollTop: 1868 });
  view.fire("scroll");
  assert.equal($("latest").hidden, false);
  live.answer += "\n补充";
  view.scrollHeight += 180;
  window.fire("online");
  await settle();
  assert.match($("turns").textContent, /补充/);
  assert.equal(view.scrollTop, 1868);
  view.scrollTop = view.scrollHeight - view.clientHeight - 0.5;
  view.fire("scroll");
  assert.equal($("latest").hidden, true);
  live.answer += "\n结论";
  view.scrollHeight += 80;
  window.fire("online");
  await settle();
  assert.equal(view.scrollTop, view.scrollHeight);
});

test("compact screens keep the same jump-to-latest control while reading", async () => {
  const f = fixture();
  f.add("read");
  f.turns.read.push({ id: "job", provider: "codex", answer: "合成正文" });
  const { $, window } = client(f.serve, { local: memory([["minicode.token", "test-device"]]),
    initial: { sid: "read" }, screen: { width: 320, height: 568, visible: 260 } });
  await settle();
  const view = $("main"), latest = $("latest"), viewport = window.visualViewport;
  Object.assign(view, { scrollHeight: 2400, clientHeight: 150, scrollTop: 100 });
  view.fire("scroll");
  assert.equal(latest.hidden, false);
  assert.ok($("navigation").children.includes(latest));
  assert.doesNotMatch(source("app.css"), /#shell\.compact #latest\s*\{\s*display:\s*none/);
  $("findTurn").fire();
  assert.equal(latest.hidden, true);
  $("turnClose").fire();
  assert.equal(latest.hidden, false);
  viewport.height = 568;
  viewport.fire("resize");
  assert.ok($("dock").children.includes(latest));
  assert.ok(!$("navigation").children.includes(latest));
  viewport.height = 260;
  viewport.fire("resize");
  assert.ok($("navigation").children.includes(latest));
  assert.equal(view.scrollTop, 100);
  latest.fire();
  assert.equal(latest.hidden, true);
  assert.equal(view.scrollTop, view.scrollHeight);
});


test("connection panel tracks the current failure, even while the panel stays open", async () => {
  const f = fixture();
  let problem = null;
  const c = client(url => problem || f.serve(url), { code: "test-pair" });
  await settle();
  c.type("这份草稿不提交");
  c.$("connection").fire();
  const panel = c.$("panel");
  assert.match(panel.textContent, /已连接电脑/);
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  assert.match(panel.textContent, /手机暂时离线/);
  assert.doesNotMatch(panel.textContent, /已连接电脑/);
  assert.match(panel.textContent, /待连接/);
  c.window.navigator.onLine = true;
  for (const reason of ["中继连接繁忙，请稍后重试。", "电脑未响应，正在重新连接。", "新地址未识别原配对。"]) {
    problem = { statusCode: 503, error: reason };
    await findButton(panel, "刷新连接").fire();
    await settle();
    assert.ok(panel.textContent.includes(reason), panel.textContent);
    assert.doesNotMatch(panel.textContent, /已连接电脑|任务不受影响/);
    assert.equal(c.$("sheet").open, true);
  }
  c.$("close").fire();
  c.$("connection").fire();
  assert.match(panel.textContent, /新地址未识别原配对/);
  problem = null;
  c.window.fire("online");
  await settle();
  assert.match(panel.textContent, /已连接电脑/);
  assert.doesNotMatch(panel.textContent, /新地址未识别原配对|待连接/);
  assert.equal(c.$("prompt").value, "这份草稿不提交");
  assert.equal(c.calls.filter(call => call.body && call.url !== "/pair").length, 0);
});

test("connection hints distinguish an offline phone on cold start from a later host failure", async () => {
  const f = fixture();
  const local = memory([["minicode.token", "test-device"]]);
  let outcome = "offline";
  const c = client(url => {
    if (outcome === "offline") throw new Error("failed transport");
    if (outcome === "host") return { statusCode: 504, error: "电脑未响应，正在重新连接。" };
    return f.serve(url);
  }, { local });
  c.window.navigator.onLine = false;
  await settle();
  assert.match(c.$("welcomeBody").textContent, /手机暂时离线/);
  assert.doesNotMatch(c.$("welcomeBody").textContent, /重新扫码|配对已失效/);
  assert.equal(c.$("pairRetry").hidden, false);
  outcome = "host";
  c.window.navigator.onLine = true;
  c.window.fire("online");
  await settle();
  assert.match(c.$("welcomeBody").textContent, /电脑未响应/);
  assert.doesNotMatch(c.$("welcomeBody").textContent, /手机暂时离线/);
  outcome = "up";
  c.$("pairRetry").fire();
  await settle();
  assert.equal(c.$("home").hidden, false);
  assert.equal(c.$("notice").hidden, true);
  assert.equal(local.getItem("minicode.token"), "test-device");
  assert.deepEqual(c.calls.map(c => c.url), ["/state", "/state", "/state"]);
});


test("a restored tab cannot replay a different pairing's pending send after missing a storage event", async () => {
  const f = fixture();
  const missingReceipt = url => {
    if (url === "/send") throw new Error("模拟回执丢失");
    return f.serve(url);
  };
  const a = client(missingReceipt, { code: "test-pair" });
  await settle();
  a.type("甲电脑的待核对任务");
  a.$("composer").fire("submit");
  await settle();
  assert.equal(a.calls.filter(row => row.url === "/send").length, 1);
  const retry = client(missingReceipt, { local: a.local, tab: a.tab });
  await settle();
  assert.equal(retry.calls.filter(r => r.url === "/send").length, 0, "a refresh alone cannot send an unconfirmed task");
  findButton(retry.$("dispatch"), "按原编号重试").fire();
  await settle();
  assert.deepEqual(retry.calls.filter(row => row.url === "/send"), a.calls.filter(row => row.url === "/send"));
  // While the first tab is discarded, a second tab pairs with a different
  // computer on this same relay. The old tab's sessionStorage survives.
  const b = client(url => url === "/pair" ? { token: "test-replacement" } : f.serve(url),
    { local: a.local, code: "replacement-pair" });
  await settle();
  const restored = client(f.serve, { local: b.local, tab: a.tab });
  await settle();
  assert.equal(restored.calls[0].auth, "Bearer test-replacement");
  assert.deepEqual(restored.calls.map(row => row.url), ["/state"]);
  assert.equal(restored.$("prompt").value, "");
});

test("draft ownership survives reload but not a missed pairing change on the same relay", async () => {
  const f = fixture();
  const a = client(f.serve, { code: "test-pair" });
  await settle();
  a.type("原电脑的未发草稿");
  await settle();
  const same = client(f.serve, { local: a.local, tab: a.tab });
  await settle();
  assert.equal(same.$("prompt").value, "原电脑的未发草稿");
  assert.doesNotMatch(a.tab.getItem("minicode.work"), /test-device|test-pair/);
  a.local.setItem("minicode.token", "test-replacement");
  const other = client(f.serve, { local: a.local, tab: a.tab });
  await settle();
  assert.equal(other.$("prompt").value, "");
  assert.deepEqual(other.calls.map(row => row.url), ["/state"]);
});

test("a discarded tab's session link cannot mark the new pairing's same-named session read", async () => {
  const f = fixture();
  f.add("shared");
  const a = client(f.serve, { code: "test-pair" });
  await settle();
  a.$("sessions").children[0].fire();
  await settle();
  const initial = a.history.state;
  assert.equal(initial.sid, "shared");
  assert.doesNotMatch(JSON.stringify(initial), /test-device|test-pair/);
  const same = client(f.serve, { local: a.local, tab: a.tab, initial });
  await settle();
  assert.ok(same.calls.some(row => row.url.startsWith("/session?")));
  a.local.setItem("minicode.token", "test-replacement");
  const other = client(f.serve, { local: a.local, tab: a.tab, initial });
  await settle();
  other.window.fire("popstate", { state: initial });
  await settle();
  assert.equal(other.calls.some(row => row.url.startsWith("/session?")), false);
  assert.equal(other.$("home").hidden, false);
});

test("unbound legacy browser work is never auto-submitted using the current pairing", async () => {
  const f = fixture();
  const legacy = JSON.stringify([[["", "旧版标签页文字"]], [], [["", {
    pid: "scratch", sid: "", requestID: "0".repeat(32), prompt: "旧版待核对请求"
  }]]]);
  const c = client(f.serve, {
    local: memory([["minicode.token", "test-replacement"]]),
    tab: memory([["minicode.work", legacy]])
  });
  await settle();
  assert.equal(c.tab.getItem("minicode.work"), legacy);
  assert.deepEqual(c.calls.map(row => row.url), ["/state"]);
  assert.equal(c.$("prompt").value, "");
});


test("M001 same-name projects stay distinct across inbox, fresh polls, selector and original job", async () => {
  const f = fixture();
  const projects = ["aabbcc1001", "aabbcc2002", "review", "failure", "finished"];
  f.index.projects = projects.map((id, i) => ({ id, name: ["图册", "图册", "批注", "索引", "导出"][i] }));
  const ask = (pid, sid, jid) => {
    Object.assign(f.add(sid, "codex", "选择尺寸"), { pid, updated: 3, unread: true, status: "等我回答",
      attentionReason: "等我回答", attentionID: jid });
    return addQuestion(f, { pid, sid, jid, project: "图册", title: "保留原图？", member: "评审" });
  };
  ask(projects[0], "first", "job-1");
  const second = ask(projects[1], "second", "job-2");
  Object.assign(f.add("r", "codex", "标注样式"), { pid: "review", updated: 4, running: true, activeID: "recent",
    status: "执行中", attentionID: "earlier", attentionReason: "待合并" });
  Object.assign(f.add("f", "codex", "全量测试"), { pid: "failure", updated: 1, unread: true,
    status: "未完成", attentionID: "test", attentionReason: "任务失败" });
  Object.assign(f.add("d", "codex", "导出目录"), { pid: "finished", updated: 5, unread: true,
    status: "已完成", attentionID: "", attentionReason: "" });
  const c = client((url, body) => url === "/answer" ? resolveQuestion(f, body) : f.serve(url),
    { code: "m001-synthetic" });
  await settle();
  const { $ } = c;
  const cards = () => $("questions").children;
  const textFor = sid => $("sessions").children.find(row => row.rowKey === sid).textContent;
  assert.equal(cards().length, 2);
  assert.notEqual(cards()[0].textContent, cards()[1].textContent);
  assert.match(cards()[0].textContent, /aabbcc1 · 图册/);
  assert.match(cards()[1].textContent, /aabbcc2 · 图册/);
  assert.match(textFor("first"), /aabbcc1 · 图册/);
  assert.match(textFor("second"), /aabbcc2 · 图册/);
  assert.doesNotMatch(textFor("r"), /review ·/);
  $("project").fire();
  findButton($("panel"), "aabbcc2 · 图册").fire();
  assert.equal($("folder").textContent, "aabbcc2 · 图册");
  findButton(cards()[1], "写答复").fire();
  assert.match($("panel").textContent, /aabbcc2 · 图册/);
  const input = writeAnswer(c, "按原尺寸");
  f.index.projects.reverse();
  await refresh(c);
  assert.equal($("panel").find(n => n.tag === "textarea"), input);
  assert.match($("panel").textContent, /aabbcc2 · 图册/);
  f.index.projects.find(p => p.id === projects[0]).name = "另一个项目";
  await refresh(c);
  assert.doesNotMatch($("panel").textContent, /aabbcc2/);
  assert.match(cards()[0].textContent, /另一个项目/);
  assert.doesNotMatch(cards()[1].textContent, /aabbcc2/);
  assert.equal(input.value, "按原尺寸");
  assert.equal(c.calls.some(call => call.url.startsWith("/session?")), false);
  assert.deepEqual(answerCalls(c), []);
  findButton($("panel"), "发送答复").fire();
  await settle();
  assert.equal(answerCalls(c).length, 1);
  assert.equal(answerCalls(c)[0].jid, second.jid);
  assert.equal(answerCalls(c)[0].id, second.id);
  assert.equal(answerCalls(c)[0].answer, "按原尺寸");
});

test("M001 project labels are searchable for archived folders and differ from the scratch option", async () => {
  const f = fixture();
  f.index.projects = [{ id: "01abcd000", name: "无项目对话" }];
  for (const [sid, pid] of [["x", "dead00100"], ["y", "dead00200"], ["z", "01abcd000"]]) {
    Object.assign(f.add(sid, "codex", "同名会话"), { pid, unread: true });
  }
  const c = client(f.serve, { code: "m001-archive" });
  await settle();
  const { $ } = c;
  assert.match($("sessions").textContent, /dead001 · 原项目/);
  assert.match($("sessions").textContent, /dead002 · 原项目/);
  $("project").fire();
  findButton($("panel"), "无项目对话");
  findButton($("panel"), "01abcd · 无项目对话").fire();
  assert.equal($("folder").textContent, "01abcd · 无项目对话");
  $("find").fire();
  $("query").value = "dead002";
  $("query").fire("input");
  assert.deepEqual($("sessions").children.map(node => node.rowKey), ["y"]);
  assert.equal(c.calls.some(call => call.url.startsWith("/session?")), false);
});

test("M001 home search and accessible text include both the current state and earlier review", async () => {
  const f = fixture();
  Object.assign(f.add("active", "codex", "排版"), {
    status: "执行中", running: true, activeID: "current", attentionReason: "待合并", attentionID: "earlier"
  });
  Object.assign(f.add("failed", "codex", "测试"), {
    status: "未完成", unread: true, attentionReason: "任务失败", attentionID: "failure"
  });
  Object.assign(f.add("done", "codex", "发布"), {
    status: "已完成", attentionReason: "", attentionID: "historical"
  });
  const c = client(f.serve, { code: "m001-search" });
  await settle();
  const { $ } = c;
  const search = term => {
    $("query").value = term;
    $("query").fire("input");
    return $("sessions").children.map(row => row.rowKey);
  };
  $("find").fire();
  assert.deepEqual(search("待合并"), ["active"]);
  const active = $("sessions").children[0];
  for (const label of [active.textContent, active.getAttribute("aria-label")]) {
    assert.match(label, /执行中/);
    assert.match(label, /待合并/);
  }
  assert.deepEqual(search("未完成"), ["failed"]);
  assert.deepEqual(search("失败"), ["failed"]);
  assert.match($("sessions").children[0].getAttribute("aria-label"), /未读.*任务失败/);
  assert.deepEqual(search("已完成"), ["done"]);
  assert.equal(c.calls.some(call => call.url.startsWith("/session?")), false);
});


test("choice-only draft keeps the selected project and direct settings when composing from another conversation", async () => {
  const f = modern();
  f.index.projects.push({ id: "second", name: "项目" });
  f.index.providers[1].supportsCodexFast = true;
  const serve = url => url === "/send" ? { sids: ["main"] } : f.serve(url);
  const c = client(serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("project").fire();
  $("panel").children.filter(n => n.tag === "button").at(-1).fire();
  $("providers").children[1].fire();
  $("settings").fire();
  phoneSetting($, "模型", "selected");
  phoneSetting($, "思考强度", "high");
  phoneSetting($, "工作模式", "edit");
  const fast = phoneSetting($, "快速模式");
  fast.checked = true;
  fast.fire("change");
  $("close").fire();
  const d = client(serve, { local: c.local, tab: c.tab });
  await settle();
  await openMain(d);
  d.$("compose").fire();
  await settle();
  assert.equal(d.calls.some(call => call.url === "/send"), false);
  d.type("保留手选配置");
  d.$("composer").fire("submit");
  await settle();
  const body = d.calls.find(call => call.url === "/send").body;
  assert.equal(body.pid, "second");
  assert.equal(body.sid, "");
  assert.deepEqual(body.targets, [
    { provider: "codex", model: "selected", effort: "high", mode: "edit", botID: "", codexFast: true }
  ]);
  // Once the receipt arrives, composing from a conversation may seed the next draft again.
  d.$("compose").fire();
  await settle();
  assert.equal(d.$("targetText").textContent, "Claude");
});

test("choice-only draft retains the chosen Bot snapshot until updated explicitly", async () => {
  const f = modern();
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  c.$("parallel").fire();
  const rows = c.$("panel").children.filter(n => n.tag === "button");
  rows[0].fire();
  rows.at(-1).fire();
  c.$("close").fire();
  f.index.bots[0].mode = "agent";
  const d = client(f.serve, { local: c.local, tab: c.tab });
  await settle();
  d.type("这次只读");
  d.$("composer").fire("submit");
  await settle();
  assert.equal(d.calls.some(call => call.url === "/send"), false);
  assert.equal(d.$("prompt").value, "这次只读");
  assert.match(d.$("targetNotice").textContent, /配置已变更/);
  findButton(d.$("targetNotice"), "重新选择").fire();
  d.$("close").fire();
  assert.equal(d.$("targetNotice").hidden, true);
});

test("choice-only draft preserves a goal's original host when composing from another conversation", async () => {
  const f = modern();
  const other = f.add("elsewhere", "grok");
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("goalOption").fire();
  fill(c, "验收命令", "fixture-check");
  $("close").fire();
  $("sessions").children.find(row => row.rowKey === other.id).fire();
  await settle();
  $("compose").fire();
  await settle();
  assert.equal($("targetText").textContent, "Claude");
  assert.match($("goalOption").textContent, /已设置/);
});

test("manual direct mode survives switching to a Bot with different access and back", async () => {
  const f = modern();
  f.index.bots[0].mode = "agent";
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("settings").fire();
  phoneSetting($, "工作模式", "ask");
  $("close").fire();
  c.type("只读检查");
  $("parallel").fire();
  const rows = $("panel").children.filter(n => n.tag === "button");
  rows[0].fire();
  rows.at(-1).fire();
  $("close").fire();
  const d = client(f.serve, { local: c.local, tab: c.tab });
  await settle();
  d.$("providers").children[0].fire();
  assert.equal(d.$("mode").textContent, "问答");
  assert.equal(d.$("prompt").value, "只读检查");
});

test("manual effort survives compatible model changes and resets for an incompatible model", async () => {
  const f = modern();
  f.index.providers[0].models.push({ id: "next", title: "新模型", efforts: ["high"] },
    { id: "basic", title: "基础", efforts: ["low"] });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("settings").fire();
  phoneSetting($, "模型", "selected");
  phoneSetting($, "思考强度", "high");
  phoneSetting($, "模型", "next");
  assert.equal(phoneSetting($, "思考强度").value, "high");
  phoneSetting($, "模型", "basic");
  assert.equal(phoneSetting($, "思考强度").value, "");
});

test("manual effort from a legacy unlisted model is not transferred onto a new selection", async () => {
  const f = modern();
  Object.assign(f.index.sessions[0], { model: "legacy", effort: "high" });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  c.$("settings").fire();
  phoneSetting(c.$, "模型", "selected");
  assert.equal(phoneSetting(c.$, "思考强度").value, "");
});

test("same-named draft projects remain distinguishable after a catalog reorder", async () => {
  const f = modern();
  const projects = [{ id: "123456a000", name: "同名" }, { id: "123456b000", name: "同名" }];
  f.index.projects.push(...projects);
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  c.$("project").fire();
  const names = c.$("panel").children.filter(n => n.tag === "button").map(n => n.textContent);
  assert.equal(new Set(names).size, names.length);
  const b = names.find(name => name.includes("123456b"));
  assert.ok(b);
  findButton(c.$("panel"), b).fire();
  f.index.projects.reverse();
  const d = client(f.serve, { local: c.local, tab: c.tab });
  await settle();
  assert.equal(d.$("folder").textContent, b);
  d.$("project").fire();
  assert.equal(findButton(d.$("panel"), b).getAttribute("aria-pressed"), "true");
});


test("M052 list search identifies its scope and never opens another conversation", async () => {
  const f = modern();
  f.add("sibling", "codex", "另一条对话").unread = true;
  f.turns.sibling.push({ id: "only", prompt: "只在正文的编号", provider: "codex" });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  const { $ } = c, before = c.calls.length;
  $("find").fire();
  $("query").value = "只在正文的编号";
  $("query").fire("input");
  assert.equal($("noResults").hidden, false);
  assert.match($("noResults").textContent, /列表.*正文/);
  $("running").fire();
  assert.match($("noResults").textContent, /进行中.*正文/);
  assert.equal(c.calls.length, before);
});

test("M052 thread search distinguishes loading, stale local results and a fresh match", async () => {
  const f = modern();
  f.turns.main.push({ id: "first", prompt: "已收到的内容", provider: "codex" });
  let offline = true;
  const c = client(url => offline && url.startsWith("/session?")
    ? { statusCode: 503, error: "未同步" } : f.serve(url), { code: "test-pair" });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  $("findTurn").fire();
  $("turnQuery").value = "新回答";
  $("turnQuery").fire("input");
  assert.equal($("turnCount").textContent, "读取中");
  await settle();
  assert.equal($("turnCount").textContent, "待同步");
  assert.equal($("turnScope").textContent, "");
  offline = false;
  await refresh(c);
  assert.equal($("turnScope").textContent, "已加载内容");
  assert.equal($("turnCount").textContent, "无匹配");
  const before = c.calls.length;
  c.window.fire("offline");
  f.turns.main.push({ id: "second", answer: "电脑上的新回答", provider: "codex" });
  assert.equal($("turnScope").textContent, "上次同步");
  assert.equal($("turnCount").textContent, "无匹配");
  assert.equal(c.calls.length, before);
  await refresh(c);
  assert.equal($("turnScope").textContent, "已加载内容");
  assert.equal($("turnCount").textContent, "1/1");
  assert.ok($("turns").children[1].classList.contains("find-current"));
  $("turnClose").fire();
  assert.equal($("turnScope").textContent, "");
});

test("M052 a legacy host with an empty transcript is distinct from a failed read", async () => {
  const f = fixture();
  f.add("main");
  let malformed = false;
  const c = client(url => malformed && url.startsWith("/session?")
    ? { session: f.index.sessions[0] } : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $ } = c;
  $("findTurn").fire();
  const lookup = word => { $("turnQuery").value = word; $("turnQuery").fire("input"); };
  lookup("目标");
  assert.equal($("turnScope").textContent, "已加载内容");
  assert.equal($("turnCount").textContent, "暂无消息");
  f.turns.main.push({ id: "one", prompt: "目标", provider: "claude" });
  await refresh(c);
  assert.equal($("turnCount").textContent, "1/1");
  malformed = true;
  await refresh(c);
  assert.equal($("turnScope").textContent, "上次同步");
  assert.equal($("turnCount").textContent, "1/1");
  lookup("");
  assert.equal($("turnScope").textContent, "");
  assert.equal($("turnCount").textContent, "");
  lookup("目标");
  malformed = false;
  f.turns.main.length = 0;
  await refresh(c);
  assert.equal($("turnScope").textContent, "已加载内容");
  assert.equal($("turnCount").textContent, "暂无消息");
  assert.equal($("turnNext").disabled, true);
});


test("closing or clearing thread search restores code columns without undoing manual scrolling", async () => {
  const f = modern();
  const code = "1234 ".repeat(12) + "原句保留";
  f.turns.main.push({ id: "column", answer: "\x60\x60\x60txt\n" + code + "\n\x60\x60\x60", provider: "codex" });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  await openMain(c);
  const { $, document } = c, view = $("main"), query = $("turnQuery");
  const answer = $("turns").find(n => n.className === "answer");
  const pre = answer.find(n => n.tag === "pre");
  pre.scrollLeft = 72;
  pre.getBoundingClientRect = () => ({ left: 0, right: 320 });
  answer.querySelector = selector => selector === "pre" ? pre : null;
  const text = { data: code, parentElement: { closest: selector => selector === "pre" ? pre : null } };
  document.createTreeWalker = () => {
    const nodes = [{ data: answer.textContent.slice(0, -code.length) }, text];
    return { nextNode: () => nodes.shift() };
  };
  document.createRange = () => ({
    setStart(node, offset) { assert.equal(node, text); assert.equal(offset, code.indexOf(query.value)); },
    setEnd() {},
    getClientRects() {
      const left = 20 + 7 * code.indexOf(query.value) - pre.scrollLeft;
      return [{ left, right: left + 90, height: 18 }];
    }
  });
  Object.assign(view, { scrollHeight: 1000, clientHeight: 200, scrollTop: 345 });
  view.fire("scroll");
  c.type("保留草稿");
  const requests = c.calls.length;
  const type = value => { query.value = value; query.fire("input"); };
  $("findTurn").fire();
  type("原句");
  assert.equal(pre.scrollLeft, 426);
  view.scrollTop = 70;
  $("turnClose").fire();
  assert.equal(view.scrollTop, 345);
  assert.equal(pre.scrollLeft, 72, "closing search should restore the original code column");
  $("findTurn").fire();
  type("原句");
  assert.equal(pre.scrollLeft, 426);
  type("1234");
  assert.equal(pre.scrollLeft, 6);
  type("原句");
  assert.equal(pre.scrollLeft, 426);
  type("");
  assert.equal(pre.scrollLeft, 72, "clearing the query should restore the original code column");
  type("原句");
  assert.equal(pre.scrollLeft, 426);
  pre.scrollLeft = 240;
  type("1234");
  assert.equal(pre.scrollLeft, 6);
  $("back").fire();
  assert.equal(pre.scrollLeft, 240, "use the latest manual offset as the next jump's origin");
  $("findTurn").fire();
  type("原句");
  assert.equal(pre.scrollLeft, 240, "a visible hit needs no horizontal movement");
  type("1234");
  assert.equal(pre.scrollLeft, 6);
  pre.scrollLeft = 180;
  $("back").fire();
  assert.equal(pre.scrollLeft, 180, "keep a later manual horizontal scroll");
  assert.equal(pre.textContent, code);
  assert.equal($("prompt").value, "保留草稿");
  assert.equal(c.calls.length, requests);
});


test("recover an interrupted receipt on the original job without submitting a second task", async () => {
  const f = modern();
  f.index.orchestration = true;
  const job = { id: hex("a"), provider: "codex", phase: "error", running: false,
    recoverable: true, prompt: "改示例", answer: "已经完成第一步", error: "收取中断" };
  f.turns.main.push(job, { ...job, id: hex("b"), recoverable: false });
  let acknowledge;
  const c = client(url => url === "/action"
    ? new Promise(resolve => { acknowledge = resolve; }) : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  c.type("保留我正在写的下一条");
  const turns = c.$("turns");
  const recover = findButton(turns.children[0], "继续收取原任务");
  assert.doesNotMatch(turns.children[1].textContent, /继续收取/);
  recover.fire();
  recover.fire();
  assert.match(turns.textContent, /正在请求收取/);
  assert.match(turns.textContent, /已经完成第一步/);
  assert.deepEqual(commandCalls(c), [{ id: job.id, action: "recover" }]);
  Object.assign(job, { phase: "queued", running: true, status: "等待收取", error: "" });
  acknowledge({ ok: true });
  await settle();
  assert.match(c.$("toast").textContent, /已请求继续收取原任务/);
  assert.doesNotMatch(c.$("toast").textContent, /已收取|成功|已合并/);
  assert.match(turns.textContent, /等待收取/);
  assert.doesNotMatch(turns.textContent, /继续收取原任务/);
  recover.fire(); // A stale button must not invoke recovery once the original task is queued.
  await settle();
  assert.equal(commandCalls(c).length, 1);
  assert.equal(c.calls.filter(row => ["/send", "/compose", "/work"].includes(row.url)).length, 0);
  assert.equal(c.$("prompt").value, "保留我正在写的下一条");
});

test("recover controls follow host capability and never replay on a dropped receipt", async () => {
  const f = modern();
  const job = { id: hex("c"), provider: "claude", phase: "error", running: false, recoverable: true,
    prompt: "试验", answer: "已有结果", status: "收取中断" };
  f.turns.main.push(job);
  const c = client(url => {
    if (url === "/action") throw new Error("receipt lost");
    if (url.startsWith("/session?")) {
      const turnsTag = hex("e"), session = f.index.sessions[0];
      return url.includes("knownTurns=" + turnsTag)
        ? { turnsUnchanged: true, session, turnsTag }
        : { turns: f.turns.main, session, turnsTag };
    }
    return f.serve(url);
  }, { code: "test-pair" });
  await settle();
  await openMain(c);
  const turns = c.$("turns");
  assert.doesNotMatch(turns.textContent, /继续收取原任务/);
  f.index.orchestration = true;
  await refresh(c);
  const recover = findButton(turns, "继续收取原任务");
  await recover.fire();
  await settle();
  assert.match(c.$("toast").textContent, /没收到电脑的确认|等待电脑确认/);
  await refresh(c);
  assert.deepEqual(commandCalls(c), [{ id: job.id, action: "recover" }]);
  f.index.orchestration = false;
  await refresh(c);
  assert.doesNotMatch(turns.textContent, /继续收取原任务/);
  recover.fire();
  await settle();
  assert.equal(commandCalls(c).length, 1);
});

test("delivery labels separate never-sent and unconfirmed turns on the home list and cold start", async () => {
  const f = fixture();
  f.add("first");
  f.add("second");
  const c = client(url => {
    if (url === "/send") throw new Error("lost response");
    return f.serve(url);
  }, { code: "test-pair" });
  await settle();
  const rows = () => c.$("sessions").children;
  rows()[0].fire();
  await settle();
  c.type("第一次");
  c.$("composer").fire("submit");
  await settle();
  assert.match(c.$("send").getAttribute("aria-label"), /等待电脑确认/);
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.history.back();
  await settle();
  rows()[1].fire();
  await settle();
  c.type("第二次");
  c.$("composer").fire("submit");
  await settle();
  assert.match(c.$("send").getAttribute("aria-label"), /尚未发出/);
  c.history.back();
  await settle();
  for (const label of [row => row.textContent, row => row.getAttribute("aria-label")]) {
    assert.match(label(rows()[0]), /等待电脑确认/);
    assert.match(label(rows()[1]), /尚未发出/);
  }
  assert.equal(c.calls.filter(r => r.url === "/send").length, 1);
  const d = client(() => ({ statusCode: 503, error: "模拟断网" }), { local: c.local, tab: c.tab });
  await settle();
  assert.match(d.$("welcomeBody").textContent, /1 条消息尚未发出/);
  assert.match(d.$("welcomeBody").textContent, /1 条消息没收到电脑的确认/);
  assert.equal(d.calls.filter(r => r.url === "/send").length, 0);
});

test("delivery labels switch as a queued request leaves the phone before the next poll", async () => {
  const f = fixture();
  f.add("origin");
  let resolveSend;
  const c = client(url => url === "/send"
    ? new Promise(resolve => { resolveSend = resolve; }) : f.serve(url), { code: "test-pair" });
  await settle();
  c.$("sessions").children[0].fire();
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.type("先保存在本机");
  c.$("composer").fire("submit");
  c.history.back();
  await settle();
  const rows = c.$("sessions");
  assert.match(rows.textContent, /尚未发出/);
  c.window.navigator.onLine = true;
  await refresh(c);
  assert.match(rows.textContent, /等待电脑确认/);
  assert.doesNotMatch(rows.textContent, /尚未发出/);
  resolveSend({ statusCode: 400, error: "已移除" });
  await settle();
  assert.doesNotMatch(rows.textContent, /尚未发出|等待电脑确认/);
  assert.equal(c.calls.filter(r => r.url === "/send").length, 1);
  rows.children[0].fire();
  await settle();
  assert.equal(c.$("prompt").value, "先保存在本机");
  assert.equal(c.$("prompt").readOnly, false);
});

test("recover controls require a real acknowledgement before announcing acceptance", async () => {
  const f = modern();
  f.index.orchestration = true;
  f.turns.main.push({ id: hex("f"), provider: "claude", prompt: "收取例子", answer: "",
    phase: "error", running: false, recoverable: true, status: "收取中断" });
  const c = client(url => url === "/action" ? { ok: "false" } : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  await findButton(c.$("turns"), "继续收取原任务").fire();
  await settle();
  assert.match(c.$("toast").textContent, /没收到电脑的确认|等待电脑确认/);
  assert.doesNotMatch(c.$("toast").textContent, /已请求|成功/);
  assert.equal(commandCalls(c).length, 1);
});


// Exercise the scripts produced for the APK, including the one-use native
// exchange. Only the native work string and fake computer survive a relaunch.
let androidSendScripts;
function androidSendFixture(reply = receipt => receipt) {
  if (!androidSendScripts) {
    const out = fs.mkdtempSync(path.join(require("node:os").tmpdir(), "liny-android-send-"));
    try {
      require("node:child_process").execFileSync(process.execPath,
        [path.join(__dirname, "../Android/web/prepare.mjs"), out]);
      androidSendScripts = ["bridge.js", "app.js"].map(name => fs.readFileSync(path.join(out, name), "utf8")).join("\n");
    } finally { fs.rmSync(out, { recursive: true, force: true }); }
  }
  const f = modern(), attempts = [], jobs = new Map();
  let work = null;
  function android(context) {
    const staged = new Map(), request = context.window.miniRequest;
    new Element("section").append(context.document.getElementById("pairRetry"));
    context.window.LinyPhone = {
      readWork: () => work,
      writeWork(value) { work = value; return true; },
      prepare(id, method, url, body) {
        if (staged.has(id)) return false;
        staged.set(id, { method, url, body });
        return true;
      },
      discard(id) { staged.delete(id); }
    };
    context.fetch = (url, options) => {
      const id = /^\/native\/([a-f0-9]{32})$/.exec(url)?.[1];
      const entry = staged.get(id);
      staged.delete(id);
      return request(entry.url, { ...options, method: entry.method, headers: {},
        body: entry.method === "POST" ? entry.body : undefined });
    };
    return androidSendScripts;
  }
  function serve(url, body) {
    if (url !== "/send") return f.serve(url);
    attempts.push(body);
    // Accept once *before* optionally dropping or holding the response.
    if (!jobs.has(body.requestID)) {
      const sid = body.sid || f.add("sent-" + jobs.size).id;
      const jid = "job-" + jobs.size;
      f.turns[sid].push({ id: jid, prompt: body.prompt, answer: "模拟完成", provider: body.targets[0].provider });
      jobs.set(body.requestID, { sids: [sid], jids: [jid] });
    }
    return reply(jobs.get(body.requestID), attempts.length);
  }
  async function launch(offline = false) {
    const c = client(offline ? () => ({ statusCode: 503, error: "离线" }) : serve, { android });
    await settle();
    if (offline) assert.equal(c.calls.some(call => call.body), false, "no writes before a successful sync");
    return c;
  }
  return { attempts, jobs, launch };
}

test("Android send: withdrawing offline, editing and reopening never submits the old draft", async () => {
  const peer = androidSendFixture();
  const first = await peer.launch();
  first.window.navigator.onLine = false;
  first.window.fire("offline");
  first.type("初稿");
  first.$("composer").fire("submit");
  first.$("composer").fire("submit");
  assert.equal(first.$("prompt").readOnly, true);
  findButton(first.$("dispatch"), "取消发送").fire();
  assert.equal(first.$("prompt").readOnly, false);
  assert.equal(first.$("prompt").value, "初稿");
  first.type("改稿\n保留最后一个字");
  first.document.hidden = true;
  first.document.fire("visibilitychange");
  const next = await peer.launch();
  await refresh(next);
  assert.equal(next.$("prompt").value, "改稿\n保留最后一个字");
  assert.equal(next.$("send").disabled, false);
  assert.equal(peer.attempts.length, 0);
  next.$("composer").fire("submit");
  await settle();
  assert.deepEqual(peer.attempts.map(body => body.prompt), ["改稿\n保留最后一个字"]);
  assert.equal(peer.jobs.size, 1);
});

test("Android send: taps, keyboard submit and reconnects share one in-flight request", async () => {
  let finish;
  const peer = androidSendFixture(receipt => new Promise(resolve => { finish = () => resolve(receipt); }));
  const c = await peer.launch();
  await openMain(c);
  c.type("只做一次");
  c.$("composer").fire("submit");
  c.$("composer").fire("submit");
  c.$("prompt").fire("keydown", { key: "Enter", ctrlKey: true });
  c.window.fire("pageshow", { persisted: true });
  c.document.fire("visibilitychange");
  await refresh(c);
  assert.equal(c.$("send").disabled, true);
  assert.equal(peer.attempts.length, 1);
  assert.equal(peer.jobs.size, 1);
  finish();
  await settle();
  assert.equal(c.$("prompt").value, "");
  assert.equal(c.$("dispatch").hidden, true);
  await peer.launch();
  assert.equal(peer.attempts.length, 1);
});

test("Android send: explicit retries on legacy hosts after cold starts reuse exactly the accepted envelope", async t => {
  const peer = androidSendFixture((receipt, count) => count < 3 ? { statusCode: 503, error: "回执丢失" } : receipt);
  const c = await peer.launch();
  c.type("只执行原任务");
  c.$("composer").fire("submit");
  await settle();
  const [original] = peer.attempts;
  assert.match(original.requestID, /^[a-f0-9]{32}$/);
  assert.equal(peer.attempts.length, 1);
  const second = await peer.launch();
  assert.equal(peer.attempts.length, 1, "a refresh alone cannot send an unconfirmed task");
  findButton(second.$("dispatch"), "按原编号重试").fire();
  await settle();
  assert.equal(peer.attempts.length, 2);
  assert.equal(second.$("prompt").value, original.prompt);
  assert.equal(second.$("send").disabled, true);
  const third = await peer.launch();
  assert.equal(peer.attempts.length, 2, "a refresh alone cannot send an unconfirmed task");
  findButton(third.$("dispatch"), "按原编号重试").fire();
  await settle();
  assert.equal(third.history.state.sid, peer.jobs.get(original.requestID).sids[0]);
  assert.equal(third.$("prompt").value, "");
  await peer.launch();
  assert.deepEqual(peer.attempts, [original, original, original]);
  assert.equal(peer.jobs.size, 1);
  t.diagnostic("模拟电脑 3 次请求、1 次执行 " + original.requestID);
});

test("Android send: identical deliberate follow-ups create two jobs in the same conversation", async t => {
  const peer = androidSendFixture();
  const c = await peer.launch();
  await openMain(c);
  for (let i = 0; i < 2; i++) {
    c.type("请再检查一次");
    assert.equal(c.$("send").disabled, false);
    c.$("composer").fire("submit");
    await settle();
    assert.equal(c.$("prompt").value, "");
    assert.equal(peer.jobs.size, i + 1);
  }
  await peer.launch();
  assert.equal(peer.attempts.length, 2);
  const [first, second] = peer.attempts;
  assert.equal(first.pid, "p");
  assert.equal(first.sid, "main");
  assert.equal(first.prompt, "请再检查一次");
  assert.match(second.requestID, /^[a-f0-9]{32}$/);
  assert.notEqual(first.requestID, second.requestID);
  assert.deepEqual(second, { ...first, requestID: second.requestID });
  assert.equal(c.$("turns").childElementCount, 2);
  t.diagnostic("模拟电脑 2 次主动发送、2 次执行 " + first.requestID + " " + second.requestID);
});

test("Android send: a never-sent offline task remains distinct from a missing receipt on relaunch", async () => {
  const peer = androidSendFixture();
  const c = await peer.launch();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.type("联网后提交");
  c.$("composer").fire("submit");
  assert.equal(peer.attempts.length, 0);
  const offline = await peer.launch(true);
  assert.match(offline.$("welcomeBody").textContent, /1 条消息尚未发出/);
  assert.doesNotMatch(offline.$("welcomeBody").textContent, /没收到电脑的确认|等待电脑确认/);
  const resumed = await peer.launch();
  await refresh(resumed);
  assert.deepEqual(peer.attempts.map(body => body.prompt), ["联网后提交"]);
  assert.equal(peer.jobs.size, 1);
});

test("Android send: cold start counts unsent and accepted-without-receipt messages independently", async () => {
  const peer = androidSendFixture((receipt, count) => count === 1 ? { statusCode: 503, error: "回执丢失" } : receipt);
  const c = await peer.launch();
  await openMain(c);
  c.type("原会话的消息");
  c.$("composer").fire("submit");
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.$("back").fire();
  await settle();
  c.type("首页的新任务");
  c.$("composer").fire("submit");
  assert.equal(peer.attempts.length, 1);
  const offline = await peer.launch(true);
  const status = offline.$("welcomeBody").textContent;
  assert.match(status, /1 条消息尚未发出/);
  assert.match(status, /1 条消息没收到电脑的确认/);
  await peer.launch();
  assert.equal(peer.jobs.size, 2);
  const [original] = peer.attempts;
  assert.deepEqual(peer.attempts.filter(body => body.sid === "main"), [original], "only the definitively unsent task dispatches automatically");
  assert.deepEqual(peer.attempts.filter(body => !body.sid).map(body => body.prompt), ["首页的新任务"]);
});

test("Android send: the shared browser surface excludes offline answers from the task count", async () => {
  const f = fixture();
  addQuestion(f);
  const c = client(f.serve, { code: "phone-fixture" });
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  findButton(c.$("questions"), "第一个版本").fire();
  c.type("独立新任务");
  c.$("composer").fire("submit");
  assert.equal(c.calls.filter(call => call.url === "/send" || call.url === "/answer").length, 0);
  const next = client(() => ({ statusCode: 503, error: "离线" }), { local: c.local, tab: c.tab });
  await settle();
  assert.match(next.$("welcomeBody").textContent, /1 条消息尚未发出/);
  assert.doesNotMatch(next.$("welcomeBody").textContent, /没收到电脑的确认/);
});


// Exercise the APK's actual bridge and prepared script, including the path without
// newer native draft methods. Each boot creates a fresh DOM, JS heap and history.
// Only the strings accepted by the fake native store survive a restart.
let androidDraftScripts;
function androidDraftDevice(f, staged = true) {
  if (!androidDraftScripts) {
    const out = fs.mkdtempSync(path.join(require("node:os").tmpdir(), "liny-drafts-"));
    try {
      require("node:child_process").execFileSync(process.execPath,
        [path.join(__dirname, "../Android/web/prepare.mjs"), out]);
      androidDraftScripts = ["bridge.js", "app.js"].map(file => fs.readFileSync(path.join(out, file), "utf8")).join("\n");
    } finally {
      fs.rmSync(out, { recursive: true, force: true });
    }
  }
  const device = { work: null, full: false, rejected: 0, posts: [] };
  device.open = async () => {
    const c = client(f.serve, { boot(context, $) {
      $("welcome").append($("pairRetry")); // bridge inserts the settings button after it
      // The browser and native boot scripts may subscribe to the same lifecycle event.
      for (const node of [context.document, context.window, $("prompt")]) {
        node.addEventListener = (name, fn) => {
          const previous = node.events.get(name);
          node.events.set(name, e => { previous?.(e); return fn(e); });
        };
      }
      const requests = new Map(), transport = context.window.miniRequest;
      let template, pending;
      function accept(value) {
        if (device.full) { device.rejected++; return false; }
        device.work = value;
        pending = null;
        return true;
      }
      const phone = context.window.LinyPhone = {
        prepare(id, method, url, body) {
          if (method === "POST") device.posts.push(url);
          requests.set(id, { method, url, body });
          return true;
        },
        discard: id => requests.delete(id),
        readWork: () => device.work,
        writeWork(value) { template = null; return accept(value); }
      };
      if (staged) Object.assign(phone, {
        stageDraft(before, row, after) {
          if (device.full) { device.rejected++; return false; }
          if (before || after) template = { before, after };
          if (!template) return false;
          pending = template.before + row + template.after;
          return true;
        },
        flushDraft() { return pending == null || accept(pending); }
      });
      context.fetch = (path, options) => {
        const { method, url, body } = requests.get(path.replace(/^\/native\//, ""));
        return transport(url, { ...options, method, headers: {}, body: method === "POST" ? body : undefined });
      };
      return androidDraftScripts;
    } });
    await settle();
    assert.equal(c.$("dock").hidden, false);
    return c;
  };
  return device;
}

function androidCompose(field, prefix, word, lastInput = true) {
  field.fire("compositionstart");
  field.value = prefix + (word === "文" ? "wen" : "zi");
  field.fire("input", { isComposing: true, inputType: "insertCompositionText" });
  field.fire("keydown", { key: "Enter", ctrlKey: true, isComposing: true });
  field.fire("keydown", { key: "Enter", ctrlKey: true, keyCode: 229 });
  field.value = prefix + word;
  field.fire("compositionend", { data: word });
  if (lastInput) field.fire("input", { isComposing: false, data: word });
}

function androidHide(c) {
  c.document.hidden = true;
  c.document.fire("visibilitychange");
}

test("Android drafts restore 20 long Chinese follow-ups after a background renderer restart", async () => {
  const f = fixture();
  const entries = Array.from({ length: 20 }, (_, i) => {
    const sid = "草稿[" + i + "]";
    f.add(sid, i % 2 ? "codex" : "claude");
    return { sid, prefix: sid + "\n" + '  段落🧭「原文」"\\\n'.repeat(512) };
  });
  const device = androidDraftDevice(f);
  async function select(c, sid) {
    if (!c.$("navigation").hidden) {
      c.$("back").fire();
      await settle();
    }
    const row = c.$("sessions").children.find(row => row.textContent.includes(sid));
    assert.ok(row, sid);
    row.fire();
    await settle();
    assert.equal(c.$("subject").textContent, sid);
  }
  const before = await device.open();
  before.type("单独的新任务");
  for (const entry of entries) {
    await select(before, entry.sid);
    assert.equal(before.$("prompt").value, "");
    entry.target = before.$("targetText").textContent;
    before.type(entry.prefix);
    androidCompose(before.$("prompt"), entry.prefix, "文");
    androidCompose(before.$("prompt"), entry.prefix + "文", "字");
  }
  androidHide(before); // no timer tick, blur, or pagehide after committing the final word
  assert.ok(device.work);
  assert.equal(before.tab.getItem("minicode.work"), null);
  // A reload must restore the draft's own target, even after a change on the host.
  for (const s of f.index.sessions) s.provider = s.provider === "claude" ? "codex" : "claude";
  const after = await device.open();
  for (const entry of entries.reverse()) {
    await select(after, entry.sid);
    assert.ok(after.$("prompt").value === entry.prefix + "文字", "exact restored text for " + entry.sid);
    assert.equal(after.$("targetText").textContent, entry.target);
  }
  after.$("back").fire();
  await settle();
  assert.equal(after.$("prompt").value, "单独的新任务");
  assert.deepEqual(device.posts, []);
});

test("Android drafts capture compositionend even when the trailing input never arrives", async () => {
  const device = androidDraftDevice(fixture());
  const c = await device.open();
  c.type("最后一");
  androidCompose(c.$("prompt"), "最后一", "字", false);
  c.window.fire("pagehide", { persisted: false });
  const restored = await device.open();
  assert.equal(restored.$("prompt").value, "最后一字");
  assert.deepEqual(device.posts, []);
});

for (const staged of [false, true]) {
  test("Android drafts expose storage refusal and recover on the next edit (" + (staged ? "staged" : "legacy") + ")", async () => {
    const device = androidDraftDevice(fixture(), staged);
    const c = await device.open();
    c.type("存储正常");
    c.window.fire("pagehide", { persisted: true });
    const saved = device.work;
    assert.ok(saved);
    c.window.fire("pageshow", { persisted: true });
    await settle();
    device.full = true;
    c.type("存储不足也可接着写");
    assert.ok(device.rejected > 0);
    assert.equal(device.work, saved);
    assert.equal(c.$("prompt").value, "存储不足也可接着写");
    const warning = c.$("toast").hidden ? "" : c.$("toast").textContent;
    device.full = false;
    c.type("存储不足也可接着写完");
    androidHide(c);
    const restored = await device.open();
    assert.equal(restored.$("prompt").value, "存储不足也可接着写完");
    assert.deepEqual(device.posts, []);
    assert.match(warning, /保存|存储|空间|草稿/, "storage refusal must be visible");
  });
}

test("Android drafts keep a question reply when the new-task text is explicitly cleared", async () => {
  const f = fixture();
  addQuestion(f);
  const device = androidDraftDevice(f);
  const c = await device.open();
  c.type("即将主动删除");
  findButton(c.$("questions"), "写答复").fire();
  const answer = writeAnswer(c, "保留末");
  androidCompose(answer, "保留末", "字");
  c.$("close").fire();
  c.type("");
  androidHide(c);
  const after = await device.open();
  assert.equal(after.$("prompt").value, "");
  findButton(after.$("questions"), "继续答复").fire();
  assert.equal(after.$("panel").find(n => n.tag === "textarea").value, "保留末字");
  assert.deepEqual(device.posts, []);
});


// Exercise the scripts as bundled, including androidBack(), without a device or
// network. Insets, viewport sizes and keyboard events below are synthetic.
let composerAssets;
function androidComposerAssets(context, nodes, tab) {
  if (!composerAssets) {
    const dir = fs.mkdtempSync(path.join(require("node:os").tmpdir(), "liny-composer-"));
    try {
      require("node:child_process").execFileSync(process.execPath, [
        path.join(__dirname, "../Android/web/prepare.mjs"), dir
      ]);
      composerAssets = ["bridge.js", "app.js"].map(file => fs.readFileSync(path.join(dir, file), "utf8"));
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
  }
  const { window, document } = context;
  const request = window.miniRequest, prepared = new Map();
  Object.assign(window, { document, requestAnimationFrame: context.requestAnimationFrame });
  window.LinyPhone = {
    readWork: () => tab.getItem("work") || "",
    writeWork: value => { tab.setItem("work", value); return true; },
    prepare(id, method, url, body) { prepared.set("/native/" + id, { method, url, body }); return true; },
    discard(id) { prepared.delete("/native/" + id); }
  };
  context.fetch = (key, options) => {
    const { method, url, body } = prepared.get(key);
    return request(url, { ...options, method, headers: {}, body: method === "POST" ? body : undefined });
  };
  nodes.get("welcome").append(nodes.get("pairRetry"));
  for (const node of nodes.values()) {
    node.click = () => { if (!node.disabled) node.fire("click", { type: "click", detail: 0 }); };
    node.focus = () => {
      if (document.activeElement === node) return;
      document.activeElement?.blur?.();
      document.activeElement = node;
      node.fire("focus");
    };
    node.blur = () => {
      if (document.activeElement !== node) return;
      document.activeElement = null;
      node.fire("blur");
    };
    node.setSelectionRange = (start, end) => { node.selectionStart = start; node.selectionEnd = end; };
    node.style.setProperty = (name, value) => { node.style[name] = value; };
  }
  vm.runInNewContext(composerAssets[0], context, { filename: "Android/web/bridge.js" });
  return composerAssets[1];
}

function composerViewport(c, width, height, visible = height, top = 0) {
  const { window, $ } = c;
  const v = window.visualViewport;
  Object.assign(window, { innerWidth: width, innerHeight: height });
  Object.assign(v, { width, height: visible, pageTop: top, offsetTop: top });
  window.fire("resize", { type: "resize" });
  v.fire("resize", { type: "resize" });
  v.fire("scroll", { type: "scroll" });
  assert.equal($("shell").style.height, visible + "px");
  assert.equal($("shell").style.top, top + "px");
  assert.equal($("sheet").style["--keyboard-inset"], Math.max(0, height - visible - top) + "px");
  assert.equal($("sheet").style["--viewport-top"], top + "px");
}

test("Android composer keeps multiline drafts and selection through repeated IME opens, rotations and gesture insets", async () => {
  const f = modern();
  const options = { androidComposer: true, screen: { width: 320, height: 568 } };
  const c = client(f.serve, options);
  await settle();
  const { $ } = c, field = $("prompt");
  field.focus();
  const draft = "保留这行 🛠️\n" + "下一行，继续编辑。\n".repeat(18) + "末尾字";
  field.scrollHeight = 20 + 23 * 20;
  c.type(draft);
  const cursor = draft.indexOf("下一行");
  Object.assign(field, { selectionStart: cursor, selectionEnd: cursor + 3 });
  const calls = c.calls.length;
  for (let cycle = 0; cycle < 3; cycle++) {
    // Native adjustResize shrinks both heights. An overlay IME can instead
    // shrink and pan just the visual viewport. Vary the system bar space too.
    for (const size of [[320, 248], [568, 154], [512, 140], [568, 296], [320, 544, 254, 16], [320, 568]]) {
      composerViewport(c, ...size);
      assert.equal($("prompt"), field);
      assert.equal(field.value, draft);
      assert.equal(c.document.activeElement, field);
      assert.deepEqual([field.selectionStart, field.selectionEnd], [cursor, cursor + 3]);
      assert.equal($("send").disabled, false);
      assert.equal($("dock").hidden, false);
      assert.equal($("shell").classList.contains("short"), (size[2] ?? size[1]) < 220);
    }
    assert.ok(field.rows > 1);
    assert.equal($("shell").classList.contains("compact"), false);
    assert.equal($("shell").classList.contains("keyboard"), false);
  }
  assert.equal(c.calls.length, calls);
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  const restored = client(f.serve, { ...options, tab: c.tab });
  await settle();
  assert.equal(restored.$("prompt").value, draft);
  assert.equal(restored.calls.some(row => row.body), false);
});

test("Android composer Back closes the foreground panel, find, conversation and list filter one at a time", async () => {
  for (const legacy of [false, true]) {
    const c = client(modern().serve, { androidComposer: true, legacy, screen: { width: 320, height: 544 } });
    await settle();
    const { $, window } = c;
    const back = () => assert.equal(window.androidBack(), true);
    c.type("新任务\n保留首页");
    $("find").fire();
    $("query").value = "main";
    $("query").fire("input");
    await openMain(c);
    c.type("原对话\n不要发送");
    $("findTurn").fire();
    $("settings").fire();
    assert.equal($("sheet").open, true);
    composerViewport(c, 568, 148);
    composerViewport(c, 568, 296);
    back();
    assert.equal($("sheet").open, false);
    assert.equal($("turnSearch").hidden, false);
    back();
    assert.equal($("turnSearch").hidden, true);
    assert.equal($("thread").hidden, false);
    assert.equal($("prompt").value, "原对话\n不要发送");
    back();
    await settle();
    assert.equal($("home").hidden, false);
    assert.equal($("query").value, "main");
    assert.equal($("prompt").value, "新任务\n保留首页");
    back();
    assert.equal($("queryField").hidden, true);
    assert.equal($("query").value, "");
    assert.equal(window.androidBack(), false);
    await openMain(c);
    assert.equal($("prompt").value, "原对话\n不要发送");
    assert.equal(c.calls.some(row => row.body), false);
  }
});

test("Android composer never submits a Chinese candidate with a missing composing flag, then accepts an explicit shortcut", async () => {
  const f = modern();
  const c = client((url, body) => url === "/send" ? { sids: [body.sid], jids: ["next"] } : f.serve(url),
    { androidComposer: true, screen: { width: 320, height: 568 } });
  await settle();
  await openMain(c);
  const field = c.$("prompt");
  field.focus();
  c.type("第一行");
  field.fire("keydown", { key: "Enter", keyCode: 13 });
  field.fire("compositionstart");
  c.type("第一行\nbao");
  composerViewport(c, 320, 252);
  const shortcut = { key: "Enter", keyCode: 13, ctrlKey: true, isComposing: false };
  field.fire("keydown", { ...shortcut, isComposing: true });
  field.fire("keydown", { ...shortcut, keyCode: 229 });
  field.fire("keydown", shortcut);
  assert.deepEqual(c.calls.filter(row => row.body).map(row => row.body.prompt), [], "unconfirmed candidate reached the transport");
  assert.equal(field.readOnly, false);
  c.type("第一行\n保留");
  field.fire("compositionend", { data: "保留" });
  field.fire("keydown", shortcut);
  field.fire("keydown", { ...shortcut, repeat: true });
  await settle();
  const sent = c.calls.filter(row => row.body);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].body.sid, "main");
  assert.equal(sent[0].body.prompt, "第一行\n保留");
});

test("Android composer Back collapses the expanded editor before leaving the thread", async () => {
  const c = client(modern().serve, { androidComposer: true, screen: { width: 320, height: 544 } });
  await settle();
  await openMain(c);
  const { $, window } = c;
  const field = $("prompt"), expand = $("expandPrompt");
  c.type("第一段\n第二段\n最后一段");
  Object.assign(field, { selectionStart: 4, selectionEnd: 7 });
  expand.click();
  assert.equal(expand.getAttribute("aria-expanded"), "true");
  assert.equal($("shell").classList.contains("prompt-expanded"), true);
  assert.equal(c.document.activeElement, field);
  composerViewport(c, 568, 152);
  composerViewport(c, 568, 296);
  let refocused = false;
  field.focus = () => { refocused = true; };
  assert.equal(window.androidBack(), true);
  assert.equal(refocused, false, "Back must not request the keyboard again");
  assert.equal(expand.getAttribute("aria-expanded"), "false");
  assert.equal($("shell").classList.contains("prompt-expanded"), false);
  assert.equal($("thread").hidden, false);
  assert.equal(field.value, "第一段\n第二段\n最后一段");
  assert.deepEqual([field.selectionStart, field.selectionEnd], [4, 7]);
  assert.equal(window.androidBack(), true);
  await settle();
  assert.equal($("home").hidden, false);
  assert.equal(window.androidBack(), false);
  assert.equal(c.calls.some(row => row.body), false);
});

test("Android composer resizing above a live turn leaves history in place and stopping does not send the draft", async () => {
  const f = modern();
  const live = { id: "active", provider: "claude", running: true, canCancel: true, answer: "第一行输出" };
  f.turns.main.push({ id: "old", provider: "claude", answer: "原位置" }, live);
  const c = client(url => {
    if (url !== "/action") return f.serve(url);
    Object.assign(live, { running: false, canCancel: false });
    return { ok: true };
  }, { androidComposer: true, screen: { width: 320, height: 568 } });
  await settle();
  await openMain(c);
  const { $ } = c;
  const view = Object.assign($("main"), { scrollHeight: 1100, clientHeight: 250, scrollTop: 323 });
  view.fire("scroll");
  $("prompt").focus();
  c.type("暂存\n还有修改");
  composerViewport(c, 320, 250);
  composerViewport(c, 568, 152);
  live.answer += "\n第二行输出";
  await refresh(c);
  composerViewport(c, 568, 296);
  assert.equal(view.scrollTop, 323);
  assert.equal($("send").disabled, false);
  assert.equal(c.calls.some(row => row.body), false);
  await findButton($("progress"), "停止").fire();
  await settle();
  assert.deepEqual(c.calls.filter(row => row.body).map(row => row.body), [{ id: "active", action: "cancel" }]);
  assert.equal($("prompt").value, "暂存\n还有修改");
  assert.equal($("progress").hidden, true);
});


test("sideways code reading keeps the vertical position and selected prefix during appends, and copies one snapshot", async () => {
  const f = fixture();
  f.add("reader");
  const selected = "界🙂e\u0301 <i>原文</i>";
  const code = "\t" + "abcdefgh ".repeat(18) + selected + "  ";
  const live = { provider: "codex", id: "live", running: true, answer: "~~~text\r\n" + code };
  f.turns.reader = [{ id: "old", provider: "codex", answer: "上文\n".repeat(60) }, live];
  const { $, window } = client(f.serve, { local: memory([["minicode.token", "test-device"]]), initial: { sid: "reader" } });
  await settle();
  const main = $("main"), rows = $("turns"), row = rows.lastChild;
  const pre = row.find(n => n.tag === "pre");
  Object.assign(main, { scrollHeight: 1400, clientHeight: 440, scrollTop: 770 });
  main.fire("scroll");
  Object.assign(pre, { scrollWidth: 1640, clientWidth: 285, scrollLeft: 1060 });
  pre.fire("scroll");
  // This DOM double represents text as strings. Detect destruction of the
  // selected text even if a replacement would have an identical prefix.
  const replace = pre.replaceChildren.bind(pre);
  let replacements = 0;
  pre.replaceChildren = (...args) => { replacements++; replace(...args); };
  const offset = code.indexOf(selected);
  const writes = [];
  let finish;
  window.navigator.clipboard = { writeText: value => {
    writes.push(value);
    if (writes.length === 1) return new Promise(resolve => { finish = resolve; });
  } };
  const pending = findButton(row, "复制代码").fire();
  const next = "\t第二行 & 结束  ";
  live.answer += "\r\n" + next;
  main.scrollHeight += 54;
  window.fire("online");
  await settle();
  assert.ok(rows.find(n => n === pre));
  assert.equal(replacements, 0);
  assert.equal(pre.textContent.slice(offset, offset + selected.length), selected);
  assert.equal(pre.scrollLeft, 1060);
  assert.equal(main.scrollTop, 770);
  finish();
  await pending;
  assert.deepEqual(writes, [code]);
  live.answer += "\r\n~~~\r\n代码块外的说明";
  live.running = false;
  main.scrollHeight += 80;
  window.fire("online");
  await settle();
  const actual = rows.lastChild.find(n => n.tag === "pre");
  assert.equal(actual.scrollLeft, 1060);
  assert.equal(main.scrollTop, 770);
  await findButton(rows.lastChild, "复制代码").fire();
  await findButton(rows.lastChild, "复制回复").fire();
  assert.deepEqual(writes, [code, code + "\n" + next, live.answer]);
  window.navigator.clipboard.writeText = async () => { throw Error("denied"); };
  await findButton(rows.lastChild, "复制代码").fire();
  assert.doesNotMatch($("toast").textContent, /已复制/);
  assert.match($("toast").textContent, /长按|选择|选中|手动/);
  assert.equal(main.scrollTop, 770);
  assert.equal(actual.scrollLeft, 1060);
});


// M064 — compare what reaches a phone and what the user can actually copy.
async function markdownPhoneFixture(answer, extra = {}) {
  const f = fixture();
  f.index.liny2 = true;
  f.add("source-review");
  const turn = { id: "line-check", provider: "codex", running: true, answer, ...extra };
  f.turns["source-review"].push(turn);
  const c = client(f.serve, {
    initial: { sid: "source-review" }, local: memory([["minicode.token", "source-fixture"]])
  });
  let clipboard;
  c.window.navigator.clipboard = { writeText: async value => { clipboard = value; } };
  await settle();
  return {
    ...c,
    article: () => c.$("turns").lastChild,
    async copy(label) {
      clipboard = undefined;
      await findButton(this.article(), label).fire();
      return clipboard;
    },
    async revise(value, running) {
      Object.assign(turn, { answer: value, running });
      c.window.fire("online");
      await settle();
    }
  };
}

test("M064 long table, nested tasks and wide literals keep every marker and original source", async () => {
  const lines = Array.from({ length: 192 }, (_, n) =>
    "| R" + String(n).padStart(3, "0") + " | 甲\\|乙 | 单元" + n + "结束 |");
  const table = ["| 行 | 名称 | 状态 |", "|:---|:---:|---:|", ...lines].join("\r\n");
  const tasks = ["1. 父项", "   - [x] 中层", "     - 子项", "2. 尾项"].join("\r\n");
  const literal = ["  开头", "", "\t<em>" + "宽".repeat(350) + "</em>  ", "末尾"].join("\n");
  const source = [table, tasks, "~~~txt\r\n" + literal.replaceAll("\n", "\r\n") + "\r\n~~~", "尾段"].join("\r\n\r\n");
  const c = await markdownPhoneFixture(source.slice(0, 509));
  await c.revise(source.slice(0, source.indexOf("宽") + 9), true);
  await c.revise(source, false);
  const text = c.article().textContent;
  assert.deepEqual(text.match(/R\d{3}/g), lines.map(line => line.slice(2, 6)));
  assert.deepEqual(text.match(/单元\d+结束/g), lines.map((_, n) => "单元" + n + "结束"));
  assert.deepEqual(text.match(/父项|中层|子项|尾项|尾段/g), ["父项", "中层", "子项", "尾项", "尾段"]);
  assert.equal(await c.copy("复制代码"), literal);
  assert.equal(await c.copy("复制回复"), source);
  assert.equal(c.article().find(n => n.tag === "em"), undefined);
  assert.deepEqual(c.errors, []);
});

test("M064 verification excerpt renders the entire delivered output as plain text", async () => {
  const output = ["首个错误", ...Array.from({length: 428}, (_, n) => "日志" + n + " <x>"), "  结束"].join("\n");
  // The current CandidateCheck.phoneValue sends only a suffix. All characters
  // here are single-code-unit graphemes, so slice agrees with Swift's suffix.
  const excerpt = output.slice(-2800);
  const c = await markdownPhoneFixture("公开正文", {
    verification: { id: "review-check", command: "fixture", host: "测试机",
      state: "failed", exitCode: 1, output: excerpt }
  });
  c.article().find(n => n.tag === "button" && n.textContent.includes("验收未通过")).fire();
  assert.match(c.$("panel").textContent, /输出节选/);
  assert.ok(c.$("panel").find(n => n.tag === "pre" && n.textContent === excerpt));
  assert.equal(c.$("panel").find(n => n.tag === "x"), undefined);
  assert.equal(await c.copy("复制回复"), "公开正文");
});

test("M064 four-space fence inside a top-level code block must stay literal", async () => {
  const literal = "首行\n    ```\n末行";
  const source = "```md\n" + literal + "\n```\n后文";
  const c = await markdownPhoneFixture(source.split("末行")[0]);
  await c.revise(source, false);
  assert.equal(await c.copy("复制回复"), source);
  assert.equal(await c.copy("复制代码"), literal);
  assert.equal(c.article().find(n => n.tag === "pre").textContent, literal);
});

test("M064 ordered list strips only the list container indentation when copying Python", async () => {
  const source = "1. 执行\n   ```py\n   if True:\n       run()\n   ```\n2. 完成";
  const c = await markdownPhoneFixture(source);
  assert.equal(await c.copy("复制回复"), source);
  assert.equal(await c.copy("复制代码"), "if True:\n    run()");
});

test("M064 CR-only line endings keep code and prose separate", async () => {
  const source = "~~~sh\rline1\rline2\r~~~\r后文";
  const c = await markdownPhoneFixture(source);
  assert.equal(await c.copy("复制回复"), source);
  assert.equal(await c.copy("复制代码"), "line1\nline2");
  assert.match(c.article().textContent, /后文/);
});


test("goal notice prioritizes decisions and anchors the matching round before later messages", async () => {
  const f = modern();
  const goal = id => ({ id, objective: "核对样例", command: "fixture-check", state: "active", round: 2 });
  const done = f.index.sessions[0].goal = goal("done");
  const blocked = f.add("review", "codex", "需处理").goal = goal("review");
  const ask = f.add("other", "codex", "等答复").goal = goal("task");
  f.turns.other.push(
    { id: "old", provider: "codex", goal: { ...ask, state: "waiting", round: 1 } },
    { id: "original", provider: "codex", goal: ask, answer: "一段较长的说明".repeat(100) },
    { id: "newer", provider: "codex", answer: "后来的独立任务" }
  );
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  done.state = "passed";
  blocked.state = "blocked";
  ask.state = "waiting";
  await refresh(c);
  await refresh(c);
  const alerts = c.$("goalAlerts");
  assert.equal(alerts.childElementCount, 3);
  assert.deepEqual(alerts.children.map(row => row.rowKey), ["other", "review", "main"]);
  assert.equal(c.calls.filter(r => r.url.startsWith("/session?")).length, 0);
  findButton(alerts, "目标等待答复，进入 等答复").fire();
  await settle();
  const [old, original, newer] = c.$("turns").children;
  assert.equal(old.find(node => node.scrolled), undefined);
  assert.equal(newer.find(node => node.scrolled), undefined);
  assert.equal(original.find(node => node.className === "goal-card").scrolled, "center");
  assert.equal(c.calls.filter(r => r.url.startsWith("/session?")).length, 1);
  assert.equal(c.calls.filter(r => r.body && r.url !== "/pair").length, 0);
});

test("goal notice retires a stale round without jumping to a different goal or sending", async () => {
  const f = modern();
  const goal = f.index.sessions[0].goal = { id: "task", objective: "合成样例", state: "active", round: 2 };
  f.turns.main.push({ id: "original", provider: "codex", goal });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  goal.state = "blocked";
  await refresh(c);
  const entry = findButton(c.$("goalAlerts"), "目标需要接手，进入 main");
  f.index.sessions[0].goal = { ...goal, state: "active", round: 3 };
  f.turns.main.push({ id: "next", provider: "codex", goal: f.index.sessions[0].goal });
  entry.fire();
  await settle();
  assert.equal(c.history.state.sid, "main");
  assert.equal(c.$("turns").find(node => node.scrolled), undefined);
  assert.match(c.$("toast").textContent, /目标.*更新/);
  assert.equal(c.calls.filter(r => r.body && r.url !== "/pair").length, 0);
});

test("goal notice keeps a requested pause quiet and preserves unexpected pauses", async () => {
  const f = modern();
  const asked = f.index.sessions[0].goal = { id: "asked", state: "pausing", round: 1 };
  const unexpected = f.add("auto", "codex", "意外暂停").goal = { id: "other", state: "active", round: 1 };
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  asked.state = unexpected.state = "paused";
  await refresh(c);
  assert.deepEqual(c.$("goalAlerts").children.map(row => row.rowKey), ["auto"]);
});

test("goal notice opens an actionable question in its own task when the task continues below", async () => {
  const f = modern();
  const goal = f.index.sessions[0].goal = { id: "question-goal", state: "active", round: 2 };
  f.turns.main.push({ id: "original", provider: "codex", goal }, { id: "later", provider: "codex", answer: "后续会话" });
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  goal.state = "waiting";
  f.index.questions = [
    { id: "q", jid: "later", sid: "main", kind: "clarification", title: "另一项问题", acceptsText: true },
    { id: "q", jid: "original", sid: "main", kind: "clarification", title: "原目标的问题", acceptsText: true }
  ];
  await refresh(c);
  findButton(c.$("goalAlerts"), "目标等待答复，进入 main").fire();
  await settle();
  const [original, later] = c.$("turns").children;
  assert.equal(original.find(node => node.questionKey).scrolled, "center");
  assert.equal(later.find(node => node.scrolled), undefined);
  assert.equal(c.calls.filter(r => r.body && r.url !== "/pair").length, 0);
});


test("team tabs and duplicate member numbering stay inside the selected project", async () => {
  const f = fixture();
  f.index.projects.push({ id: "other", name: "项目" });
  Object.assign(f.add("owner", "codex"), { groupID: "shared" });
  Object.assign(f.add("peer", "grok"), { groupID: "shared" });
  Object.assign(f.add("foreign", "codex"), { groupID: "shared", pid: "other", unread: true });
  const c = client(f.serve, { code: "isolated-team-pair" });
  await settle();
  const row = c.$("sessions").children.find(n => n.rowKey === "owner");
  const label = row.getAttribute("aria-label");
  row.fire();
  await settle();
  const tabs = c.$("team").children;
  assert.deepEqual(tabs.map(n => n.rowKey), ["owner", "peer"]);
  assert.equal(tabs[0].textContent, "Codex");
  assert.doesNotMatch(label, /Codex \d/);
  tabs[1].fire();
  await settle();
  assert.equal(c.history.state.sid, "peer");
  assert.ok(!c.calls.some(r => r.url.includes("id=foreign")));
});

test("team tabs drop an obsolete cached peer when its group changes", async () => {
  const f = fixture();
  f.add("owner").groupID = "shared";
  const peer = f.add("old", "grok");
  peer.groupID = "shared";
  const c = client(f.serve, { code: "isolated-team-pair" });
  await settle();
  c.$("sessions").children.find(n => n.rowKey === "owner").fire();
  await settle();
  assert.equal(c.$("team").hidden, false);
  peer.groupID = "other";
  c.window.fire("online");
  await settle();
  assert.equal(c.$("team").hidden, true);
  assert.equal(c.history.state.sid, "owner");
  assert.ok(!c.calls.some(r => r.url.includes("id=old")));
});


test("reviewing a later turn reopens the exact path without forwarding a different candidate", async () => {
  const f = modern();
  const source = "包/核心/Index ?#.swift";
  const other = "包/别处/Index ?#.swift";
  const files = Array.from({ length: 30 }, (_, i) => ({
    path: i === 29 ? source : i === 0 ? other : "模块/" + i + ".swift", plus: 3, minus: 1
  }));
  const lines = ["+  keep(1)", "+  keep(2)"];
  const patch = [
    "--- a/" + source, "+++ b/" + source, "@@ -1,2049 +1,2051 @@",
    ...Array.from({ length: 2048 }, (_, i) => "   context(" + i + ")"),
    "-  run(0)", ...lines, "+  run(1)", ""
  ].join("\n");
  const before = crewTurn({ running: false, phase: "done", files });
  before.steps = [{ ...before.steps[1], changedPaths: [source], mergeState: "merged", mergeDetail: "" }];
  const after = { id: hex("d"), prompt: "", answer: "新候选待核对", files, provider: "claude", canApply: true };
  f.turns.main.push(before);
  const c = client((url, body) => {
    if (url.startsWith("/diff?")) {
      const query = new URLSearchParams(url.split("?")[1]);
      assert.equal(query.get("path"), source);
      return { text: query.get("id") === before.id ? patch : patch.replace("run(1)", "run(2)") };
    }
    if (url === "/work") {
      after.prompt = body.prompt;
      f.turns.main.push(after);
      return { sids: ["main"], jids: [after.id] };
    }
    return f.serve(url);
  }, { code: "review-pair" });
  await settle();
  await openMain(c);
  const { $ } = c;
  const panelFile = path => $("panel").find(n => n.rowKey === path);
  const jumpLabel = "核对本轮差异，" + source;
  const jump = () => $("panel").find(n => n.getAttribute("aria-label") === jumpLabel);
  findButton($("turns"), "查看文件差异").fire();
  assert.equal(jump(), undefined);
  await panelFile(source).fire();
  let copied;
  c.window.navigator.clipboard = { writeText: async value => { copied = value; } };
  await findButton($("panel"), "复制补丁").fire();
  assert.equal(copied, patch);
  $("close").fire();
  findButton($("turns"), "定向追问").fire();
  // Manual baseline: the old UI requires copying out the two lines and adding their source.
  const quote = copied.split("\n").slice(-4, -2).join("\n");
  assert.equal(quote, lines.join("\n"));
  const prompt = [before.id, source, "新行 2049–2050", quote, "这段先保留，改下面的逻辑"].join("\n");
  c.type(prompt);
  assert.equal(workCalls(c).length, 0);
  $("composer").fire("submit");
  await settle();
  assert.equal(workCalls(c).length, 1);
  const [sent] = workCalls(c);
  assert.equal(sent.sid, "main");
  assert.equal(sent.pid, "p");
  assert.equal(sent.prompt, prompt);
  assert.equal(sent.collaborators[0].memberID, before.steps[0].memberID);
  assert.equal(sent.collaborators[0].followUpJID, before.steps[0].id);
  const openFiles = () => findButton($("turns").lastChild, "查看文件差异").fire();
  openFiles();
  assert.ok(jump(), "expected a shortcut to the recently read path among 30 files");
  assert.equal(c.calls.filter(row => row.url.startsWith("/diff?")).length, 1);
  await jump().fire();
  const urls = c.calls.filter(row => row.url.startsWith("/diff?")).map(row => row.url);
  assert.deepEqual(urls, [before, after].map(t => "/diff?id=" + t.id + "&path=" + encodeURIComponent(source)));
  assert.match($("panel").textContent, /run\(2\)/);
  assert.doesNotMatch($("panel").textContent, /run\(1\)/);
  $("panelBack").fire();
  assert.ok(jump(), "returning to the file list must not shift its rows");
  $("close").fire();
  after.files = files.slice(0, -1);
  await refresh(c);
  openFiles();
  assert.equal(jump(), undefined);
  assert.ok(panelFile(other));
  assert.deepEqual(commandCalls(c), []);
});


test("M017 draft picker restores a new task, session and exact answer locally without opening unrelated threads", async () => {
  const f = fixture();
  const q = addQuestion(f);
  addQuestion(f, { jid: "job-B", sid: "b", title: q.title });
  const before = client(f.serve, { code: "M017-fixture" });
  await settle();
  assert.equal(before.$("resumeDrafts").hidden, true);
  before.type("新任务正文");
  assert.equal(before.$("resumeDrafts").hidden, true, "a standalone new draft is already in the visible editor");
  findButton(before.$("questions").children[1], "写答复").fire();
  writeAnswer(before, "第二题的独立答复");
  before.$("close").fire();
  before.$("sessions").children[0].fire();
  await settle();
  before.type("续聊正文");
  before.$("back").fire();
  await settle();

  const c = client(f.serve, {local: before.local, tab: before.tab});
  await settle();
  const { $ } = c;
  assert.match($("resumeDrafts").textContent, /3 份草稿/);
  const pick = text => {
    $("resumeDrafts").fire();
    const row = $("panel").find(el => el.tag === "button" && el.textContent.includes(text));
    assert.ok(row, $("panel").textContent);
    row.fire();
  };
  pick("新任务正文");
  assert.equal($("prompt").value, "新任务正文");
  pick("第二题的独立答复");
  assert.equal($("panel").find(el => el.tag === "textarea").value, "第二题的独立答复");
  $("close").fire();
  assert.equal(c.calls.some(row => row.url.startsWith("/session?")), false);
  pick("续聊正文");
  await settle();
  assert.equal(c.history.state.sid, q.sid);
  assert.equal($("prompt").value, "续聊正文");
  assert.equal(c.calls.filter(row => row.url.startsWith("/session?")).length, 1);
  assert.equal(c.calls.some(row => row.body), false);
});

test("M017 a disappeared question or a choice does not consume separate text, even after closing and reloading", async () => {
  for (const action of ["电脑处理", "第一个版本", "标为已处理"]) {
    const f = fixture();
    addQuestion(f);
    const serve = (url, body) => url === "/answer" ? resolveQuestion(f, body) : f.serve(url);
    const c = client(serve, { code: "M017-fixture" });
    await settle();
    findButton(c.$("questions"), "写答复").fire();
    const value = "  留下原文\n和标点。  ";
    writeAnswer(c, value);
    c.$("close").fire();
    if (action === "电脑处理") {
      f.index.questions = [];
      c.window.fire("online");
    } else findButton(c.$("questions"), action).fire();
    await settle();
    assert.equal(answerCalls(c).length, action === "电脑处理" ? 0 : 1);
    assert.equal(answerCalls(c)[0]?.answer, undefined);
    const d = client(serve, { local: c.local, tab: c.tab });
    await settle();
    assert.equal(d.$("inbox").hidden, true);
    assert.match(d.$("resumeDrafts").textContent, /取回.*答复/);
    d.$("resumeDrafts").fire();
    const input = d.$("panel").find(n => n.tag === "textarea");
    assert.equal(input.value, value);
    assert.equal(input.readOnly, true);
    assert.doesNotMatch(d.$("panel").textContent, /发送答复/);
    let copied = null;
    d.window.navigator.clipboard = { writeText: async text => { copied = text; } };
    await findButton(d.$("panel"), "复制原文").fire();
    assert.equal(copied, value);
    assert.equal(d.calls.some(r => r.body), false);
  }
});

test("M017 unsent and awaiting-receipt envelopes stay out of drafts until withdrawn", async () => {
  const f = fixture();
  addQuestion(f);
  const c = client(f.serve, { code: "M017-fixture" });
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.type("离线新任务");
  c.$("composer").fire("submit");
  assert.equal(c.$("resumeDrafts").hidden, true);
  findButton(c.$("questions"), "写答复").fire();
  writeAnswer(c, "离线答复");
  findButton(c.$("panel"), "发送答复").fire();
  c.$("close").fire();
  assert.equal(c.$("resumeDrafts").hidden, true);
  findButton(c.$("questions"), "取消发送").fire();
  assert.equal(c.$("resumeDrafts").hidden, false);
  assert.match(c.$("resumeDrafts").textContent, /答复草稿/);
  findButton(c.$("dispatch"), "取消发送").fire();
  assert.match(c.$("resumeDrafts").textContent, /2 份草稿/);
  assert.equal(c.calls.filter(row => row.body && row.url !== "/pair").length, 0);

  const other = client(url => {
    if (url === "/send") throw new Error("lost");
    return f.serve(url);
  }, { code: "M017-receipt" });
  await settle();
  other.type("回包丢失");
  other.$("composer").fire("submit");
  await settle();
  assert.equal(other.$("resumeDrafts").hidden, true);
  assert.equal(other.calls.filter(row => row.url === "/send").length, 1);
});

test("M017 an unavailable task draft cannot be silently sent to a same-named project or a new session", async () => {
  const f = fixture();
  const s = f.add("old", "codex", "同名");
  const c = client(f.serve, { code: "M017-old" });
  await settle();
  c.$("sessions").children[0].fire();
  await settle();
  c.type("原项目未发送内容");
  c.$("back").fire();
  await settle();
  f.index.projects.push({ id: "p2", name: "项目" });
  s.pid = "p2";
  const d = client(f.serve, { local: c.local, tab: c.tab });
  await settle();
  assert.match(d.$("resumeDrafts").textContent, /取回.*续聊/);
  d.$("resumeDrafts").fire();
  assert.equal(d.$("panel").find(n => n.tag === "textarea").value, "原项目未发送内容");
  assert.deepEqual(d.calls.map(row => row.url), ["/state"]);
  assert.equal(d.$("prompt").value, "");
});

test("M017 local answer removal follows only the stale draft, while newly live questions remain editable", async () => {
  const f = fixture();
  const q = addQuestion(f);
  const c = client(f.serve, { code: "M017-remove" });
  await settle();
  c.$("questions").find(n => n.tag === "button" && n.textContent === "写答复").fire();
  writeAnswer(c, "保留到主动清理");
  c.$("close").fire();
  const sync = async values => {
    f.index.questions = values;
    c.window.fire("online");
    await settle();
  };
  await sync([]);
  c.$("resumeDrafts").fire();
  await sync([q]);
  findButton(c.$("panel"), "删除本机答复草稿").fire();
  assert.match(c.tab.getItem("minicode.work"), /保留到主动清理/);
  c.$("close").fire();
  c.$("resumeDrafts").fire();
  assert.equal(c.$("panel").find(n => n.tag === "textarea").value, "保留到主动清理");
  c.$("close").fire();
  await sync([]);
  c.$("resumeDrafts").fire();
  findButton(c.$("panel"), "删除本机答复草稿").fire();
  assert.equal(c.$("resumeDrafts").hidden, true);
  assert.doesNotMatch(c.tab.getItem("minicode.work"), /保留到主动清理/);
  assert.equal(answerCalls(c).length, 0);
});


test("mobile delivery log keeps an ambiguous command's ID and never retries on its own", async () => {
  const f = modern();
  f.turns.main.push({ id: hex("d"), provider: "claude", running: true, goal: { state: "active", round: 1 } });
  let reply = {};
  const host = url => url === "/action" ? reply : f.serve(url);
  const c = client(host, { code: "test-pair" });
  await settle();
  await openMain(c);
  await findButton(c.$("turns"), "本轮后暂停").fire();
  await refresh(c);
  assert.equal(commandCalls(c).length, 1);
  findButton(c.$("turns"), "重试暂停");
  const d = client(host, { local: c.local, tab: c.tab });
  await settle();
  d.$("deliveries").fire();
  assert.match(d.$("panel").textContent, /等待电脑确认/);
  assert.match(d.$("panel").textContent, /暂停目标/);
  findButton(d.$("panel"), "查看原任务").fire();
  await settle();
  assert.equal(commandCalls(d).length, 0);
  reply = { ok: true };
  await findButton(d.$("turns"), "重试暂停").fire();
  await settle();
  assert.deepEqual(commandCalls(d), commandCalls(c));
});

test("mobile delivery log distinguishes a mismatched receipt, a rejection and a fresh send", async () => {
  const f = modern();
  let reply = { sids: ["elsewhere"], jids: ["old"] };
  const c = client(url => url === "/send" ? reply : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  c.type("原稿");
  c.$("composer").fire("submit");
  await settle();
  assert.equal(c.$("prompt").value, "原稿");
  assert.equal(c.$("prompt").readOnly, true);
  reply = { ok: false, error: "原项目已关闭" };
  await refresh(c);
  assert.equal(c.calls.filter(r => r.url === "/send").length, 1, "a refresh alone cannot send an unconfirmed task");
  findButton(c.$("dispatch"), "按原编号重试").fire();
  await settle();
  assert.equal(c.$("prompt").readOnly, false);
  assert.equal(c.$("prompt").value, "原稿");
  c.$("back").fire();
  await settle();
  c.$("deliveries").fire();
  assert.match(c.$("panel").textContent, /电脑未受理/);
  assert.match(c.$("panel").textContent, /原项目已关闭/);
  findButton(c.$("panel"), "继续编辑").fire();
  await settle();
  reply = { sids: ["main"] }; // Older desktops only confirmed a session.
  c.$("composer").fire("submit");
  await settle();
  const sent = c.calls.filter(call => call.url === "/send").map(call => call.body);
  assert.equal(sent.length, 3);
  assert.deepEqual(sent[0], sent[1]);
  assert.notEqual(sent[1].requestID, sent[2].requestID);
  c.$("back").fire();
  await settle();
  c.$("deliveries").fire();
  findButton(c.$("panel"), "查看原对话");
  assert.doesNotMatch(c.$("panel").textContent, /查看原任务/);
});

test("mobile delivery log recovers an accepted turn without reading its neighbours or saving its text", async () => {
  const f = modern();
  const a = f.index.sessions[0], b = f.add("b", "claude", "同名");
  a.title = b.title;
  let respond;
  const c = client(url => url === "/send" ? new Promise(resolve => { respond = resolve; }) : f.serve(url),
    { code: "test-pair" });
  await settle();
  await openMain(c);
  c.type("已受理的文字");
  c.$("composer").fire("submit");
  c.$("back").fire();
  await settle();
  c.$("sessions").children.find(row => row.rowKey === b.id).fire();
  await settle();
  c.type("B 的草稿");
  f.turns.main.push({ id: "first", prompt: "已受理的文字", phase: "done", running: false },
    { id: "second", prompt: "更晚的任务", phase: "run", running: true });
  Object.assign(a, { activeID: "second", running: true });
  respond({ sids: [a.id], jids: ["first"] });
  await settle();
  assert.equal(c.history.state.sid, b.id);
  assert.equal(c.$("prompt").value, "B 的草稿");
  assert.doesNotMatch(c.tab.getItem("minicode.work"), /已受理的文字/);
  const d = client(f.serve, { local: c.local, tab: c.tab });
  await settle();
  assert.equal(d.$("deliveries").hidden, false);
  d.$("deliveries").fire();
  assert.match(d.$("panel").textContent, /已受理/);
  assert.doesNotMatch(d.$("panel").textContent, /执行中/);
  assert.equal(d.calls.filter(row => row.url.startsWith("/session?")).length, 0);
  findButton(d.$("panel"), "查看原任务").fire();
  await settle();
  assert.equal(d.history.state.sid, a.id);
  assert.equal(d.$("turns").children[0].scrolled, "end");
  assert.equal(d.$("turns").children[1].scrolled, undefined);
  d.$("back").fire();
  await settle();
  d.$("deliveries").fire();
  assert.match(d.$("panel").textContent, /已结束/);
  assert.equal(d.calls.filter(row => row.body).length, 0);
});

test("mobile delivery log cancels only genuinely unsent items and preserves draft text", async () => {
  const f = modern();
  addQuestion(f);
  const c = client(f.serve, { code: "test-pair" });
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.type("离线任务");
  c.$("composer").fire("submit");
  findButton(c.$("questions"), "第一个版本").fire();
  c.$("deliveries").fire();
  assert.match(c.$("panel").textContent, /尚未发出/);
  assert.match(c.$("panel").textContent, /问题答复/);
  findButton(c.$("panel"), "取消发送").fire();
  findButton(c.$("panel"), "取消发送").fire();
  assert.doesNotMatch(c.$("panel").textContent, /取消发送/);
  assert.equal(c.$("prompt").value, "离线任务");
  c.window.navigator.onLine = true;
  await refresh(c);
  assert.equal(c.calls.filter(r => r.url === "/answer" || r.url === "/send").length, 0);
});

test("mobile delivery log leaves a resolved question with lost receipt unconfirmed", async () => {
  const f = fixture();
  addQuestion(f);
  const c = client((url, body) => {
    if (url !== "/answer") return f.serve(url);
    resolveQuestion(f, body);
    throw Error("丢失回执");
  }, { code: "test-pair" });
  await settle();
  findButton(c.$("questions"), "第一个版本").fire();
  await settle();
  c.$("deliveries").fire();
  assert.match(c.$("panel").textContent, /问题已关闭.*送达未确认/);
  assert.doesNotMatch(c.$("panel").textContent, /已受理|取消发送|重试/);
  await refresh(c);
  assert.equal(answerCalls(c).length, 1);
});

test("mobile delivery log rejects an old answer receipt without losing the new draft", async () => {
  const f = fixture();
  addQuestion(f);
  let finish;
  const c = client(url => url === "/answer" ? new Promise(resolve => { finish = resolve; }) : f.serve(url),
    { code: "test-pair" });
  await settle();
  findButton(c.$("questions"), "写答复").fire();
  writeAnswer(c, "已经提交");
  findButton(c.$("panel"), "发送答复").fire();
  writeAnswer(c, "后来输入的内容");
  finish({ ok: true, requestID: hex("e") });
  await settle();
  assert.match(c.tab.getItem("minicode.work"), /后来输入的内容/);
  c.$("close").fire();
  c.$("deliveries").fire();
  assert.match(c.$("panel").textContent, /等待电脑确认/);
  assert.doesNotMatch(c.$("panel").textContent, /取消发送/);
  assert.equal(answerCalls(c).length, 1);
});

test("mobile delivery log never transmits tasks or answers from an unsaved state", async () => {
  for (const offline of [true, false]) for (const question of [true, false]) {
    const f = modern();
    if (question) addQuestion(f);
    const c = client((url, body) => {
      if (url === "/answer") return resolveQuestion(f, body);
      if (url === "/send") return { sids: ["main"], jids: ["accepted"] };
      return f.serve(url);
    }, { code: "test-pair" });
    await settle();
    if (offline) {
      c.window.navigator.onLine = false;
      c.window.fire("offline");
    }
    c.type("本地合成任务");
    const write = c.tab.setItem;
    const fail = () => { throw Error("空间不足"); };
    if (!offline) c.tab.setItem = fail;
    if (question) findButton(c.$("questions"), "第一个版本").fire();
    else c.$("composer").fire("submit");
    if (offline) {
      c.tab.setItem = fail;
      c.window.navigator.onLine = true;
      await refresh(c);
    }
    await settle();
    const requests = () => c.calls.filter(row => ["/send", "/answer"].includes(row.url));
    assert.equal(requests().length, 0);
    c.$("deliveries").fire();
    assert.match(c.$("panel").textContent, /尚未发出/);
    assert.match(c.$("panel").textContent, /保存失败/);
    c.tab.setItem = write;
    findButton(c.$("panel"), "重试保存").fire();
    await settle();
    assert.equal(requests().length, 1);
    assert.match(requests()[0].body.requestID, /^[0-9a-f]{32}$/);
  }
});

test("mobile delivery log persists a cancellation separately when the larger work snapshot fails", async () => {
  for (const question of [false, true]) for (const fullFailure of [true, false]) {
    const f = modern();
    if (question) addQuestion(f);
    const c = client(f.serve, { code: "test-pair" });
    await settle();
    c.window.navigator.onLine = false;
    c.window.fire("offline");
    if (question) findButton(c.$("questions"), "第一个版本").fire();
    else { c.type("离线旧请求"); c.$("composer").fire("submit"); }
    const write = c.tab.setItem;
    c.tab.setItem = (key, value) => {
      if (fullFailure || key === "minicode.work") throw Error("合成的存储错误");
      write(key, value);
    };
    findButton(c.$(question ? "questions" : "dispatch"), "取消发送").fire();
    c.window.navigator.onLine = true;
    await refresh(c);
    assert.equal(c.calls.filter(row => ["/send", "/answer"].includes(row.url)).length, 0);
    c.$("deliveries").fire();
    if (fullFailure) {
      assert.match(c.$("panel").textContent, /取消尚未保存/);
      assert.doesNotMatch(c.$("panel").textContent, /已取消/);
      c.tab.setItem = write;
      findButton(c.$("panel"), "重试保存").fire();
      await settle();
      assert.match(c.$("panel").textContent, /已取消/);
    }
    c.tab.setItem = write;
    const d = client(f.serve, { local: c.local, tab: c.tab });
    await settle();
    assert.equal(d.calls.filter(row => ["/send", "/answer"].includes(row.url)).length, 0);
    if (!question) assert.equal(d.$("prompt").value, "离线旧请求");
  }
});

test("mobile delivery log validates task receipt counts, duplicate IDs and the original preset revision", async () => {
  for (const [preset, receipt] of [
    [false, { sids: ["main", "other"] }],
    [false, { sids: ["main"], jids: [] }],
    [false, { sids: ["main"], jids: ["missing", "wrong"] }],
    [true, { sids: ["a", "a", "b"], jids: ["first", "second", "third"] }],
    [true, { sids: ["a", "b", "c"], jids: ["first", "second", "second"] }],
    [true, { sids: ["a", "b"], jids: ["first", "second"] }]
  ]) {
    const f = modern();
    const team = savedTeam();
    if (preset) f.index.teamPresets = [team];
    const c = client(url => url === "/send" ? receipt : f.serve(url), { code: "test-pair" });
    await settle();
    if (preset) chooseTeam(c, team);
    c.type("保留原稿");
    c.$("composer").fire("submit");
    await settle();
    assert.equal(c.$("prompt").value, "保留原稿");
    assert.equal(c.$("prompt").readOnly, true);
    assert.match(c.$("dispatch").textContent, /等电脑确认/);
    assert.equal(c.calls.filter(row => row.url === "/send").length, 1);
  }
});

test("mobile delivery log reports acceptance separately from a failed local receipt save", async () => {
  const f = modern();
  let ack;
  const c = client(url => url === "/send" ? new Promise(resolve => { ack = resolve; }) : f.serve(url),
    { code: "test-pair" });
  await settle();
  await openMain(c);
  c.type("本地写入失败前已受理");
  c.$("composer").fire("submit");
  const write = c.tab.setItem;
  c.tab.setItem = () => { throw Error("不可写"); };
  ack({ sids: ["main"], jids: ["id"] });
  await settle();
  c.$("back").fire();
  await settle();
  c.$("deliveries").fire();
  assert.match(c.$("panel").textContent, /已受理.*回执未保存/);
  c.tab.setItem = write;
  findButton(c.$("panel"), "重试保存").fire();
  await settle();
  assert.doesNotMatch(c.$("panel").textContent, /回执未保存/);
  const d = client(f.serve, { local: c.local, tab: c.tab });
  await settle();
  assert.equal(d.calls.filter(row => row.url === "/send").length, 0);
});

for (const android of [false, true]) {
  const platform = android ? "Android" : "browser";
  test(platform + " uses a read-only lookup after losing the receipt, including a cold start", async () => {
    const f = fixture(), vault = {};
    f.index.receiptLookup = true;
    let posts = 0, executions = 0, lookups = 0, requestID;
    const serve = (url, body) => {
      if (url === "/send") {
        posts++;
        if (!requestID) { requestID = body.requestID; executions++; f.add("restored"); }
        throw Error("connection reset after acceptance");
      }
      if (url.startsWith("/receipt?")) {
        assert.equal(url, "/receipt?id=" + requestID);
        assert.equal(body, undefined);
        lookups++;
        return { found: true, requestID, sids: ["restored"], jids: ["accepted"], hasImages: false };
      }
      return f.serve(url);
    };
    const first = android ? androidPage(serve, vault) : client(serve, { code: "test-pair" });
    await settle();
    first.type("打包被回收前的消息");
    first.$("composer").fire("submit");
    await settle();
    assert.equal(posts, 1);
    const second = android ? androidPage(serve, vault) : client(serve, { tab: first.tab, local: first.local });
    await settle();
    assert.equal(second.history.state.sid, "restored");
    assert.equal(second.$("prompt").value, "");
    await refresh(second);
    assert.deepEqual({ posts, executions, lookups }, { posts: 1, executions: 1, lookups: 1 });
    assert.deepEqual(second.errors, []);
  });
  test(platform + " checks a missing receipt without dispatch, then retries only on an explicit tap", async () => {
    const f = fixture();
    f.index.receiptLookup = true;
    const sent = [];
    let lookups = 0, executed = 0;
    const serve = (url, body) => {
      if (url === "/send") {
        sent.push(body);
        if (sent.length === 1) throw Error("never arrived");
        executed++; f.add("resumed");
        return { sids: ["resumed"], jids: ["accepted"] };
      }
      if (url.startsWith("/receipt?")) {
        lookups++;
        return { found: false, requestID: sent[0].requestID };
      }
      return f.serve(url);
    };
    const c = android ? androidPage(serve, {}) : client(serve, { code: "test-pair" });
    await settle();
    c.type("没有回执");
    c.$("composer").fire("submit");
    await settle();
    await refresh(c);
    await refresh(c);
    assert.deepEqual([sent.length, lookups, executed], [1, 1, 0]);
    assert.match(c.$("dispatch").textContent, /暂未查到/);
    findButton(c.$("dispatch"), "按原编号重试").fire();
    await settle();
    assert.equal(executed, 1);
    assert.deepEqual(sent, [sent[0], sent[0]]);
    assert.equal(c.history.state.sid, "resumed");
  });
}
test("a wrong or unsupported receipt stays pending and forgetting it never stops or sends anything", async () => {
  for (const detail of [{ requestID: hex("f") }, { hasImages: true }, { statusCode: 404 }, { jids: [] }]) {
    const f = fixture();
    f.index.receiptLookup = true;
    let original, queries = 0;
    const c = client((url, body) => {
      if (url === "/send") { original = body; throw Error("unknown"); }
      if (url.startsWith("/receipt?")) {
        queries++;
        return { found: true, requestID: original.requestID, hasImages: false, sids: ["wrong"], jids: ["x"], ...detail };
      }
      return f.serve(url);
    }, { code: "test-pair" });
    await settle();
    c.type("原稿不能被误清");
    c.$("composer").fire("submit");
    await settle();
    findButton(c.$("dispatch"), "核对回执").fire();
    await settle();
    assert.equal(queries, 1);
    assert.equal(c.$("prompt").readOnly, true);
    c.$("deliveries").fire();
    findButton(c.$("panel"), "放弃核对").fire();
    await refresh(c);
    assert.equal(c.$("prompt").readOnly, false);
    assert.equal(c.$("prompt").value, "原稿不能被误清");
    assert.deepEqual(c.calls.filter(call => call.url === "/action" || call.url === "/send").map(r => r.body), [original]);
  }
});


test("diff quotations keep both selected lines, the original turn and draft through refresh, editing and explicit send", async () => {
  const f = fixture();
  f.add("sid-a", "codex", "同名会话");
  f.index.projects.push({ id: "other", name: "项目" });
  f.add("sid-b", "claude", "同名会话").pid = "other";
  const file = { path: "乙/主 文件.js", plus: 2, minus: 1 };
  const original = { id: "job-a", provider: "codex", model: "selected", prompt: "先看这里",
    files: [{ ...file, path: "甲/主 文件.js" }, file] };
  f.turns["sid-a"].push(original, { id: "job-later", provider: "codex", prompt: "另一轮" });
  const text = [
    "rename from 原/早期.js", "rename to 乙/主 文件.js", "--- a/原/早期.js", "+++ b/乙/主 文件.js",
    "@@ -15,2 +19,2 @@ fn()", " 上下文", "--- 删除", "\\ No newline at end of file", "+++ 新增",
    "@@ -99,0 +104 @@ fn2()", "+  <script>只保留这里</script>  ", ""
  ].join("\r\n");
  const revision = require("node:crypto").createHash("sha256").update(text).digest("hex");
  const respond = url => url.startsWith("/diff?") ?
    { text, pid: "p", sid: "sid-a", jid: original.id, path: file.path, revision } :
    url === "/send" ? { sids: ["sid-a"] } : f.serve(url);
  const c = client(respond, { local: memory([["minicode.token", "test-device"]]), initial: { sid: "sid-a" } });
  await settle();
  const { $ } = c;
  c.type("  已有草稿\n保留末尾空格  ");
  findButton($("turns"), "查看文件差异").fire();
  await $("panel").children[0].children[1].fire();
  const pick = (oldLine, newLine) => $("panel").find(node => node.className === "diffPick"
    && node.dataset.oldLine === oldLine && node.dataset.newLine === newLine);
  assert.ok(pick("15", "19") && pick("", "20"));
  assert.equal($("panel").find(node => node.tag === "script"), undefined);
  pick("", "104").fire();
  pick("16", "").fire();
  const quote = findButton($("panel"), "引用 2 行追问");
  file.path = "更新后的目录/新版.js";
  c.window.fire("online");
  await settle();
  assert.match($("panel").textContent, /已变|已更新/);
  assert.ok(pick("16", ""));
  quote.fire();
  quote.fire(); // A detached button and a repeated tap must not append twice.
  const draft = $("prompt").value;
  assert.equal($("sheet").open, false);
  assert.ok(draft.startsWith("  已有草稿\n保留末尾空格  \n\n"));
  for (const item of ["项目", "sid-a", "job-a", "codex", revision, "乙/主 文件.js", "原/早期.js", "旧行 16", "新行 104"]) {
    assert.ok(draft.includes(item), item);
  }
  assert.match(draft, /--- 删除[\s\S]*\+  <script>只保留这里<\/script>  \n/);
  assert.equal(draft.split(revision).length, 2);
  assert.doesNotMatch(draft, /甲\/主|更新后的|sid-b|job-later|上下文|\+\+\+ 新增/);
  assert.equal(c.calls.some(call => ["/send", "/work", "/action"].includes(call.url)), false);
  const restored = client(respond, { local: c.local, tab: c.tab, initial: { sid: "sid-a" } });
  await settle();
  assert.equal(restored.$("prompt").value, draft);
  assert.equal(restored.calls.some(call => !!call.body), false);
  restored.type(draft + "这段先保留，改下面的逻辑");
  restored.$("composer").fire("submit");
  await settle();
  const sent = restored.calls.filter(call => call.url === "/send");
  assert.equal(sent.length, 1);
  assert.equal(sent[0].body.pid, "p");
  assert.equal(sent[0].body.sid, "sid-a");
  assert.equal(sent[0].body.targets[0].provider, "codex");
  assert.equal(sent[0].body.prompt, (draft + "这段先保留，改下面的逻辑").trim());
});

test("diff quotations distinguish a legacy patch from a mismatched reply and preserve queued work", async () => {
  const f = fixture();
  f.add("a", "codex");
  const text = "@@ -1 +1 @@\n-before\n+after\n--- not a deleted line\n+++ not an addition\n";
  f.turns.a.push({ id: "j", provider: "codex", files: [{ path: "x", plus: 1, minus: 1 }] });
  let reply = { text, pid: "elsewhere" };
  const c = client(url => url.startsWith("/diff?") ? reply : f.serve(url),
    { local: memory([["minicode.token", "test-device"]]), initial: { sid: "a" } });
  await settle();
  const { $ } = c;
  c.type("先确认");
  const open = async () => {
    findButton($("turns"), "查看文件差异").fire();
    await $("panel").find(row => row.rowKey === "x").fire();
  };
  await open();
  assert.doesNotMatch($("panel").textContent, /before/);
  assert.match($("panel").textContent, /来源/);
  for (const key of ["sid", "jid", "path"]) {
    reply = { text, [key]: "elsewhere" };
    await findButton($("panel"), "重试").fire();
    assert.doesNotMatch($("panel").textContent, /before/);
    assert.match($("panel").textContent, /来源/);
  }
  reply = { text, revision: "0".repeat(64) };
  await findButton($("panel"), "重试").fire();
  assert.match($("panel").textContent, /版本/);
  reply = { text };
  await findButton($("panel"), "重试").fire();
  const picks = [];
  $("panel").find(n => { if (n.className === "diffPick") picks.push(n); });
  assert.equal(picks.length, 2);
  picks[0].fire();
  findButton($("panel"), "引用 1 行追问").fire();
  assert.ok($("prompt").value.includes(require("node:crypto").createHash("sha256").update(text).digest("hex")));
  const prior = $("prompt").value;
  c.window.fire("offline");
  $("composer").fire("submit");
  await open();
  $("panel").find(n => n.className === "diffPick").fire();
  const quote = findButton($("panel"), "引用 1 行追问");
  quote.fire();
  assert.match($("panelMessage").textContent, /上一条/);
  assert.equal($("prompt").value, prior);
  $("close").fire();
  findButton($("dispatch"), "取消发送").fire();
  quote.fire();
  assert.equal($("prompt").value, prior);
  assert.equal(c.calls.some(call => call.url === "/send"), false);
});

test("diff quotations retain cross-page picks and original versions of equal-sized replacements", async () => {
  const f = fixture();
  const session = f.add("a", "codex");
  const file = { path: "目录/# + ?/同名.txt", plus: 2101, minus: 0 };
  f.turns.a.push({ id: "first", provider: "codex", files: [file] });
  const large = ["@@ -0,0 +1,2100 @@", ...Array.from({ length: 2100 }, (_, i) => "+" + i),
    "@@ -0,0 +4000 @@", "+原文", ""].join("\n");
  let patch = large;
  const c = client(url => url.startsWith("/diff?") ? { text: patch } : f.serve(url),
    { local: memory([["minicode.token", "test-device"]]), initial: { sid: "a" } });
  await settle();
  const { $ } = c;
  const open = async () => {
    findButton($("turns"), "查看文件差异").fire();
    await $("panel").find(n => n.rowKey === file.path).fire();
  };
  const pick = n => $("panel").find(node => node.className === "diffPick" && node.dataset.newLine === String(n));
  await open();
  pick(2).fire();
  findButton($("panel"), "下一处改动").fire();
  pick(4000).fire();
  findButton($("panel"), "上一处改动").fire();
  assert.equal(pick(2).getAttribute("aria-pressed"), "true");
  const block = $("panel").find(node => node.getAttribute("aria-label") === "跳到改动块");
  block.value = "1";
  block.fire("change");
  assert.equal(pick(4000).getAttribute("aria-pressed"), "true");
  patch = large.replace("原文", "改写");
  c.window.fire("online");
  await settle();
  findButton($("panel"), "引用 2 行追问").fire();
  const prior = $("prompt").value;
  assert.match(prior, /新行 2 +\+1\n新行 4000 +\+原文/);
  assert.doesNotMatch(prior, /改写/);
  await open();
  findButton($("panel"), "下一处改动").fire();
  pick(4000).fire();
  session.pid = "new";
  c.window.fire("online");
  await settle();
  findButton($("panel"), "引用 1 行追问").fire();
  assert.match($("panelMessage").textContent, /原项目或会话/);
  assert.equal($("prompt").value, prior);
  session.pid = "p";
  c.window.fire("online");
  await settle();
  findButton($("panel"), "引用 1 行追问").fire();
  const both = $("prompt").value;
  assert.ok(both.startsWith(prior + "\n\n"));
  assert.match(both, /新行 4000 +\+改写/);
  for (const source of [large, patch]) {
    assert.ok(both.includes(require("node:crypto").createHash("sha256").update(source).digest("hex")));
  }
  assert.equal(c.calls.some(call => call.body), false);
});


// Android uses this same reader, with an Activity back callback in bridge.js.
// Keep the transport private and run the real back callback against the sheet.
async function openPhoneDiffReader({ legacy = false, trailing = "\r\n" } = {}) {
  const f = fixture();
  f.add("review", "codex");
  const files = Array.from({ length: 30 }, (_, i) => ({
    path: "目录 " + i + "/同名+?#.swift", plus: 3, minus: 2
  }));
  const file = files[23];
  const patch = [
    "--- a/" + file.path, "+++ b/" + file.path,
    "@@ -8,2 +8,3 @@ f", " 保留", "-旧内容", "+\t长行🙂" + "abcdef".repeat(120) + "  ",
    "+\t<em>原文&空格</em>  ", "@@ -101 +102 @@ g", "-旧结尾", "+新结尾",
    "\\ No newline at end of file"
  ].join("\r\n") + trailing;
  const live = { id: "tail", provider: "codex", running: true, answer: "继续输出" };
  f.turns.review.push({ id: "job", provider: "codex", files, answer: "请核对" }, live);
  const c = client(url => url.startsWith("/diff?") ? { text: patch } : f.serve(url),
    { code: "diff-test-only", legacy, screen: { width: 320, height: 568 } });
  await settle();
  const { $ } = c;
  $("sessions").children[0].fire();
  await settle();
  c.type("保留原稿");
  Object.assign($("main"), { scrollHeight: 4600, clientHeight: 400, scrollTop: 1280 });
  $("main").fire("scroll");
  findButton($("turns"), "查看文件差异").fire();
  const panel = $("panel");
  panel.scrollTop = 947;
  await panel.find(n => n.rowKey === file.path).fire();
  await settle();
  const request = c.calls.find(call => call.url.startsWith("/diff?"));
  assert.ok(request);
  const args = new URLSearchParams(request.url.split("?")[1]);
  assert.equal(args.get("id"), "job");
  assert.equal(args.get("path"), file.path);
  assert.equal($("panelTitle").textContent, file.path);
  const view = panel.find(n => n.className === "diff");
  assert.ok(view, panel.textContent.slice(0, 120));
  return { ...c, live, panel, view, file, patch };
}

test("M112 Android diff quote exposes the current selection count without replacing the button or editing the draft", async () => {
  const { $, panel, calls } = await openPhoneDiffReader();
  const removed = findButton(panel, "选择旧行 9");
  const added = findButton(panel, "选择新行 9");
  const quote = panel.find(n => n.className === "diffQuote");
  const check = count => {
    const label = count ? "引用 " + count + " 行追问" : "点行号追问";
    // aria-label takes priority over visible text on a WebView button.
    assert.equal(quote.getAttribute("aria-label") || quote.textContent, label);
    assert.equal(quote.textContent, label);
    assert.equal(quote.disabled, !count);
    assert.equal(panel.find(n => n.className === "diffQuote"), quote);
  };
  check(0);
  assert.equal(quote.getAttribute("aria-live"), "polite");
  assert.equal(quote.getAttribute("aria-atomic"), "true");
  removed.fire();
  check(1);
  added.fire();
  check(2);
  findButton(panel, "下一处改动").fire();
  findButton(panel, "选择新行 102").fire();
  check(3);
  findButton(panel, "选择新行 102").fire();
  findButton(panel, "上一处改动").fire();
  check(2);
  removed.fire();
  check(1);
  added.fire();
  check(0);
  assert.equal($("prompt").value, "保留原稿");
  assert.deepEqual(calls.filter(c => c.body && c.url !== "/pair"), []);
});

test("M112 Android diff counts identify additions and removals even if punctuation is silent", async () => {
  const { $, panel, file } = await openPhoneDiffReader();
  const check = root => {
    const counts = root.find(n => n.className === "changes");
    assert.equal(counts.textContent, "+3−2");
    assert.equal(counts.getAttribute("role"), "img");
    assert.equal(counts.getAttribute("aria-label"), "新增 3 行，删除 2 行");
  };
  check(panel.find(n => n.className === "diffTools"));
  $("panelBack").fire();
  check(panel.find(n => n.rowKey === file.path));
});

test("Android diff reader leaves long-press text selectable and keeps the same horizontal viewport on refresh", async () => {
  const { $, view, panel, window, document, live, calls } = await openPhoneDiffReader();
  const longLine = view.find(node => node.nodes.some(text => typeof text === "string" && text.includes("长行🙂")));
  assert.ok(longLine);
  for (let node = longLine; node; node = node.parent) assert.notEqual(node.tag, "button");
  const before = longLine.textContent;
  assert.equal(view.find(n => n.tag === "em"), undefined);
  const css = source("app.css");
  assert.match(css, /\.diff\s*\{[^}]*white-space:\s*pre\s*;/);
  assert.match(css, /\.diff\s*\{[^}]*overflow-x:\s*auto/);
  assert.match(css, /\.diff\.wrap\s*\{[^}]*white-space:\s*pre-wrap/);
  assert.doesNotMatch(css, /\.diff(?:\s+\.line)?\s*\{[^}]*user-select:\s*none/);

  // Native selection and layout are WebView responsibilities. Model the events
  // and anchor, checking that the app neither consumes them nor removes the node.
  const selection = { anchorNode: longLine, focusNode: longLine, rangeCount: 1,
    isCollapsed: false, toString: () => "长行🙂" };
  window.getSelection = document.getSelection = () => selection;
  for (const event of ["touchstart", "contextmenu", "selectstart", "touchend"]) {
    const payload = { target: longLine, preventDefault: () => assert.fail("blocked " + event) };
    for (let node = longLine; node; node = node.parent) node.fire(event, payload);
    $("sheet").fire(event, payload);
    document.fire(event, payload);
    window.fire(event, payload);
  }
  document.fire("selectionchange");
  view.scrollLeft = 219;
  view.fire("scroll");
  panel.scrollTop = 156;
  live.answer += "，已到下一步";
  window.fire("online");
  await settle();
  assert.match($("turns").textContent, /已到下一步/);
  assert.ok(panel.find(n => n === view));
  assert.ok(view.find(n => n === selection.anchorNode));
  assert.equal(longLine.textContent, before);
  assert.equal(view.find(n => n.className === "diffPick" && n.getAttribute("aria-pressed") === "true"), undefined);
  assert.equal(view.scrollLeft, 219);
  assert.equal(panel.scrollTop, 156);
  assert.equal(calls.filter(c => c.url.startsWith("/diff?")).length, 1);
  assert.equal($("prompt").value, "保留原稿");
  assert.deepEqual(calls.filter(c => c.body && c.url !== "/pair"), []);
});

test("Android diff reader copies the exact patch despite wrapping, CRLF, tabs, trailing spaces and clipboard rejection", async () => {
  for (const trailing of ["\r\n", ""]) {
    const { $, panel, view, window, patch } = await openPhoneDiffReader({ trailing });
    const writes = [];
    window.navigator.clipboard = { writeText: async raw => { writes.push(raw); } };
    const wrap = findButton(panel, "自动换行");
    assert.equal(wrap.getAttribute("aria-pressed"), "false");
    wrap.fire();
    assert.equal(view.classList.contains("wrap"), true);
    assert.equal(findButton(panel, "取消换行").getAttribute("aria-pressed"), "true");
    await findButton(panel, "复制补丁").fire();
    assert.deepEqual(writes, [patch]);
    findButton(panel, "取消换行").fire();
    assert.equal(view.classList.contains("wrap"), false);
    assert.equal(findButton(panel, "自动换行").getAttribute("aria-pressed"), "false");
    window.navigator.clipboard.writeText = async () => { throw new Error("denied"); };
    await findButton(panel, "复制补丁").fire();
    assert.equal($("panelMessage").hidden, false);
    assert.match($("panelMessage").textContent, /长按/);
    assert.doesNotMatch($("panelMessage").textContent, /已复制/);
    assert.ok(panel.find(n => n === view));
  }
});

test("Android diff reader returns to the same file row, list offset and transcript using the shipped back bridge", async () => {
  const bridge = fs.readFileSync(path.join(__dirname, "../Android/web/bridge.js"), "utf8");
  for (const legacy of [false, true]) {
    const { $, window, document, panel, file, history } = await openPhoneDiffReader({ legacy });
    new Element("div").append($("pairRetry"));
    for (const id of ["shade", "panelBack", "back", "clear"]) $(id).click = () => $(id).fire();
    const phoneWindow = Object.create(window);
    vm.runInNewContext(bridge, { window: phoneWindow, document }, { filename: "Android/web/bridge.js" });
    document.createElement = tag => {
      const node = new Element(tag);
      node.focus = () => { document.activeElement = node; };
      return node;
    };
    panel.scrollTop = 372;
    assert.equal(phoneWindow.androidBack(), true);
    assert.equal($("sheet").open, true);
    assert.equal($("panelBack").hidden, true);
    assert.equal(panel.scrollTop, 947);
    assert.equal(document.activeElement?.rowKey, file.path);
    assert.ok(panel.find(n => n === document.activeElement));
    assert.equal(phoneWindow.androidBack(), true);
    assert.equal($("sheet").open, false);
    assert.equal(history.state.sid, "review");
    assert.equal($("main").scrollTop, 1280);
    assert.equal($("prompt").value, "保留原稿");
  }
});

test("Android diff reader recovers horizontal offset after wrapped layout clamps it to zero", async () => {
  const { panel, view } = await openPhoneDiffReader();
  // The inert DOM has no layout engine. Model the browser clamping scrollLeft
  // as soon as the wrapped line fits entirely in the 320 px viewport.
  const toggle = view.classList.toggle;
  view.classList.toggle = (key, on) => {
    const enabled = toggle(key, on);
    if (key === "wrap" && enabled) view.scrollLeft = 0;
    return enabled;
  };
  for (const left of [217, 53, 0]) {
    view.scrollLeft = left;
    view.fire("scroll");
    findButton(panel, "自动换行").fire();
    assert.equal(view.scrollLeft, 0);
    findButton(panel, "取消换行").fire();
    await settle();
    assert.equal(view.scrollLeft, left);
  }
});

test("Android diff reader keeps chosen line numbers separate from native text and raw patch copy", async () => {
  const { $, panel, view, window, patch, calls } = await openPhoneDiffReader();
  const pick = (oldLine, newLine) => {
    const line = view.find(n => n.className === "diffPick"
      && n.dataset.oldLine === oldLine && n.dataset.newLine === newLine);
    assert.ok(line, "missing old/new line " + oldLine + "/" + newLine);
    return line;
  };
  const removed = pick("9", ""), added = pick("", "9");
  assert.equal(removed.getAttribute("aria-pressed"), "false");
  removed.fire();
  added.fire();
  findButton(panel, "自动换行").fire();
  assert.equal(pick("9", "").getAttribute("aria-pressed"), "true");
  assert.equal(pick("", "9").getAttribute("aria-pressed"), "true");
  assert.equal(pick("", "10").getAttribute("aria-pressed"), "false");
  const writes = [];
  window.navigator.clipboard = { writeText: async value => { writes.push(value); } };
  await findButton(panel, "复制补丁").fire();
  assert.deepEqual(writes, [patch]);
  pick("9", "").fire();
  assert.equal(pick("9", "").getAttribute("aria-pressed"), "false");
  assert.equal(pick("", "9").getAttribute("aria-pressed"), "true");
  assert.equal($("prompt").value, "保留原稿");
  assert.deepEqual(calls.filter(c => c.body && c.url !== "/pair"), []);
});


// Exercise the APK scripts with a pair-specific image store and an isolated
// native boundary. Real bitmap decoding, Keystore and Android grants need AVD.
let imageTestScripts;
function nativeImageFixture() {
  if (!imageTestScripts) {
    const out = fs.mkdtempSync(path.join(require("node:os").tmpdir(), "liny-image-test-"));
    try {
      require("node:child_process").execFileSync(process.execPath, [path.join(__dirname, "../Android/web/prepare.mjs"), out]);
      imageTestScripts = ["bridge.js", "app.js"].map(file => fs.readFileSync(path.join(out, file), "utf8")).join("\n");
    } finally { fs.rmSync(out, { recursive: true, force: true }); }
  }
  const f = fixture(), files = new Map(), writes = [];
  f.index.imageSend = true;
  f.index.providers[0].images = true;
  f.add("A");
  f.add("B");
  let work = "", picked = "";
  const boot = (context, $) => {
    new Element("section").append($("pairRetry"));
    const requests = new Map(), request = context.window.miniRequest;
    context.window.LinyPhone = {
      readWork: () => work,
      writeWork(value) { work = value; return true; },
      images: () => JSON.stringify([...files].map(([id, bytes]) => ({ id, bytes }))),
      pickImage(id) { picked = id; return true; },
      removeImage(id) { files.delete(id); return true; },
      prepare(id, method, url, body) { requests.set(id, { method, url, body }); return true; },
      discard(id) { requests.delete(id); }
    };
    context.fetch = (url, options) => {
      const entry = requests.get(url.slice("/native/".length));
      return request(entry.url, { ...options, headers: {}, method: entry.method,
        body: entry.method === "POST" ? entry.body : undefined });
    };
    return imageTestScripts;
  };
  const launch = async (reply, sid = "A") => {
    const c = client((url, body) => {
      if (url.startsWith("/receipt?")) return reply(url);
      if (!body) return f.serve(url);
      writes.push({ url, body });
      return reply(url, body);
    }, { initial: { sid }, boot });
    await settle();
    return c;
  };
  function select(c, bytes = 500) {
    c.$("pickImage").fire();
    assert.match(picked, /^[a-f0-9]{32}$/);
    files.set(picked, bytes);
    c.window.fire("liny-images", { detail: { id: picked, added: true } });
    return picked;
  }
  return { f, files, writes, launch, select, work: () => JSON.parse(work) };
}

test("Android image picker preserves text, blocks an older computer and removes only the selected photo", async () => {
  const p = nativeImageFixture();
  delete p.f.index.imageSend;
  const c = await p.launch();
  c.type("先把这段说明留住");
  const id = p.select(c);
  assert.equal(c.$("prompt").value, "先把这段说明留住");
  assert.equal(c.$("send").disabled, true);
  assert.match(c.$("imageIssue").textContent, /更新电脑端/);
  c.$("composer").fire("submit");
  c.$("prompt").fire("keydown", { key: "Enter", ctrlKey: true });
  await settle();
  assert.equal(p.writes.length, 0);
  const fresh = await p.launch();
  assert.equal(fresh.$("prompt").value, "先把这段说明留住");
  findButton(fresh.$("imageTray"), "预览图片 1").fire();
  assert.equal(fresh.$("panel").firstChild.src, "/image/" + id);
  fresh.$("close").fire();
  findButton(fresh.$("imageTray"), "移除图片").fire();
  assert.equal(p.files.size, 0);
  assert.equal(fresh.$("send").disabled, false);
  assert.equal(fresh.$("prompt").value, "先把这段说明留住");
});

test("Android image picker keeps one immutable batch across a lost reply and relaunch", async () => {
  const p = nativeImageFixture();
  const c = await p.launch(() => { throw Error("reply lost"); });
  c.type("看两张截图");
  const ids = [p.select(c), p.select(c)];
  c.$("composer").fire("submit");
  c.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes.length, 1);
  assert.equal(p.writes[0].url, "/send-images");
  assert.deepEqual(p.writes[0].body.imageRefs, ids);
  assert.equal(p.writes[0].body.prompt, "看两张截图");
  assert.equal(p.files.size, 2);
  const fresh = await p.launch(() => ({ sids: ["A"], jids: ["one"] }));
  // Releases with the receipt panel wait for an explicit resubmission on a
  // computer without receiptLookup. The original protocol replays on launch.
  if (p.writes.length === 1) {
    findButton(fresh.$("dispatch"), "按原编号重试").fire();
    await settle();
  }
  assert.deepEqual(p.writes, [p.writes[0], p.writes[0]]);
  assert.equal(fresh.$("prompt").value, "");
  assert.equal(p.files.size, 0);
  assert.equal(p.work()[2].length, 0);
});

test("Android image picker binds a system share only on explicit selection, and protects image-only drafts", async () => {
  const p = nativeImageFixture(), shared = "a".repeat(32);
  p.files.set(shared, 900);
  const c = await p.launch();
  c.type("甲的说明");
  assert.equal(p.writes.length, 0);
  c.window.fire("popstate", { state: { sid: "B" } });
  await settle();
  findButton(c.$("imageTray"), "添加到这里").fire();
  c.window.fire("online");
  await settle();
  assert.equal(c.$("prompt").value, "");
  assert.equal(c.$("send").disabled, false);
  const fresh = await p.launch(() => ({ sids: ["B"], jids: ["photo"] }), "B");
  fresh.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes[0].url, "/send-images");
  assert.deepEqual(p.writes[0].body.imageRefs, [shared]);
  assert.equal(p.writes[0].body.sid, "B");
  assert.equal(p.writes[0].body.prompt, "");
  assert.equal(new Map(p.work()[0]).get("A"), "甲的说明");
});

test("Android image picker recovers offline drafts without text fallback after a capability change", async () => {
  const p = nativeImageFixture();
  const c = await p.launch();
  const id = p.select(c);
  c.type("看截图");
  c.window.navigator.onLine = false;
  c.$("composer").fire("submit");
  delete p.f.index.providers[0].images;
  const fresh = await p.launch();
  assert.equal(p.writes.length, 0);
  assert.equal(fresh.$("prompt").value, "看截图");
  assert.equal(fresh.$("send").disabled, true);
  assert.equal(p.files.has(id), true);
  assert.equal(p.work()[2].length, 0);
  assert.deepEqual(new Map(p.work()[1]).get("A").imageRefs, [id]);
});

test("Android image picker checks the original receipt when an already submitted file becomes inaccessible", async () => {
  const p = nativeImageFixture();
  const c = await p.launch(() => { throw Error("receipt lost"); });
  p.select(c);
  c.type("检查照片");
  c.$("composer").fire("submit");
  await settle();
  p.files.clear();
  p.f.index.receiptLookup = true;
  const requestID = p.writes[0].body.requestID;
  const fresh = await p.launch(url => {
    assert.equal(url, "/receipt?id=" + requestID);
    return { found: true, requestID, hasImages: true, sids: ["A"], jids: ["original"] };
  });
  assert.equal(p.writes.length, 1);
  assert.equal(fresh.$("prompt").value, "");
  assert.equal(p.work()[2].length, 0);
});

test("Android launcher shortcuts take precedence over a restored thread without fetching it or sending", async () => {
  const f = fixture(), old = f.add("old", "codex"), vault = {};
  addQuestion(f, { title: "正文要保留吗？" });
  const before = client(f.serve, { androidVault: vault });
  await settle();
  before.type("首页已有新稿");
  before.$("sessions").children.find(row => row.rowKey === old.id).fire();
  await settle();
  before.type("旧对话最后一字");
  before.document.hidden = true;
  before.document.fire("visibilitychange");
  assert.equal(JSON.parse(vault.work).find(row => row.readingVersion)?.current.sid, "old");
  old.unread = true;
  let pending = "inbox";
  const c = client(f.serve, { android(context) {
    const program = androidRuntime(context, vault);
    context.window.LinyPhone.takeShortcut = () => {
      const item = pending;
      pending = null;
      return item;
    };
    return program;
  } });
  await settle();
  assert.deepEqual(c.calls.map(r => r.url), ["/state"]);
  assert.equal(c.$("sheet").open, true);
  assert.match(c.$("panel").textContent, /正文要保留吗/);
  assert.equal(c.$("prompt").value, "首页已有新稿");
  assert.match(vault.work, /旧对话最后一字/);
  assert.equal(c.window.androidBack(), true);
  c.window.androidTakeShortcut();
  await settle();
  assert.equal(c.$("sheet").open, false);
  assert.equal(c.window.androidShortcut("send"), false);
  assert.deepEqual(c.calls.map(r => r.url), ["/state"]);
});

test("Android launcher shortcuts preserve a final IME edit and switch from thread search to the existing home draft", async () => {
  const f = fixture(), vault = {};
  f.add("one");
  const q = addQuestion(f);
  const c = client(f.serve, { androidVault: vault });
  await settle();
  c.type("保留首页稿件");
  c.$("sessions").children.find(row => row.rowKey === "one").fire();
  await settle();
  c.type("保留续聊");
  c.$("findTurn").fire();
  assert.equal(c.$("turnSearch").hidden, false);
  let focused = false;
  c.$("prompt").focus = () => { focused = true; };
  assert.equal(c.window.androidShortcut("compose"), true);
  assert.equal(focused, true);
  assert.equal(c.$("prompt").value, "保留首页稿件");
  assert.equal(c.$("turnSearch").hidden, true);
  await settle();
  const field = openReply(c, q);
  field.value = "还没触发输入的最后一个字";
  c.window.androidShortcut("compose");
  await settle();
  assert.equal(c.$("prompt").value, "保留首页稿件");
  assert.equal(openReply(c, q, "继续答复").value, "还没触发输入的最后一个字");
  assert.match(vault.work, /保留续聊/);
  assert.equal(c.calls.filter(row => row.body).length, 0);
});

test("Android launcher shortcuts wait for the current index and never take focus back after the user types", async () => {
  const f = fixture(), q = addQuestion(f);
  let wait = false, release;
  const c = client(url => wait ? new Promise(resolve => { release = resolve; }) : f.serve(url), { androidVault: {} });
  await settle();
  c.$("toggleQuestions").fire();
  wait = true;
  c.window.androidShortcut("inbox");
  assert.ok(!c.$("sheet").open);
  resolveQuestion(f, q);
  wait = false;
  release(f.index);
  await settle();
  assert.ok(!c.$("sheet").open);
  assert.match(c.$("toast").textContent, /没有待处理/);
  wait = true;
  c.window.androidShortcut("inbox");
  c.type("我已经开始写了");
  addQuestion(f, { jid: "new" });
  wait = false;
  release(f.index);
  await settle();
  assert.equal(c.$("prompt").value, "我已经开始写了");
  assert.ok(!c.$("sheet").open);
  assert.equal(c.$("questions").hidden, false);
  assert.equal(c.calls.some(r => r.body || r.url.startsWith("/session")), false);
});

test("Android launcher shortcuts keep the active question open when an older home task is acknowledged", async () => {
  const f = fixture();
  addQuestion(f);
  let accept;
  const c = client(url => url === "/send" ? new Promise(resolve => { accept = resolve; }) : f.serve(url),
    { androidVault: {} });
  await settle();
  c.type("先前明确发送的一条任务");
  c.$("composer").fire("submit");
  c.window.androidShortcut("inbox");
  await settle();
  const field = writeAnswer(c, "待回复的一句");
  f.add("receipt");
  accept({ sids: ["receipt"], jids: ["task"] });
  await settle();
  assert.equal(c.$("sheet").open, true);
  assert.equal(c.$("panel").find(n => n.tag === "textarea"), field);
  assert.equal(field.value, "待回复的一句");
  assert.deepEqual(c.calls.filter(r => r.body || r.url.startsWith("/session")).map(r => r.url), ["/send"]);
});

test("Android launcher shortcuts consume a warm start before resuming the old thread or showing the keyboard", async () => {
  const f = fixture();
  f.add("old");
  const c = client(f.serve, { androidVault: {} });
  await settle();
  c.$("sessions").children[0].fire();
  await settle();
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  const offset = c.calls.length;
  let keyboard = 0;
  const field = c.$("prompt");
  field.focus = () => { c.document.activeElement = field; };
  field.matches = () => true;
  c.document.hasFocus = () => false;
  c.window.LinyPhone.showShortcutKeyboard = () => { keyboard++; };
  c.window.LinyPhone.takeShortcut = () => "compose";
  c.document.hidden = false;
  c.document.fire("visibilitychange");
  await settle();
  assert.deepEqual(c.calls.slice(offset).map(row => row.url), ["/state"]);
  assert.equal(c.history.state.sid, "");
  assert.equal(keyboard, 0);
  c.window.fire("focus");
  assert.equal(keyboard, 1);
});

test("Android launcher shortcuts distinguish an unsent offline task from a pending receipt", async () => {
  const f = fixture(), c = client(f.serve, { androidVault: {} });
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.type("离线手动提交");
  c.$("composer").fire("submit");
  c.window.androidShortcut("compose");
  assert.match(c.$("toast").textContent, /尚未发出/);
  assert.equal(c.$("prompt").value, "离线手动提交");
  assert.equal(c.$("prompt").readOnly, true);
  await settle();
  assert.equal(c.calls.some(row => row.body), false);
});


// Exercise the APK-prepared bridge with a synthetic host. Session recency and
// visible follow-ups intentionally differ from the order and IDs of the team.
function reviewPhone(action) {
  const f = modern();
  f.index.orchestration = true;
  const team = { id: "review-fixture", flow: "review", members: [] };
  const slots = ["author", "peer-a", "peer-b", "peer-c", "main"];
  for (const [index, sid] of slots.entries()) {
    Object.assign(sid === "main" ? f.index.sessions[0] : f.add(sid), { groupID: team.id, unread: true });
    const id = "job-" + sid;
    const member = { id, sid, name: "测试员", stage: index === 4 ? "汇总" : index ? "复核" : "执行",
      running: false, delivered: true, status: "已完成", attempts: 1 };
    team.members.push(member);
    f.turns[sid].push({ id, provider: "claude", phase: "done", running: false, groupID: team.id, answer: "交付 " + sid },
      { id: "later-" + sid, provider: "claude", answer: "之后的追问" });
  }
  const [author, , , peer, lead] = team.members;
  Object.assign(author, { phase: "error", delivered: false, retry: "重试此步", status: "任务失败", issue: "示例额度不足" });
  for (const row of [peer, lead]) Object.assign(row, { phase: "waiting", running: true, delivered: false, status: "等待前序", inputSIDs: ["author"] });
  f.index.sessions.reverse();
  const serve = (url, body) => {
    if (url === "/action") return action(body);
    const data = f.serve(url);
    if (url.startsWith("/session?") && url.includes("details=1")) data.team = team;
    return data;
  };
  return { f, team, author, lead, c: client(serve, { androidVault: {} }) };
}
function openTeamProgress(c) {
  const entry = c.$("progress").find(node => node.className === "flow-summary");
  assert.ok(entry, "team progress must be reachable above the input");
  entry.fire();
  return c.$("panel");
}

test("M091 Android five-member review locates a failed attempt, retries only that step and refreshes in place", async () => {
  let release;
  const { c, author, team } = reviewPhone(() => new Promise(resolve => { release = resolve; }));
  await settle();
  await openMain(c);
  c.type("保留汇总草稿");
  assert.match(c.$("progress").textContent, /2\/5 已交付.*执行.*失败.*2 人等待/);
  const panel = openTeamProgress(c);
  assert.match(panel.textContent, /示例额度不足/);
  assert.match(panel.textContent, /前序.*执行/);
  assert.equal(c.calls.filter(r => r.url.startsWith("/session?")).length, 1);
  const original = findButton(panel, "重试此步");
  original.fire();
  original.fire();
  assert.deepEqual(commandCalls(c), [{ id: author.id, action: "retryTeam" }]);
  Object.assign(author, { id: "retry-author", running: true, retry: undefined, status: "进行中", phase: "run", issue: "" });
  release({ ok: true });
  await settle();
  original.fire();
  assert.doesNotMatch(panel.textContent, /重试此步|示例额度不足/);
  assert.equal(c.$("prompt").value, "保留汇总草稿");
  assert.equal(commandCalls(c).length, 1);
  assert.equal(team.members[1].delivered, true);
  assert.equal(c.calls.some(r => ["/work", "/send", "/compose"].includes(r.url)), false);
});

test("M091 Android recoverable member links to the original turn and its existing control without replay", async () => {
  const { c, f, author } = reviewPhone(() => { throw Error("lost"); });
  author.recoverable = true;
  Object.assign(f.turns.author[0], { phase: "error", recoverable: true, status: "收取中断" });
  await settle();
  await openMain(c);
  const panel = openTeamProgress(c);
  assert.doesNotMatch(panel.textContent, /重试此步/);
  assert.match(panel.textContent, /继续收取原任务/);
  panel.find(n => n.tag === "button" && n.textContent.includes("执行")).fire();
  await settle();
  assert.equal(c.history.state.sid, "author");
  assert.equal(c.$("turns").children[0].scrolled, "end");
  assert.equal(c.$("turns").children[1].scrolled, undefined);
  assert.deepEqual(commandCalls(c), []);
  await findButton(c.$("turns"), "继续收取原任务").fire();
  await refresh(c);
  assert.deepEqual(commandCalls(c), [{ id: author.id, action: "recover" }]);
});

test("M091 Android cannot rerun stale, unanswered or cross-project steps or replay a lost team command", async () => {
  const { c, f, author, lead } = reviewPhone(() => { throw Error("lost"); });
  await settle();
  await openMain(c);
  const panel = openTeamProgress(c);
  const stale = findButton(panel, "重试此步");
  author.needsReply = true;
  await refresh(c);
  stale.fire();
  assert.doesNotMatch(panel.textContent, /重试此步/);
  assert.match(panel.textContent, /待答/);
  author.needsReply = false;
  f.index.orchestration = false;
  await refresh(c);
  stale.fire();
  assert.doesNotMatch(panel.textContent, /重试此步/);
  assert.deepEqual(commandCalls(c), []);
  f.index.orchestration = true;
  Object.assign(author, { phase: "done", status: "已完成", delivered: true, issue: "", retry: undefined });
  Object.assign(lead, { phase: "done", status: "已汇总", delivered: true, running: false, retry: "重新汇总" });
  await refresh(c);
  await findButton(panel, "重新汇总").fire();
  await refresh(c);
  assert.deepEqual(commandCalls(c), [{ id: lead.id, action: "retryTeam" }]);
  assert.match(c.$("panelMessage").textContent, /等待电脑确认/);
  const old = findButton(panel, "重新汇总");
  f.index.sessions.find(s => s.id === "author").pid = "other";
  await refresh(c);
  old.fire();
  assert.equal(c.$("sheet").open, false);
  assert.equal(commandCalls(c).length, 1);
});

test("M091 Android progress points to the latest matching goal, never a later unrelated turn", async () => {
  const f = modern(), goal = { id: "goal", round: 3, state: "blocked", canResume: true, detail: "缺少样例" };
  f.index.sessions[0].goal = goal;
  f.turns.main.push({ id: "old", goal: { ...goal, round: 2 } }, { id: "current", goal }, { id: "later", answer: "后续内容" });
  const c = client(f.serve, { androidVault: {} });
  await settle();
  await openMain(c);
  const button = c.$("progress").find(n => n.tag === "button");
  assert.match(button.textContent, /目标.*第 3 轮.*需要接手/);
  button.fire();
  assert.equal(c.$("turns").children[1].find(n => n.goalKey).scrolled, "center");
  assert.equal(c.$("turns").children[2].scrolled, undefined);
  assert.deepEqual(commandCalls(c), []);
});

test("M091 Android only stops the named step or promotes the specified queued turn once", async () => {
  const f = modern(), t = crewTurn({ canCancel: true });
  const second = t.steps[2];
  second.canStop = true;
  const queued = { id: hex("d"), phase: "queued", running: true, promoteTo: t.id, prompt: "仅排队", provider: "claude" };
  f.index.orchestration = true;
  f.turns.main.push(t, queued);
  const c = client(url => {
    if (url === "/action") throw Error("lost");
    return f.serve(url);
  }, { androidVault: {} });
  await settle();
  await openMain(c);
  c.type("尚未发送的补充");
  const stop = findButton(c.$("turns"), "只停这位");
  stop.fire();
  stop.fire();
  await refresh(c);
  const promote = findButton(c.$("turns"), "立即引导");
  promote.fire();
  promote.fire();
  await refresh(c);
  assert.deepEqual(commandCalls(c), [{ id: t.id, action: "cancelMember", member: second.id },
    { id: queued.id, action: "promote", steerTo: t.id }]);
  second.canStop = false;
  delete queued.promoteTo;
  await refresh(c);
  stop.fire();
  promote.fire();
  assert.equal(commandCalls(c).length, 2);
  assert.doesNotMatch(c.$("turns").textContent, /只停这位|立即引导/);
  assert.equal(c.$("prompt").value, "尚未发送的补充");
  assert.equal(c.calls.some(r => ["/work", "/send", "/compose"].includes(r.url)), false);
});

test("M091 Android steering binds the explicit submit to one live target and preserves the ordinary send route", async () => {
  const f = modern();
  f.index.orchestration = true;
  const job = { id: hex("5"), phase: "run", running: true, provider: "claude",
    steerTarget: { provider: "claude", model: "", botID: "" } };
  f.turns.main.push(job);
  const c = client(url => ["/send", "/compose"].includes(url) ? { sids: ["main"], jids: [hex("6")] } : f.serve(url),
    { androidVault: {} });
  await settle();
  await openMain(c);
  const posted = () => c.calls.filter(r => ["/send", "/compose", "/work"].includes(r.url));
  c.type("引导这一轮");
  const stale = findButton(c.$("progress"), "引导本轮");
  job.steerTarget.model = "other";
  await refresh(c);
  stale.fire();
  assert.equal(posted().length, 0);
  assert.doesNotMatch(c.$("progress").textContent, /引导本轮/);
  job.steerTarget.model = "";
  await refresh(c);
  c.window.navigator.onLine = false;
  findButton(c.$("progress"), "引导本轮").fire();
  assert.equal(posted().length, 0);
  assert.equal(c.$("prompt").value, "引导这一轮");
  c.window.navigator.onLine = true;
  await refresh(c);
  assert.equal(posted().length, 0);
  const guide = findButton(c.$("progress"), "引导本轮");
  guide.fire();
  guide.fire();
  await settle();
  assert.equal(posted().length, 1);
  assert.equal(posted()[0].url, "/compose");
  assert.equal(posted()[0].body.steerTo, job.id);
  assert.equal(posted()[0].body.sid, "main");
  assert.equal(posted()[0].body.prompt, "引导这一轮");
  c.type("普通排队");
  c.$("composer").fire("submit");
  await settle();
  assert.equal(posted()[1].url, "/send");
  assert.equal("steerTo" in posted()[1].body, false);
});

test("M091 stale recovery retires when only the roster changes, including unchanged tagged turns", async () => {
  const { f, team, author } = reviewPhone();
  const session = f.index.sessions.find(s => s.id === author.sid);
  author.recoverable = true;
  Object.assign(f.turns.author[0], { phase: "error", recoverable: true });
  const c = client(url => {
    if (url.startsWith("/session?")) return { team, session, turnsTag: hex("2"),
      ...(url.includes("knownTurns=") ? { turnsUnchanged: true } : { turns: f.turns.author }) };
    return f.serve(url);
  }, { code: "isolated-review" });
  await settle();
  c.$("sessions").children.find(n => n.rowKey === author.sid).fire();
  await settle();
  const previous = findButton(c.$("turns"), "继续收取原任务");
  Object.assign(author, { id: "new-job", recoverable: false, retry: undefined, status: "已交付", delivered: true, phase: "done" });
  await refresh(c);
  assert.doesNotMatch(c.$("turns").textContent, /继续收取原任务/);
  previous.fire();
  assert.deepEqual(commandCalls(c), []);
});

test("M091 legacy team status separates waiting, approvals, missing results and merge conflicts", async () => {
  const { c, author, team } = reviewPhone();
  for (const m of team.members) delete m.phase;
  Object.assign(author, { status: "等我回答", issue: "" });
  Object.assign(team.members[1], { status: "需要处理冲突", issue: "同一个文件", timing: "运行 2 秒", usage: "输入 30", attempts: 2 });
  Object.assign(team.members[2], { notice: "有 1 位成员未交付结果", missingSIDs: [author.sid] });
  await settle();
  await openMain(c);
  const panel = openTeamProgress(c);
  assert.match(c.$("progress").textContent, /2\/5 已交付.*执行待答.*2 人等待/);
  assert.doesNotMatch(c.$("progress").textContent, /失败|可重试/);
  assert.doesNotMatch(panel.textContent, /重试此步/);
  assert.match(panel.textContent, /已交付 · 需要处理冲突/);
  assert.match(panel.textContent, /本次缺少 · 执行/);
  assert.match(panel.textContent, /2 次用量合计 · 输入 30/);
  const details = panel.find(n => n.tag === "details" && n.textContent.includes("运行 2 秒"));
  details.open = true;
  team.members[1].timing = "运行 3 秒";
  await refresh(c);
  assert.equal(panel.find(n => n.tag === "details" && n.textContent.includes("运行 3 秒")).open, true);
  assert.deepEqual(commandCalls(c), []);
});

test("M091 Android lost steering stays bound to its original request across reload and capability changes", async () => {
  const f = modern(), androidVault = {};
  f.index.orchestration = true;
  const job = { id: hex("7"), phase: "run", provider: "claude", running: true,
    steerTarget: { provider: "claude", model: "", botID: "" } };
  f.turns.main.push(job);
  const posts = [];
  const serve = (url, body) => {
    if (body) { posts.push({ url, body }); throw Error("lost"); }
    return f.serve(url);
  };
  const first = client(serve, { androidVault });
  await settle();
  await openMain(first);
  first.type("继续原任务");
  findButton(first.$("progress"), "引导本轮").fire();
  await settle();
  assert.equal(posts[0].url, "/compose");
  f.index.orchestration = false;
  job.id = hex("8");
  const next = client(serve, { androidVault });
  await settle();
  if (!next.history.state?.sid) await openMain(next);
  await refresh(next);
  assert.equal(posts.length, 1);
  assert.equal(next.$("prompt").value, "继续原任务");
  assert.match(next.$("dispatch").textContent, /等待|正在等/);
  assert.doesNotMatch(next.$("progress").textContent, /引导本轮/);
});

test("M091 a later foreground job is never labelled as the older goal", async () => {
  const f = modern();
  f.index.sessions[0].goal = { id: "g0", state: "blocked", round: 1 };
  f.turns.main.push({ id: "g0", goal: f.index.sessions[0].goal },
    { id: "g1", provider: "claude", running: true, phase: "run", activity: "新任务", canCancel: true });
  const c = client(f.serve, { code: "isolated-goal" });
  await settle();
  await openMain(c);
  assert.match(c.$("progress").textContent, /新任务.*停止/);
  assert.doesNotMatch(c.$("progress").textContent, /目标|需要接手/);
});

test("同一题的批准依据或选项文字变更后，重开也不沿用旧选择", async () => {
  for (const field of ["detail", "label"]) {
    const f = fixture();
    const q = addQuestion(f, { kind: "approval", detail: "新增 A.txt", acceptsText: false,
      choices: [{ id: "once", label: "允许一次" }] });
    const serve = (url, body) => url === "/answer" ? resolveQuestion(f, body) : f.serve(url);
    const c = client(serve, { code: "synthetic-once" });
    await settle();
    c.window.navigator.onLine = false;
    c.window.fire("offline");
    findButton(c.$("questions"), "允许一次").fire();
    if (field === "detail") q.detail = "删除 B.txt";
    else q.choices[0].label = "允许本次会话";
    const d = client(serve, { local: c.local, tab: c.tab });
    await settle();
    assert.equal(answerCalls(d).length, 0);
    findButton(d.$("questions"), q.choices[0].label).fire();
    await settle();
    assert.equal(answerCalls(d).length, 1);
    assert.deepEqual(Object.keys(answerCalls(d)[0]).sort(), ["choice", "id", "jid", "requestID"]);
  }
});

test("同号新问题在旧答复迟到和状态重放时仍然可见", async () => {
  for (const delayed of [false, true]) {
    const f = fixture();
    const q = addQuestion(f, { kind: "approval", detail: "新增 A.txt", acceptsText: false });
    let release;
    const c = client(url => url === "/answer" ? new Promise(resolve => release = resolve) : f.serve(url), { code: "synthetic-stale" });
    await settle();
    findButton(c.$("questions"), "第一个版本").fire();
    if (!delayed) { release({ ok: true }); await settle(); }
    q.detail = "删除 B.txt";
    c.window.fire("online");
    await settle();
    if (delayed) { release({ ok: true }); await settle(); }
    assert.match(c.$("questions").textContent, /删除 B.txt/);
    assert.ok(findButton(c.$("questions"), "第一个版本"));
    assert.equal(answerCalls(c).length, 1);
  }
});


test("Android file results keep a passing check separate from partial writeback and open the exact conflict", async () => {
  const f = modern(), path = "乙/同名?#.js";
  const turn = { id: "earlier", provider: "codex", canApply: true, canUndo: true,
    status: "已合并 1 个文件，1 个冲突", merge: "partial", mergeError: "请先核对电脑里的版本。",
    verification: { id: "check", state: "passed", exitCode: 0 },
    files: ["甲/同名?#.js", path, "待处理.js"].map(path => ({ path, plus: 2, minus: 1 })),
    written: ["甲/同名?#.js"], conflicts: [path], pendingPaths: [path, "待处理.js"] };
  f.turns.main.push(turn, { id: "later", provider: "codex", files: turn.files, canApply: true });
  const c = client(url => url.startsWith("/diff?") ? { text: "@@ -1 +1 @@\n-旧\n+新\n" } : f.serve(url), { androidVault: {} });
  await settle();
  await openMain(c);
  const { $ } = c, panel = $("panel");
  const card = () => $("turns").children[0];
  assert.match(card().textContent, /验收通过.*已写回 1 个文件.*冲突 1 个.*待合并 1 个/);
  assert.doesNotMatch(card().textContent, /冲突没解决前合并不会写入/);
  await findButton(card(), "查看冲突差异，" + path).fire();
  assert.equal(c.calls.at(-1).url, "/diff?id=earlier&path=" + encodeURIComponent(path));
  assert.equal(c.window.androidBack(), true);
  assert.match(panel.textContent, /验收通过/);
  const row = path => panel.find(n => n.rowKey === path);
  assert.match(row("甲/同名?#.js").textContent, /已写回/);
  assert.match(row(path).textContent, /合并冲突/);
  assert.match(row("待处理.js").textContent, /待合并/);
  const stale = findButton(panel, "重新合并");
  await refresh(c);
  assert.equal(findButton(panel, "重新合并"), stale);
  Object.assign(turn.verification, { state: "failed", exitCode: 7 });
  await refresh(c);
  assert.match(panel.textContent, /验收未通过.*退出码 7/);
  assert.match(panel.textContent, /已写回 1 个文件/);
  stale.fire();
  assert.deepEqual(commandCalls(c), []);
  Object.assign(turn, { merge: "undoConflict", status: "撤回遇到冲突", canApply: false,
    mergeError: "请保留后续编辑。", conflicts: ["甲/同名?#.js"] });
  await refresh(c);
  stale.fire();
  assert.match(row("甲/同名?#.js").textContent, /撤回冲突/);
  assert.match(panel.textContent, /撤回未完成.*请保留后续编辑/);
  assert.doesNotMatch(panel.textContent, /已撤回|重新合并/);
  assert.doesNotMatch($("turns").lastChild.textContent, /撤回冲突|保留后续编辑/);
  assert.deepEqual(commandCalls(c), []);
});

test("Android file results keep the action in flight when reopening the sheet during delayed reconciliation", async () => {
  const f = modern(), turn = { id: "original", provider: "codex", canUndo: true,
    status: "已合并", files: [{ path: "A.txt", plus: 1, minus: 1 }] };
  f.turns.main.push(turn, { id: "later", provider: "codex", answer: "最后一轮" });
  let wait = false, release;
  const c = client(url => {
    if (url === "/action") { wait = true; return { ok: true }; }
    if (!url.startsWith("/session?")) return f.serve(url);
    const snapshot = () => ({ ...f.serve(url), turnsTag: hex("a"), prefixTag: hex("b") });
    if (wait) return new Promise(resolve => { release = () => resolve(snapshot()); });
    return snapshot();
  }, { androidVault: {} });
  await settle();
  await openMain(c);
  const { $ } = c, panel = $("panel");
  const open = () => findButton($("turns"), "查看文件差异").fire();
  open();
  await findButton(panel, "撤回").fire();
  await settle();
  assert.equal(c.calls.at(-1).url, "/session?id=main&details=1");
  assert.equal(c.window.androidBack(), true);
  open();
  assert.match(panel.textContent, /受理撤回/);
  const action = panel.find(node => node.tag === "button" && node.textContent === "正在核对原轮");
  assert.ok(action.disabled);
  action.fire();
  assert.deepEqual(commandCalls(c), [{ id: "original", action: "undo" }]);
  Object.assign(turn, { canUndo: false, canApply: true, status: "已撤回", merge: "reverted", written: [] });
  wait = false;
  release();
  await settle();
  assert.match(panel.textContent, /本轮已撤回/);
  assert.doesNotMatch(panel.textContent, /受理撤回/);
  findButton(panel, "核对原轮").fire();
  await settle();
  assert.equal(c.calls.at(-1).url, "/session?id=main&details=1");
  assert.equal(commandCalls(c).length, 1);
  assert.match($("panelMessage").textContent, /已同步原轮/);
});

test("Android file results preserve refused and ambiguous legacy receipts until the original turn changes", async () => {
  for (const refused of [false, true]) {
    const f = modern(), turn = { id: "original", provider: "codex", canApply: true, status: "待合并",
      files: [{ path: "A.txt", plus: 2, minus: 2 }] };
    f.turns.main.push(turn);
    const c = client(url => {
      if (url !== "/action") return f.serve(url);
      if (refused) return { statusCode: 400, error: "文件有冲突，保留当前项目。请检查 A.txt" };
      throw new Error("lost receipt");
    }, { androidVault: {} });
    await settle();
    await openMain(c);
    const { $ } = c;
    findButton($("turns"), "查看文件差异").fire();
    await findButton($("panel"), "合并").fire();
    await settle();
    await refresh(c);
    for (const key of ["turns", "panel"]) {
      assert.match($(key).textContent, refused ? /请检查 A.txt/ : /等待电脑确认/);
      assert.doesNotMatch($(key).textContent, /已写回|已合并|已受理/);
    }
    Object.assign(turn, { status: "本机已有相同内容", canApply: false });
    findButton($("panel"), "核对原轮").fire();
    await settle();
    assert.match($("panel").textContent, /本机已有相同内容/);
    assert.doesNotMatch($("panel").textContent, /等待电脑确认|请检查 A.txt|已写回/);
    assert.deepEqual(commandCalls(c), [{ id: "original", action: "apply" }]);
  }
});


test("M115 Android list clock keeps its row and digest follows same-ID edits, reorder and question changes", async () => {
  const f = modern(), s = f.index.sessions[0];
  let now = new Date(2026, 10, 10, 14).getTime(), writes = 0;
  const vault = {};
  Object.assign(s, { title: "原记录", attentionReason: "任务失败", attentionID: "first", updated: now / 1000 - 56 });
  for (let i = 0; i < 60; i++) {
    f.index.projects.push({ id: "p" + i, name: "项目" + i });
    Object.assign(f.add("side-" + i), { pid: "p" + i, lastPhase: "done", lastTurnID: "j" + i,
      unread: true, status: "已完成", updated: now / 1000 - 4100 - i });
  }
  const c = client(f.serve, { boot(ctx) {
    ctx.Date = class extends Date {
      constructor(...args) { super(...(args.length ? args : [now])); }
      static now() { return now; }
    };
    const program = androidRuntime(ctx, vault);
    const save = ctx.window.LinyPhone.writeWork;
    ctx.window.LinyPhone.writeWork = data => { writes++; return save(data); };
    return program;
  } });
  await settle();
  const { $ } = c;
  const original = $("sessions").firstChild;
  assert.match(original.textContent, /刚刚/);
  const firstWrites = writes;
  now += 5000;
  f.index.sessions.reverse();
  await refresh(c);
  assert.equal(writes, firstWrites, "the same events in a different order require no new write");
  assert.equal($("sessions").firstChild === original, true, "a changing timestamp must not detach the button");
  assert.match(original.textContent, /1 分钟/);
  s.title = "原任务改名";
  f.index.projects[0].name = "更名项目";
  await refresh(c);
  assert.match($("digestRows").textContent, /原任务改名.*更名项目/);
  assert.equal(writes, firstWrites);
  Object.assign(s, { attentionReason: "待合并", attentionID: "second" });
  await refresh(c);
  assert.match($("digestRows").textContent, /待审.*新增/);
  assert.doesNotMatch($("digestRows").textContent, /失败/);
  const q = { id: "pick", sid: s.id, jid: "second", kind: "clarification", title: "确认项目", acceptsText: true };
  f.index.questions = [q];
  s.attentionReason = "等我回答";
  await refresh(c);
  assert.match($("digestRows").textContent, /待答.*确认项目/);
  q.title = "确认日期";
  await refresh(c);
  assert.match($("digestRows").textContent, /确认日期/);
  f.index.questions = [];
  await refresh(c);
  assert.doesNotMatch($("digestRows").textContent, /确认日期|待答/);
  delete f.index.questions;
  await refresh(c);
  assert.match($("digestRows").textContent, /待答/);
  assert.ok(c.calls.every(r => r.url === "/state"));
});

test("M115 a tagged tail can change queue eligibility with the same active ID", async () => {
  const f = modern();
  f.index.orchestration = true;
  f.index.sessions[0].activeID = "active";
  const waiting = { id: "before", running: true, phase: "queued", prompt: "追问", answer: "", promoteTo: "active" };
  const active = { id: "active", running: true, canCancel: true, phase: "run", prompt: "原任务", answer: "", activity: "执行中" };
  f.turns.main.push(waiting, active);
  const c = streamingClient(f);
  await settle();
  await openMain(c);
  const { $ } = c;
  assert.match($("turns").firstChild.textContent, /立即引导/);
  active.recoverable = true;
  await refresh(c);
  assert.doesNotMatch($("turns").firstChild.textContent, /立即引导/);
  active.recoverable = false;
  await refresh(c);
  assert.match($("turns").firstChild.textContent, /立即引导/);
  const stop = findButton($("progress"), "停止");
  active.answer = "末轮继续";
  await refresh(c);
  assert.equal(stop === findButton($("progress"), "停止"), true);
  assert.match($("turns").lastChild.textContent, /末轮继续/);
  active.phase = "queued";
  await refresh(c);
  assert.doesNotMatch($("turns").firstChild.textContent, /立即引导/);
  assert.match($("progress").textContent, /取消排队/);
  assert.deepEqual(commandCalls(c), []);
});

test("M115 Android unchanged history accepts provider renames and preserves focused progress", async () => {
  const f = modern();
  const current = f.index.sessions[0];
  current.groupID = f.add("peer").groupID = "team";
  const team = { id: "team", flow: "review", members: [
    { sid: "main", id: "job", running: true, delivered: false },
    { sid: "peer", id: "other", running: false, delivered: true }
  ] };
  const t = { id: "job", prompt: "进展", provider: "claude", running: true, canCancel: true, phase: "run", answer: "第一段" };
  f.turns.main.push(t);
  const c = client(url => {
    if (!url.startsWith("/session?")) return f.serve(url);
    return { session: current, team, turnsTag: hex("c"),
      ...url.includes("knownTurns") ? { turnsUnchanged: true } : { turns: f.turns.main } };
  }, { androidVault: {} });
  await settle();
  await openMain(c);
  const { $ } = c;
  const progress = $("progress").firstChild, stop = findButton($("progress"), "停止");
  const answer = $("turns").firstChild.find(n => n.className === "answer");
  assert.match(progress.textContent, /1\/2/);
  await refresh(c);
  assert.equal(progress === $("progress").firstChild, true);
  assert.equal(stop === findButton($("progress"), "停止"), true);
  const original = $("turns").firstChild;
  f.index.providers.reverse();
  await refresh(c);
  assert.equal(original === $("turns").firstChild, true);
  f.index.providers.find(p => p.id === "claude").title = "自定义智能体";
  await refresh(c);
  assert.match($("turns").firstChild.textContent, /自定义智能体/);
  assert.equal($("turns").firstChild.find(n => n.className === "answer") === answer, true);
  team.members[1].delivered = false;
  await refresh(c);
  assert.match($("progress").textContent, /0\/2/);
  assert.equal(c.calls.filter(x => x.url.startsWith("/session?") && !x.url.includes("knownTurns")).length, 1);
  assert.deepEqual(commandCalls(c), []);
});

test("M115 Android stale details with another active job leave the new event unread", async () => {
  const f = modern(), s = f.index.sessions[0];
  Object.assign(s, { title: "核对原任务", attentionReason: "待合并", attentionID: "first", activeID: "live" });
  f.turns.main.push({ id: "first", prompt: "前次" }, { id: "second", prompt: "本次" });
  let stale = true;
  const c = client(url => {
    const data = f.serve(url);
    if (stale && url.startsWith("/session?")) data.session = { ...s, activeID: "older" };
    return data;
  }, { androidVault: {} });
  await settle();
  s.attentionID = "second";
  await refresh(c);
  assert.match(c.$("digestRows").textContent, /新增/);
  for (const mismatch of [true, false]) {
    stale = mismatch;
    await openMain(c);
    c.window.androidBack();
    await settle();
    assert.equal(c.$("digestRows").textContent.includes("新增"), mismatch);
  }
  assert.ok(c.calls.every(x => !x.body));
});

test("M115 Android idle list invalidates for source labels, activity filters, search, dates and roster order", async () => {
  const f = modern();
  let now = new Date(2026, 10, 10, 23, 59, 59).getTime();
  const s = Object.assign(f.index.sessions[0], { updated: now / 1000 - 7200, botID: "review", status: "任务失败" });
  const second = Object.assign(f.add("other"), { updated: s.updated - 1, title: "原对话", running: true });
  const c = client(f.serve, { boot(ctx) {
    ctx.Date = class extends Date {
      constructor(...args) { super(...(args.length ? args : [now])); }
      static now() { return now; }
    };
    return androidRuntime(ctx, {});
  } });
  await settle();
  const { $ } = c, rows = $("sessions");
  assert.match(rows.firstChild.textContent, /审查.*21:59/);
  const original = rows.firstChild, snapshot = original.snapshot;
  let reads = 0;
  Object.defineProperty(original, "snapshot", { get() { reads++; return snapshot; } });
  f.index.revision++;
  await refresh(c);
  assert.equal(reads, 0);
  now += 2000;
  await refresh(c);
  assert.match(rows.firstChild.textContent, /11 月 10 日/);
  f.index.bots[0].name = "复核员";
  f.index.providers[0].title = "测试智能体";
  f.index.projects[0].name = "新项目";
  await refresh(c);
  assert.match(rows.firstChild.textContent, /新项目.*复核员/);
  assert.match(rows.lastChild.textContent, /测试智能体/);
  $("running").fire();
  assert.equal(rows.childElementCount, 1);
  assert.equal(rows.firstChild.rowKey, second.id);
  $("recent").fire();
  $("query").value = "任务失败";
  $("query").fire("input");
  assert.equal(rows.childElementCount, 1);
  $("query").value = "";
  $("query").fire("input");
  second.updated = s.updated + 100;
  second.title = "更名";
  second.unread = true;
  await refresh(c);
  assert.equal(rows.firstChild.rowKey, second.id);
  assert.match(rows.firstChild.getAttribute("aria-label"), /未读.*更名/);
  assert.ok(c.calls.every(x => x.url === "/state"));
});

test("M115 connection details exclude large model catalogs but refresh capabilities and availability", async () => {
  const f = modern(), p = f.index.providers[0];
  p.models = Array.from({ length: 1000 }, (_, i) => ({ id: "model-" + i, title: "模型 " + i }));
  let catalogs = 0;
  const c = client(f.serve, { boot(ctx) {
    ctx.JSON = { parse: JSON.parse, stringify(value, ...args) {
      if (value?.models?.length === p.models.length) catalogs++;
      return JSON.stringify(value, ...args);
    } };
    return androidRuntime(ctx, {});
  } });
  await settle();
  c.$("connection").fire();
  await refresh(c);
  assert.equal(catalogs, 0);
  p.available = false;
  p.images = true;
  p.message = "模型正在升级";
  await refresh(c);
  assert.match(c.$("panel").textContent, /模型正在升级.*支持图片.*不可用/);
  assert.equal(catalogs, 0);
});

// The fake Android interceptor can outlive an aborted Fetch, just as a
// blocking socket read can outlive a WebView transition.
test("Android network: a stalled pre-background read cannot hold up the resumed poll or erase a draft", async () => {
  const f = fixture(), item = f.add("same", "claude", "旧进度");
  const old = Promise.withResolvers();
  let calls = 0;
  const c = androidPage(url => ++calls === 2 ? old.promise : f.serve(url), {});
  await settle();
  const stale = structuredClone(f.index);
  c.type("原稿");
  c.window.fire("online");
  await settle();
  assert.equal(c.staged.size, 1);
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  await settle();
  assert.equal(c.staged.size, 0);
  assert.equal(calls, 2, "no replacement poll in the background");
  item.title = "已恢复";
  c.document.hidden = false;
  c.document.fire("visibilitychange");
  await settle();
  assert.equal(calls, 3);
  assert.match(c.$("sessions").textContent, /已恢复/);
  old.resolve(stale);
  await settle();
  assert.match(c.$("sessions").textContent, /已恢复/);
  assert.equal(c.$("prompt").value, "原稿");
  assert.ok(c.calls.every(r => r.url === "/state"));
});

test("Android network: cold-start network handoff supersedes a stalled first read, including without offline", async () => {
  const f = fixture(), old = Promise.withResolvers();
  const item = f.add("same", "claude", "旧进度");
  const stale = structuredClone(f.index);
  let calls = 0;
  const c = client(url => ++calls === 1 ? old.promise : f.serve(url), { androidVault: {} });
  await settle();
  item.title = "蜂窝已连上";
  c.window.fire("liny-network", { detail: true });
  await settle();
  assert.equal(calls, 2);
  assert.match(c.$("sessions").textContent, /蜂窝已连上/);
  old.resolve(stale);
  await settle();
  assert.match(c.$("sessions").textContent, /蜂窝已连上/);
  assert.ok(c.calls.every(r => r.url === "/state"));
});

test("Android network: loss queues a draft, an authenticated native sync works even with a stale WebView hint", async () => {
  const peer = androidSendFixture();
  const c = await peer.launch();
  c.window.fire("liny-network", { detail: false });
  assert.match(c.$("noticeText").textContent, /离线/);
  c.type("连上原电脑再提交");
  c.$("composer").fire("submit");
  await settle();
  assert.equal(peer.attempts.length, 0);
  c.window.navigator.onLine = false;
  c.window.fire("liny-network", { detail: true });
  await settle();
  assert.equal(peer.attempts.length, 1);
  assert.equal(peer.attempts[0].prompt, "连上原电脑再提交");
  c.window.fire("liny-network", { detail: true });
  await settle();
  assert.equal(peer.attempts.length, 1);
  assert.equal(peer.jobs.size, 1);
});

test("Android network: handoff leaves a pending write intact until its own receipt arrives", async () => {
  const held = Promise.withResolvers();
  const peer = androidSendFixture(() => held.promise);
  const c = await peer.launch();
  c.type("只提交一次");
  c.$("composer").fire("submit");
  await settle();
  c.window.fire("liny-network", { detail: false });
  c.window.fire("liny-network", { detail: true });
  await settle();
  assert.equal(peer.attempts.length, 1);
  assert.equal(c.$("prompt").value, "只提交一次");
  held.resolve([...peer.jobs.values()][0]);
  await settle();
  assert.equal(peer.attempts.length, 1);
  assert.equal(c.$("prompt").value, "");
  assert.equal(c.history.state.sid, "sent-0");
});

test("Android network: reconnect releases a stalled receipt read and only looks up the same request", async () => {
  const f = fixture();
  f.index.receiptLookup = true;
  f.add("accepted");
  const stalled = Promise.withResolvers(), read = [];
  let writes = 0, requestID;
  const c = androidPage((url, body) => {
    if (url === "/send") {
      writes++;
      requestID = body.requestID;
      return { statusCode: 503, error: "未收到回执" };
    }
    if (url.startsWith("/receipt?")) {
      read.push(url);
      if (read.length === 1) return stalled.promise;
      return { requestID, found: true, hasImages: false, sids: ["accepted"], jids: ["accepted-job"] };
    }
    return f.serve(url);
  }, {});
  await settle();
  c.type("按原编号核对");
  c.$("composer").fire("submit");
  await settle();
  c.window.fire("online");
  await settle();
  assert.equal(read.length, 1);
  c.window.fire("liny-network", { detail: true });
  await settle();
  assert.deepEqual(read, Array(2).fill("/receipt?id=" + requestID));
  assert.equal(c.staged.size, 0);
  assert.equal(c.history.state.sid, "accepted");
  c.type("查到回执之后的新草稿");
  stalled.resolve({ requestID, found: false });
  await settle();
  assert.equal(c.$("prompt").value, "查到回执之后的新草稿");
  assert.equal(writes, 1);
  assert.equal(c.staged.size, 0);
});

test("Android network: opening address settings checkpoints the final IME value before the old bridge retires", async () => {
  const f = fixture(), vault = {};
  const c = androidPage(f.serve, vault);
  await settle();
  c.type("改地址前的最");
  c.$("connection").fire();
  // Native settings deactivates the page before onPause can flush it.
  c.$("prompt").value = "改地址前的最后一字";
  let workAtRetirement;
  c.window.LinyPhone.settings = () => { workAtRetirement = vault.work; };
  findButton(c.$("panel"), "连接地址与配对").fire();
  assert.match(workAtRetirement, /改地址前的最后一字/);
  const reopened = androidPage(f.serve, { work: workAtRetirement });
  await settle();
  assert.equal(reopened.$("prompt").value, "改地址前的最后一字");
  assert.ok([...c.calls, ...reopened.calls].every(r => r.url === "/state"));
});


// Android share and image lifecycle. Use the prepared APK scripts and native
// fixture above. Only a disk-backed image ID may authorize an attachment.
function reservePickedImage(p, c, sid = "A") {
  c.$("pickImage").fire();
  const id = new Map(p.work()[1]).get(sid).imageRefs.at(-1);
  assert.match(id, /^[a-f0-9]{32}$/);
  return id;
}

test("Android share keeps a delayed picker result and a new share in separate same-name projects", async () => {
  const p = nativeImageFixture();
  p.f.index.projects.push({ id: "other", name: "项目" });
  for (const item of p.f.index.sessions) item.title = "同名任务";
  Object.assign(p.f.index.sessions[1], { pid: "other", provider: "codex", model: "selected" });
  p.f.index.providers[1].images = true;
  let ack;
  const c = await p.launch(() => new Promise(resolve => { ack = resolve; }));
  c.type("甲的截图");
  const picked = reservePickedImage(p, c);
  c.window.fire("popstate", { state: { sid: "B" } });
  await settle();
  c.type("乙的截图");
  const shared = hex("f");
  p.files.set(picked, 850);
  p.files.set(shared, 920);
  c.window.fire("liny-images", { detail: { id: picked, added: true } });
  c.window.fire("liny-images");
  assert.equal(c.$("imageTray").childElementCount, 1);
  findButton(c.$("imageTray"), "添加到这里").fire();
  c.window.fire("liny-images");
  assert.equal(p.writes.length, 0);
  c.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes.length, 1);
  const { url, body } = p.writes[0];
  assert.equal(url, "/send-images");
  assert.deepEqual([body.pid, body.sid, body.prompt, body.imageRefs], ["other", "B", "乙的截图", [shared]]);
  assert.deepEqual(body.targets.map(t => [t.provider, t.model]), [["codex", "selected"]]);
  c.window.fire("popstate", { state: { sid: "A" } });
  await settle();
  assert.equal(c.$("prompt").value, "甲的截图");
  c.type("甲的截图更新");
  ack({ sids: ["B"], jids: ["job-b"] });
  await settle();
  assert.equal(c.$("prompt").value, "甲的截图更新");
  assert.deepEqual([...p.files.keys()], [picked]);
  assert.deepEqual(new Map(p.work()[1]).get("A").imageRefs, [picked]);
  assert.equal(p.writes.length, 1);
});

test("Android share survives project and recipient changes, including a cold start on a legacy host", async () => {
  const p = nativeImageFixture(), shared = hex("a");
  p.f.index.projects.push({ id: "next", name: "目标项目" });
  p.files.set(shared, 800);
  const c = await p.launch(undefined, "");
  c.type("按截图修复");
  findButton(c.$("imageTray"), "添加到这里").fire();
  c.$("project").fire();
  findButton(c.$("panel"), "目标项目").fire();
  c.$("providers").children.find(row => row.rowKey === "codex").fire();
  assert.match(c.$("imageIssue").textContent, /支持图片的智能体/);
  c.$("composer").fire("submit");
  assert.equal(p.writes.length, 0);
  p.f.index.providers[1].images = true;
  delete p.f.index.imageSend;
  const d = await p.launch(() => ({ sids: ["B"], jids: ["job-b"] }), "");
  assert.equal(d.$("prompt").value, "按截图修复");
  assert.match(d.$("imageIssue").textContent, /更新电脑端/);
  d.$("prompt").fire("keydown", { key: "Enter", ctrlKey: true });
  d.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes.length, 0);
  assert.ok(p.files.has(shared));
  p.f.index.imageSend = true;
  await refresh(d);
  assert.equal(p.writes.length, 0);
  d.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes.length, 1);
  const { url, body } = p.writes[0];
  assert.equal(url, "/send-images");
  assert.deepEqual([body.pid, body.sid, body.prompt, body.imageRefs], ["next", "", "按截图修复", [shared]]);
  assert.deepEqual(body.targets.map(t => t.provider), ["codex"]);
});

test("Android share ignores late image notifications from the old pairing even with identical project and session IDs", async () => {
  // MainActivity opens a fresh renderer with another Vault when pairing changes.
  const previous = nativeImageFixture(), active = nativeImageFixture();
  const old = await previous.launch();
  old.type("旧电脑草稿");
  const stale = reservePickedImage(previous, old);
  const live = await active.launch(() => ({ sids: ["A"], jids: ["live"] }));
  assert.equal(live.$("prompt").value, "");
  live.type("新电脑草稿");
  const current = reservePickedImage(active, live);
  previous.files.set(stale, 800);
  live.window.fire("liny-images", { detail: { id: stale, added: true } });
  assert.equal(live.$("send").disabled, true);
  assert.equal(live.$("imageTray").childElementCount, 1);
  assert.equal(active.writes.length, 0);
  active.files.set(current, 920);
  live.window.fire("liny-images", { detail: { id: current, added: true } });
  live.$("composer").fire("submit");
  await settle();
  assert.equal(active.writes.length, 1);
  assert.equal(active.writes[0].url, "/send-images");
  assert.deepEqual(active.writes[0].body.imageRefs, [current]);
  assert.equal(active.writes[0].body.prompt, "新电脑草稿");
  assert.equal(previous.writes.length, 0);
  assert.ok(previous.files.has(stale));
});

test("Android share keeps text when a picker grant expires during recreation, then sends only the replacement image", async () => {
  const p = nativeImageFixture(), a = await p.launch();
  a.type("看圈出的按钮");
  const revoked = reservePickedImage(p, a);
  const b = await p.launch(() => ({ sids: ["A"], jids: ["replaced"] }));
  b.window.fire("liny-images", { detail: { id: revoked, error: true } });
  assert.match(b.$("imageIssue").textContent, /图片读取失败/);
  assert.equal(b.$("send").disabled, true);
  b.$("prompt").fire("keydown", { key: "Enter", ctrlKey: true });
  b.$("composer").fire("submit");
  assert.equal(p.writes.length, 0);
  assert.equal(b.$("prompt").value, "看圈出的按钮");
  findButton(b.$("imageTray"), "移除图片").fire();
  const cancelled = reservePickedImage(p, b);
  b.window.fire("liny-images", { detail: { id: cancelled, cancelled: true } });
  assert.equal(b.$("imageTray").hidden, true);
  const replacement = p.select(b);
  b.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes.length, 1);
  assert.equal(p.writes[0].url, "/send-images");
  assert.deepEqual(p.writes[0].body.imageRefs, [replacement]);
  assert.equal(p.writes[0].body.prompt, "看圈出的按钮");
});

test("Android share cold restart checks the exact lost receipt, rejects a text receipt and never repeats an accepted dispatch", async () => {
  const p = nativeImageFixture();
  p.f.index.receiptLookup = true;
  const accepted = new Map();
  const first = await p.launch((url, body) => {
    accepted.set(body.requestID, { found: true, requestID: body.requestID,
      hasImages: true, sids: [body.sid], jids: ["accepted"] });
    p.f.turns.A.push({ id: "accepted", prompt: body.prompt, imageCount: body.imageRefs.length,
      provider: "claude", status: "已受理", running: false });
    throw Error("accepted but response dropped");
  });
  first.type("相同说明");
  const id = p.select(first);
  first.$("composer").fire("submit");
  first.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes.length, 1);
  const { requestID } = p.writes[0].body;
  assert.equal(p.writes[0].url, "/send-images");
  assert.deepEqual(p.writes[0].body.imageRefs, [id]);
  assert.match(first.$("dispatch").textContent, /等电脑确认/);
  const reads = [];
  const fresh = await p.launch((url, body) => {
    if (body) return { sids: ["A"], jids: ["follow-up"] };
    reads.push(url);
    const receipt = accepted.get(new URLSearchParams(url.split("?")[1]).get("id"));
    return reads.length === 1 ? { ...receipt, hasImages: false } : receipt;
  });
  const query = "/receipt?id=" + requestID;
  assert.deepEqual(reads, [query]);
  assert.equal(fresh.$("prompt").value, "相同说明");
  assert.equal(fresh.$("prompt").readOnly, true);
  assert.ok(p.files.has(id));
  assert.deepEqual(new Map(p.work()[2]).get("A"), p.writes[0].body);
  findButton(fresh.$("dispatch"), "核对回执").fire();
  await settle();
  await refresh(fresh);
  assert.deepEqual(reads, [query, query]);
  assert.deepEqual(p.f.turns.A.map(t => [t.id, t.imageCount]), [["accepted", 1]]);
  assert.equal(p.writes.length, 1);
  assert.equal(p.work()[2].length, 0);
  assert.equal(p.files.size, 0);
  assert.equal(fresh.$("prompt").value, "");
  fresh.type("相同说明");
  fresh.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes.length, 2);
  assert.equal(p.writes[1].url, "/send");
  assert.notEqual(p.writes[1].body.requestID, requestID);
  assert.equal("imageRefs" in p.writes[1].body, false);
});

test("Android share does not offer an accepted image to other conversations when saving its receipt fails", async () => {
  const p = nativeImageFixture();
  let accept;
  const c = await p.launch(() => new Promise(resolve => { accept = resolve; }));
  c.type("图文已收");
  const id = p.select(c);
  c.$("composer").fire("submit");
  const save = c.window.LinyPhone.writeWork;
  c.window.LinyPhone.writeWork = () => false;
  accept({ sids: ["A"], jids: ["received"] });
  await settle();
  assert.ok(p.files.has(id));
  assert.equal(p.work()[2].length, 1);
  c.window.fire("popstate", { state: { sid: "" } });
  await settle();
  assert.equal(c.$("imageTray").textContent.includes("添加到这里"), false);
  c.window.LinyPhone.writeWork = save;
  c.$("deliveries").fire();
  findButton(c.$("panel"), "重试保存").fire();
  await settle();
  assert.equal(p.work()[2].length, 0);
  assert.equal(p.files.has(id), false);
  assert.equal(p.writes.length, 1);
});

test("Android share distinguishes a new share from an accepted image left on disk across restart", async () => {
  const p = nativeImageFixture();
  const c = await p.launch(() => ({ sids: ["A"], jids: ["received"] }));
  const accepted = p.select(c);
  c.window.LinyPhone.removeImage = () => false;
  c.type("请看第一张");
  c.$("composer").fire("submit");
  await settle();
  assert.ok(p.files.has(accepted));
  assert.equal(p.work()[2].length, 0);
  const shared = hex("b");
  p.files.set(shared, 500);
  const fresh = await p.launch(() => ({ sids: ["B"], jids: ["next"] }), "B");
  assert.equal(fresh.$("imageTray").childElementCount, 1);
  findButton(fresh.$("imageTray"), "添加到这里").fire();
  assert.equal(p.files.has(accepted), false);
  assert.equal(p.writes.length, 1);
  fresh.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes.length, 2);
  assert.deepEqual(p.writes[1].body.imageRefs, [shared]);
});


// The native editor reserves a new random image. The APK bridge may replace
// a source only in the exact, still-unsubmitted draft that opened the editor.
function startNativeMarkup(c, number = 1) {
  let result;
  c.window.LinyPhone.editImage = (source, id) => { result = { source, id }; return true; };
  c.$("close").click = () => c.$("close").fire();
  findButton(c.$("imageTray"), "预览图片 " + number).fire();
  assert.equal(result, undefined, "a preview does not open the editor");
  const mark = findButton(c.$("panel"), "圈选与裁剪");
  mark.fire();
  assert.match(result.id, /^[0-9a-f]{32}$/);
  assert.notEqual(result.source, result.id);
  return { ...result, finish: saved => c.window.fire("liny-image-edit", { detail: { ...result, saved } }) };
}

test("Android image markup replaces one selected image offline, persists before deletion and sends the edited batch", async () => {
  const p = nativeImageFixture();
  p.f.index.imageSend = false;
  const c = await p.launch();
  const keep = p.select(c), before = p.select(c);
  c.type("请看我圈出的位置");
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  const entry = startNativeMarkup(c, 2);
  assert.equal(entry.source, before);
  let removed;
  c.window.LinyPhone.removeImage = id => {
    removed = [id, new Map(p.work()[1]).get("A").imageRefs];
    return p.files.delete(id);
  };
  p.files.set(entry.id, 420);
  c.window.fire("liny-images");
  assert.doesNotMatch(c.$("imageTray").textContent, /添加到这里/);
  entry.finish(true);
  assert.deepEqual(removed, [before, [keep, entry.id]]);
  assert.equal(c.$("sheet").open, false);
  assert.equal(c.$("prompt").value, "请看我圈出的位置");
  assert.equal(c.$("send").disabled, true);
  assert.equal(p.writes.length, 0);
  p.f.index.imageSend = true;
  const fresh = await p.launch(() => ({ sids: ["A"], jids: ["marked"] }));
  fresh.$("composer").fire("submit");
  await settle();
  assert.equal(p.writes.length, 1);
  assert.equal(p.writes[0].url, "/send-images");
  assert.deepEqual(p.writes[0].body.imageRefs, [keep, entry.id]);
  assert.equal(p.writes[0].body.prompt, "请看我圈出的位置");
});

test("Android image markup preserves the original on cancel, missing pixels and a refused draft write", async () => {
  for (const failure of ["cancel", "missing", "storage"]) {
    const p = nativeImageFixture(), c = await p.launch();
    const source = p.select(c);
    c.type("原来这句");
    const entry = startNativeMarkup(c);
    if (failure === "storage") {
      p.files.set(entry.id, 990);
      c.window.LinyPhone.writeWork = () => false;
    }
    entry.finish(failure !== "cancel");
    assert.deepEqual([...p.files.keys()], [source]);
    assert.deepEqual(new Map(p.work()[1]).get("A").imageRefs, [source]);
    assert.equal(c.$("prompt").value, "原来这句");
    assert.equal(p.writes.length, 0);
  }
});

test("Android image markup ignores a result from another session or a previous editor", async () => {
  const p = nativeImageFixture(), c = await p.launch();
  const source = p.select(c), first = startNativeMarkup(c);
  first.finish(false);
  c.$("close").fire();
  const second = startNativeMarkup(c);
  first.finish(true);
  assert.deepEqual(new Map(p.work()[1]).get("A").imageRefs, [source]);
  c.window.fire("popstate", { state: { sid: "B" } });
  await settle();
  c.type("乙项目");
  p.files.set(second.id, 880);
  second.finish(true);
  assert.deepEqual(new Map(p.work()[1]).get("A").imageRefs, [source]);
  assert.equal(new Map(p.work()[1]).get("B").imageRefs, undefined);
  assert.equal(c.$("prompt").value, "乙项目");
  assert.deepEqual([...p.files.keys()], [source]);
  assert.equal(p.writes.length, 0);
});

test("Android image markup leaves a submitted envelope intact and keeps queued and shared previews read-only", async () => {
  const p = nativeImageFixture(), c = await p.launch();
  const shared = "b".repeat(32);
  p.files.set(shared, 680);
  c.window.LinyPhone.editImage = () => assert.fail("unattached preview cannot launch editor");
  c.window.fire("liny-images");
  findButton(c.$("imageTray"), "预览图片 1").fire();
  assert.doesNotMatch(c.$("panel").textContent, /圈选与裁剪/);
  c.$("close").fire();
  const source = p.select(c);
  c.window.navigator.onLine = false;
  const entry = startNativeMarkup(c);
  c.$("composer").fire("submit");
  p.files.set(entry.id, 700);
  entry.finish(true);
  const queued = new Map(p.work()[2]).get("A");
  assert.deepEqual(queued.imageRefs, [source]);
  assert.deepEqual(new Map(p.work()[1]).get("A").imageRefs, [source]);
  assert.equal(p.files.has(entry.id), false);
  assert.equal(p.files.has(source), true);
  assert.equal(p.files.has(shared), true);
  c.$("close").fire();
  findButton(c.$("imageTray"), "预览图片 1").fire();
  assert.doesNotMatch(c.$("panel").textContent, /圈选与裁剪/);
  assert.equal(p.writes.length, 0);
});


test("M102 Android reminders: a double tap opens only the matching task once across identical session and goal labels", async () => {
  const f = modern();
  const goal = { id: "shared", round: 1, state: "active" };
  for (const id of ["first", "second"]) {
    const task = f.add(id, "codex", "同名会话");
    task.goal = { ...goal };
    f.turns[id].push({ id: "turn-" + id, provider: "codex", goal: task.goal });
  }
  const c = client(f.serve, { androidVault: {} });
  await settle();
  c.type("还没发送的新任务");
  for (const task of f.index.sessions.slice(1)) task.goal.state = "blocked";
  await refresh(c);
  f.index.sessions.reverse();
  await refresh(c);
  const alerts = c.$("goalAlerts");
  assert.equal(alerts.childElementCount, 2);
  const row = alerts.children.find(row => row.rowKey === "second");
  const open = findButton(row, "目标需要接手，进入 同名会话");
  open.fire();
  open.fire();
  await settle();
  assert.equal(c.history.state.sid, "second");
  assert.equal(c.$("turns").find(n => n.goalKey).scrolled, "center");
  assert.deepEqual(c.calls.filter(v => v.url.startsWith("/session?")).map(v => v.url),
    ["/session?id=second&details=1"]);
  assert.equal(c.window.androidBack(), true);
  await settle();
  assert.deepEqual(alerts.children.map(row => row.rowKey), ["first"]);
  assert.equal(c.$("prompt").value, "还没发送的新任务");
  assert.equal(c.calls.some(v => v.body), false);
});

test("M102 Android reminders: late dismiss or open callbacks cannot consume a replacement round", async () => {
  const f = modern();
  const task = f.index.sessions[0];
  task.goal = { id: "review", round: 1, state: "active" };
  const c = client(f.serve, { androidVault: {} });
  await settle();
  task.goal.state = "waiting";
  await refresh(c);
  const alerts = c.$("goalAlerts");
  const ignore = findButton(alerts, "忽略提醒 main");
  const open = findButton(alerts, "目标等待答复，进入 main");
  Object.assign(task.goal, { round: 2, state: "blocked" });
  await refresh(c);
  await refresh(c);
  assert.equal(alerts.childElementCount, 1);
  // Deliver already queued events against the old DOM row.
  open.fire();
  ignore.fire();
  await settle();
  assert.ok(c.calls.every(v => v.url === "/state"));
  assert.equal(alerts.childElementCount, 1);
  findButton(alerts, "目标需要接手，进入 main");
  findButton(alerts, "忽略提醒 main").fire();
  await refresh(c);
  assert.equal(alerts.hidden, true);
});

test("M102 Android reminders: two inbox shortcuts reject an older reply and recover only a draft after renderer loss", async () => {
  const f = modern(), vault = {};
  const q = addQuestion(f, { title: "原来的问题" });
  const stale = structuredClone(f.index);
  const old = Promise.withResolvers(), fresh = Promise.withResolvers(), backlog = [];
  const c = client(url => backlog.length ? backlog.shift() : f.serve(url), { androidVault: vault });
  await settle();
  c.type("尚未发出的新任务");
  openReply(c, q);
  writeAnswer(c, "只留作草稿");
  backlog.push(old.promise, fresh.promise);
  c.window.androidShortcut("inbox");
  c.window.androidShortcut("inbox");
  old.resolve(stale);
  await settle();
  assert.ok(!c.$("sheet").open);
  resolveQuestion(f, q);
  fresh.resolve(f.index);
  await settle();
  assert.ok(!c.$("sheet").open);
  assert.match(c.$("toast").textContent, /没有待处理/);
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  let pending = "inbox";
  const next = client(f.serve, { android(context) {
    const app = androidRuntime(context, vault);
    context.window.LinyPhone.takeShortcut = () => {
      const action = pending;
      pending = null;
      return action;
    };
    return app;
  } });
  await settle();
  assert.equal(next.window.androidTakeShortcut(), false);
  assert.equal(next.$("inbox").hidden, true);
  assert.ok(!next.$("sheet").open);
  assert.equal(next.$("prompt").value, "尚未发出的新任务");
  assert.equal(next.$("answerRecovery").hidden, false);
  let copied;
  next.window.navigator.clipboard = { writeText: async text => { copied = text; } };
  findButton(next.$("savedAnswers"), "复制草稿").fire();
  await settle();
  assert.equal(copied, "只留作草稿");
  assert.ok([...c.calls, ...next.calls].every(v => v.url === "/state"));
});

test("M102 Android reminders: an already handled goal cannot fall through to another question in a mixed snapshot", async () => {
  const f = modern();
  const task = f.index.sessions[0];
  task.goal = { id: "goal", round: 1, state: "active" };
  const first = addQuestion(f, { sid: task.id, jid: "first", title: "旧问题" });
  addQuestion(f, { sid: task.id, jid: "second", id: first.id, title: "同编号的新问题" });
  f.turns.main[0].goal = task.goal;
  const session = Promise.withResolvers();
  const c = client(url => url.startsWith("/session?") ? session.promise : f.serve(url), { androidVault: {} });
  await settle();
  task.goal.state = "waiting";
  await refresh(c);
  const open = findButton(c.$("goalAlerts"), "目标等待答复，进入 main");
  // /state has advanced. A slower /session still includes the old question.
  const old = structuredClone(f.serve("/session?id=main"));
  resolveQuestion(f, first);
  task.goal = { ...task.goal, round: 2, state: "active" };
  open.fire();
  session.resolve(old);
  await settle();
  const turns = c.$("turns");
  assert.doesNotMatch(turns.textContent, /旧问题/);
  assert.match(turns.textContent, /同编号的新问题/);
  assert.equal(turns.find(node => node.scrolled), undefined);
  assert.match(c.$("toast").textContent, /目标.*更新/);
  assert.equal(c.calls.some(row => row.body), false);
});

test("hidden phone: pairing completes once and defers the initial catalog until visible", async () => {
  const f = fixture();
  let finish;
  const c = client(url => url === "/pair" ? new Promise(resolve => { finish = resolve; }) : f.serve(url),
    { code: "test-pair" });
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  finish(f.serve("/pair"));
  await settle();
  assert.deepEqual(c.calls.map(r => r.url), ["/pair"]);
  assert.equal(c.local.getItem("minicode.token"), "test-device");
  c.document.hidden = false;
  c.document.fire("visibilitychange");
  await settle();
  assert.deepEqual(c.calls.map(r => r.url), ["/pair", "/state"]);
  assert.equal(c.$("home").hidden, false);
});

for (const android of [false, true]) {
  const platform = android ? "Android" : "browser";
  for (const receiptLookup of [false, true]) {
    test("foreground cadence " + platform + " receiptLookup=" + receiptLookup + " keeps idle polling after a lost reply", async t => {
      const f = fixture(), polls = new Map(), lookups = [];
      if (receiptLookup) f.index.receiptLookup = true;
      let requestID, timer = 0, now = 0;
      const c = client((url, body) => {
        if (url === "/send") {
          requestID = body.requestID;
          throw Error("reply lost");
        }
        if (url.startsWith("/receipt?")) {
          lookups.push({ now, url });
          return { requestID, found: false };
        }
        return f.serve(url);
      }, { code: android ? null : "test-pair", boot(context) {
        context.Date = class extends Date { static now() { return now; } };
        context.setTimeout = (fn, delay) => {
          const id = ++timer;
          if (fn.name === "wake") polls.set(id, { fn, when: now + delay });
          return id;
        };
        context.clearTimeout = id => polls.delete(id);
        return android ? androidRuntime(context, {}) : js;
      } });
      await settle();
      c.type("等待电脑回执");
      c.$("composer").fire("submit");
      await settle();
      assert.ok(requestID);
      await refresh(c);
      const count = () => c.calls.filter(r => r.url === "/state").length;
      const start = count();
      // Advance only the app's single existing timer for one simulated minute.
      for (;;) {
        assert.equal(polls.size, 1);
        const [id, task] = polls.entries().next().value;
        assert.ok(task.when - now >= 1350 && task.when - now <= 4500);
        if (task.when > 60000) break;
        polls.delete(id);
        now = task.when;
        task.fn();
        await settle();
      }
      assert.equal(c.calls.filter(r => r.url === "/send").length, 1);
      assert.equal(c.calls.length, count() + lookups.length + (android ? 1 : 2));
      t.diagnostic(JSON.stringify({ receiptLookup, stateReads: count() - start, lookupMS: lookups.map(r => r.now) }));
      if (receiptLookup) {
        assert.ok(count() - start <= 18, "receipt backoff should not keep the catalog busy");
        assert.deepEqual(lookups.map(r => r.now), [0, 5000, 15000, 35000]);
        for (const row of lookups) assert.equal(row.url, "/receipt?id=" + requestID);
      } else {
        assert.equal(lookups.length, 0);
        assert.equal(count() - start, Math.floor(60000 / 4500));
      }
      f.add("running").running = true;
      await refresh(c);
      assert.equal(polls.size, 1);
      assert.equal(polls.values().next().value.when - now, 1350);
      c.document.hidden = true;
      c.document.fire("visibilitychange");
      assert.equal(polls.size, 0);
    });
  }
}

test("Android cold offline: preserve the original thread and caret while reconnecting, no implicit read or send", async () => {
  const androidVault = {}, f = fixture();
  f.index.projects.push({ id: "other", name: "项目" });
  f.add("a", "codex", "同名记录");
  f.add("b", "codex", "同名记录").pid = "other";
  const before = client(f.serve, { androidVault });
  await settle();
  before.$("sessions").children[0].fire();
  await settle();
  const sid = before.history.state.sid;
  before.type("编辑到一半");
  before.window.fire("pagehide");

  let offline = true;
  const again = client(url => offline ? { statusCode: 503, error: "离线" } : f.serve(url), { androidVault });
  await settle();
  const { $, calls, window } = again;
  assert.equal($("offlineDrafts").hidden, false);
  assert.match($("offlineDrafts").textContent, /续聊草稿.*项目.*同名记录/);
  $("offlineDrafts").fire();
  const field = $("panel").find(node => node.tag === "textarea");
  assert.equal(field.value, "编辑到一半");
  assert.ok(!field.readOnly);
  field.value = "编辑到一半✍️\n新的想法";
  field.selectionStart = field.selectionEnd = 4;
  field.fire("input");
  const row = JSON.parse(androidVault.work)[0].find(row => row[0] === sid);
  assert.deepEqual(row, [sid, field.value, [4, 4]]);
  offline = false;
  window.fire("online");
  await settle();
  assert.ok(calls.every(call => call.url === "/state"));
  assert.equal($("panel").find(node => node.tag === "textarea"), field);
  field.value += "！";
  field.fire("input");
  findButton($("panel"), "回到原对话").fire();
  await settle();
  assert.equal(again.history.state.sid, sid);
  assert.equal($("prompt").value, field.value);
  assert.deepEqual(calls.filter(call => call.body), []);
  assert.ok(calls.filter(call => call.url.startsWith("/session?")).every(call => call.url.includes("id=" + sid)));
  field.value = "旧页面的最后一个回调";
  field.fire("input");
  assert.equal(JSON.parse(androidVault.work)[0].find(row => row[0] === sid)[1], $("prompt").value);
});

test("Android cold offline: an answer stays local across a second kill, even when the original question has closed", async () => {
  const androidVault = {}, f = fixture(), q = addQuestion(f);
  const before = client(f.serve, { androidVault });
  await settle();
  openReply(before, q);
  writeAnswer(before, "选第一项");
  before.$("close").fire();
  const offline = () => client(() => ({ statusCode: 503, error: "未连接" }), { androidVault });
  const second = offline();
  await settle();
  const fieldFor = c => {
    c.$("offlineDrafts").fire();
    return c.$("panel").find(node => node.tag === "textarea");
  };
  const field = fieldFor(second);
  assert.equal(field.value, "选第一项");
  field.value = "";
  field.fire("input");
  field.value = "改成第二项";
  field.fire("input");
  const third = offline();
  await settle();
  assert.equal(fieldFor(third).value, "改成第二项");
  const other = client(f.serve, { androidVault: {} });
  await settle();
  assert.equal(other.$("offlineDrafts").hidden, true);
  assert.equal(other.$("resumeDrafts").hidden, true);
  const next = client(fixture().serve, { androidVault });
  await settle();
  next.$("resumeDrafts").fire();
  assert.equal(next.$("panel").find(node => node.tag === "textarea").value, "改成第二项");
  assert.deepEqual([second, third, next].flatMap(c => c.calls.filter(call => call.body)), []);
});

test("Android cold offline: do not replace a pending send with a changed local draft at reconnect", async () => {
  const f = fixture(), androidVault = {};
  const before = client(url => url === "/send" ? { statusCode: 503, error: "失联" } : f.serve(url), { androidVault });
  await settle();
  before.type("原文");
  before.$("composer").fire("submit");
  await settle();
  const body = before.calls.find(call => call.url === "/send").body;
  const after = client(() => ({ statusCode: 503, error: "离线" }), { androidVault });
  await settle();
  assert.equal(after.$("offlineDrafts").hidden, true);
  assert.equal(JSON.parse(androidVault.work)[2][0][1].requestID, body.requestID);
  assert.equal(JSON.parse(androidVault.work)[2][0][1].prompt, "原文");
  assert.ok(after.calls.every(call => !call.body));
});


test("M072 a frozen Web tab must recheck its pairing before waking an offline outbox", async () => {
  const a = fixture(), b = fixture();
  const c = client(url => url === "/send" ? { statusCode: 503 } : a.serve(url), { code: "first" });
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.type("留在旧电脑");
  c.$("composer").fire("submit");
  await settle();
  assert.equal(c.calls.filter(row => row.url === "/send").length, 0);
  const baseline = c.calls.length;
  c.window.fire("pagehide", { persisted: true });
  const replacement = client(url => url === "/pair" ? { token: "second-device" } : b.serve(url),
    { local: c.local, code: "second" });
  await settle();
  assert.equal(replacement.local.getItem("minicode.token"), "second-device");
  c.window.navigator.onLine = true;
  // The browser has thawed the old document, before dispatching storage.
  c.window.fire("pageshow", { persisted: true });
  await settle();
  assert.deepEqual(c.calls.slice(baseline).map(row => row.url), ["/state"]);
  assert.equal(c.calls.at(-1).auth, "Bearer second-device");
  assert.equal(c.$("prompt").value, "");
  assert.doesNotMatch(c.tab.getItem("minicode.work") || "", /留在旧电脑/);
});
test("M072 a frozen Web tab cannot re-open a same-ID conversation after the original session is cleared", async () => {
  const f = fixture();
  f.add("shared");
  const c = client(f.serve, { code: "first" });
  await settle();
  c.$("sessions").children[0].fire();
  await settle();
  c.type("刚写到这里");
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  const baseline = c.calls.length;
  c.local.removeItem("minicode.token");
  c.document.hidden = false;
  c.document.fire("visibilitychange");
  await settle();
  assert.equal(c.calls.length, baseline);
  assert.equal(c.$("prompt").value, "");
  assert.equal(c.$("welcome").hidden, false);
});
test("M072 an intentionally memory-only pairing survives tab resume", async () => {
  const f = fixture();
  const local = memory([["minicode.token", "old"]]);
  local.setItem = () => { throw Error("simulated denied write"); };
  const c = client(f.serve, { local, code: "new" });
  await settle();
  c.type("保留在本页");
  c.window.fire("pageshow", { persisted: true });
  await settle();
  assert.equal(c.calls.at(-1).auth, "Bearer test-device");
  assert.equal(c.$("prompt").value, "保留在本页");
});
test("M072 a Web resume read error does not masquerade as an explicit pairing change", async () => {
  const f = fixture();
  const c = client(f.serve, { code: "first" });
  await settle();
  c.type("原配对未变");
  c.local.getItem = () => { throw Error("temporary storage failure"); };
  c.window.fire("pageshow", { persisted: true });
  await settle();
  assert.equal(c.calls.at(-1).auth, "Bearer test-device");
  assert.equal(c.$("prompt").value, "原配对未变");
});
test("M072 a delayed storage event after Web resume cannot revive an intermediate pairing", async () => {
  const f = fixture();
  const c = client(f.serve, { code: "first" });
  await settle();
  c.type("原任务");
  c.local.setItem("minicode.token", "third-device");
  c.window.fire("pageshow", { persisted: true });
  await settle();
  c.type("第三台电脑的草稿");
  c.window.fire("storage", { storageArea: c.local, key: "minicode.token", newValue: "second-device" });
  await settle();
  assert.equal(c.calls.at(-1).auth, "Bearer third-device");
  assert.equal(c.$("prompt").value, "第三台电脑的草稿");
  assert.equal(c.calls.some(entry => entry.auth === "Bearer second-device"), false);
});
test("M072 Web storage.clear from another tab invalidates active pairing without needing a key", async () => {
  const f = fixture();
  const c = client(f.serve, { code: "first" });
  await settle();
  c.type("这台设备已移除");
  c.local.removeItem("minicode.token");
  c.window.fire("storage", { storageArea: c.local, key: null, newValue: null });
  assert.equal(c.$("prompt").value, "");
  assert.equal(c.$("welcome").hidden, false);
});
test("M072 network recovery before a delayed storage event cannot send the previous Web pairing's queue", async () => {
  const f = fixture();
  const c = client(url => url === "/send" ? { statusCode: 503 } : f.serve(url), { code: "first" });
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  c.type("旧配对离线稿");
  c.$("composer").fire("submit");
  c.local.setItem("minicode.token", "second-device");
  c.window.navigator.onLine = true;
  c.window.fire("online");
  await settle();
  assert.equal(c.calls.at(-1).auth, "Bearer second-device");
  assert.equal(c.calls.some(row => row.url === "/send"), false);
  assert.equal(c.$("prompt").value, "");
});

test("M072 Android resumes the original photo intent after a route reload but never opens it under the replacement vault", async () => {
  const a = nativeImageFixture(), b = nativeImageFixture();
  a.f.index.receiptLookup = b.f.index.receiptLookup = true;
  const queued = await a.launch(() => { throw Error("dropped receipt"); });
  queued.type("原主机图片");
  const image = a.select(queued);
  queued.$("composer").fire("submit");
  await settle();
  assert.equal(a.writes.length, 1);
  const { requestID } = a.writes[0].body;
  const reads = [];
  const migrated = await a.launch(url => {
    reads.push(url);
    return { found: false, requestID };
  });
  migrated.window.fire("pageshow", { persisted: true });
  await settle();
  assert.deepEqual(reads, ["/receipt?id=" + requestID]);
  assert.equal(a.writes.length, 1);
  assert.equal(migrated.$("prompt").value, "原主机图片");
  assert.deepEqual(new Map(a.work()[2]).get("A").imageRefs, [image]);
  const replacement = await b.launch();
  replacement.window.fire("liny-images", { detail: { id: image, added: true } });
  replacement.window.fire("pageshow", { persisted: true });
  await settle();
  assert.equal(replacement.$("prompt").value, "");
  assert.equal(replacement.$("imageTray").childElementCount, 0);
  assert.equal(replacement.calls.some(row => row.url.includes(requestID) || row.body), false);
  assert.equal(b.writes.length, 0);
  assert.equal(a.files.has(image), true);
});

for (const android of [false, true]) test("M072 a cold draft editor reports a second disconnection after syncing once · "
  + (android ? "Android" : "Web"), async () => {
  const f = fixture(), vault = {};
  const first = android ? androidPage(f.serve, vault) : client(f.serve, { code: "first" });
  await settle();
  first.type("回到草稿");
  let failure = true;
  const serve = url => failure ? { statusCode: 503, error: "暂时无法连接" } : f.serve(url);
  const c = android ? androidPage(serve, vault) : client(serve, { local: first.local, tab: first.tab });
  await settle();
  assert.equal(c.$("offlineDrafts").hidden, false);
  c.$("offlineDrafts").fire();
  const panel = c.$("panel");
  const field = panel.find(node => node.tag === "textarea");
  assert.equal(field.value, "回到草稿");
  assert.match(panel.textContent, /离线编辑/);
  failure = false;
  c.window.fire("online");
  await settle();
  assert.match(panel.textContent, /电脑已连接/);
  field.value += "继续写";
  field.fire("input");
  failure = true;
  c.window.fire("online");
  await settle();
  assert.doesNotMatch(panel.textContent, /电脑已连接/);
  assert.match(panel.textContent, /离线编辑/);
  assert.equal(panel.find(node => node.tag === "textarea"), field);
  assert.equal(field.value, "回到草稿继续写");
  assert.ok(c.calls.every(row => row.url === "/state"));
});


test("diff quotations target the earlier file author on a fresh draft and respect prior work and manual choices", async () => {
  for (const scenario of ["fresh", "typed", "selected", "legacy", "missing"]) {
    const f = fixture();
    f.add("mixed", "claude", "审阅");
    const target = { provider: "codex", model: "selected", mode: "edit", effort: "high", botID: "" };
    const path = "乙/同名.swift";
    const before = "rename from 旧/同名.swift\nrename to " + path + "\n@@ -9 +9 @@\n-旧\n+新  \n";
    let patch = before;
    f.turns.mixed.push({ id: "earlier", provider: "codex", model: "展示名",
      reviewTarget: scenario === "legacy" ? undefined : target,
      files: ["甲/同名.swift", path].map(path => ({ path, plus: 1, minus: 1 })) },
      { id: "later", provider: "claude", model: "other" });
    if (scenario === "missing") f.index.providers = f.index.providers.filter(p => p.id !== "codex");
    const serve = url => url.startsWith("/diff?") ? { text: patch, path, jid: "earlier" }
      : url === "/send" ? { sids: ["mixed"], jids: ["follow"] } : f.serve(url);
    const open = async options => {
      const c = client(serve, { local: memory([["minicode.token", "test-device"]]), initial: { sid: "mixed" }, ...options });
      await settle();
      return c;
    };
    const c = await open();
    const { $ } = c;
    if (scenario === "typed") c.type("已有草稿");
    if (scenario === "selected") {
      $("target").fire();
      phoneSetting($, "模型", "selected");
      $("close").fire();
    }
    findButton($("turns"), "查看文件差异").fire();
    await $("panel").find(n => n.rowKey === path).fire();
    findButton($("panel"), "选择新行 9").fire();
    findButton($("panel"), "选择旧行 9").fire();
    patch = before.replace("+新", "+改");
    c.window.fire("online");
    await settle();
    findButton($("panel"), "引用 2 行追问").fire();
    const draft = $("prompt").value;
    assert.ok(draft.includes(require("node:crypto").createHash("sha256").update(before).digest("hex")));
    assert.ok(draft.includes("原路径 旧/同名.swift\n旧行 9  -旧\n新行 9  +新  \n我的意见："));
    assert.doesNotMatch(draft, /甲\/同名|\+改/);
    assert.equal(c.calls.filter(r => r.url === "/send").length, 0);
    if (scenario === "missing") {
      assert.match($("targetNotice").textContent, /停用/);
      assert.equal($("send").disabled, true);
      continue;
    }
    if (scenario === "fresh") assert.match($("targetText").textContent, /^Codex/);
    const resumed = await open({local:c.local, tab:c.tab});
    assert.equal(resumed.$("prompt").value, draft);
    resumed.type(draft + "保留");
    resumed.$("composer").fire("submit");
    await settle();
    const sends = resumed.calls.filter(r => r.url === "/send");
    assert.equal(sends.length, 1);
    const body = sends[0].body;
    assert.equal(body.prompt, draft + "保留");
    assert.equal(body.sid, "mixed");
    if (scenario === "fresh") assert.deepEqual(body.targets, [target]);
    else assert.equal(body.targets[0].provider, "claude", scenario);
    if (scenario === "selected") assert.equal(body.targets[0].model, "selected");
  }
});

test("M123 Android distinguishes remote revocation from a refused local clear and retains photo drafts", async () => {
  const p = nativeImageFixture();
  const issue = "电脑已撤销配对，手机未能移除本地记录。请检查可用空间，再到「连接地址与配对」移除。";
  const c = await p.launch(() => ({ statusCode: 507, error: issue }), "");
  c.type("带图的未发草稿");
  const id = p.select(c);
  let settings = 0;
  c.window.LinyPhone.disconnected = () => assert.fail("reported a completed local removal");
  c.window.LinyPhone.settings = () => settings++;
  // This index was read while the desktop still considered us paired.
  const stale = Promise.withResolvers();
  p.f.serve = () => stale.promise;
  c.window.fire("online");
  await settle();
  assert.equal(c.calls.at(-1).url, "/state");
  c.$("connection").fire();
  const revoke = findButton(c.$("panel"), "断开本机配对");
  await revoke.fire();
  stale.resolve(p.f.index);
  await settle();
  assert.deepEqual(p.writes.map(row => row.url), ["/revoke"]);
  assert.equal(c.$("connection").dataset.state, "offline");
  assert.equal(c.$("noticeText").textContent, issue);
  assert.ok(c.$("panel").textContent.includes(issue));
  assert.doesNotMatch(c.$("panel").textContent, /已连接电脑/);
  findButton(c.$("panel"), "连接地址与配对").fire();
  assert.equal(settings, 1);
  assert.deepEqual(new Map(p.work()[1]).get("").imageRefs, [id]);
  assert.equal(new Map(p.work()[0]).get(""), "带图的未发草稿");
  assert.ok(p.files.has(id));
  assert.equal(p.writes.length, 1);
});

test("M123 Android upgrades a nine-slot draft without replaying its unconfirmed sibling", async () => {
  const f = fixture(), device = androidDraftDevice(f);
  f.add("s");
  const prefs = { pid: "p", auto: true, targets: [{ provider: "codex", model: "selected", mode: "ask" }] };
  const body = { ...prefs, requestID: "6".repeat(32), sid: "s", prompt: "已点过发送" };
  device.work = JSON.stringify([[["", "旧稿"], ["s", body.prompt]], [["", prefs], ["s", prefs]],
    [["s", body]], [], [], [["reply", "保留答复"]], [], [], []]);
  const page = await device.open();
  assert.equal(page.$("prompt").value, "旧稿");
  page.type("升级后写到最");
  androidCompose(page.$("prompt"), "升级后写到最后一", "字", false);
  androidHide(page);
  const next = await device.open();
  assert.equal(next.$("prompt").value, "升级后写到最后一字");
  const saved = JSON.parse(device.work);
  assert.deepEqual(new Map(saved[1]).get("").targets, prefs.targets);
  assert.deepEqual(new Map(saved[2]).get("s"), body);
  assert.equal(new Map(saved[5]).get("reply"), "保留答复");
  assert.equal(saved.find(item => item?.deliveries)?.deliveries.find(d => d.id === body.requestID)?.state, "pending");
  assert.deepEqual(device.posts, []);
});

test("M123 a browser host storage error has no Android local-removal semantics", async () => {
  const f = fixture();
  const page = client(url => url === "/revoke" ? { statusCode: 507, error: "电脑存储不足" } : f.serve(url),
    { code: "test-pair" });
  await settle();
  page.type("网页保留稿");
  page.$("connection").fire();
  await findButton(page.$("panel"), "断开本机配对").fire();
  assert.equal(page.$("panelMessage").textContent, "电脑存储不足");
  assert.equal(page.$("connection").dataset.state, "ok");
  assert.equal(page.local.getItem("minicode.token"), "test-device");
  const restored = client(f.serve, { local: page.local, tab: page.tab });
  await settle();
  assert.equal(restored.$("prompt").value, "网页保留稿");
  assert.deepEqual(restored.calls.map(row => row.url), ["/state"]);
});


test("Android file actions: a readback can show partial undo conflicts before a lost POST returns", async () => {
  const f = modern(), paths = ["左/说明.md", "右/说明.md"];
  const turn = { id: hex("a"), provider: "codex", phase: "done", status: "已合并到本机",
    merge: "applied", written: paths, canUndo: true, canApply: false,
    files: paths.map(path => ({ path, plus: 1, minus: 1 })) };
  f.turns.main.push(turn);
  let finish, offline = false;
  const c = client(url => {
    if (url === "/action") return new Promise(resolve => { finish = resolve; });
    return offline ? { statusCode: 503, error: "连接中断" } : f.serve(url);
  }, { androidVault: {} });
  await settle();
  await openMain(c);
  const { $ } = c, panel = $("panel");
  findButton($("turns"), "查看文件差异").fire();
  const undo = findButton(panel, "撤回");
  const sent = undo.fire();
  undo.fire();
  Object.assign(turn, { status: "正在撤回", localOp: "undo", canUndo: false, merge: undefined, written: undefined });
  await refresh(c);
  assert.match(panel.textContent, /正在撤回/);
  // A concurrent edit prevented one batch from reverting. Mac reports the
  // remaining written set. Absence from it alone does not prove a reversal.
  const reason = "同一位置在两边都有修改。请对照差异处理冲突，再合并。";
  Object.assign(turn, { status: "撤回遇到冲突", localOp: "", canUndo: true, merge: "undoConflict",
    written: [paths[0]], conflicts: [paths[0]], mergeError: reason, error: reason });
  findButton(panel, "核对原轮").fire();
  await settle();
  const before = [$("turns").textContent, panel.textContent];
  assert.match($("panelMessage").textContent, /已同步原轮/);
  const retry = panel.find(n => n.tag === "button" && n.textContent === "撤回" && !n.disabled);
  if (retry) retry.fire();
  offline = true;
  c.window.navigator.onLine = false;
  c.window.fire("liny-network", { detail: false });
  finish({ statusCode: 503, error: "暂时无法连接。" });
  await sent;
  await settle();
  const disconnected = [$("turns").textContent, panel.textContent];
  assert.match(panel.find(node => node.rowKey === paths[0]).textContent, /撤回冲突/);
  assert.doesNotMatch(panel.find(node => node.rowKey === paths[1]).textContent, /已撤回|已写回/);
  offline = false;
  c.window.navigator.onLine = true;
  c.window.fire("liny-network", { detail: true });
  await settle();
  assert.deepEqual(commandCalls(c), [{ id: turn.id, action: "undo" }]);
  assert.doesNotMatch(panel.textContent, /等待电脑确认/);
  for (const text of disconnected) assert.match(text, /等待电脑确认/);
  for (const text of [...before, ...disconnected, $("turns").textContent, panel.textContent]) {
    assert.match(text, /撤回未完成/);
    assert.match(text, /同一位置在两边都有修改/);
    assert.doesNotMatch(text, /已撤回|正在撤回/);
  }
});

test("Android file actions: a late result stays with its original turn when another file sheet is open", async () => {
  const f = modern();
  const files = [{ path: "同名.md", plus: 1, minus: 1 }];
  const turn = { id: hex("a"), provider: "codex", status: "待合并", files, canApply: true };
  f.turns.main.push(turn, { ...turn, id: hex("b") });
  let finish;
  const c = client(url => url === "/action"
    ? new Promise(resolve => { finish = resolve; }) : f.serve(url), { androidVault: {} });
  await settle();
  await openMain(c);
  const { $ } = c;
  const open = index => findButton($("turns").children[index], "查看文件差异").fire();
  open(0);
  const sent = findButton($("panel"), "合并").fire();
  assert.equal(c.window.androidBack(), true);
  open(1);
  finish({ statusCode: 400, error: "保留第一轮文件里的外部修改。" });
  await sent;
  await settle();
  assert.deepEqual(commandCalls(c), [{ id: turn.id, action: "apply" }]);
  assert.match($("turns").children[0].textContent, /保留第一轮/);
  assert.doesNotMatch($("turns").children[1].textContent + $("panel").textContent, /保留第一轮/);
  assert.ok($("panelMessage").hidden || !$("panelMessage").textContent.includes("保留第一轮"),
    "A command from the earlier turn must not place a message in the new sheet");
  assert.equal(c.window.androidBack(), true);
  open(0);
  assert.match($("panel").textContent, /保留第一轮/);
});

test("Android file actions: a cold reconnect reads the original partial apply without replay", async () => {
  const f = modern(), androidVault = {};
  const turn = { id: hex("a"), provider: "codex", status: "待合并", canApply: true,
    files: ["甲/旧.txt", "乙/旧.txt"].map(path => ({ path, plus: 1, minus: 1 })) };
  f.turns.main.push(turn, { ...turn, id: hex("b") });
  let offline = false;
  const serve = url => {
    if (url === "/action") {
      Object.assign(turn, { merge: "partial", status: "已合并 1 个文件，1 个冲突", canUndo: true,
        written: ["甲/旧.txt"], conflicts: ["乙/旧.txt"], pendingPaths: ["乙/旧.txt"] });
      offline = true;
    }
    return offline ? { statusCode: 503, error: "网络断开" } : f.serve(url);
  };
  const before = client(serve, { androidVault });
  await settle();
  await openMain(before);
  before.type("保留乙目录的新内容");
  await findButton(before.$("turns").children[0], "合并").fire();
  await settle();
  assert.match(before.$("turns").children[0].textContent, /等待电脑确认/);
  before.window.fire("pagehide");
  const after = client(serve, { androidVault });
  await settle();
  assert.ok(after.calls.every(row => row.url === "/state"));
  offline = false;
  after.window.fire("liny-network", { detail: true });
  await settle();
  await refresh(after);
  const { $ } = after;
  assert.equal(after.history.state.sid, "main");
  assert.equal($("prompt").value, "保留乙目录的新内容");
  assert.match($("turns").children[0].textContent, /已写回 1 个文件.*冲突 1 个/);
  assert.doesNotMatch($("turns").children[1].textContent, /已写回|冲突|等待电脑确认/);
  assert.deepEqual([...before.calls, ...after.calls].filter(row => row.body).map(row => row.body),
    [{ id: turn.id, action: "apply" }]);
});

test("review changes: previously viewed files are compared by exact bytes across reopening and repeated rounds", async () => {
  const f = modern(), vault = {};
  const paths = ["one/A+B.swift", "two/A+B.swift", "caf\u00e9.txt", "cafe\u0301.txt", "new/A+B.swift"];
  const files = paths.map(path => ({ path, plus: 1, minus: 1 }));
  const turn = { id: "old", files, provider: "claude", canApply: true, prompt: "最初版本" };
  f.turns.main.push(turn);
  const raw = "@@ -1 +1 @@\r\n-蓝\r\n+绿\r\n";
  const h = text => require("node:crypto").createHash("sha256").update(text).digest("hex");
  const seen = [];
  const serve = url => {
    if (!url.startsWith("/diff?")) return f.serve(url);
    const query = new URLSearchParams(url.split("?")[1]);
    const jid = query.get("id"), path = query.get("path");
    if (!query.get("meta")) return { text: raw };
    seen.push(path);
    const scope = { pid: "p", sid: "main", jid, path };
    if (path === paths[0]) return { ...scope, revision: h(raw) };
    if (path === paths[1]) return { ...scope, revision: h(raw.replace("绿", "橙")) };
    if (path === paths[2]) return { text: raw }; // old host
    return { ...scope, path: paths[2], revision: h(raw) }; // wrong Unicode form
  };
  const first = client(serve, { androidVault: vault });
  await settle();
  await openMain(first);
  const row = (c, key) => c.$("panel").find(item => item.rowKey === key);
  for (const path of paths.slice(0, 4)) {
    findButton(first.$("turns"), "查看文件差异").fire();
    await row(first, path).fire();
    assert.match(first.$("panel").textContent, /绿/);
    first.$("close").fire();
  }
  assert.deepEqual(seen, [], "viewing a patch does not prefetch another version");
  assert.ok(!vault.work.includes("蓝") && !vault.work.includes("绿"));
  f.turns.main = [{...turn, id: "current", prompt: "候选版本" }];
  const next = client(serve, { androidVault: vault });
  await settle();
  if (!next.history.state?.sid) await openMain(next);
  const { $ } = next;
  findButton($("turns"), "查看文件差异").fire();
  await findButton($("panel"), "只看变化").fire();
  assert.match($("panel").textContent, /合并仍按整轮处理/);
  assert.deepEqual(seen.sort(), paths.slice(0,4).sort());
  assert.equal(row(next, paths[0]), undefined);
  assert.match(row(next, paths[1]).textContent, /已变化/);
  assert.equal(row(next, paths[2]), undefined);
  assert.match(row(next, paths[3]).textContent, /未能核对/);
  assert.match(row(next, paths[4]).textContent, /未查看/);
  await refresh(next);
  assert.equal(seen.length, 4, "foreground polls do not repeat file checks");
  assert.deepEqual(commandCalls(next), []);
  findButton($("panel"), "显示全部").fire();
  assert.doesNotMatch($("panel").textContent, /合并仍按整轮处理/);
  for (const path of paths) assert.ok(row(next, path));
  assert.ok(next.calls.every(call => !call.body));
});

test("review changes: even an identical patch with a writeback conflict stays visible, late reads cannot hide another round", async () => {
  const f = modern();
  const files = [{ path: "same", plus: 1, minus: 1 }];
  f.turns.main.push({ id: "job", files, provider: "claude", conflicts: ["same"], prompt: "查看", canApply: true });
  const text = "@@ -1 +1 @@\n-old\n+new\n";
  let hold, calls = 0;
  const c = client(url => {
    if (url.startsWith("/diff?")) {
      if (url.includes("meta=") && ++calls === 2) return new Promise(resolve => { hold = resolve; });
      return { text };
    }
    return f.serve(url);
  }, { code: "synthetic-review" });
  await settle();
  await openMain(c);
  const { $ } = c;
  const file = () => $("panel").find(n => n.rowKey === "same");
  findButton($("turns"), "查看文件差异").fire();
  await file().fire();
  $("panelBack").fire();
  await findButton($("panel"), "只看变化").fire();
  assert.match(file().textContent, /冲突/);
  findButton($("panel"), "显示全部").fire();
  const late = findButton($("panel"), "只看变化").fire();
  $("close").fire();
  f.turns.main = [{ id: "next", files, provider: "claude", prompt: "新的一轮" }];
  await refresh(c);
  findButton($("turns"), "查看文件差异").fire();
  hold({ text });
  await late;
  assert.ok(file());
  assert.match($("panel").textContent, /只看变化/);
  assert.deepEqual(commandCalls(c), []);
});


// M094. The Mac uses a member slot ID for assignment, a step ID to stop
// one attempt and a nested steer step ID for a promoted or direct message.
test("M094 Android reconnect confirms a late addition by slot and stops only its current step", async () => {
  const f = modern(), vault = {}, posts = [];
  const host = crewTurn({ canCancel: true, teamwork: "members" });
  const partner = host.steps[2];
  Object.assign(partner, { provider: "claude", canStop: true });
  f.index.orchestration = true;
  f.turns.main.push(host);
  let joined;
  function serve(url, body) {
    if (!body) return f.serve(url);
    posts.push({ url, body });
    if (body.action === "addMember") {
      joined = { ...partner, id: hex("8"), memberID: body.member.memberID, body: body.member.assignment };
    } else if (body.action === "cancelMember" && body.member === joined.id) {
      Object.assign(joined, { state: "stopped", canStop: false });
    }
    throw Error("response lost after acceptance");
  }
  const c = androidPage(serve, vault);
  await settle();
  await openMain(c);
  c.type("主持人的未发草稿");
  findButton(c.$("turns"), "增派成员").fire();
  fill(c, "分工（可选）", "复核脚本");
  fill(c, "工作范围（可选，每行一个）", "checks/unit");
  const dep = c.$("panel").find(el => el.type === "checkbox" && el.parent.textContent.includes("Codex"));
  dep.checked = true;
  dep.fire("change");
  const add = findButton(c.$("panel"), "加入本轮");
  add.fire();
  add.fire();
  await settle();
  assert.equal(posts.length, 1);
  const [{ url, body }] = posts;
  assert.equal(url, "/action");
  assert.equal(body.id, host.id);
  assert.equal(body.action, "addMember");
  assert.match(body.requestID, /^[a-f0-9]{32}$/);
  assert.deepEqual(body.member.dependencies, [hex("b")]);
  assert.deepEqual(body.member.writeScopes, ["checks/unit"]);
  assert.match(body.member.memberID, /^[a-f0-9]{32}$/);
  assert.notEqual(body.member.memberID, joined.id);
  c.window.fire("liny-network", { detail: false });
  host.steps.push(joined);
  const next = androidPage(serve, vault);
  await settle();
  if (next.$("thread").hidden) await openMain(next);
  assert.equal(JSON.parse(vault.work)[8].length, 0, "roster confirms the lost addition");
  const card = next.$("turns").find(n => n.className === "member-card" && n.textContent.includes("复核脚本"));
  const stop = findButton(card, "只停这位");
  stop.fire();
  stop.fire();
  next.window.fire("liny-network", { detail: false });
  await settle();
  next.window.fire("liny-network", { detail: true });
  await refresh(next);
  assert.deepEqual(posts.slice(1), [{ url: "/action", body: { id: host.id, action: "cancelMember", member: joined.id } }]);
  assert.match(next.$("turns").textContent, /已停止/);
  assert.equal(next.$("prompt").value, "主持人的未发草稿");
  findButton(next.$("turns"), "只停这位"); // the other Claude is still running
  findButton(next.$("progress"), "停止");
});

for (const direct of [true, false]) {
  test("M094 Android reconnect locates the exact nested " + (direct ? "failed guide after lookup" : "sent guide after promotion"), async () => {
    const f = modern(), vault = {}, posts = [], reads = [];
    Object.assign(f.index, { orchestration: true, receiptLookup: true });
    const text = "保留原格式", jid = hex("7");
    const host = { id: hex("a"), phase: "run", running: true, prompt: "主持人", answer: "", provider: "claude",
      steerTarget: { provider: "claude", model: "", botID: "" }, steps: [
        { id: hex("3"), kind: "steer", body: text, state: direct ? "sent" : "error" }
      ] };
    const queued = { id: jid, phase: "queued", running: true, prompt: text, answer: "", provider: "claude", promoteTo: host.id };
    f.turns.main.push(host);
    function serve(url, body) {
      if (url.startsWith("/receipt?")) {
        reads.push(url);
        return { found: true, requestID: posts[0].body.requestID, sids: ["main"], jids: [jid], hasImages: false };
      }
      if (!body) return f.serve(url);
      posts.push({ url, body });
      if (url === "/send") {
        f.turns.main.push(queued);
        return { sids: ["main"], jids: [jid] };
      }
      // Backend.Engine.add_steer consumes the queued turn. The receipt still
      // refers to that ID and the host can have several identical messages.
      f.turns.main.length = 1;
      host.steps.push({ id: jid, kind: "steer", body: text, state: direct ? "error" : "sent" });
      throw Error("response lost after acceptance");
    }
    const c = androidPage(serve, vault);
    await settle();
    await openMain(c);
    c.type(text);
    if (direct) {
      findButton(c.$("progress"), "引导本轮").fire();
    } else {
      c.window.fire("liny-network", { detail: false });
      c.$("composer").fire("submit");
      assert.equal(posts.length, 0);
      c.window.fire("liny-network", { detail: true });
      await settle();
      findButton(c.$("turns"), "立即引导").fire();
    }
    await settle();
    c.window.fire("liny-network", { detail: false });
    const restored = androidPage(serve, vault);
    await settle();
    if (restored.$("thread").hidden) await openMain(restored);
    await refresh(restored);
    assert.equal(posts[0].body.sid, "main");
    assert.equal(posts[0].body.steerTo, direct ? host.id : undefined);
    assert.equal(restored.$("dispatch").hidden, true);
    assert.equal(restored.$("prompt").value, "");
    assert.deepEqual(reads, direct ? ["/receipt?id=" + posts[0].body.requestID] : []);
    assert.deepEqual(posts.map(row => row.url), direct ? ["/compose"] : ["/send", "/action"]);
    if (!direct) assert.deepEqual(posts[1].body, { id: jid, action: "promote", steerTo: host.id });
    restored.$("back").fire();
    await settle();
    restored.$("deliveries").fire();
    const receipt = restored.$("panel");
    assert.match(receipt.textContent, direct ? /引导未送达/ : /已引导/);
    assert.ok(receipt.textContent.includes(jid), "the original receipt ID stays available");
    findButton(receipt, "查看原任务").fire();
    await settle();
    const guides = restored.$("turns").children[0].children.filter(n => n.className === "steer-note");
    assert.equal(guides[0].scrolled, undefined);
    assert.equal(guides[1].scrolled, "center");
    assert.doesNotMatch(restored.$("toast").textContent, /暂未找到/);
    assert.equal(posts.length, direct ? 1 : 2, "no write on navigation or recovery");
  });
}

test("M094 Android a last-turn delta refreshes the guide outcome without losing a previous receipt", async () => {
  const f = modern(), session = f.index.sessions[0], prefixTag = hex("e");
  const earlier = { id: hex("6"), kind: "steer", body: "同一句", state: "sent" };
  const later = { ...earlier, id: hex("7"), state: "pending" };
  f.turns.main.push(
    { id: hex("a"), phase: "done", running: false, answer: "", prompt: "前轮", steps: [earlier] },
    { id: hex("b"), phase: "run", running: true, answer: "", prompt: "本轮", steps: [later] });
  const deliveries = [earlier, later].map((step, i) => ({
    kind: "send", id: hex(String(i + 1)), jid: step.id, sid: "main", pid: "p", state: "accepted", time: 1
  }));
  const vault = { work: JSON.stringify([...Array(10).fill([]), { deliveries }]) };
  let version = 0;
  const c = androidPage(url => {
    if (!url.startsWith("/session?")) return f.serve(url);
    const turnsTag = hex(String(++version));
    const content = url.includes("knownPrefix=") ? { turnCount: 2, lastTurn: f.turns.main[1] } : { turns: f.turns.main };
    return { session, turnsTag, prefixTag, ...content };
  }, vault);
  const results = () => JSON.parse(vault.work).find(part => part.deliveries).deliveries.map(row => row.result);
  await settle();
  await openMain(c);
  assert.deepEqual(results(), ["已引导", "已受理 · 引导待确认"]);
  later.state = "error";
  await refresh(c);
  assert.match(c.calls.at(-1).url, /knownPrefix=/);
  assert.deepEqual(results(), ["已引导", "引导未送达"]);
  c.$("back").fire();
  await settle();
  c.$("deliveries").fire();
  const old = c.$("panel").children.find(row => row.textContent.includes(earlier.id));
  findButton(old, "查看原任务").fire();
  await settle();
  const note = row => row.find(n => n.className === "steer-note");
  assert.equal(note(c.$("turns").children[0]).scrolled, "center");
  assert.equal(note(c.$("turns").children[1]).scrolled, undefined);
  assert.equal(c.calls.some(r => r.body), false);
});

test("M087 home opens the earlier incomplete merge even if a later turn finished", async () => {
  const f = fixture();
  Object.assign(f.add("review"), {
    status: "已完成", attentionReason: "合并未完成", attentionID: "early", lastTurnID: "later", lastPhase: "done"
  });
  f.turns.review.push(
    { id: "early", provider: "codex", status: "合并未完成", canApply: true,
      files: [{ path: "甲/同名.txt", plus: 1, minus: 1 }], mergeError: "部分文件未能恢复" },
    { id: "later", provider: "codex", status: "已完成" }
  );
  const c = client(f.serve, { code: "fake-merge-device" });
  await settle();
  const rows = c.$("digestRows");
  assert.match(rows.textContent, /失败.*合并未完成/);
  assert.ok(c.calls.every(call => !call.url.startsWith("/session?")));
  rows.find(node => node.tag === "button").fire();
  await settle();
  assert.equal(c.history.state.sid, "review");
  assert.equal(c.$("turns").children.find(row => row.rowKey === "early").scrolled, "end");
  assert.ok(c.calls.every(call => call.url !== "/action"));
});


function interruptedSynthesisPhone(action) {
  const page = reviewPhone(action);
  const { f, author, team, lead } = page;
  team.flow = "synthesis";
  Object.assign(author, { stage: "并行", recoverable: true, issue: "收取中断", retry: undefined });
  Object.assign(f.turns.author[0], { phase: "error", recoverable: true });
  for (const peer of team.members.slice(1, 4)) {
    Object.assign(peer, { stage: "并行", phase: "done", delivered: true, running: false, status: "已完成" });
  }
  Object.assign(lead, { phase: "done", running: false, delivered: true, status: "已汇总",
    inputSIDs: team.members.slice(0, 4).map(m => m.sid), missingSIDs: [author.sid] });
  return page;
}

test("M095 Android collects an interrupted team result in place and only re-summarizes on a second tap", async () => {
  let finish;
  const { c, author, lead } = interruptedSynthesisPhone(body => {
    if (body.action === "recover") return new Promise((_, reject) => { finish = reject; });
    return { ok: true };
  });
  await settle();
  await openMain(c);
  c.type("保留汇总草稿");
  const panel = openTeamProgress(c);
  const collect = findButton(panel, "继续收取原任务");
  collect.fire();
  collect.fire();
  assert.deepEqual(commandCalls(c), [{ id: author.id, action: "recover" }]);
  assert.equal(c.history.state.sid, "main");
  Object.assign(author, { recoverable: false, phase: "done", delivered: true, issue: "", status: "已完成" });
  lead.retry = "重新汇总";
  finish(Error("lost acknowledgement"));
  await settle();
  assert.doesNotMatch(panel.textContent, /继续收取原任务/);
  assert.match(panel.textContent, /本次缺少/);
  collect.fire();
  assert.equal(commandCalls(c).length, 1);
  await findButton(panel, "重新汇总").fire();
  assert.deepEqual(commandCalls(c), [{ id: author.id, action: "recover" }, { id: lead.id, action: "retryTeam" }]);
  assert.equal(c.$("prompt").value, "保留汇总草稿");
  assert.ok(c.calls.filter(row => row.url.startsWith("/session?")).every(row => row.url.startsWith("/session?id=main&")));
});

test("M095 Android panel and original-turn recovery share the same in-flight action", async () => {
  let finish;
  const { c, f, author } = reviewPhone(() => new Promise(resolve => { finish = resolve; }));
  author.recoverable = true;
  Object.assign(f.turns.author[0], { phase: "error", recoverable: true });
  await settle();
  c.$("sessions").children.find(row => row.rowKey === author.sid).fire();
  await settle();
  const original = findButton(c.$("turns"), "继续收取原任务");
  const panel = openTeamProgress(c);
  const button = findButton(panel, "继续收取原任务");
  author.needsReply = true;
  await refresh(c);
  button.fire();
  assert.deepEqual(commandCalls(c), []);
  author.needsReply = false;
  await refresh(c);
  findButton(panel, "继续收取原任务").fire();
  original.fire();
  assert.deepEqual(commandCalls(c), [{ id: author.id, action: "recover" }]);
  assert.match(c.$("turns").textContent, /正在请求收取/);
  finish({ ok: true });
  await settle();
});

test("M095 Android invalidates an older summary control when an input changes attempt or recovers in place", async () => {
  const { c, author, team, lead } = interruptedSynthesisPhone(() => ({ ok: true }));
  // Another peer has already supplied an updated result. The same summary
  // can therefore be rerun both before and after the remaining steps change.
  const failed = team.members[1];
  Object.assign(failed, { phase: "error", status: "未完成", delivered: false, retry: "重试此步" });
  Object.assign(lead, { retry: "重新汇总", missingSIDs: [author.sid, failed.sid, team.members[2].sid] });
  await settle();
  await openMain(c);
  const panel = openTeamProgress(c);
  const before = findButton(panel, "重新汇总");
  Object.assign(author, { phase: "done", delivered: true, recoverable: false, status: "已完成" });
  await refresh(c);
  before.fire();
  assert.deepEqual(commandCalls(c), []);
  const recovered = findButton(panel, "重新汇总");
  failed.id = "peer-next-attempt";
  await refresh(c);
  recovered.fire();
  assert.deepEqual(commandCalls(c), []);
  await findButton(panel, "重新汇总").fire();
  assert.deepEqual(commandCalls(c), [{ id: lead.id, action: "retryTeam" }]);
});

// A summary may have been built from only part of the team. The historical
// inputs, current roster, this attempt's own outcome and file state can differ.
function partialSummaryPhone() {
  const f = modern();
  f.index.orchestration = true;
  const team = { id: "partial-summary", flow: "synthesis", members: [] };
  for (const [i, sid] of ["first", "second", "main"].entries()) {
    Object.assign(sid === "main" ? f.index.sessions[0] : f.add(sid), { groupID: team.id });
    const m = { sid, id: "attempt-" + sid, name: "样例成员", stage: i === 2 ? "汇总" : "并行",
      running: false, delivered: true, phase: "done", status: "已完成" };
    team.members.push(m);
  }
  const [first, second, summary] = team.members;
  Object.assign(summary, { inputSIDs: [first.sid, second.sid], missingSIDs: [first.sid], retry: "重新汇总",
    status: "已汇总 · 有 1 位成员未交付结果" });
  const c = androidPage((url, body) => {
    if (url === "/action") return { ok: true };
    const response = f.serve(url);
    if (url.startsWith("/session?")) response.team = team;
    return response;
  }, {});
  return { c, first, second, summary };
}

test("M096 Android distinguishes an empty answer from delivery, including an old partial summary", async () => {
  const { c, first, summary } = partialSummaryPhone();
  Object.assign(first, { delivered: false, retry: "重试此步" });
  Object.assign(summary, { delivered: false, retry: "重试此步" });
  await settle();
  await openMain(c);
  const panel = openTeamProgress(c);
  assert.match(c.$("progress").textContent, /1\/3 已交付/);
  assert.doesNotMatch(panel.textContent, /未交付 · 已完成|已汇总/);
  assert.equal(panel.textContent.match(/已结束 · 未交付/g)?.length, 2);
  assert.match(panel.textContent, /有 1 位成员未交付结果/);
  assert.match(panel.textContent, /本次缺少 · 并行 1/);
  Object.assign(first, { status: "已结束 · 未交付" });
  Object.assign(summary, { status: "已结束 · 未交付", notice: "有 1 位成员未交付结果" });
  await refresh(c);
  assert.doesNotMatch(panel.textContent, /未交付 · 已结束/);
  assert.deepEqual(commandCalls(c), []);
});

test("M096 Android distinguishes the summary's own failure from missing inputs after original-job recovery", async () => {
  const { c, first, second, summary } = partialSummaryPhone();
  Object.assign(summary, { delivered: false, phase: "error", status: "未完成",
    issue: "汇总服务已中断", retry: "重试此步" });
  await settle();
  await openMain(c);
  const panel = openTeamProgress(c);
  assert.match(c.$("progress").textContent, /2\/3 已交付.*汇总失败.*可重试/);
  assert.match(panel.textContent, /汇总服务已中断.*本次缺少 · 并行 1/);
  assert.doesNotMatch(panel.textContent, /并行 1失败|需核对前序/);
  for (const source of [first, second]) Object.assign(source, {
    id: "new-" + source.sid, delivered: false, phase: "cancelled", status: "已停止"
  });
  Object.assign(summary, { retry: undefined, hint: "还没有能用于汇总的结果。" });
  await refresh(c);
  assert.match(c.$("progress").textContent, /汇总需核对前序/);
  assert.doesNotMatch(panel.textContent, /重试此步/);
  assert.deepEqual(commandCalls(c), []);
});

test("M096 Android retains a member reply, an unsuccessful combined check and pending project writeback separately", async () => {
  const f = modern();
  const step = { id: hex("2"), memberID: hex("3"), kind: "subagent", provider: "codex", state: "ok",
    detail: "已改动样例", changedPaths: ["demo.txt"], mergeState: "merged", checkState: "failed" };
  f.turns.main.push({ id: hex("1"), provider: "claude", phase: "done", status: "待合并", canApply: true,
    files: [{ path: "demo.txt", plus: 1, minus: 1 }], merge: "preview", written: [], steps: [step] });
  const c = androidPage(f.serve, {});
  await settle();
  await openMain(c);
  const turns = c.$("turns");
  assert.match(turns.textContent, /待合并.*已回复.*已并入主持人副本.*联合验收未通过/);
  assert.doesNotMatch(turns.textContent, /已写回|已合并到本机|验收通过/);
  Object.assign(step, { mergeState: "unchanged", mergeDetail: "主持人副本中已包含相同内容。", checkDetail: "联合验收未通过（退出码 1）" });
  await refresh(c);
  assert.match(turns.textContent, /主持人副本中已包含相同内容.*联合验收未通过（退出码 1）/);
  assert.doesNotMatch(turns.textContent, /无改动|已写回/);
  assert.equal(turns.textContent.match(/主持人副本中已包含相同内容/g)?.length, 1);
  Object.assign(step, { mergeState: "merged", mergeDetail: "已并入主持人副本。" });
  await refresh(c);
  assert.equal(turns.textContent.match(/已并入主持人副本/g)?.length, 1);
  assert.deepEqual(commandCalls(c), []);
});

test("M096 Android does not count an empty group answer as completed in the digest", async () => {
  const f = modern();
  Object.assign(f.index.sessions[0], { status: "已结束 · 未交付 · 当时有 1 位成员未交付结果",
    lastTurnID: "empty", lastPhase: "done", unread: true, groupID: "summary" });
  const c = androidPage(f.serve, {});
  await settle();
  assert.doesNotMatch(c.$("digestRows").textContent, /完成/);
  assert.match(c.$("sessions").textContent, /未交付/);
  Object.assign(f.index.sessions[0], { status: "已汇总 · 当时有 1 位成员未交付结果", lastTurnID: "report" });
  await refresh(c);
  assert.match(c.$("digestRows").textContent, /完成/);
  assert.deepEqual(commandCalls(c), []);
});

test("M096 Android distinguishes delivered candidates from checks and actual project changes", async () => {
  const f = modern(), team = { id: "contest", flow: "competition", members: [], passed: 1 };
  f.index.orchestration = true;
  for (const [index, sid] of ["main", "peer"].entries()) {
    Object.assign(index ? f.add(sid) : f.index.sessions[0], { groupID: team.id });
    team.members.push({ sid, id: "job-" + sid, stage: "候选 " + (index + 1), name: "同名",
      phase: "done", delivered: true, running: false, status: "待合并",
      verification: { id: "check-" + sid, state: index ? "passed" : "failed", exitCode: index ? 0 : 1 } });
  }
  const c = androidPage(url => {
    const reply = f.serve(url);
    if (url.startsWith("/session?")) reply.team = team;
    return reply;
  }, {});
  await settle();
  await openMain(c);
  const panel = openTeamProgress(c);
  assert.match(panel.textContent, /2\/2 已交付.*候选 1.*待合并.*验收未通过.*候选 2.*待合并.*验收通过/);
  assert.doesNotMatch(panel.textContent, /未交付|已写回|已合并|本次缺少/);
  team.members[1].verification.exitCode = 2;
  await refresh(c);
  assert.match(panel.textContent, /候选 2.*待合并.*退出码异常/);
  assert.doesNotMatch(panel.textContent, /验收通过/);
  assert.deepEqual(commandCalls(c), []);
});

test("the inbox shortcut keeps one-tap choices in view and focuses free-form questions", async () => {
  for (const withChoices of [true, false]) {
    const f = fixture();
    addQuestion(f, withChoices ? {} : { choices: [] });
    const c = client(f.serve, { androidVault: {} });
    await settle();
    let keyboard = 0;
    const make = c.document.createElement;
    c.document.createElement = tag => {
      const item = make(tag);
      item.focus = () => { c.document.activeElement = item; };
      item.matches = () => tag === "textarea";
      return item;
    };
    c.window.LinyPhone.showShortcutKeyboard = () => { keyboard++; };
    c.window.androidShortcut("inbox");
    await settle();
    assert.equal(c.document.activeElement.tag, withChoices ? "h3" : "textarea");
    assert.equal(keyboard, withChoices ? 0 : 1);
    if (withChoices) {
      const panel = c.$("panel");
      assert.ok(findButton(panel, "第一个版本"));
      assert.equal(panel.scrollTop, 0);
      c.window.androidBack();
      findButton(c.$("questions"), "写答复").fire();
      assert.equal(c.document.activeElement.tag, "textarea");
    }
    assert.equal(c.calls.some(call => call.body), false);
  }
});

for (const [platform, options] of [["Android", { androidVault: {} }], ["Web", { code: "digest-pair" }]]) {
  test("M104 " + platform + " foreground keeps a newer review and unread marker when the same tail returns stale details", async () => {
    const f = modern(), s = Object.assign(f.index.sessions[0], {
      title: "核对修改", status: "已完成", lastTurnID: "tail", lastPhase: "done",
      attentionID: "second", attentionReason: "待合并", activeID: "", unread: false
    });
    for (const id of ["first", "second", "tail"]) {
      f.turns.main.push({ id, phase: "done", prompt: "合成任务 " + id, answer: "已执行" });
    }
    // Applying a later patch can expose an older pending review without
    // changing the last turn, timestamp, or set of IDs in the conversation.
    let opened = { ...s };
    const c = client(url => url.startsWith("/session?")
      ? { session: opened, turns: f.turns.main } : f.serve(url), options);
    await settle();
    const { $, document, window } = c;
    window.navigator.onLine = false;
    window.fire("offline");
    document.hidden = true;
    document.fire("visibilitychange");
    assert.match($("syncStamp").textContent, /离线.*上次同步/);
    const before = c.calls.length;
    s.attentionID = "first";
    s.unread = true;
    window.navigator.onLine = true;
    window.fire("online");
    await settle();
    assert.equal(c.calls.length, before);
    document.hidden = false;
    document.fire("visibilitychange");
    await settle();
    assert.equal(c.calls.filter(r => r.url.startsWith("/session?")).length, 0);
    assert.match($("digestRows").textContent, /待审.*新增/);
    assert.doesNotMatch($("syncStamp").textContent, /离线/);
    for (const mismatch of ["job", "reason", "project", "none"]) {
      if (mismatch !== "job") opened = { ...s, unread: false };
      if (mismatch === "reason") opened.attentionReason = "合并冲突";
      if (mismatch === "project") opened.pid = "other-project";
      $("digestRows").children.find(row => row.dataset.lane === "待审").fire();
      await settle();
      assert.equal(c.history.state.sid, s.id);
      c.history.back();
      // Check the cached home before the next /state can overwrite it.
      const row = $("sessions").children.find(row => row.rowKey === s.id);
      assert.deepEqual([$("digestRows").textContent.includes("新增"), row.getAttribute("aria-label").includes("未读")],
        [mismatch !== "none", mismatch !== "none"], mismatch);
      if (mismatch === "none") s.unread = false;
      await settle();
    }
    await refresh(c);
    assert.doesNotMatch(c.$("digestRows").textContent, /新增/);
    assert.ok(c.calls.every(r => r.url === "/pair" || !r.body));
    assert.equal(c.calls.filter(r => r.url.startsWith("/session?")).length, 4);
  });
}

for (const mixed of [false, true]) {
  test("M103 Android reminder refuses another project reusing all IDs, mixed=" + mixed, async () => {
    const f = modern();
    f.index.projects.push({ id: "other", name: "同名项目" });
    const original = f.index.sessions[0];
    const goal = original.goal = { id: "shared", round: 2, state: "active" };
    f.turns.main.push({ id: "shared-job", provider: "codex", goal });
    const c = client(url => {
      const reply = f.serve(url);
      if (mixed && reply.session) return { ...reply, session: { ...reply.session, pid: "other" } };
      return reply;
    }, { androidVault: {} });
    await settle();
    goal.state = "waiting";
    await refresh(c);
    const button = findButton(c.$("goalAlerts"), "目标等待答复，进入 main");
    if (!mixed) original.pid = "other";
    button.fire();
    await settle();
    assert.match(c.$("toast").textContent, /目标.*项目.*更新/);
    assert.equal(c.$("home").hidden, false);
    assert.equal(c.$("turns").childElementCount, 0);
    assert.equal(c.calls.filter(r => r.url.startsWith("/session?")).length, 1);
    assert.ok(c.calls.every(r => !r.body));
    button.fire();
    await settle();
    assert.equal(c.calls.filter(r => r.url.startsWith("/session?")).length, 1);
  });
}


test("M105: a home question opens its own answer sheet without reading the session, then advances", async () => {
  for (const options of [{ androidVault: {} }, { code: "synthetic-digest" }]) {
    const f = modern();
    const first = addQuestion(f, { sid: "first", jid: "j1", member: "甲", choices: [] });
    const second = addQuestion(f, { sid: "second", jid: "j2", member: "乙", kind: "approval",
      acceptsText: false, choices: [{ id: "once", label: "仅本次" }] });
    f.index.sessions.forEach(s => { s.unread = true; });
    const c = client((url, body) => url === "/answer" ? resolveQuestion(f, body) : f.serve(url), options);
    await settle();
    const { $ } = c, panel = $("panel"), rows = $("digestRows");
    const row = member => rows.children.find(b => b.textContent.includes(member));
    $("toggleQuestions").fire();
    c.type("首页留稿");
    row(first.member).fire();
    await settle();
    assert.deepEqual(c.calls.filter(r => r.url.startsWith("/session?")).map(r => r.url), []);
    assert.equal($("sheet").open, true);
    assert.equal(row(first.member).getAttribute("aria-haspopup"), "dialog");
    assert.match(row(first.member).textContent, /答复/);
    assert.match(row(second.member).textContent, /查看/);
    assert.match(panel.textContent, /甲/);
    assert.deepEqual(answerCalls(c), []);
    const editor = writeAnswer(c, "仅答复甲");
    row(second.member).fire(); // A second tap from the background must not replace the active editor.
    assert.equal(panel.find(n => n.tag === "textarea"), editor);
    findButton(panel, "发送答复").fire();
    await settle();
    assert.match(panel.textContent, /乙/);
    assert.equal(panel.find(n => n.tag === "textarea"), undefined);
    assert.deepEqual(answerCalls(c).map(({ requestID, ...body }) => body),
      [{ jid: first.jid, id: first.id, answer: "仅答复甲" }]);
    assert.ok(c.calls.every(r => !r.url.startsWith("/session?")));
    findButton(panel, "查看原对话").fire();
    await settle();
    assert.equal(c.history.state.sid, second.sid);
    assert.ok(c.calls.some(r => r.url.startsWith("/session?id=second")));
    $("back").fire();
    await settle();
    assert.equal($("prompt").value, "首页留稿");
    assert.match(panel.textContent, /乙/);
    assert.equal(answerCalls(c).length, 1);
  }
});

test("M105: an offline digest answer stays in its draft and a retired card cannot reopen", async () => {
  const f = modern(), q = addQuestion(f), c = client(f.serve, { androidVault: {} });
  await settle();
  c.window.navigator.onLine = false;
  c.window.fire("offline");
  const { $ } = c, row = $("digestRows").children[0];
  row.fire();
  assert.equal($("sheet").open, true);
  writeAnswer(c, "下电梯再发");
  assert.equal(c.window.androidBack(), true);
  row.fire();
  assert.equal($("panel").find(n => n.tag === "textarea").value, "下电梯再发");
  assert.equal(c.window.androidBack(), true);
  resolveQuestion(f, q);
  c.window.navigator.onLine = true;
  await refresh(c);
  row.fire();
  assert.equal($("sheet").open, false);
  assert.match($("savedAnswers").textContent, /下电梯再发/);
  assert.ok(c.calls.every(r => r.url === "/state"));
});

test("M105: an older host with only a waiting status still opens the original conversation", async () => {
  const f = fixture();
  Object.assign(f.add("legacy"), { status: "等待答复" });
  const c = client(f.serve, { code: "synthetic-digest" });
  await settle();
  c.$("digestRows").children[0].fire();
  await settle();
  assert.equal(c.history.state.sid, "legacy");
  assert.ok(c.calls.some(r => r.url.startsWith("/session?id=legacy")));
  assert.deepEqual(answerCalls(c), []);
});


for (const android of [false, true]) {
  for (const lookup of [false, true]) {
    test("M108 " + (android ? "Android" : "web") + " distinguishes receipt checks from resubmission after offline startup on " +
      (lookup ? "lookup hosts" : "legacy hosts"), async () => {
      const f = fixture(), vault = {}, posts = [], reads = [], jobs = new Map();
      if (lookup) f.index.receiptLookup = true;
      let offline = false;
      const serve = (url, body) => {
        if (offline) return { statusCode: 503, error: "模拟断网" };
        if (url === "/send") {
          posts.push(body);
          // Legacy accepted the first POST. A newer host never got it.
          if (lookup && posts.length === 1) throw Error("lost request");
          if (!jobs.has(body.requestID)) {
            const sid = f.add("task-" + jobs.size).id;
            jobs.set(body.requestID, { sids: [sid], jids: ["job-" + jobs.size] });
          }
          if (posts.length === 1) throw Error("lost reply");
          return jobs.get(body.requestID);
        }
        if (url.startsWith("/receipt?")) {
          reads.push(url);
          return { found: false, requestID: posts[0].requestID };
        }
        return f.serve(url);
      };
      const first = android ? androidPage(serve, vault) : client(serve, { code: "test-pair" });
      await settle();
      first.type("只核实这一条");
      first.$("composer").fire("submit");
      await settle();
      offline = true;
      const next = android ? androidPage(serve, vault) : client(serve, { tab: first.tab, local: first.local });
      await settle();
      const panel = next.$("panel");
      assert.equal(next.$("deliveries").hidden, false);
      next.$("deliveries").fire();
      assert.match(panel.textContent, /等待电脑确认/);
      assert.doesNotMatch(panel.textContent, /电脑暂不支持|只查询，不会补发/);
      assert.match(panel.textContent, /如果电脑支持.*自动查询回执/);
      assert.match(next.$("welcomeBody").textContent, /不会重复发送.*发送记录/);
      assert.doesNotMatch(next.$("welcomeBody").textContent, /恢复连接后按原编号核对/);
      assert.equal(posts.length, 1);
      offline = false;
      await refresh(next);
      const query = "/receipt?id=" + posts[0].requestID;
      assert.deepEqual(reads, lookup ? [query] : []);
      if (lookup) {
        assert.match(panel.textContent, /只查询，不会补发/);
        findButton(panel, "核对回执").fire();
        await settle();
        assert.deepEqual(reads, [query, query]);
      } else {
        assert.match(panel.textContent, /电脑暂不支持单独查询回执/);
        assert.doesNotMatch(panel.textContent, /核对回执/);
      }
      assert.equal(posts.length, 1);
      findButton(panel, "按原编号重试").fire();
      await settle();
      assert.deepEqual(posts, [posts[0], posts[0]]);
      assert.equal(jobs.size, 1);
      assert.equal(next.history.state.sid, "task-0");
      assert.deepEqual(next.errors, []);
    });
  }
}


test("Android answer Back commits the focused IME value before retiring the sheet, even on a second Back", async () => {
  for (const legacy of [false, true]) {
    const f = fixture(), q = addQuestion(f), androidVault = {};
    const c = client(f.serve, { legacy, androidVault, screen: { width: 390, height: 751 } });
    await settle();
    const field = openReply(c, q);
    c.document.activeElement = field;
    field.fire("compositionstart");
    writeAnswer(c, "第一段\n最后一个zi");
    Object.assign(c.window, { innerWidth: 781, innerHeight: 164 });
    Object.assign(c.window.visualViewport, { width: 781, height: 164 });
    c.window.fire("resize", { type: "resize" });
    assert.ok(c.$("shell").classList.contains("short"));
    // The IME finalizes the value synchronously at blur. Its input and
    // compositionend arrive only after the next system Back invocation.
    field.blur = () => {
      field.value = "第一段\n最后一个字";
      field.selectionStart = field.selectionEnd = field.value.length;
      c.document.activeElement = null;
    };
    const panel = c.$("panel"), replace = panel.replaceChildren.bind(panel);
    panel.replaceChildren = (...items) => {
      if (c.document.activeElement === field) field.blur();
      replace(...items);
    };
    assert.equal(c.window.androidBack(), true);
    assert.equal(c.$("sheet").open, false);
    assert.equal(c.window.androidBack(), false);
    field.fire("compositionend");
    field.fire("input");
    const after = client(f.serve, { legacy, androidVault });
    await settle();
    assert.equal(openReply(after, q, "继续答复").value, "第一段\n最后一个字");
    assert.deepEqual([...c.calls, ...after.calls].filter(row => row.body), []);
  }
});

test("Android answer Back preserves the pending last character only for its own deferred question", async () => {
  const f = fixture(), first = addQuestion(f), second = addQuestion(f, { jid: "job-B", sid: "b" });
  const device = androidDraftDevice(f);
  const before = await device.open();
  before.$("shade").click = () => before.$("shade").fire();
  const old = openReply(before, first);
  writeAnswer(before, "第一份");
  old.value += "甲";
  findButton(before.$("panel"), "稍后处理").fire();
  const next = writeAnswer(before, "第二份");
  assert.notEqual(old, next);
  old.value += "迟到";
  old.fire("input");
  next.value += "乙";
  assert.equal(before.window.androidBack(), true);
  androidHide(before);
  const after = await device.open();
  assert.equal(openReply(after, first, "继续答复").value, "第一份甲");
  after.$("close").fire();
  assert.equal(openReply(after, second, "继续答复").value, "第二份乙");
  assert.deepEqual(device.posts, []);
});

test("Android answer Back and background capture the latest edit without resurrecting an erased reply", async () => {
  const f = fixture(), q = addQuestion(f), device = androidDraftDevice(f);
  const before = await device.open();
  const field = openReply(before, q);
  writeAnswer(before, "只保留");
  field.value += "新稿";
  androidHide(before);
  const resumed = await device.open();
  const restored = openReply(resumed, q, "继续答复");
  assert.equal(restored.value, "只保留新稿");
  restored.value = "";
  resumed.$("close").fire();
  androidHide(resumed);
  const after = await device.open();
  assert.equal(openReply(after, q).value, "");
  assert.deepEqual(device.posts, []);
});

test("Android answer Back never restores an acknowledged draft or commits a late edit from a read-only field", async () => {
  const f = fixture(), q = addQuestion(f), androidVault = {};
  let resolve;
  const before = client((url, body) => url === "/answer"
    ? new Promise(done => { resolve = () => done(resolveQuestion(f, body)); }) : f.serve(url), { androidVault });
  await settle();
  const input = openReply(before, q);
  writeAnswer(before, "已确定");
  findButton(before.$("panel"), "发送答复").fire();
  assert.equal(input.readOnly, true);
  input.value = "失效编辑器";
  assert.equal(before.window.androidBack(), true);
  resolve();
  await settle();
  androidHide(before);
  const after = client(f.serve, { androidVault });
  await settle();
  assert.equal(after.$("answerRecovery").hidden, true);
  assert.equal(JSON.parse(androidVault.work)[5].length, 0);
  assert.deepEqual([...answerCalls(before), ...answerCalls(after)].map(x => x.answer), ["已确定"]);
});

test("Android answer Back leaves the sheet intact on resize and keeps the answer action above a large keyboard", async () => {
  const f = fixture(), q = addQuestion(f);
  addQuestion(f, { jid: "job-B", sid: "b" });
  const c = client(f.serve, { androidVault: {}, screen: { width: 393, height: 751 } });
  await settle();
  const field = openReply(c, q), panel = c.$("panel"), buttons = panel.lastChild;
  writeAnswer(c, "不发送");
  assert.ok(findButton(buttons, "稍后处理"));
  assert.ok(findButton(buttons, "发送答复"));
  c.document.activeElement = field;
  field.matches = () => true;
  field.classList.toggle("ask-input", true);
  field.nextElementSibling = buttons;
  // Approximate pre-fix 1.6x answer bounds at 440 dpi. Both heights shrink
  // under adjustResize. The field fits but the action would be partly cut.
  panel.getBoundingClientRect = () => ({ top: 124, bottom: 502 });
  field.getBoundingClientRect = () => ({ top: 325 - panel.scrollTop, bottom: 463 - panel.scrollTop });
  buttons.getBoundingClientRect = () => ({ top: 474 - panel.scrollTop, bottom: 525 - panel.scrollTop });
  c.window.innerHeight = c.window.visualViewport.height = 502;
  c.window.fire("resize", { type: "resize" });
  assert.ok(c.$("shell").classList.contains("keyboard"));
  assert.equal(panel.scrollTop, 23);
  c.window.visualViewport.fire("resize", { type: "resize" });
  assert.equal(panel.scrollTop, 23);
  // In a short landscape viewport, prefer the editable line when both cannot fit.
  panel.scrollTop = 0;
  panel.getBoundingClientRect = () => ({ top: 52, bottom: 164 });
  field.getBoundingClientRect = () => ({ top: 115, bottom: 183 });
  buttons.getBoundingClientRect = () => ({ top: 189, bottom: 240 });
  Object.assign(c.window, { innerWidth: 781, innerHeight: 164 });
  Object.assign(c.window.visualViewport, { width: 781, height: 164 });
  c.window.fire("resize", { type: "resize" });
  assert.equal(panel.scrollTop, 19);
  assert.equal(c.$("sheet").open, true);
  assert.equal(c.window.androidBack(), true);
  assert.equal(openReply(c, q, "继续答复").value, "不发送");
  assert.deepEqual(answerCalls(c), []);
});

function longPhoneClient(f, touch = false) {
  const c = client(f.serve, { android(context) {
    const program = androidRuntime(context, {});
    context.window.LinyPhone.touchExploration = () => touch;
    const doc = context.document, make = doc.createElement;
    const frame = doc.getElementById("main");
    Object.assign(frame, { clientHeight: 560, scrollHeight: f.turns.main.length * 200,
      getBoundingClientRect: () => ({ top: 0, height: 560, bottom: 560 }) });
    doc.createElement = tag => {
      const node = make(tag);
      if (tag !== "article") return node;
      Object.defineProperty(node, "parentNode", { get: () => node.parent });
      node.querySelectorAll = () => [];
      node.getBoundingClientRect = () => {
        const top = Number(node.rowKey) * 200 - frame.scrollTop;
        return { top, height: 200, bottom: top + 200 };
      };
      node.scrollIntoView = () => { frame.scrollTop = Number(node.rowKey) * 200; };
      return node;
    };
    return program;
  } });
  return c;
}

test("Android long thread search visits distant turns, copies unmodified source, and keeps the original reading line", async () => {
  const f = modern();
  const turns = f.turns.main = Array.from({ length: 500 }, (_, i) =>
    ({ id: String(i), provider: "codex", prompt: "页 " + i, answer: "行 " + i }));
  turns[4].prompt = "头一条 **针尖**";
  turns[4].answer = "## 片段\r\n\r\n**针尖** \t\r\n```js\r\nconst n = 1;\r\n```\r\n";
  turns[90].answer = "";
  turns[90].steps = [{ kind: "text", body: "别的步骤" }, { kind: "text", body: "第二段针尖" }];
  turns[246].files = [{ path: "目录/针尖.swift", plus: 1, minus: 2 }];
  const c = longPhoneClient(f);
  await settle();
  await openMain(c);
  const { $, window } = c;
  const cells = () => $("turns").children;
  const input = $("turnQuery"), copy = $("turnCopy");
  const copied = [];
  window.navigator.clipboard = { writeText: async value => { copied.push(value); } };
  assert.equal(cells().length, 500);
  assert.equal(cells()[4].childElementCount, 0);
  $("main").scrollTop = 340 * 200 + 19;
  $("main").fire("scroll");
  assert.match(cells()[340].textContent, /行 340/);
  $("findTurn").fire();
  input.value = "针尖";
  input.fire("input");
  for (let i = 0; i < 4; i++) {
    assert.equal($("turnCount").textContent, (i+1) + "/4");
    await copy.fire();
    if (i !== 3) $("turnNext").fire();
  }
  assert.deepEqual(copied, [turns[4].prompt, turns[4].answer, turns[90].steps[1].body, turns[246].files[0].path]);
  $("turnNext").fire();
  await copy.fire();
  assert.equal(copied.at(-1), turns[4].prompt);
  turns.at(-1).answer = "继续输出";
  await refresh(c);
  $("turnClose").fire();
  assert.equal($("main").scrollTop, 68019);
  assert.equal(copy.hidden, true);
  $("main").fire("scroll");
  assert.match(cells()[340].textContent, /行 340/);
  assert.equal(cells()[4].childElementCount, 0);
  assert.ok(cells().filter(r => !r.deferred).length < 40);
  assert.deepEqual(c.errors, []);
});

test("Android touch exploration gets every reply even if enabled while reading", async () => {
  const f = modern();
  f.turns.main = Array.from({ length: 230 }, (_, i) =>
    ({ id: String(i), provider: "codex", prompt: "问题", answer: "正文 " + i }));
  for (const start of [true, false]) {
    const c = longPhoneClient(f, start);
    await settle();
    await openMain(c);
    if (!start) {
      assert.ok(c.$("turns").children.some(row => row.deferred));
      c.window.LinyPhone.touchExploration = () => true;
      c.window.fire("liny-exploration");
    }
    c.$("turns").children.forEach((row, i) => assert.ok(row.textContent.includes("正文 " + i)));
    assert.deepEqual(c.errors, []);
  }
});

test("search copy honors the last clipboard response and ignores a closed result", async () => {
  const f = modern();
  f.turns.main.push({ id: "old", provider: "codex", prompt: "问题", answer: "保留\r\n原文  " });
  const c = client(f.serve, { code: "clipboard-response" });
  await settle();
  await openMain(c);
  const { $, window } = c;
  $("findTurn").fire();
  $("turnQuery").value = "原文";
  $("turnQuery").fire("input");
  const writes = [];
  let resolve;
  window.navigator.clipboard = { writeText: text => {
    writes.push(text);
    if (writes.length === 1) return new Promise(r => { resolve = r; });
    return Promise.reject(new Error("clipboard denied"));
  }};
  const slow = $("turnCopy").fire();
  await $("turnCopy").fire();
  resolve();
  await slow;
  assert.match($("toast").textContent, /未能复制/);
  $("turnClose").fire();
  await $("turnCopy").fire();
  assert.deepEqual(writes, [f.turns.main[0].answer, f.turns.main[0].answer]);
});

test("Android uses a write-only clipboard on WebViews without navigator.clipboard and reports failure", async () => {
  const f = modern(), source = "正文  \r\n\t第二行", written = [];
  f.turns.main.push({ id: "source", prompt: "查找", answer: source, provider: "codex" });
  const c = client(f.serve, { androidVault: {} });
  await settle();
  await openMain(c);
  c.window.LinyPhone.copyText = text => { written.push(text); return true; };
  c.$("findTurn").fire();
  c.$("turnQuery").value = "第二行";
  c.$("turnQuery").fire("input");
  await c.$("turnCopy").fire();
  assert.deepEqual(written, [source]);
  assert.match(c.$("toast").textContent, /已复制/);
  c.window.LinyPhone.copyText = () => false;
  await c.$("turnCopy").fire();
  assert.match(c.$("toast").textContent, /未能复制/);
});

test("M113 Android foreground refresh shows the next question while the old receipt is pending", async () => {
  const f = fixture(), receipt = Promise.withResolvers(), state = Promise.withResolvers();
  f.index.receiptLookup = true;
  let id, reads = 0, waitForState = false;
  // Cross a clock minute while remaining inside the first 5 s backoff.
  let now = new Date(2026, 0, 1, 12, 34, 59).getTime();
  const c = client((url, body) => {
    if (url === "/send") {
      id = body.requestID;
      return { statusCode: 503, error: "未收到回执" };
    }
    if (url.startsWith("/receipt?")) {
      assert.equal(url, "/receipt?id=" + id);
      if (++reads === 1) return { requestID: id, found: false };
      return receipt.promise;
    }
    if (waitForState && url === "/state") return state.promise;
    return f.serve(url);
  }, { boot(context) {
    context.Date = class extends Date {
      constructor(...args) { super(...(args.length ? args : [now])); }
      static now() { return now; }
    };
    return androidRuntime(context, {});
  } });
  await settle();
  c.type("帮我检查间距");
  c.$("composer").fire("submit");
  await settle();
  await refresh(c);
  await refresh(c);
  assert.equal(reads, 1, "ordinary refresh honors the negative receipt backoff");
  const stamp = c.$("syncStamp").textContent;
  assert.match(stamp, /12:34/);
  const start = c.calls.length;
  c.document.hidden = true;
  c.document.fire("visibilitychange");
  await settle();
  assert.equal(c.calls.length, start);
  const q = addQuestion(f);
  now += 2000;
  waitForState = true;
  c.document.hidden = false;
  c.document.fire("visibilitychange");
  await settle();
  assert.deepEqual(c.calls.slice(start).map(r => r.url), ["/state"]);
  assert.equal(c.$("syncStamp").textContent, stamp);
  assert.doesNotMatch(c.$("questions").textContent, new RegExp(q.title));
  state.resolve(f.index);
  await settle();
  assert.deepEqual(c.calls.slice(start).map(r => r.url), ["/state", "/receipt?id=" + id]);
  assert.match(c.$("syncStamp").textContent, /12:35/);
  assert.match(c.$("questions").textContent, new RegExp(q.title));
  const editor = openReply(c, q);
  assert.equal(editor.readOnly, false);
  writeAnswer(c, "未发的新回复");
  receipt.resolve({ requestID: id, found: false });
  await settle();
  assert.equal(editor.value, "未发的新回复");
  assert.equal(c.calls.filter(r => r.body).length, 1, "no automatic resubmission or answer");
  assert.equal(c.calls.some(r => r.url.startsWith("/session?")), false);
});

test("Fleet keeps same-ID conversations, drafts, receipt owners and unread state on their own computers", async () => {
  const first = fixture(), second = fixture();
  first.add("same").unread = true;
  second.add("same").running = true;
  second.add("answer").attentionReason = "等我回答";
  const delayed = [];
  let c, offline = false, hold = false;
  c = client((url, body) => {
    const a = c.calls.at(-1).auth === "Bearer first-device";
    if (url === "/pair") return { token: "second-device" };
    if (a && offline) throw Error("offline");
    if (url === "/send" && a) return new Promise(resolve => delayed.push(resolve));
    if (url.startsWith("/receipt?")) {
      assert.equal(a, true);
      return { pending: true };
    }
    if (a && hold && url === "/state") return new Promise(resolve => delayed.push(resolve));
    return (a ? first : second).serve(url);
  }, { local: memory([["minicode.token", "first-device"]]), initial: { sid: "same" } });
  await settle();
  c.type("电脑一的草稿");
  c.location.hash = "#pair=second";
  c.window.fire("hashchange");
  await settle();
  const panel = c.$("panel");
  const show = async () => { c.$("computers").fire(); await settle(); };
  const row = name => panel.find(n => n.className === "row computer-task" && n.textContent.startsWith("same" + name));
  await show();
  assert.match(panel.textContent, /待处理 · 1.*运行中 · 1.*完成 · 1/);
  assert.match(row("电脑 1").textContent, /未读/);
  assert.doesNotMatch(row("电脑 2").textContent, /未读/);
  assert.equal(c.calls.filter(x => x.url.startsWith("/session?")).length, 1);
  findButton(panel, "只看这台").fire();
  await settle();
  assert.ok(row("电脑 1"));
  assert.ok(!row("电脑 2"));
  findButton(panel, "备注").fire();
  panel.find(n => n.tag === "input").value = "客厅";
  findButton(panel, "保存").fire();
  await settle();
  assert.ok(row("客厅"));
  findButton(panel, "查看全部").fire();
  await settle();
  row("电脑 2").fire();
  await settle();
  assert.equal(c.$("prompt").value, "");
  c.type("电脑二的草稿");
  c.$("back").fire();
  await settle();
  offline = true;
  await show();
  assert.match(panel.textContent, /离线/);
  assert.ok(row("电脑 2"));
  offline = false;
  findButton(panel, "刷新").fire();
  await settle();
  row("客厅").fire();
  await settle();
  assert.equal(c.$("prompt").value, "电脑一的草稿");
  assert.equal(c.calls.at(-1).auth, "Bearer first-device");
  c.$("composer").fire("submit");
  c.$("back").fire();
  await settle();
  await show();
  row("电脑 2").fire();
  await settle();
  delayed.shift()({ sids: ["same"], jids: ["late"] });
  await settle();
  assert.equal(c.$("prompt").value, "电脑二的草稿");
  assert.doesNotMatch(c.tab.getItem("minicode.work"), /电脑一的草稿|late/);
  c.$("back").fire();
  await settle();
  hold = true;
  await show();
  row("电脑 2").fire();
  delayed.shift()(first.index);
  await settle();
  assert.equal(c.$("sheet").open, false);
  assert.equal(c.calls.at(-1).auth, "Bearer second-device");
  assert.equal(c.$("prompt").value, "电脑二的草稿");
});

test("phone shows planned overlap and adjusts scopes without replacing the original split", async () => {
  const f = modern();
  const t = { id: hex("a"), prompt: "拆分", answer: "分工", provider: "claude", running: false,
    teamProposal: { members: [{ provider: "codex", enabled: true }, { provider: "codex", enabled: true }],
      writePlan: "预计重叠 · src/test", scopePlan: [
        { writeScopes: ["./src"], dependencies: [] }, { writeScopes: ["Src//test"], dependencies: [] }] } };
  f.turns.main.push(t);
  const c = client((url, body) => url === "/action" ? { ok: true } : f.serve(url), { code: "test-pair" });
  await settle();
  await openMain(c);
  assert.match(c.$("turns").textContent, /预计重叠/);
  findButton(c.$("turns"), "调整范围与顺序").fire();
  assert.match(c.$("panel").textContent, /预计重叠/);
  fill(c, "2 · Codex", "tests");
  assert.doesNotMatch(c.$("panel").textContent, /预计重叠/);
  findButton(c.$("panel"), "按调整后的分工开始").fire();
  await settle();
  const [body] = commandCalls(c);
  assert.equal(body.action, "startTeam");
  assert.equal(body.scopePlan[1].writeScopes[0], "tests");
});

test("phone shows affected attempts and sends revision against the exact candidate", async () => {
  const { c, team } = reviewPhone(() => ({ ok: true }));
  const peer = team.members[1];
  Object.assign(peer, { planStage: 2, executionHost: "示例主机", changedFiles: ["test.txt"], affectedBy: ["前序 A"],
    canRevise: true, revisionTargets: ["codex"], revisionCheckID: "check-b", attempt: 2, revisionNotes: ["修正示例行"] });
  await settle();
  await openMain(c);
  const panel = openTeamProgress(c);
  assert.match(panel.textContent, /阶段 2.*第 2 次.*示例主机.*受影响.*前序 A.*test\.txt/);
  findButton(panel, "仅重测").fire();
  await settle();
  assert.deepEqual(commandCalls(c)[0], { id: peer.id, action: "retestDelivery", checkID: "check-b" });
  const note = panel.find(n => n.type === "checkbox");
  note.checked = true;
  note.fire("change");
  fill(c, "需要修正的问题", "修复指定版本");
  findButton(panel, "发送续改").fire();
  await settle();
  const body = commandCalls(c)[1];
  assert.deepEqual(body, { id: peer.id, action: "reviseDelivery", requestID: body.requestID,
    checkID: "check-b", handoff: "", text: "修复指定版本", notes: ["修正示例行"] });
});

test("Fleet routes the selected Codex account with its own same-ID draft after a round trip", async () => {
  const f = modern();
  Object.assign(f.index.sessions[0], { provider: "codex", model: "selected", codexAccount: "default" });
  Object.assign(f.index.providers[1], { defaultAccount: "default",
    accounts: [{ id: "default", title: "主账号" }, { id: "work", title: "工作" }] });
  const c = client((url, body) => {
    if (url === "/pair" && body.code === "extra") return { token: "extra-host" };
    if (url === "/send") return { sids: ["main"] };
    return f.serve(url);
  }, { code: "first" });
  await settle();
  await openMain(c);
  c.$("settings").fire();
  phoneSetting(c.$, "账号", "work");
  c.$("close").fire();
  c.type("主机一选择工作账号");
  c.location.hash = "#pair=extra";
  c.window.fire("hashchange");
  await settle();
  await openMain(c);
  c.$("settings").fire();
  assert.equal(phoneSetting(c.$, "账号").value, "default");
  c.$("close").fire();
  c.type("主机二选择主账号");
  c.$("composer").fire("submit");
  await settle();
  c.$("back").fire();
  await settle();
  c.$("computers").fire();
  await settle();
  c.$("panel").find(node => node.className === "row computer-task" && node.textContent.includes("电脑 1")).fire();
  await settle();
  assert.equal(c.$("prompt").value, "主机一选择工作账号");
  c.$("settings").fire();
  assert.equal(phoneSetting(c.$, "账号").value, "work");
  c.$("close").fire();
  c.$("composer").fire("submit");
  await settle();
  assert.deepEqual(c.calls.filter(x => x.url === "/send").map(x => [x.auth, x.body.targets[0].codexAccount]), [
    ["Bearer extra-host", "default"], ["Bearer test-device", "work"]
  ]);
});

test("Fleet Android packaged bridge lists peer tasks with native opaque keys and switches through the vault", async () => {
  const f = modern(), selected = [], renamed = [];
  const c = client(url => url.startsWith("/computer/") ? f.index : f.serve(url), {
    android: context => {
      const source = androidHomeScript(context, {});
      Object.assign(context.window.LinyPhone, {
        computers: () => JSON.stringify([{ id: "first", active: true }, { id: "second", alias: "桌面乙" }]),
        selectComputer: (key, sid) => { selected.push([key, sid]); return true; },
        renameComputer: (key, alias) => { renamed.push([key, alias]); return true; }
      });
      return source;
    }
  });
  await settle();
  c.$("computers").fire();
  await settle();
  const panel = c.$("panel");
  assert.match(panel.textContent, /桌面乙/);
  assert.ok(c.calls.some(x => x.url === "/computer/second"));
  assert.ok(c.calls.every(x => !x.auth && !x.url.startsWith("/session")));
  findButton(panel, "备注").fire();
  panel.find(n => n.tag === "input").value = "桌面甲";
  findButton(panel, "保存").fire();
  await settle();
  panel.find(node => node.className === "row computer-task" && node.textContent.includes("桌面乙")).fire();
  assert.deepEqual(renamed, [["first", "桌面甲"]]);
  assert.deepEqual(selected, [["second", "main"]]);
  assert.equal(c.local.getItem("minicode.computers"), null);
});

test("Fleet keeps answer drafts under their pairing after one computer revokes access", async () => {
  const f = fixture();
  addQuestion(f);
  const c = client((url, body) => {
    if (url === "/pair" && body.code === "extra") return { token: "extra-host" };
    if (url === "/revoke" || url === "/answer") return { ok: true };
    return f.serve(url);
  }, { code: "first" });
  await settle();
  const { $ } = c;
  findButton($("questions"), "写答复").fire();
  writeAnswer(c, "只答第一台");
  $("close").fire();
  c.location.hash = "#pair=extra";
  c.window.fire("hashchange");
  await settle();
  findButton($("questions"), "写答复").fire();
  assert.equal($("panel").find(n => n.tag === "textarea").value, "");
  writeAnswer(c, "只答第二台");
  $("close").fire();
  $("connection").fire();
  await findButton($("panel"), "断开本机配对").fire();
  assert.equal(c.local.getItem("minicode.token"), null);
  assert.doesNotMatch(c.local.getItem("minicode.computers"), /extra-host/);
  assert.equal($("otherComputers").hidden, false);
  $("otherComputers").fire();
  await settle();
  $("panel").find(n => n.className === "row" && n.textContent.includes("电脑 1")).fire();
  await settle();
  findButton($("questions"), "继续答复").fire();
  assert.equal($("panel").find(n => n.tag === "textarea").value, "只答第一台");
  findButton($("panel"), "发送答复").fire();
  await settle();
  const calls = c.calls.filter(r => r.url === "/answer");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].auth, "Bearer test-device");
  assert.equal(calls[0].body.answer, "只答第一台");
});
