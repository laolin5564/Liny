(() => {
  "use strict";

  // Only this boundary handles pairing material and authorization headers.
  function readPairingCode() {
    const code = new URLSearchParams(location.hash.slice(1)).get("pair");
    if (location.hash || location.search) history.replaceState(null, "", "/");
    return code;
  }
  let pairing = readPairingCode();

  const storage = {
    get(area, key) {
      try { return window[area].getItem("minicode." + key); } catch { return null; }
    },
    put(area, key, value) {
      try {
        if (value == null) window[area].removeItem("minicode." + key);
        else window[area].setItem("minicode." + key, value);
        return true;
      } catch { return false; }
    }
  };

  const requestID = () => Array.from(crypto.getRandomValues(new Uint8Array(16)),
    byte => byte.toString(16).padStart(2, "0")).join("");

  class RequestError extends Error {
    constructor(message, status = 0) {
      super(message);
      this.status = status;
    }
    get transient() { return !this.status || this.status >= 500 || [408, 429].includes(this.status); }
  }

  const api = (() => {
    let token = storage.get("localStorage", "token");
    let generation = 0;
    // iOS can reuse the current Safari tab for a second scanned QR code.
    window.addEventListener("hashchange", () => {
      const next = readPairingCode();
      if (!next) return;
      generation++;
      unpaired();
      pairing = next;
      needsScan = false;
      wake();
    });
    window.addEventListener("storage", event => {
      if (event.key !== "minicode.token" || event.newValue === token) return;
      generation++;
      token = event.newValue;
      storage.put("sessionStorage", "work", null);
      unpaired();
      if (token) { needsScan = false; wake(); }
    });
    function replace(value) {
      generation++;
      token = value;
      storage.put("sessionStorage", "work", null);
      return storage.put("localStorage", "token", value);
    }
    async function request(path, body, signal) {
      const epoch = generation;
      const headers = { Accept: "application/json" };
      if (path !== "/pair") {
        if (!token) throw new RequestError("请重新扫码配对。", 401);
        headers.Authorization = "Bearer " + token;
      }
      const options = { method: "GET", headers, credentials: "omit", cache: "no-store", referrerPolicy: "no-referrer" };
      if (signal) options.signal = signal;
      if (body !== undefined) {
        headers["Content-Type"] = "application/json";
        options.method = "POST";
        options.body = JSON.stringify(body);
      }
      let response;
      try {
        response = await window.miniRequest(path, options);
      } catch {
        throw new RequestError("暂时连不上电脑，正在重连…");
      }
      const data = await response.json().catch(() => null);
      if (epoch !== generation) throw new RequestError("连接已更新。", 401);
      if (response.status === 401 && path !== "/pair") {
        replace(null);
        unpaired("配对已失效。请在电脑的 Liny 里打开手机控制，再用相机扫描新二维码。");
        throw new RequestError("请重新扫码配对。", 401);
      }
      if (!response.ok || !data) {
        let message = typeof data?.error === "string" ? data.error : "没有收到完整的响应，请重试。";
        if ((token && message.includes(token)) || (pairing && message.includes(pairing))) message = "连接失败，请重试。";
        throw new RequestError(message.replace(/\bminicode\b/gi, "Liny"), response.ok ? 0 : response.status);
      }
      return data;
    }
    return {
      connected: () => !!token,
      async pair() {
        const data = await request("/pair", { code: pairing, name: "手机" });
        if (!data.token || typeof data.token !== "string") throw new RequestError("配对未完成，请重新扫码。", 400);
        pairing = null;
        return replace(data.token);
      },
      state: signal => request("/state", undefined, signal),
      session: (id, signal, details) => request("/session?id=" + encodeURIComponent(id) + (details ? "&details=1" : ""), undefined, signal),
      diff: (id, path, signal) => request("/diff?id=" + encodeURIComponent(id) + "&path=" + encodeURIComponent(path), undefined, signal),
      sources: (id, signal) => request("/sources?id=" + encodeURIComponent(id), undefined, signal),
      // An older Mac would ignore unknown fields, so new options have their own route.
      send: body => request(["goalCommand", "sessionRefs", "collaborators"].some(key => key in body) ? "/work" : "/send", body),
      answer: body => request("/answer", body),
      action: (id, action) => request("/action", { id, action }),
      command: body => request("/action", body),
      async revoke() { await request("/revoke", {}); replace(null); }
    };
  })();

  // All project, model and message strings are inserted as literal text.
  const $ = id => document.getElementById(id);
  const visible = (element, show) => { element.hidden = !show; };
  function el(tag, cls = "", ...children) {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    node.append(...children);
    return node;
  }
  const span = (cls, ...content) => el("span", cls, ...content);
  const paths = {
    down: "m6 9 6 6 6-6", left: "m15 5-7 7 7 7", right: "m9 5 7 7-7 7",
    send: "M12 20V4m-7 7 7-7 7 7", bottom: "M12 4v16m-7-7 7 7 7-7",
    search: "M17 10a7 7 0 1 1-14 0 7 7 0 0 1 14 0Zm-2 5 6 6",
    team: "M14 8a4 4 0 1 1-8 0 4 4 0 0 1 8 0ZM2 20a8 6 0 0 1 16 0M17 4a4 4 0 0 1 0 8m2 3q3 1 3 5",
    sliders: "M3 7h3m5 0h10M3 17h10m5 0h3M11 7a2.5 2.5 0 1 1-5 0 2.5 2.5 0 0 1 5 0Zm7 10a2.5 2.5 0 1 1-5 0 2.5 2.5 0 0 1 5 0Z",
    compose: "M11 4H5a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2v-6M8 16l1-4L19 2l3 3-10 10Z",
    folder: "M2 6a2 2 0 0 1 2-2h5l2 2h9a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2ZM2 9h20",
    check: "m5 12 5 5 9-10", circle: "M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0Z",
    stop: "M6 5h12a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1Z",
    copy: "M9 8h10a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H9a2 2 0 0 1-2-2v-9a2 2 0 0 1 2-2Zm-6 8V5a2 2 0 0 1 2-2h10",
    file: "M5 2h9l5 5v15H5ZM14 2v6h5M9 13h6m-6 4h4",
    undo: "m8 4-6 6 6 6M2 10h12a6 6 0 0 1 6 6v3",
    bot: "M12 3v4M5 7h14a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V9a2 2 0 0 1 2-2Zm3 5v3m8-3v3",
    claude: "M12 2v20M2 12h20M7 3.34l10 17.32M3.34 7l17.32 10M17 3.34 7 20.66M20.66 7 3.34 17",
    codex: "M8 9 11 12 8 15m5 0h3M6 18.5A5.2 5.2 0 0 1 5.4 8.2a7 7 0 0 1 13.35.45A5.1 5.1 0 0 1 18 18.5Z",
    agy: "M2.5 18Q5 17 8 9q4-11 8 0 3 8 5.5 9M5 17q7-11 14 0",
    grok: "M18 5a9 9 0 0 0-13 12M6 19a9 9 0 0 0 13-12M3 21l12-9h-4l10-9Z",
    deepseek: "M2 11q7-5 13 0 2 1 3-1-2-1-2-5 3 0 4 2l2-2q1 4-2 6-1 8-9 8-7 0-9-8Zm5 1h.2M3 14q3 2 7 1"
  };
  function icon(name) {
    const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    const path = document.createElementNS(svg.namespaceURI, "path");
    svg.setAttribute("viewBox", "0 0 24 24");
    svg.setAttribute("aria-hidden", "true");
    svg.setAttribute("fill", name === "stop" ? "currentColor" : "none");
    svg.setAttribute("stroke", "currentColor");
    svg.setAttribute("stroke-width", "1.8");
    svg.setAttribute("stroke-linecap", "round");
    svg.setAttribute("stroke-linejoin", "round");
    path.setAttribute("d", Object.prototype.hasOwnProperty.call(paths, name) ? paths[name] : paths.bot);
    svg.append(path);
    return svg;
  }
  function button(cls, label, run, ...content) {
    const b = el("button", cls, ...content);
    b.type = "button";
    if (label) b.setAttribute("aria-label", label);
    b.addEventListener("click", run);
    return b;
  }
  const pressed = (b, on) => b.setAttribute("aria-pressed", String(on));
  function text(id, value) {
    if ($(id).textContent !== value) $(id).textContent = value;
  }

  // Reuse unchanged rows while polling, so selecting text and scrolling still work.
  function reconcile(host, items, make, signature = JSON.stringify) {
    const old = new Map(Array.from(host.children, child => [child.rowKey, child]));
    items.forEach((item, i) => {
      const hash = signature(item);
      let row = old.get(item.id);
      if (row?.snapshot !== hash) {
        const next = make(item, row);
        next.rowKey = item.id;
        next.snapshot = hash;
        if (row && next !== row) row.replaceWith(next);
        row = next;
      }
      if (host.children[i] !== row) host.insertBefore(row, host.children[i] || null);
      old.delete(item.id);
    });
    old.forEach(node => node.remove());
  }

  const modes = { agent: "开发", edit: "编辑", ask: "问答" };
  const strengths = { none: "关闭", minimal: "极低", low: "低", medium: "中", high: "高", xhigh: "很高", max: "最高", ultra: "极高" };
  const blank = () => ({ projects: [], sessions: [], providers: [], bots: [] });
  let state = blank(), detail = null, route = history.state?.sid || "";
  let online = false, loaded = false, onlyRunning = false, follow = true, listOffset = 0;
  let needsScan = false;
  let serial = 0, timer, syncing = false, repeat = false, failures = 0;
  let toastTimer, sheetVersion = 0, sheetRefresh = null, sheetReturn = null;
  let sheetCommit = null, sheetFocus = null, pollRequest = null, diffRequest = null;
  const controller = () => typeof AbortController !== "undefined" ? new AbortController() : null;
  const operations = new Map(), sending = new Set();
  const drafts = new Map(), options = new Map(), queue = new Map(), teams = new Map();
  const notStarted = new Set();
  const questions = new Map(), answerDrafts = new Map(), answers = new Map();
  const answering = new Set(), recheck = new Set();
  let jumpTarget = null;
  // Unsent goal, references and members by conversation; member and goal
  // commands by turn. A command keeps its request until the Mac confirms it.
  const extras = new Map(), commands = new Map(), commanding = new Set(), openCards = new Set();
  const goalSeen = new Set(), goalAlerts = new Map();
  let goalsPrimed = false;
  const liny2 = () => state.liny2 === true;
  const named = (map, key, other = "") => Object.prototype.hasOwnProperty.call(map, key) ? map[key] : other;
  const clip = (value, size) => {
    const letters = Array.from(String(value || "").replace(/\s+/g, " ").trim());
    return letters.length > size ? letters.slice(0, size).join("") + "…" : letters.join("");
  };
  const reachable = () => online && window.navigator?.onLine !== false;

  // This tab keeps drafts and exact send envelopes, never a copy of the chat log.
  function saveWork() {
    const work = [drafts, options, queue, teams].map(map => [...map]);
    work.push([...notStarted], [...answerDrafts], [...answers], [...extras], [...commands]);
    return storage.put("sessionStorage", "work", JSON.stringify(work));
  }
  function loadWork() {
    try {
      const work = JSON.parse(storage.get("sessionStorage", "work") || "[]");
      [drafts, options, queue, teams].forEach((map, i) => {
        for (const [key, value] of work[i] || []) map.set(key, value);
      });
      // Older versions did not record this distinction. Treat those
      // envelopes as sent until their original IDs have been checked.
      for (const id of work[4] || []) notStarted.add(id);
      for (const [key, value] of work[5] || []) answerDrafts.set(key, value);
      for (const [key, value] of work[6] || []) answers.set(key, value);
      for (const [key, value] of work[7] || []) extras.set(key, value);
      for (const [key, value] of work[8] || []) commands.set(key, value);
    } catch { storage.put("sessionStorage", "work", null); }
  }
  const provider = id => state.providers.find(item => item.id === id);
  const shortNames = { claude: "Claude", codex: "ChatGPT", agy: "Antigravity", grok: "Grok", deepseek: "DeepSeek" };
  const bot = id => state.bots.find(item => item.id === id);
  const session = id => state.sessions.find(item => item.id === id);
  const project = id => state.projects.find(item => item.id === id);
  const projectName = pid => pid === "scratch" ? "无项目" : project(pid)?.name || "原项目";
  const agentName = id => provider(id)?.title || named(shortNames, id) || id || "智能体";
  const targetName = t => t.botName || bot(t.botID)?.name || (t.botID ? "原 Bot" : agentName(t.provider));
  const targetKey = t => t.botID ? "bot:" + t.botID : "agent:" + t.provider;
  function target(t) {
    const result = { provider: t.provider, model: t.model || "", mode: t.mode || "agent", effort: t.effort || "", botID: t.botID || "" };
    if (t.botID && typeof t.auto === "boolean") result.auto = t.auto;
    return result;
  }
  function botTarget(profile, sid = route) {
    const current = sid && session(sid);
    // A team slot can override its Bot's regular model, mode and merge setting.
    const source = current?.groupID && current.botID === profile.id && current.provider === profile.provider
      ? current : { ...profile, botID: profile.id };
    return { ...target(source), botName: profile.name };
  }
  function botChanged(t, sid) {
    if (!t.botID) return false;
    const profile = bot(t.botID);
    if (!profile) return true;
    const live = botTarget(profile, sid);
    return ["provider", "model", "mode", "effort", "auto"].some(key => live[key] !== t[key]);
  }
  const flowNames = { parallel: "直接并行", relay: "顺序接力", synthesis: "并行后汇总", review: "先做后评", competition: "方案竞赛" };
  function presets() {
    if (!Array.isArray(state.teamPresets)) return [];
    return state.teamPresets.filter(p => p && ["id", "revision", "name", "summary"].every(key =>
      typeof p[key] === "string" && p[key]) && Object.prototype.hasOwnProperty.call(flowNames, p.flow)
      && Array.isArray(p.members) && p.members.length && p.members.every(m => typeof m === "string"));
  }
  const matchesPreset = (p, ref) => p.id === ref?.id && p.revision === ref.revision;
  function staleTarget(prefs) {
    if (prefs?.teamPreset) return presets().some(p => matchesPreset(p, prefs.teamPreset)) ? null : prefs;
    const sid = prefs?.sid ?? (prefs === options.get("") ? "" : route);
    return prefs?.targets.find(t => !provider(t.provider)) || prefs?.targets.find(t => botChanged(t, sid));
  }
  function staleReason(t) {
    if (t.teamPreset) return presets().some(p => p.id === t.teamPreset.id)
      ? "团队模板已变更" : "团队模板已移除或不可用";
    if (!provider(t.provider)) return agentName(t.provider) + " 已停用";
    return targetName(t) + (bot(t.botID) ? " 配置已变更" : " 已移除");
  }
  function firstProvider() {
    return state.providers.find(p => p.available)?.id || state.providers[0]?.id;
  }
  // Falling back to a supported mode may only reduce what an agent can do.
  function supportedMode(id, mode) {
    const allowed = provider(id)?.modes;
    if (!Array.isArray(allowed) || !allowed.length || allowed.includes(mode)) return mode;
    const order = ["agent", "edit", "ask"];
    return order.slice(order.indexOf(mode) + 1).find(m => allowed.includes(m)) || mode;
  }
  function direct(id, pid, previous) {
    // A deliberate mode follows the draft, even when changing providers.
    const inferred = !previous || previous.inferred === true;
    const mode = supportedMode(id, inferred ? (pid === "scratch" ? "ask" : "agent") : previous.mode);
    return { ...target({ provider: id, mode }), inferred };
  }
  function config() {
    if (!options.has(route)) {
      const s = route ? detail?.session || session(route) : session(state.selected);
      const pid = route ? s?.pid : project(s?.pid)?.id || "scratch";
      const inherit = s && (route || provider(s.provider));
      const initial = inherit ? (s.botID && bot(s.botID) ? botTarget(bot(s.botID)) : target(s)) : null;
      const targets = initial ? [initial] : (!route && firstProvider() ? [direct(firstProvider(), pid)] : []);
      if (pid && targets.length) options.set(route, { pid, targets, auto: s?.auto !== false });
    }
    return options.get(route);
  }
  function changeConfig() {
    const current = config();
    if (current) current.custom = true;
    saveWork();
    renderComposer();
    if (!route) renderProviders();
  }
  function chooseProject(pid) {
    const prefs = config();
    prefs.pid = pid;
    for (const t of prefs.targets) {
      if (!t.botID && t.inferred) t.mode = supportedMode(t.provider, pid === "scratch" ? "ask" : "agent");
    }
    changeConfig();
  }
  function relative(time) {
    const date = new Date(Number(time) * 1000);
    if (!Number.isFinite(date.getTime())) return "";
    const age = Math.max(0, Date.now() - date);
    if (age < 60000) return "刚刚";
    if (age < 3600000) return Math.floor(age / 60000) + " 分钟";
    if (date.toDateString() === new Date().toDateString()) return date.toLocaleTimeString("zh-CN", { hour: "2-digit", minute: "2-digit", hour12: false });
    return (date.getMonth() + 1) + " 月 " + date.getDate() + " 日";
  }
  function tell(message) {
    clearTimeout(toastTimer);
    const host = $("sheet").open ? $("panelMessage") : $("toast");
    host.textContent = message;
    visible(host, true);
    toastTimer = setTimeout(() => visible(host, false), 4200);
  }
  function landing(title, body, retry = false) {
    for (const id of ["navigation", "team", "home", "thread", "dock", "notice", "connection", "goalAlerts"]) visible($(id), false);
    visible($("brand"), true);
    visible($("welcome"), true);
    text("welcomeTitle", title);
    text("welcomeBody", body);
    visible($("pairRetry"), retry);
  }
  function unpaired(reason) {
    clearTimeout(timer);
    serial++;
    pollRequest?.abort();
    pairing = null;
    needsScan = true;
    loaded = online = false;
    state = blank();
    detail = null;
    route = "";
    jumpTarget = null;
    history.replaceState(null, "", "/");
    for (const m of [drafts, options, queue, teams, operations, sending, notStarted]) m.clear();
    for (const m of [questions, answerDrafts, answers, answering, recheck]) m.clear();
    for (const m of [extras, commands, commanding, openCards, goalSeen, goalAlerts]) m.clear();
    goalsPrimed = false;
    closePanel();
    for (const id of ["goalAlerts", "providers", "questions", "sessions", "turns", "team", "panel", "progress", "dispatch", "targetNotice"]) $(id).replaceChildren();
    for (const id of ["subject", "subtitle", "folder", "targetText", "toast"]) text(id, "");
    $("prompt").value = $("query").value = "";
    landing("连接到 Liny", reason || "在电脑的 Liny 里打开手机控制，用手机相机扫描配对二维码。");
  }
  function connection(error = "") {
    online = !error;
    text("linkState", online ? "电脑已连接" : "正在重连");
    $("connection").dataset.state = online ? "ok" : "offline";
    visible($("notice"), !online);
    text("noticeText", error);
    if (loaded && !route) renderProviders();
  }
  function openPanel(title, back = null) {
    const version = ++sheetVersion;
    diffRequest?.abort();
    diffRequest = null;
    sheetReturn = back;
    sheetRefresh = sheetCommit = null;
    visible($("panelBack"), !!back);
    visible($("panelMessage"), false);
    visible($("toast"), false);
    text("panelTitle", title);
    text("close", "完成");
    $("close").disabled = false;
    $("panel").replaceChildren();
    const sheet = $("sheet");
    if (!sheet.open) {
      sheetFocus = document.activeElement;
      document.activeElement?.blur();
      if (typeof sheet.showModal === "function") sheet.showModal();
      else {
        sheet.setAttribute("open", "");
        sheet.open = true;
        visible($("shade"), true);
        $("shell").setAttribute("aria-hidden", "true");
        $("close").focus();
      }
    }
    $("panel").scrollTop = 0;
    return version;
  }
  function closePanel() {
    ++sheetVersion;
    diffRequest?.abort();
    diffRequest = sheetRefresh = sheetReturn = sheetCommit = null;
    const sheet = $("sheet");
    if (sheet.open && typeof sheet.close === "function") sheet.close();
    else if (sheet.open) {
      sheet.open = false;
      sheet.removeAttribute("open");
      visible($("shade"), false);
      $("shell").removeAttribute("aria-hidden");
      sheetFocus?.focus();
    }
    sheetFocus = null;
    $("panel").replaceChildren();
  }
  function note(body) { return el("p", "note", body); }
  function connectionLabel(p) {
    if (!online) return "待连接";
    if (p?.available) return "可用";
    return p?.message?.includes("登录") ? "待登录" : "不可用";
  }
  function availability(p) {
    return span("availability" + (online && p?.available ? " ok" : ""), span("dot"), connectionLabel(p));
  }
  function renderProviders() {
    const prefs = config();
    const cards = state.providers.map(p => ({
      id: p.id, title: p.title, available: p.available, message: p.message, online,
      locked: queue.has(""), chosen: !prefs?.teamPreset && prefs?.targets.some(t => !t.botID && t.provider === p.id)
    }));
    reconcile($("providers"), cards, p => {
      const mark = span("mark", icon(p.id));
      if (p.chosen) mark.append(span("tick", icon("check")));
      const b = button("agent", p.title + "，" + connectionLabel(p), () => {
        const current = config();
        if (!current) return;
        // Do not hand the draft a dead recipient: say why it cannot be picked instead.
        if (!p.available) return tell(provider(p.id)?.message || "这个智能体现在用不了。请先在电脑上检查它的连接，再回来选。");
        const existing = current.targets.find(t => !t.botID && t.provider === p.id);
        delete current.teamPreset;
        current.targets = [existing || direct(p.id, current.pid, current.targets[0])];
        changeConfig();
      }, mark, span("cut", named(shortNames, p.id, p.title)), availability(p));
      pressed(b, !!p.chosen);
      b.disabled = p.locked;
      return b;
    });
    visible($("presets"), !!presets().length && !!cards.length);
    $("presets").disabled = $("parallel").disabled = queue.has("") || !cards.length;
    if (!cards.length) $("providers").replaceChildren(note("请在电脑的「设置 → 模型与智能体」中启用智能体。"));
  }
  // Repeated agents can use different models or even the same model twice.
  function groupNames() {
    const slots = new Map();
    const names = new Map();
    for (const row of state.sessions) {
      if (!row.groupID) continue;
      const key = JSON.stringify([row.groupID, targetName(row)]);
      if (!slots.has(key)) slots.set(key, []);
      slots.get(key).push(row);
    }
    for (const rows of slots.values()) {
      if (rows.length < 2) continue;
      rows.sort((a, b) => a.id.localeCompare(b.id));
      const unique = rows.every(s => s.model) && new Set(rows.map(s => s.model)).size === rows.length;
      rows.forEach((s, i) => names.set(s.id, targetName(s) + (unique ? " · " + s.model : " " + (i + 1))));
    }
    return names;
  }
  // Codex can reuse a question id in another job. The pair is the identity
  // for both the inbox and the original conversation, including after reload.
  const questionKey = item => JSON.stringify([item.jid, item.id]);
  function validAnswer(q, intent) {
    if (intent.choice) return q.choices.some(c => c.id === intent.choice);
    if (intent.dismiss) return q.kind === "clarification";
    return q.acceptsText && !!intent.answer;
  }
  function loadQuestions() {
    questions.clear();
    // An explicit empty index takes precedence over a slower session poll.
    const rows = Array.isArray(state.questions) ? state.questions :
      (detail?.turns || []).flatMap(t => Array.isArray(t.questions) ? t.questions.filter(q => q?.jid === t.id && q.sid === route) : []);
    for (const q of rows) {
      if (!q || !["approval", "clarification"].includes(q.kind) ||
          ![q.jid, q.id, q.sid, q.title].every(v => typeof v === "string" && v)) continue;
      const choices = (Array.isArray(q.choices) ? q.choices : []).filter(c =>
        c && typeof c.id === "string" && c.id && typeof c.label === "string" && c.label);
      questions.set(questionKey(q), { ...q, choices, acceptsText: q.kind === "clarification" && q.acceptsText === true });
    }
    for (const [key, body] of answers) {
      const live = questions.get(key);
      if (answering.has(body) || (live && (!notStarted.has(body.requestID) || validAnswer(live, body)))) continue;
      answers.delete(key);
      recheck.delete(body);
      notStarted.delete(body.requestID);
      saveWork();
      if (live) tell("可用选项已更改，请重新选择。");
    }
  }
  function replyStatus(body) {
    if (!body) return "";
    if (notStarted.has(body.requestID)) return "恢复连接后发送";
    return answering.has(body) ? "正在提交…" : "已发出，正在等电脑确认";
  }
  function questionItems() {
    const items = [];
    for (const [id, q] of questions) {
      if (route && q.sid !== route) continue;
      items.push({ id, q, status: replyStatus(answers.get(id)), draft: answerDrafts.has(id) });
    }
    return items;
  }
  function questionCard({ id, q, status, draft }) {
    const clarification = q.kind === "clarification";
    const head = el("div", "ask-head", span("busy", clarification ? "待答复" : "Codex 请求"),
      span("meta cut", [q.project || projectName(q.pid), q.member].filter(Boolean).join(" · ")));
    if (!route) head.append(button("text-action", "查看原对话", () => navigate(q.sid, false, false, { jid: q.jid, question: id }), "原对话", icon("right")));
    const card = el("article", "ask-card", head, el("h3", "", q.title));
    card.questionKey = id;
    if (q.detail && q.detail !== q.title) card.append(el("p", "ask-context", q.detail));
    const bar = el("div", "ask-actions");
    if (status) {
      bar.append(span("meta", status));
      const body = answers.get(id);
      if (notStarted.has(body.requestID)) bar.append(button("text-action", "", () => {
        if (answers.get(id) !== body || !notStarted.delete(body.requestID)) return;
        answers.delete(id);
        saveWork();
        render();
      }, "取消发送"));
      else if (!answering.has(body)) bar.append(button("text-action", "", wake, "重试"));
    } else {
      for (const c of q.choices) bar.append(button("secondary", "", () => answer(id, { choice: c.id }), c.label));
      if (q.acceptsText) bar.append(button("text-action", "", () => answerPanel(id), draft ? "继续答复" : "写答复"));
      if (clarification) bar.append(button("text-action handled", "", () => answer(id, { dismiss: true }), "标为已处理"));
    }
    card.append(bar);
    return card;
  }
  function renderInbox() {
    visible($("inbox"), questions.size > 0);
    text("questionCount", String(questions.size));
    reconcile($("questions"), questionItems(), questionCard);
  }
  function answerPanel(key) {
    const q = questions.get(key);
    if (!q?.acceptsText) return;
    openPanel("答复问题");
    text("close", "收起");
    const title = el("h3", "ask-title", q.title);
    const input = el("textarea", "ask-input");
    input.rows = 3;
    input.placeholder = "输入答复…";
    input.setAttribute("aria-label", "问题答复");
    input.value = answerDrafts.get(key) || "";
    const submit = button("primary", "", () => answer(key, { answer: input.value.trim() }), "发送答复");
    const context = note([q.project, q.member, q.detail].filter(Boolean).join(" · "));
    $("panel").append(title, context, input, submit);
    sheetRefresh = () => {
      const current = questions.get(key);
      const live = current?.acceptsText;
      if (!live && !answerDrafts.has(key)) return closePanel();
      title.textContent = live ? current.title : "问题已处理，草稿仍可复制。";
      visible(context, !!live);
      visible(submit, !!live);
      const pending = answers.get(key);
      input.readOnly = !live || !!pending;
      submit.disabled = input.readOnly || !input.value.trim();
      submit.textContent = replyStatus(pending) || "发送答复";
    };
    input.addEventListener("input", () => {
      const hadDraft = answerDrafts.has(key);
      if (input.value) answerDrafts.set(key, input.value);
      else answerDrafts.delete(key);
      saveWork();
      submit.disabled = !input.value.trim();
      if (hadDraft === answerDrafts.has(key)) return;
      if (!route) renderInbox();
      else renderTurns();
    });
    sheetRefresh();
    input.focus();
  }
  function answer(key, fields) {
    const q = questions.get(key);
    if (!q || answers.has(key) || !validAnswer(q, fields)) return;
    const body = { jid: q.jid, id: q.id, requestID: requestID(), ...fields };
    answers.set(key, body);
    if (!online || window.navigator?.onLine === false) notStarted.add(body.requestID);
    if (!saveWork()) tell("浏览器无法保存答复，请先保持本页打开。");
    if (notStarted.has(body.requestID)) render();
    else deliverAnswer(body);
  }
  async function deliverAnswer(body) {
    const key = questionKey(body);
    if (answers.get(key) !== body || answering.has(body) || !questions.has(key)) return;
    if (notStarted.delete(body.requestID)) saveWork();
    answering.add(body);
    render();
    let message = "";
    try {
      const receipt = await api.answer(body);
      if (answers.get(key) !== body || !api.connected()) return;
      if (receipt.ok !== true) throw new RequestError("没收到电脑的确认，正在确认这条答复是否送达。");
      answers.delete(key);
      answerDrafts.delete(key);
      questions.delete(key);
      message = body.dismiss ? "已处理此问题" : "已提交答复";
    } catch (e) {
      if (answers.get(key) !== body || !api.connected()) return;
      // Check the live index first. Retry the same envelope only if the
      // question remains open, without spinning on repeated network errors.
      if (e.transient) recheck.add(body);
      else answers.delete(key);
      message = e.message || "答复未提交，请重试。";
    } finally {
      answering.delete(body);
      if (message) {
        saveWork();
        serial++;
        render();
        tell(message);
        wake();
      }
    }
  }

  function renderList() {
    const names = groupNames();
    const term = $("query").value.trim().toLocaleLowerCase();
    const active = state.sessions.filter(s => s.running || queue.has(s.id));
    text("count", String(active.length));
    pressed($("recent"), !onlyRunning);
    pressed($("running"), onlyRunning);
    const items = (onlyRunning ? active : state.sessions).map(s => ({
      id: s.id, title: s.title || "新对话", folder: projectName(s.pid), agent: names.get(s.id) || targetName(s),
      mark: s.botID ? "bot" : s.provider, status: goalSummary(s) || s.status, running: s.running,
      unread: s.unread, time: relative(s.updated), updated: s.updated, pending: queue.has(s.id)
    })).filter(s => [s.title, s.folder, s.agent].some(x => x.toLocaleLowerCase().includes(term)))
      .sort((a, b) => b.updated - a.updated);
    reconcile($("sessions"), items, s => {
      const mark = span("mark", icon(s.mark));
      if (s.unread) mark.append(span("unread"));
      const meta = span("meta", span("cut", s.folder + " · " + s.agent));
      if (s.status || s.running || s.pending) meta.append(span("cut" + (s.running || s.pending ? " busy" : ""),
        s.pending ? "待发送" : s.status || "进行中"));
      return button("row", (s.unread ? "未读，" : "") + s.title + "，" + s.folder + "，" + s.agent,
        () => navigate(s.id), mark, span("info", span("title cut", s.title), meta), span("time", s.time));
    });
    visible($("noResults"), !items.length);
    text("noResults", term ? "没有匹配的对话" : onlyRunning ? "目前没有进行中的任务" : "从下方发出第一条消息，之后可以在这里继续对话。");
  }

  function navigate(id, replace = false, fromHistory = false, destination = null) {
    closePanel();
    $("prompt").blur();
    if (!route) listOffset = $("main").scrollTop;
    if (!fromHistory) {
      const method = replace || !id || route ? "replaceState" : "pushState";
      history[method]({ sid: id, fromHome: !!id && (!route || history.state?.fromHome) }, "", "/");
    }
    route = id;
    goalAlerts.delete(id);
    jumpTarget = destination;
    serial++;
    pollRequest?.abort();
    detail = null;
    follow = true;
    $("turns").replaceChildren();
    $("prompt").value = drafts.get(route) || "";
    render();
    fitPrompt();
    $("main").scrollTop = route ? 0 : listOffset;
    wake();
  }
  function home() {
    if (history.state?.fromHome) history.back();
    else navigate("", true);
  }
  function render() {
    if (!loaded) return;
    for (const id of ["brand", "connection", "home"]) visible($(id), !route);
    for (const id of ["navigation", "thread"]) visible($(id), !!route);
    visible($("welcome"), false);
    visible($("latest"), !!route && !follow);
    visible($("team"), false);
    renderGoalAlerts();
    if (route) {
      visible($("journal"), liny2() && !!detail?.journal?.summary);
      const info = detail?.session || session(route);
      text("subject", info?.title || "新对话");
      text("subtitle", info ? projectName(info.pid) + " · " + targetName(info) : "正在同步");
      renderTeam();
      renderTurns();
    } else {
      renderInbox();
      renderProviders();
      renderList();
    }
    renderComposer();
    if (sheetRefresh) sheetRefresh();
  }

  function devicePanel() {
    openPanel("连接与智能体");
    const panel = $("panel");
    const status = note("");
    const list = el("div");
    const revoke = button("danger", "", async () => {
      revoke.disabled = true;
      try {
        await api.revoke();
        unpaired("这台设备已断开。再次连接时，请扫描电脑上的新二维码。");
      } catch (e) {
        if (api.connected()) tell(e.message);
        revoke.disabled = false;
      }
    }, "断开本机配对");
    panel.append(status, list, button("secondary", "", wake, "刷新连接"), revoke);
    sheetRefresh = () => {
      status.textContent = online ? "已连接电脑，任务由电脑上的智能体执行。" : "正在恢复连接。可先写好任务，连接恢复后会继续同步。";
      reconcile(list, state.providers.map(p => ({ ...p, online })), p =>
        el("div", "row", span("mark", icon(p.id)), span("info", span("title", p.title),
          span("description", [p.version, p.message, capabilities(p)].filter(Boolean).join(" · "))), availability(p)));
    };
    sheetRefresh();
  }
  function projectPanel() {
    openPanel("选择项目");
    const prefs = config();
    const choices = [{ id: "scratch", name: "无项目对话" }, ...state.projects.filter(p => p.id !== "scratch")];
    for (const p of choices) {
      const b = button("row", "", () => {
        chooseProject(p.id);
        closePanel();
      }, icon(p.id === "scratch" ? "compose" : "folder"), span("info", span("title", p.name)));
      if (prefs.pid === p.id) b.append(icon("check"));
      pressed(b, prefs.pid === p.id);
      $("panel").append(b);
    }
    $("panel").append(note("在电脑上打开项目后，就能在这里选择。"));
  }
  function destinationPanel() {
    if (!route && config()?.teamPreset && presets().length) return presetPanel();
    agentsPanel();
  }
  function presetPanel() {
    const prefs = config();
    const choices = presets();
    if (route || !prefs || !choices.length) return agentsPanel();
    openPanel("团队模板");
    const panel = $("panel");
    let selected = choices.find(p => matchesPreset(p, prefs.teamPreset));
    const hint = prefs.teamPreset && !selected ? staleReason(prefs) + "，请重新选择。" : "沿用电脑上的模型和分工。";
    panel.append(el("div", "preset-tools", note(hint), button("text-action", "", agentsPanel, "手选成员")));
    const rows = choices.map(p => {
      const row = button("row", p.name + "，" + p.summary, () => { selected = p; update(); },
        span("mark", icon("team")), span("info", span("title", p.name), span("description", p.summary)), span("check"));
      const members = el("ol", "", ...p.members.map(label => el("li", "", label)));
      const item = el("div", "preset", row, members);
      const command = p.flow === "competition" && typeof p.verificationCommand === "string" && p.verificationCommand
        ? el("div", "preset-command", span("meta", "电脑验收命令"), el("pre", "check-log", p.verificationCommand)) : null;
      if (command) item.append(command);
      panel.append(item);
      return { row, members, command, preset: p };
    });
    function update() {
      for (const { row, members, command, preset } of rows) {
        const active = preset === selected;
        pressed(row, active);
        row.setAttribute("aria-expanded", String(active));
        row.lastChild.replaceChildren(icon(active ? "check" : "circle"));
        visible(members, active);
        if (command) visible(command, active);
      }
    }
    sheetCommit = () => {
      if (!selected) return;
      // Preserve the manual selection independently. Persist only the display
      // name and flow with the revision, never a second copy of its members.
      const { id, revision, name, flow } = selected;
      prefs.teamPreset = { id, revision, name, flow };
      changeConfig();
    };
    update();
  }
  function agentsPanel() {
    const prefs = config();
    if (!prefs || !state.providers.length) return devicePanel();
    const stale = staleTarget(prefs);
    if (route && !stale) return settingsPanel();
    openPanel("选择智能体");
    const panel = $("panel");
    const chosen = new Map(prefs.targets.filter(t => provider(t.provider) && (!t.botID || bot(t.botID)))
      .map(t => [targetKey(t), t.botID ? botTarget(bot(t.botID)) : t]));
    const rows = new Map();
    const caption = note("");
    const update = () => {
      const n = chosen.size;
      caption.textContent = route ? "选择一位智能体或 Bot 继续当前对话。草稿将保留。" :
        n > 1 ? "已选 " + n + " 位。相同的任务会并行执行，结果分别保存在各自的对话中。" :
        "可以同时选多位，分别查看每位的执行过程和结果。";
      $("close").disabled = !n;
      text("close", n > 1 ? "完成 (" + n + ")" : "完成");
      for (const [key, row] of rows) {
        pressed(row, chosen.has(key));
        row.lastChild.replaceChildren(icon(chosen.has(key) ? "check" : "circle"));
      }
    };
    sheetCommit = () => {
      if (!chosen.size) return;
      delete prefs.teamPreset;
      prefs.targets = Array.from(chosen.values());
      changeConfig();
    };
    const add = (t, label, summary, available) => {
      const key = targetKey(t);
      const b = button("row", "", () => {
        if (available && available.available === false) return tell(available.message || "这个智能体现在用不了。请先在电脑上检查它的连接，再回来选。");
        if (route) { chosen.clear(); chosen.set(key, t); }
        else if (chosen.has(key)) chosen.delete(key);
        else chosen.set(key, t);
        update();
      }, span("mark", icon(t.botID ? "bot" : t.provider)),
      span("info", span("title", label), span("description", summary)), availability(available), span("check"));
      rows.set(key, b);
      panel.append(b);
    };
    if (stale) panel.append(note(staleReason(stale) + "，请重新选择。"));
    panel.append(caption);
    for (const p of state.providers) {
      const t = chosen.get("agent:" + p.id) || direct(p.id, prefs.pid, prefs.targets[0]);
      const host = p.host || "由电脑调用";
      add(t, p.title, p.available ? host : p.message || "暂不可用", p);
    }
    panel.append(el("h3", "", "Bot"));
    if (!state.bots.length) panel.append(note("在电脑上创建 Bot 后，可在这里选择。"));
    for (const b of state.bots) {
      const p = provider(b.provider);
      const t = botTarget(b);
      add(t, b.name, [p?.title || t.provider, p?.models?.find(m => m.id && m.id === t.model)?.title || t.model, modes[t.mode],
        strengths[t.effort], mergeLabel(t, prefs)].filter(Boolean).join(" · "), p);
    }
    update();
  }
  function capabilities(p) {
    if (!liny2()) return "";
    const labels = { images: "图片", steering: "运行中引导", mcp: "MCP", quota: "用量额度", resume: "断线接续" };
    const supported = Object.keys(labels).filter(key => p[key] === true).map(key => labels[key]);
    return supported.length ? "支持" + supported.join("、") : "";
  }
  function selectField(label, entries, value, change, done = changeConfig) {
    const select = el("select");
    for (const [key, title] of entries) select.add(new Option(title, key));
    if (!entries.some(([key]) => key === value)) select.add(new Option(value, value));
    select.value = value;
    select.addEventListener("change", () => { change(select.value); done(); });
    return el("label", "field", span("", label), select);
  }
  function modelFields(t, repaint, done) {
    const p = provider(t.provider);
    const models = p?.models || [];
    const preferred = models.find(m => m.id && m.id === p?.defaultModel);
    const choices = [["", preferred ? "默认 · " + preferred.title : "跟随智能体"],
      ...models.filter(m => m.id).map(m => [m.id, m.title || m.id])];
    const fields = [selectField("模型", choices, t.model, value => {
      t.model = value;
      t.effort = "";
      repaint();
    }, done)];
    const efforts = (models.find(m => m.id === t.model) || (!t.model && preferred))?.efforts || [];
    if (efforts.length || t.effort) {
      const levels = [["", "自动"], ...efforts.filter(Boolean).map(id => [id, strengths[id] || id])];
      fields.push(selectField("思考强度", levels, t.effort, value => { t.effort = value; }, done));
    }
    return fields;
  }
  function settingsPanel() {
    const prefs = config();
    if (!prefs) return;
    if (prefs.teamPreset || staleTarget(prefs)) return destinationPanel();
    openPanel("任务设置");
    const panel = $("panel");
    function paint() {
      panel.replaceChildren();
      for (const t of prefs.targets) {
        const p = provider(t.provider);
        panel.append(el("h3", "", targetName(t)));
        if (t.botID) {
          const here = session(route);
          const label = here?.groupID && here.botID === t.botID ? "沿用本轮分工配置" : "使用 Bot 已保存的配置";
          panel.append(note([label, p?.title, t.model, modes[t.mode],
            strengths[t.effort], mergeLabel(t, prefs)].filter(Boolean).join(" · ")));
          continue;
        }
        panel.append(...modelFields(t, paint, changeConfig));
        const allowed = Array.isArray(p?.modes) && p.modes.length ? p.modes : null;
        const roles = [["agent", "开发 · 编辑与运行"], ["edit", "编辑 · 仅修改文件"], ["ask", "问答 · 只读"]]
          .filter(([key]) => !allowed || allowed.includes(key) || key === t.mode);
        panel.append(selectField("工作模式", roles, t.mode, value => {
          t.mode = value;
          t.inferred = false;
          paint();
        }));
        if (!p?.available) panel.append(note(p?.message || "智能体暂不可用，请检查电脑上的连接。"));
      }
      if (prefs.targets.some(t => !t.botID && t.mode !== "ask")) {
        const toggle = el("input", "switch");
        toggle.type = "checkbox";
        toggle.role = "switch";
        toggle.checked = prefs.auto;
        toggle.addEventListener("change", () => { prefs.auto = toggle.checked; changeConfig(); });
        panel.append(el("label", "field", span("", "自动合并无冲突的修改"), toggle),
          note("关闭后可先查看差异，再手动合并。已写回的修改可以撤回。" +
            (prefs.targets.some(t => t.botID) ? "Bot 使用各自保存的配置。" : "")));
      }
      if (route) panel.append(note("续聊会保留原智能体。要换智能体或并行派任务，请新建对话。"));
    }
    paint();
  }

  function fitPrompt() {
    const field = $("prompt");
    if ($("dock").hidden || !field.clientWidth) return;
    field.rows = 1;
    const css = getComputedStyle(field);
    const extra = parseFloat(css.paddingTop) + parseFloat(css.paddingBottom);
    const line = parseFloat(css.lineHeight);
    field.rows = Math.min(7, Math.max(1, Math.round((field.scrollHeight - extra) / line)));
  }
  function mergeLabel(t, prefs) {
    if (t.mode === "ask") return "";
    return (t.auto ?? prefs.auto) ? "自动合并" : "手动合并";
  }
  function activeTurn() {
    if (!detail) return null;
    const activeID = detail.session.activeID || session(route)?.activeID;
    return detail.turns.find(t => t.running && t.id === activeID)
      || detail.turns.find(t => t.running && t.phase !== "queued")
      || detail.turns.find(t => t.running);
  }
  function sendState() {
    const pending = queue.has(route);
    const prefs = config();
    $("prompt").readOnly = pending;
    $("send").disabled = pending || !$("prompt").value.trim() || !prefs?.targets.length || !!staleTarget(prefs)
      || !!extraIssue(prefs, extras.get(route));
    $("send").setAttribute("aria-label", pending ? "正在发送" : route ? "发送消息" : "发送任务");
  }
  function renderComposer() {
    const prefs = config();
    visible($("dock"), !!prefs);
    if (!prefs) return;
    const locked = queue.has(route);
    const stale = staleTarget(prefs);
    const extra = extras.get(route);
    const issue = extraIssue(prefs, extra);
    visible($("targetNotice"), !!(stale || issue) && !locked);
    if (stale && !locked) {
      $("targetNotice").replaceChildren(span("cut", state.providers.length ? staleReason(stale) : "请在电脑上启用智能体。"));
      if (state.providers.length) $("targetNotice").append(button("", "", destinationPanel, "重新选择"));
    } else if (issue && !locked) {
      $("targetNotice").replaceChildren(span("cut", issue), button("", "", extrasPanel, "调整"));
    }
    const members = extra?.members || [];
    const asked = members.find(m => m.followUpJID);
    visible($("extras"), liny2() || !!extra);
    text("goalOption", extra?.goal ? "目标 · 已设置" : "目标");
    text("refsOption", extra?.refs ? "引用 " + extra.refs.length : "引用会话");
    text("crewOption", asked ? "追问 " + agentName(asked.provider) : members.length ? "协作 " + members.length : "邀请协作");
    for (const [id, on] of [["goalOption", !!extra?.goal], ["refsOption", !!extra?.refs], ["crewOption", !!members.length]]) {
      pressed($(id), on);
      $(id).disabled = locked;
    }
    const targets = prefs.targets;
    const t = targets[0];
    const preset = prefs.teamPreset;
    const group = targets.length > 1;
    const model = provider(t.provider)?.models?.find(m => m.id === t.model)?.title || t.model;
    const title = preset ? preset.name : group ? targets.length + " 位并行" : [targetName(t), model, strengths[t.effort]].filter(Boolean).join(" · ");
    text("targetText", title);
    $("agentIcon").replaceChildren(icon(preset || group ? "team" : t.botID ? "bot" : t.provider));
    text("folder", projectName(prefs.pid));
    $("project").disabled = !!route || locked;
    visible($("folderArrow"), !route && !locked);
    $("settings").disabled = $("target").disabled = locked || !state.providers.length;
    const mode = targets.every(x => x.mode === t.mode) ? modes[t.mode] : "多种模式";
    const labels = new Set(targets.map(x => mergeLabel(x, prefs)).filter(Boolean));
    const merge = labels.size > 1 ? "各自设置" : [...labels][0];
    text("mode", preset ? flowNames[preset.flow] : [mode, merge].filter(Boolean).join(" · "));
    const run = activeTurn();
    $("prompt").placeholder = extra?.goal ? "描述要达成的目标…" : asked ? "向 " + agentName(asked.provider) + " 追问…" : route ? (run ? "追加需求…" : "继续对话…") :
      preset ? "给「" + preset.name + "」布置任务…" : group ? "给 " + targets.length + " 位智能体派任务…" : "给 " + targetName(t) + " 布置任务…";
    visible($("progress"), !!run);
    if (run) {
      const running = detail.turns.filter(turn => turn.running).length;
      $("progress").replaceChildren(span("dot busy"), span("cut", (running > 1 ? running + " 条任务 · " : "") + (run.activity || run.status || "执行中")));
      if (run.canCancel) $("progress").append(actionButton(run, "cancel"));
    }
    visible($("dispatch"), locked);
    if (locked) {
      const body = queue.get(route);
      const cancellable = notStarted.has(body.requestID);
      const inFlight = sending.has(route);
      const status = cancellable ? "尚未发出，恢复连接后自动发送"
        : inFlight ? "正在发送…" : "已发出，正在等电脑确认是否收到（不会重复发送）";
      $("dispatch").replaceChildren(span("cut", status));
      if (cancellable) $("dispatch").append(button("", "", () => cancelUnsent(body), "取消发送"));
      else if (!inFlight) $("dispatch").append(button("", "", () => {
        tell("正在重新确认这条任务有没有收到，不会重复发送。");
        wake();
      }, "重新确认"));
    }
    sendState();
  }

  function memberStage(flow, index, count) {
    if (flow === "competition") return "候选 " + (index + 1);
    if (flow === "relay") return "第 " + (index + 1) + " 步";
    if ((flow === "review" || flow === "synthesis") && index === count - 1) return "汇总";
    if (flow === "review") return index === 0 ? "执行" : "复核";
    return "";
  }
  function competitionTeam() {
    const team = detail?.team;
    if (team?.flow !== "competition" || !Array.isArray(team.members) || !team.id
      || team.id !== detail.session.groupID || !team.members.some(m => m.sid === route)) return;
    return team;
  }
  function renderTeam() {
    const id = session(route)?.groupID || detail?.session?.groupID || detail?.turns.find(t => t.groupID)?.groupID;
    let group = teams.get(route)?.filter(member => session(member.id));
    if (id) {
      const peers = state.sessions.filter(s => s.groupID === id || s.id === route);
      if (peers.length > 1) {
        // Match the Mac's candidate numbering even after a reload or a retry.
        const contest = competitionTeam();
        if (contest) group = contest.members.map(m => ({ id: m.sid, stage: m.stage }));
        // Keep tab positions stable when another agent's reply bumps its recency.
        const order = new Map(group?.map((member, index) => [member.id, index]) || []);
        const stages = new Map(group?.map(member => [member.id, member.stage]) || []);
        group = peers.map(s => ({ id: s.id, name: targetName(s), stage: stages.get(s.id) }))
          .sort((a, b) => (order.get(a.id) ?? peers.length) - (order.get(b.id) ?? peers.length));
        for (const member of group) teams.set(member.id, group);
      }
    }
    if (!group || group.length < 2) return;
    visible($("team"), true);
    const names = groupNames();
    const items = group.map(({ id, name, stage }) => {
      const s = session(id);
      const label = [stage, names.get(id) || (s ? targetName(s) : name)].filter(Boolean).join(" · ");
      return { id, name: label, running: s?.running, active: route === id };
    });
    reconcile($("team"), items, member => {
      const b = button("", member.name + (member.running ? "，进行中" : ""),
        () => { if (!member.active) navigate(member.id, true); }, span("cut", member.name));
      if (member.running) b.prepend(span("dot busy"));
      if (member.active) b.setAttribute("aria-current", "page");
      return b;
    });
    const active = $("team").querySelector('[aria-current="page"]');
    if (active) {
      const area = $("team");
      if (active.offsetLeft < area.scrollLeft || active.offsetLeft + active.offsetWidth > area.scrollLeft + area.clientWidth) {
        area.scrollLeft = active.offsetLeft - (area.clientWidth - active.offsetWidth) / 2;
      }
    }
  }
  async function copy(value) {
    try {
      await navigator.clipboard.writeText(value);
      tell("已复制");
    } catch { tell("浏览器未允许复制，请长按选中文字。"); }
  }
  function copyButton(value, label) {
    return button("icon", label, () => copy(value), icon("copy"));
  }
  function inlineText(parent, value) {
    let cursor = 0;
    for (const token of value.matchAll(/\x60([^\x60\n]+)\x60|\*\*([^*\n]+)\*\*/g)) {
      parent.append(value.slice(cursor, token.index), el(token[1] ? "code" : "strong", "", token[1] || token[2]));
      cursor = token.index + token[0].length;
    }
    parent.append(value.slice(cursor));
  }
  function answerText(body) {
    const answer = el("div", "answer");
    let language = null;
    let code = [];
    function flush() {
      const value = code.join("\n");
      answer.append(el("div", "snippet",
        el("div", "meta", span("cut", language || "代码"), copyButton(value, "复制代码")),
        el("pre", "", value)));
      language = null;
      code = [];
    }
    const lines = body.split(/\r?\n/);
    lines.forEach((line, i) => {
      const fence = /^\s*\x60{3}(.*)$/.exec(line);
      if (fence && language === null) { language = fence[1].trim(); return; }
      if (language !== null) {
        if (fence && !fence[1].trim()) flush();
        else code.push(line);
        return;
      }
      const heading = /^#{1,6}\s+(.+)/.exec(line);
      if (heading) {
        const title = el("h3");
        inlineText(title, heading[1]);
        answer.append(title);
      } else {
        inlineText(answer, line);
        if (i < lines.length - 1) answer.append("\n");
      }
    });
    if (language !== null) flush();
    return answer;
  }
  function delta(files) {
    const plus = files.reduce((sum, file) => sum + file.plus, 0);
    const minus = files.reduce((sum, file) => sum + file.minus, 0);
    return span("changes", span("add", "+" + plus), span("remove", "−" + minus));
  }
  const actions = {
    cancel: ["停止", "正在停止", "stop"],
    undo: ["撤回", "正在撤回", "undo"],
    apply: ["合并", "正在合并", "check"]
  };
  function localOperation(t) {
    const op = t.localOp || operations.get(t.id);
    return op === "apply" || op === "undo" || op === "cancel" ? op : "";
  }
  function statusLabel(t) {
    const op = localOperation(t);
    return op ? actions[op][1] : t.status || (t.running ? "执行中" : "");
  }
  // Merge conflicts and failed undos are reported in the turn's own status line.
  const conflicted = turn => /冲突/.test(turn?.status || "") || /冲突/.test(turn?.error || "");
  function actionTitle(turn, action) {
    if (action === "apply" && conflicted(turn)) return "重新合并";
    return actions[action][0];
  }
  function actionSent(action, turn) {
    if (action === "cancel") return "已请求停止，停止后这条任务的状态会更新。";
    if (action === "undo") return "已请求撤回，撤回后会在这条任务上显示结果。";
    return conflicted(turn)
      ? "已请求重新合并；有冲突的文件仍要在电脑上处理。"
      : "已请求合并到电脑，合并结果会显示在这条任务上。";
  }
  function actionButton(turn, action) {
    const [, progress, symbol] = actions[action];
    const busy = localOperation(turn);
    const title = action === "cancel" && turn.phase === "queued" ? "取消排队" : actionTitle(turn, action);
    const b = button("text-action", "", () => runAction(turn.id, action),
      icon(symbol), busy === action ? progress : title);
    b.disabled = !!busy;
    return b;
  }
  async function runAction(id, action) {
    const current = detail?.turns.find(t => t.id === id);
    if (!current || localOperation(current)) return;
    const origin = route;
    operations.set(id, action);
    render();
    try {
      const reply = await api.action(id, action);
      if (!reply.ok) throw new RequestError("电脑没有受理这次操作。");
      if (route === origin) tell(actionSent(action, current));
    } catch (e) {
      if (api.connected() && route === origin) tell(e.transient
        ? "没收到电脑的确认，正在刷新这条任务的最新状态，请以稍后显示的状态为准。"
        : e.message);
    } finally {
      operations.delete(id);
      if (route === origin) serial++;
      wake();
    }
  }
  function checkStatus(check) {
    switch (check.state) {
      case "running": return ["验收中", "busy"];
      case "passed": return check.exitCode === 0 ? ["验收通过", "good"] : ["退出码异常", "error"];
      case "failed": return ["验收未通过", "error"];
      case "error": return ["验收出错", "error"];
      case "cancelled": return ["验收已停止", "meta"];
      case "interrupted": return ["验收中断", "error"];
      default: return ["验收状态未知", "meta"];
    }
  }
  function checkSummary(check) {
    const [label, tone] = checkStatus(check);
    const info = [check.host];
    if (Number.isInteger(check.exitCode)) info.push("退出码 " + check.exitCode);
    if (check.started > 0 && check.ended >= check.started) info.push((check.ended - check.started).toFixed(1) + " 秒");
    return span("info", span("title " + tone, label), span("meta", info.filter(Boolean).join(" · ")));
  }
  function verificationPanel(id) {
    openPanel("验收详情");
    sheetRefresh = () => {
      const check = detail?.turns.find(t => t.id === id)?.verification;
      if (!check) return closePanel();
      reconcile($("panel"), [check], item => el("div", "check-detail",
        checkSummary(item), el("h3", "", "验收命令"), el("pre", "check-log", item.command || "未记录"),
        el("h3", "", "输出节选"), el("pre", "check-log", item.output || "暂无输出")));
    };
    sheetRefresh();
  }
  function comparison() {
    const team = competitionTeam();
    if (!team) return;
    const passed = Number.isInteger(team.passed) && team.passed >= 0 ? team.passed : null;
    const explanation = typeof team.explanation === "string" ? team.explanation.trim() : "";
    // A recommendation names an attempt, not a session or a model.
    const pick = team.members.find(m => m.id && m.id === team.recommendedID);
    const peer = pick && session(pick.sid);
    const knownPeer = peer && peer.groupID === team.id && peer.pid === detail.session.pid;
    if (!knownPeer && passed === null && !explanation) return;
    return { id: team.members.find(m => m.sid === route).id, passed, explanation,
      pick: knownPeer ? { jid: pick.id, sid: pick.sid, name: [pick.stage, pick.name || targetName(peer)].filter(Boolean).join(" · ") } : null };
  }
  function comparisonCard({ passed, explanation, pick }) {
    const title = passed === null ? "方案比较" : "方案比较 · " + passed + " 份有改动且通过验收";
    const card = el("aside", "comparison", span("meta", title));
    if (pick) {
      const label = "优先查看 · " + pick.name;
      card.append(pick.sid === route ? el("strong", "accent", label)
        : button("text-action", label, () => navigate(pick.sid, true, false, { jid: pick.jid }), span("", label), icon("right")));
    }
    if (explanation) card.append(el("p", "", explanation));
    return card;
  }
  function makeTurn(t, primary, pending = [], result) {
    const article = el("article", "turn");
    if (t.prompt) article.append(el("p", "question", t.prompt));
    const rich = liny2();
    const steps = rich && Array.isArray(t.steps) ? t.steps.filter(Boolean) : [];
    if (rich && Array.isArray(t.sessionRefs) && t.sessionRefs.length) article.append(el("div", "ref-list",
      ...t.sessionRefs.filter(Boolean).map(ref => button("", "", () => refPanel(ref), span("cut", "引用 · " + (ref.title || "原会话"))))));
    const who = t.botName || agentName(t.provider);
    article.append(el("div", "byline", icon(t.botName ? "bot" : t.provider),
      el("h3", "cut", [who, t.model].filter(Boolean).join(" · ")),
      span("meta cut" + (t.running || localOperation(t) ? " busy" : ""), statusLabel(t))));
    if (t.assignment) article.append(el("p", "activity", "分工 · " + t.assignment));
    if (t.activity) article.append(el("p", "activity", t.activity));
    // In detailed responses Mac sends the public answer in ordered text steps.
    const answer = t.answer || (Array.isArray(t.steps) ? t.steps.filter(s => s?.kind === "text").map(s => s.body).join("\n\n") : "");
    if (rich && t.goal) article.append(goalCard(t));
    for (const step of steps) {
      if (step.kind === "text" && step.body && !t.answer) article.append(answerText(step.body));
      else if (step.kind === "steer") article.append(steerNote(step));
      else if (step.kind === "subagent" || step.kind === "consult") article.append(memberCard(t, step));
    }
    if (rich) {
      const cards = new Set(memberSteps(t).map(s => s.memberID));
      for (const m of crewMessages(t)) if (!cards.has(m.memberID)) article.append(crewMessage(t, m));
    }
    if (answer && (t.answer || !steps.length)) article.append(answerText(answer));
    if (t.error) article.append(el("p", "error", t.error));
    for (const item of pending) article.append(questionCard(item));
    if (rich && proposalMembers(t).length) article.append(proposalCard(t));
    if (t.verification) article.append(button("row verification", "", () => verificationPanel(t.id),
      checkSummary(t.verification), "详情", icon("right")));
    const bar = el("div", "actions");
    if (answer) bar.append(copyButton(answer, "复制回复"));
    if (t.files?.length) bar.append(button("files", "查看文件差异", () => filesPanel(t.id),
      icon("file"), t.files.length + " 个文件", delta(t.files), icon("right")));
    if (rich && canAddMember(t)) bar.append(button("text-action", "", () => addMemberPanel(t.id), icon("team"), "增派成员"));
    if (t.canCancel && t.id !== primary) bar.append(actionButton(t, "cancel"));
    if (t.canUndo) bar.append(actionButton(t, "undo"));
    if (t.canApply) bar.append(actionButton(t, "apply"));
    if (bar.childElementCount) article.append(bar);
    if (t.canApply && conflicted(t)) article.append(el("p", "meta", "有冲突的文件需要先在电脑上处理，冲突没解决前合并不会写入。"));
    // Keep this turn's merge action with its own diff, above any peer link.
    if (result) article.append(comparisonCard(result));
    return article;
  }
  function bottom() {
    follow = true;
    visible($("latest"), false);
    $("main").scrollTop = $("main").scrollHeight;
  }
  function renderTurns() {
    const rows = detail?.turns || [];
    visible($("loading"), !rows.length);
    text("loading", detail ? "还没有消息，可以从下方开始。" : "正在读取对话…");
    const first = activeTurn()?.id;
    const pending = new Map();
    for (const item of questionItems()) {
      if (!pending.has(item.q.jid)) pending.set(item.q.jid, []);
      pending.get(item.q.jid).push(item);
    }
    const result = comparison();
    const forTurn = t => result?.id === t.id ? result : null;
    reconcile($("turns"), rows, t => makeTurn(t, first, pending.get(t.id), forTurn(t)),
      t => JSON.stringify([t, operations.get(t.id), first === t.id, pending.get(t.id), forTurn(t), liny2(), commandState(t.id)]));
    if (detail && jumpTarget) {
      const { jid, question } = jumpTarget;
      const turn = Array.from($("turns").children).find(row => row.rowKey === jid);
      const card = turn && question ? Array.from(turn.children).find(row => row.questionKey === question) : turn;
      jumpTarget = null;
      if (card) {
        card.scrollIntoView({ block: question ? "center" : "end" });
        const view = $("main");
        follow = view.scrollHeight - view.scrollTop - view.clientHeight < 76;
      }
    }
    if (follow) requestAnimationFrame(() => { if (follow && route) bottom(); });
  }
  function filesPanel(id) {
    const t = detail?.turns.find(turn => turn.id === id);
    if (!t) return;
    openPanel("文件差异");
    const list = el("div");
    const bar = el("div", "actions");
    $("panel").append(list, bar);
    sheetRefresh = () => {
      const current = detail?.turns.find(turn => turn.id === id);
      if (!current) return;
      reconcile(list, current.files.map(file => ({ ...file, id: file.path })), file =>
        button("row file-row", "", () => diffPanel(id, file), icon("file"),
          span("path", file.path), delta([file]), icon("right")));
      bar.replaceChildren();
      if (current.canUndo) bar.append(actionButton(current, "undo"));
      if (current.canApply) bar.append(actionButton(current, "apply"));
      if (current.canApply && conflicted(current)) bar.append(span("meta", "冲突文件需先在电脑上处理"));
      if (statusLabel(current)) bar.append(span(localOperation(current) ? "meta busy" : "meta", statusLabel(current)));
    };
    sheetRefresh();
  }
  async function diffPanel(id, file) {
    const version = openPanel(file.path, () => filesPanel(id));
    const panel = $("panel");
    panel.append(note("正在读取差异…"));
    try {
      diffRequest = controller();
      const { text: patch } = await api.diff(id, file.path, diffRequest?.signal);
      if (sheetVersion !== version) return;
      const body = el("div");
      const view = el("div", "diff", body);
      const wrap = button("", "", () => {
        const on = view.classList.toggle("wrap");
        pressed(wrap, on);
        wrap.textContent = on ? "取消换行" : "自动换行";
      }, "自动换行");
      pressed(wrap, false);
      // Coalesce adjacent lines of the same kind on long patches.
      let last, block = [];
      function flush() {
        if (block.length) body.append(el("div", "line " + last, block.join("\n")));
        block = [];
      }
      let hunk = false;
      for (const line of patch.split("\n")) {
        let cls = "";
        if (line.startsWith("@@")) { cls = "hunk"; hunk = true; }
        else if (hunk && line.startsWith("+")) cls = "plus";
        else if (hunk && line.startsWith("-")) cls = "minus";
        if (cls !== last) flush();
        block.push(line);
        last = cls;
      }
      flush();
      panel.replaceChildren(el("div", "diffTools", delta([file]), wrap, copyButton(patch, "复制补丁")), view);
    } catch (e) {
      if (sheetVersion === version) panel.replaceChildren(note(e.message), button("secondary", "", () => diffPanel(id, file), "重试"));
    }
  }

  // Liny 2.0. New options live beside the draft until its receipt arrives.
  function editExtra(change) {
    const value = { ...extras.get(route) };
    change(value);
    for (const key of ["refs", "members"]) if (!value[key]?.length) delete value[key];
    if (Object.keys(value).length) extras.set(route, value);
    else extras.delete(route);
    saveWork();
    renderComposer();
  }
  const scopeList = value => [...new Set(String(value || "").split(/\r?\n/).map(s => s.trim()).filter(Boolean))];
  const validScope = path => !path.startsWith("/") && !path.includes("\0") && !path.split("/").includes("..");
  function extraIssue(prefs, extra) {
    if (!extra || !prefs) return "";
    if (!liny2()) return "这台电脑暂不支持所选的目标、引用或协作。";
    if (prefs.teamPreset || prefs.targets.length !== 1) return "目标、引用和协作需要单独一位主持人。";
    if (extra.goal) {
      if (prefs.pid === "scratch") return "目标需要在项目中执行，请先选择项目。";
      if (!["agent", "edit"].includes(prefs.targets[0].mode)) return "目标需要使用开发或编辑模式。";
      if (!extra.goal.command.trim()) return "请填写目标的验收命令。";
    }
    for (const m of extra.members || []) {
      if (!provider(m.provider)) return agentName(m.provider) + " 已停用，请移除这位成员。";
      if (!scopeList(m.scopes).every(validScope)) return "工作范围请填写项目内的相对路径。";
    }
    return "";
  }
  function memberBody(m, mode) {
    const row = { ...target({ provider: m.provider, model: m.model, effort: m.effort, mode }), memberID: m.memberID };
    if (m.assignment?.trim()) row.assignment = m.assignment.trim();
    if (m.dependencies?.length) row.dependencies = [...m.dependencies];
    const scopes = scopeList(m.scopes);
    if (scopes.length) row.writeScopes = scopes;
    if (m.followUpJID) row.followUpJID = m.followUpJID;
    return row;
  }
  function extrasPanel() {
    openPanel("目标、引用与协作");
    const panel = $("panel");
    function paint() {
      const extra = extras.get(route);
      if (!extra) return closePanel();
      panel.replaceChildren(note(extraIssue(config(), extra) || "所选内容会随下一条消息发送。"));
      const clear = key => () => { editExtra(value => { delete value[key]; }); paint(); };
      if (extra.goal) panel.append(button("row", "", goalPanel, "编辑目标"), button("row error", "", clear("goal"), "取消目标"));
      if (extra.refs) panel.append(button("row error", "", clear("refs"), "清除 " + extra.refs.length + " 条引用"));
      if (extra.members) panel.append(button("row", "", crewPanel, "编辑协作成员"), button("row error", "", clear("members"), "清除协作成员"));
      panel.append(button("row", "", agentsPanel, "调整主持人与模式"));
    }
    paint();
  }
  function textArea(label, value, placeholder, change) {
    const input = el("textarea", "ask-input");
    input.rows = 2;
    input.placeholder = placeholder;
    input.setAttribute("aria-label", label);
    input.value = value || "";
    input.addEventListener("input", () => change(input.value));
    return el("label", "stack", span("", label), input);
  }
  function goalPanel() {
    openPanel("设定目标");
    const hint = note("");
    const update = () => {
      hint.textContent = extraIssue(config(), extras.get(route)) || "下一条消息就是目标内容。主持人会持续推进，验收通过后才按合并偏好写回。";
    };
    const field = textArea("验收命令", extras.get(route)?.goal?.command, "例如：运行项目测试的命令", command => {
      editExtra(value => {
        if (command) value.goal = { command };
        else delete value.goal;
      });
      update();
    });
    $("panel").append(hint, field, note("命令在电脑上执行，退出码为 0 视为通过。清空即取消目标。"),
      button("secondary", "", settingsPanel, "任务设置"));
    update();
  }

  const refKinds = { session: "会话", reply: "回复", member: "成员答复", change: "文件改动", check: "验收记录", import: "导入会话" };
  const refKey = ref => JSON.stringify([ref.sid, ref.kind, ref.jid || "", ref.itemID || "", ref.path || ""]);
  const hasRef = ref => (extras.get(route)?.refs || []).some(item => refKey(item) === refKey(ref));
  function toggleRef(ref) {
    const on = hasRef(ref);
    editExtra(value => {
      const refs = value.refs || [];
      value.refs = on ? refs.filter(item => refKey(item) !== refKey(ref)) : [...refs, ref];
    });
  }
  const wholeSession = s => ({ sid: s.id, kind: s.imported === true ? "import" : "session", title: clip(s.title, 80) || "新对话" });
  function refRow(ref, label, summary, changed) {
    const mark = span("check");
    const row = button("row", "", () => { toggleRef(ref); paint(); changed?.(); },
      span("info", span("title", label), span("description", summary)), mark);
    function paint() {
      const on = hasRef(ref);
      pressed(row, on);
      mark.replaceChildren(icon(on ? "check" : "circle"));
    }
    paint();
    return row;
  }
  function refsPanel(query = "") {
    openPanel("引用其他会话");
    const selected = el("div");
    const list = el("div");
    const more = note("");
    const input = el("input");
    input.type = "search";
    input.placeholder = "搜索会话或项目";
    input.setAttribute("aria-label", "搜索要引用的会话");
    input.value = query;
    const paint = () => {
      reconcile(selected, (extras.get(route)?.refs || []).map(ref => ({ id: refKey(ref), ref })), ({ ref }) =>
        el("div", "ref-row", span("row", span("info", span("title", ref.title), span("description", named(refKinds, ref.kind)))),
          button("text-action", "移除引用 " + ref.title, () => { toggleRef(ref); paint(); }, "移除")));
      const term = input.value.trim().toLocaleLowerCase();
      const found = state.sessions.filter(s => s.id !== route
        && [s.title || "", projectName(s.pid)].some(v => v.toLocaleLowerCase().includes(term)))
        .sort((a, b) => b.updated - a.updated);
      const rows = found.slice(0, 60).map(s => ({ id: s.id, title: s.title, imported: s.imported,
        folder: projectName(s.pid), chosen: hasRef(wholeSession(s)) }));
      reconcile(list, rows, s => {
        const row = refRow(wholeSession(s), s.title || "新对话", s.folder + " · " + (s.imported ? "导入会话" : "近期问答与进展"), paint);
        return el("div", "ref-row", row, button("text-action", "选择具体内容 " + (s.title || "新对话"),
          () => sourcesPanel(s, input.value), "具体内容"));
      });
      more.textContent = !found.length ? "没有可引用的会话。" : found.length > rows.length ? "输入关键词可查找更多会话。"
        : "正文由电脑在发送时读取并保存快照。";
    };
    input.addEventListener("input", paint);
    $("panel").append(selected, el("div", "search", icon("search"), input), list, more);
    sheetRefresh = paint;
    paint();
  }
  async function sourcesPanel(s, query = "") {
    const version = openPanel(s.title || "会话内容", () => refsPanel(query));
    const panel = $("panel");
    panel.append(note("正在读取会话…"));
    try {
      diffRequest = controller();
      const data = await api.sources(s.id, diffRequest?.signal);
      if (sheetVersion !== version) return;
      if (data.session?.id !== s.id || !Array.isArray(data.turns)) throw new RequestError("会话内容还不完整，请重试。");
      panel.replaceChildren();
      const base = clip(s.title, 40) || "新对话";
      const add = (host, kind, label, summary, fields) => host.append(refRow(
        { sid: s.id, kind, title: base + " · " + label, ...fields }, label, clip(summary, 160)));
      if (data.journal?.summary) panel.append(el("h3", "", "关键进展"), el("pre", "check-log", data.journal.summary));
      for (const t of [...data.turns].reverse()) {
        if (!t || t.running) continue;
        const group = el("section", "source-turn", el("h3", "", clip(t.prompt, 100) || "本轮任务"));
        const answer = replyText(t);
        if (answer) add(group, "reply", "回复", answer, { jid: t.id });
        for (const step of memberSteps(t)) {
          if (replied(step) && step.detail) add(group, "member", memberName(step, t) + " 的答复", step.detail, { jid: t.id, itemID: step.id });
        }
        for (const file of t.files || []) add(group, "change", clip(file.path, 100), "+" + file.plus + " −" + file.minus, { jid: t.id, path: file.path });
        for (const check of [t.verification, ...(t.earlierVerifications || [])]) {
          if (check?.id && check.state !== "running") add(group, "check", checkStatus(check)[0], check.command, { jid: t.id, itemID: check.id });
        }
        if (s.imported !== true) add(group, "session", "截至这一轮的会话", "包含此前的近期问答与关键进展", { jid: t.id });
        if (group.childElementCount > 1) panel.append(group);
      }
      if (!panel.childElementCount) panel.append(note("这段会话还没有可单独引用的内容。"));
    } catch (e) {
      if (sheetVersion === version) panel.replaceChildren(note(e.message), button("secondary", "", () => sourcesPanel(s, query), "重试"));
    }
  }
  function refPanel(ref) {
    openPanel(ref.title || "引用内容");
    const panel = $("panel");
    panel.append(note([named(refKinds, ref.kind, "引用"), ref.path, "发送时的快照"].filter(Boolean).join(" · ")),
      el("pre", "check-log", ref.excerpt || "没有保存正文。"));
    if (ref.excerpt) panel.append(copyButton(ref.excerpt, "复制引用内容"));
    if (session(ref.sid)) panel.append(button("secondary", "", () => {
      if (ref.sid === route) jumpTo(ref.jid);
      else navigate(ref.sid, false, false, ref.jid ? { jid: ref.jid } : null);
    }, "打开原对话"));
    else panel.append(note("原对话已移除或归档，快照仍可阅读。"));
  }
  function jumpTo(jid) {
    closePanel();
    jumpTarget = { jid };
    renderTurns();
  }
  function journalPanel() {
    const journal = detail?.journal;
    if (!journal?.summary) return;
    openPanel("会话进展");
    const panel = $("panel");
    panel.append(el("pre", "check-log", journal.summary));
    const turns = detail.turns.filter(t => Array.isArray(journal.sources) && journal.sources.includes(t.id));
    if (turns.length) panel.append(el("h3", "", "来源"));
    for (const t of turns) panel.append(button("row", "", () => jumpTo(t.id),
      span("info", span("title", clip(t.prompt, 100) || "本轮任务")), icon("right")));
  }

  // A member's own result and the merge of its files are two separate facts.
  const mergeNames = {
    pending: ["待合并", "meta"], waiting: ["待合并", "meta"], merging: ["正在合并", "busy"], busy: ["正在合并", "busy"],
    merged: ["已合并", "good"], ok: ["已合并", "good"], conflict: ["有冲突", "caution"], error: ["合并失败", "error"],
    blocked: ["暂未合并", "caution"], failed: ["合并失败", "error"], skipped: ["未合并", "meta"], none: ["无改动", "meta"], unchanged: ["无改动", "meta"]
  };
  const deliveryNames = { sent: "已送达", delivered: "已送达", ok: "已送达", queued: "等待送达", pending: "等待送达", busy: "正在送达", error: "未送达", failed: "未送达" };
  const replyText = t => t.answer || (Array.isArray(t.steps) ? t.steps.filter(s => s?.kind === "text").map(s => s.body).join("\n\n") : "");
  const memberSteps = t => Array.isArray(t?.steps) ? t.steps.filter(s => s?.kind === "subagent") : [];
  const crewMessages = t => Array.isArray(t.crewMessages) ? t.crewMessages.filter(Boolean) : [];
  const legacyConflict = step => step.state === "error" && !step.mergeState && String(step.detail || "").includes("未并入主持人的副本。");
  const replied = step => step.state === "ok" || legacyConflict(step);
  const memberName = (step, t) => {
    const peers = memberSteps(t).filter(s => s.provider === step.provider);
    const index = peers.findIndex(s => s.id === step.id);
    const name = agentName(step.provider || (step.kind === "consult" ? "codex" : ""));
    return [name + (peers.length > 1 && index >= 0 ? " " + (index + 1) : ""), step.name].filter(Boolean).join(" · ");
  };
  const memberLabel = (t, id) => {
    const step = memberSteps(t).find(s => s.memberID === id);
    return step ? memberName(step, t) : "成员 " + String(id).slice(0, 8);
  };
  const activeMember = (t, step) => !!t?.running && !!step?.memberID && step.state === "busy";
  const canAddMember = t => !!t?.running && t.phase !== "queued" && memberSteps(t).length > 0 &&
    (t.teamwork === "members" || (!t.teamwork && memberSteps(t).some(s => activeMember(t, s))));

  function steerNote(step) {
    const failed = step.state === "error";
    return el("div", "steer-note", el("p", "question", step.body || ""),
      span(failed ? "error" : "meta", step.state === "sent" ? "已引导" : failed ? step.detail || "未能送达引导" : "正在引导"));
  }
  function crewMessage(t, m) {
    const sender = memberSteps(t).some(s => s.memberID === m.senderID) ? "来自 " + memberLabel(t, m.senderID) : "";
    const failed = ["error", "failed"].includes(m.state);
    return el("div", "crew-message", el("p", "", m.text || ""),
      span(failed ? "error" : "meta", [sender, named(deliveryNames, m.state, "等待电脑确认"), m.detail].filter(Boolean).join(" · ")));
  }
  function memberCard(t, step) {
    const key = t.id + "/" + step.id;
    const conflict = legacyConflict(step);
    const states = { busy: ["进行中", "busy"], ok: ["已回复", "good"], error: ["未完成", "error"], stopped: ["已停止", "meta"], cancelled: ["已停止", "meta"] };
    let [label, tone] = conflict ? states.ok : named(states, step.state, ["协作中", "meta"]);
    // Show wording from the Mac, but never an untranslated internal code.
    if (/[^\x00-\x7f]/.test(step.crewStatus || "")) label = step.crewStatus;
    const body = el("div", "member-body");
    const head = button("member-head", "", () => {
      const open = body.hidden;
      visible(body, open);
      head.setAttribute("aria-expanded", String(open));
      if (open) openCards.add(key);
      else openCards.delete(key);
    }, icon(step.provider || "codex"), span("cut", memberName(step, t)), span(tone, label), icon("down"));
    visible(body, openCards.has(key));
    head.setAttribute("aria-expanded", String(!body.hidden));
    const card = el("section", "member-card", head);
    if (step.body) card.append(el("p", "member-brief", step.body));
    if (conflict || (step.mergeState && !(step.mergeState === "none" && step.state === "busy"))) {
      const [merge, mergeTone] = conflict ? mergeNames.conflict : named(mergeNames, step.mergeState, ["状态待确认", "meta"]);
      card.append(el("p", "", "合并 · ", span(mergeTone, merge), step.mergeDetail ? " · " + step.mergeDetail : ""));
    }
    if (step.checkDetail) (step.checkState === "none" ? body : card).append(
      el("p", ["error", "failed", "interrupted"].includes(step.checkState) ? "caution" : "meta", step.checkDetail));
    if (step.scopeWarning) card.append(el("p", "caution", step.scopeWarning));
    if (step.state === "error" && !conflict && step.detail) card.append(el("p", "error", step.detail));
    else if (step.detail) body.append(answerText(step.detail), copyButton(step.detail, "复制成员答复"));
    if (step.body) body.append(el("p", "meta", "分工 · " + step.body));
    const lists = [["前置成员", (step.dependencies || []).map(id => memberLabel(t, id))], ["工作范围", step.writeScopes || []], ["实际改动", step.changedPaths || []]];
    for (const [title, values] of lists) if (values.length) body.append(el("p", "meta", title + " · " + values.join("、")));
    const messages = step.memberID ? crewMessages(t).filter(m => m.memberID === step.memberID) : [];
    for (const m of messages) (["error", "failed"].includes(m.state) ? card : body).append(crewMessage(t, m));
    if (!body.childElementCount) body.append(el("p", "meta", "还没有更多内容。"));
    card.append(body);
    const bar = el("div", "actions");
    if (activeMember(t, step)) {
      const pending = commands.get(commandKey(t.id, "messageMember", step.memberID))?.body;
      bar.append(button("text-action", "", () => messagePanel(t.id, step), pending ? "核对消息" : "发消息"));
    }
    if (step.kind === "subagent" && step.memberID && step.provider && replied(step)) {
      bar.append(button("text-action", "", () => followUp(step), "定向追问"));
    }
    if (messages.length) bar.append(span("meta", messages.length + " 条消息"));
    if (bar.childElementCount) card.append(bar);
    return card;
  }
  function followUp(step) {
    if (queue.has(route)) return tell("上一条消息还在等电脑确认，请稍后再追问。");
    const members = extras.get(route)?.members || [];
    if (members.length && members[0].followUpJID !== step.id) {
      crewPanel();
      tell("请先发送或移除已选的协作成员。");
      return;
    }
    const model = provider(step.provider)?.models?.some(m => m.id === step.name) ? step.name : "";
    editExtra(value => {
      value.members = [{ provider: step.provider, model, effort: "", memberID: step.memberID, followUpJID: step.id }];
    });
    $("prompt").focus();
  }

  function requires(members, from, id, seen = new Set()) {
    if (from === id) return true;
    if (seen.has(from)) return false;
    seen.add(from);
    return (members.find(m => m.memberID === from)?.dependencies || []).some(next => requires(members, next, id, seen));
  }
  function memberFields(m, peers, save, repaint) {
    const fields = el("div", "", ...modelFields(m, repaint, save),
      textArea("分工（可选）", m.assignment, "这位成员负责什么", value => { m.assignment = value; save(); }),
      textArea("工作范围（可选，每行一个）", m.scopes, "例如：Sources/Editor", value => { m.scopes = value; save(); }));
    if (peers.length) fields.append(note("等待哪些成员完成后再开始"));
    for (const peer of peers) {
      const toggle = el("input", "switch");
      toggle.type = "checkbox";
      toggle.checked = !!m.dependencies?.includes(peer.id);
      toggle.disabled = !!peer.blocked;
      toggle.addEventListener("change", () => {
        const rest = (m.dependencies || []).filter(id => id !== peer.id);
        m.dependencies = toggle.checked ? [...rest, peer.id] : rest;
        save();
        repaint();
      });
      fields.append(el("label", "field", span("", peer.label), toggle));
    }
    return fields;
  }
  function crewPanel() {
    openPanel("本轮协作");
    const panel = $("panel");
    const save = () => editExtra(() => {});
    function paint() {
      const members = extras.get(route)?.members || [];
      const asked = members.some(m => m.followUpJID);
      const label = m => "成员 " + (members.indexOf(m) + 1) + " · " + agentName(m.provider);
      const host = config()?.targets[0];
      panel.replaceChildren(note(asked ? "只向原成员追问，会带上其原答复。" :
        (host ? targetName(host) + " 主持并汇总。" : "") + "成员沿用主持人的工作模式和合并偏好。"));
      for (const m of members) {
        panel.append(el("div", "ref-row", el("h3", "row", label(m)), button("text-action", "移除 " + label(m), () => {
          editExtra(value => {
            value.members = members.filter(item => item !== m);
            for (const item of value.members) item.dependencies = item.dependencies?.filter(id => id !== m.memberID);
          });
          paint();
        }, "移除")));
        if (asked) continue;
        const peers = members.filter(item => item !== m).map(item => ({ id: item.memberID, label: label(item),
          blocked: requires(members, item.memberID, m.memberID) }));
        panel.append(memberFields(m, peers, save, paint));
      }
      if (asked) return;
      panel.append(el("h3", "", "添加成员"), el("div", "invite", ...state.providers.map(p =>
        button("secondary", "添加 " + p.title, () => {
          editExtra(value => { value.members = [...members, newMember(p.id)]; });
          paint();
        }, p.title))));
    }
    paint();
  }
  const newMember = id => ({ provider: id, model: "", effort: "", assignment: "", scopes: "", dependencies: [], memberID: requestID() });

  // Goal and member commands retry one immutable request, never a second copy.
  const commandKey = (jid, action, member = "") => JSON.stringify([jid, action, member]);
  const commandNotes = { pauseGoal: "已请求在本轮后暂停", resumeGoal: "已请求继续目标", messageMember: "消息已提交", addMember: "已请求增派成员",
    startTeam: "已请求开始协作，成员进度会显示在新的一轮里。" };
  const commandState = jid => [...commands.values()].filter(entry => entry.body?.id === jid)
    .map(entry => [entry.body.requestID, commanding.has(entry), entry.accepted]);
  function dropCommandBody(key, entry) {
    delete entry.body;
    if (!entry.text && !entry.member) commands.delete(key);
  }
  async function runCommand(id, action, fields = {}) {
    const key = commandKey(id, action, fields.memberID);
    const entry = commands.get(key) || {};
    if (commanding.has(entry) || entry.accepted) return;
    if (action === "startTeam" && !canStartTeam(liveTurn(id))) return;
    if (!entry.body) {
      if (!reachable()) return tell("还未连上电脑，恢复连接后再试。");
      entry.body = { id, action, requestID: requestID(), ...fields };
    }
    commands.set(key, entry);
    commanding.add(entry);
    if (!saveWork()) tell("浏览器无法保存这项操作，请先保持本页打开。");
    render();
    let message = "";
    try {
      const reply = await api.command(entry.body);
      if (commands.get(key) !== entry || !api.connected()) return;
      if (reply.ok !== true) throw new RequestError(reply.error || "电脑没有确认这次操作。", 400);
      if (action === "startTeam") entry.accepted = true;
      else commands.delete(key);
      message = commandNotes[action];
    } catch (e) {
      if (commands.get(key) !== entry || !api.connected()) return;
      if (!e.transient) dropCommandBody(key, entry);
      message = e.transient ? "没有收到电脑的确认，可以重试，同一条请求不会重复执行。" : e.message;
    } finally {
      commanding.delete(entry);
      if (message) {
        saveWork();
        serial++;
        render();
        tell(message);
        wake();
      }
    }
  }
  function settleCommands() {
    let changed = false;
    for (const [key, entry] of commands) {
      const body = entry.body;
      const t = body && !commanding.has(entry) && detail?.turns.find(turn => turn.id === body.id);
      if (!t) continue;
      let accepted;
      if (body.action === "messageMember") accepted = crewMessages(t).some(m => String(m.requestID).endsWith(body.requestID));
      else if (body.action === "addMember") accepted = memberSteps(t).some(s => s.memberID === body.member.memberID);
      else if (body.action === "startTeam") accepted = !canStartTeam(t);
      else accepted = !(body.action === "pauseGoal" ? canPause(t) : canResume(t));
      if (accepted) commands.delete(key);
      else if (!t.running && ["messageMember", "addMember"].includes(body.action)) dropCommandBody(key, entry);
      else continue;
      changed = true;
    }
    if (changed) saveWork();
  }
  const liveTurn = jid => detail?.turns.find(t => t.id === jid);
  function commandPanel({ jid, action, memberID, title, hint, label, required, live }) {
    const key = commandKey(jid, action, memberID);
    openPanel(title);
    text("close", "收起");
    let submitted = !!commands.get(key)?.body;
    const context = note(hint);
    const input = el("textarea", "ask-input");
    input.rows = 3;
    input.setAttribute("aria-label", title);
    input.placeholder = required ? "输入消息…" : "补充说明（可选）";
    input.value = commands.get(key)?.text || "";
    const submit = button("primary", "", () => {
      const value = input.value.trim();
      if (submit.disabled || (required && !value)) return;
      if (!commands.get(key)?.body && !reachable()) return tell("还未连上电脑，恢复连接后再试。");
      submitted = true;
      const fields = memberID ? { memberID } : {};
      if (value) fields.text = value;
      runCommand(jid, action, fields);
    }, label);
    $("panel").append(context, input, submit);
    sheetRefresh = () => {
      const entry = commands.get(key);
      const open = live();
      if (!entry && (submitted || !open)) return closePanel();
      const busy = commanding.has(entry);
      context.textContent = open ? hint : "任务状态已变化，草稿仍可复制。";
      input.readOnly = !open || !!entry?.body;
      submit.disabled = !open || busy || (required && !input.value.trim());
      submit.textContent = busy ? "正在提交…" : entry?.body ? "重试原请求" : label;
    };
    input.addEventListener("input", () => {
      const entry = commands.get(key) || {};
      entry.text = input.value;
      if (input.value) commands.set(key, entry);
      else commands.delete(key);
      // Editing after an explicit rejection starts a new, still unsent message.
      submitted = false;
      saveWork();
      submit.disabled = required && !input.value.trim();
    });
    sheetRefresh();
    input.focus();
  }
  function messagePanel(jid, step) {
    commandPanel({ jid, action: "messageMember", memberID: step.memberID, title: "发消息给 " + memberName(step, liveTurn(jid)),
      hint: step.body || "消息只发给这位成员。", label: "发送消息", required: true,
      live: () => activeMember(liveTurn(jid), memberSteps(liveTurn(jid)).find(s => s.id === step.id)) });
  }
  function addMemberPanel(jid) {
    const key = commandKey(jid, "addMember");
    if (!state.providers.length) return;
    openPanel("增派成员");
    text("close", "收起");
    if (!commands.has(key)) commands.set(key, { member: newMember(firstProvider()) });
    const save = () => saveWork();
    let drawn = "";
    function paint() {
      const entry = commands.get(key);
      const t = liveTurn(jid);
      if (!entry) return closePanel();
      const m = entry.member;
      const busy = commanding.has(entry);
      const open = canAddMember(t);
      const panel = $("panel");
      panel.replaceChildren(note(open ? "新成员会加入正在执行的这一轮。" : "本轮已结束，不能再增派成员。"));
      if (!entry.body && open) {
        const choices = state.providers.map(p => [p.id, p.title]);
        const peers = memberSteps(t).filter(s => s.memberID).map(s => ({ id: s.memberID, label: memberName(s, t) }));
        panel.append(selectField("智能体", choices, m.provider, value => {
          Object.assign(m, { provider: value, model: "", effort: "" });
          paint();
        }, save), memberFields(m, peers, save, paint));
      }
      const submit = button("primary", "", () => {
        if (!scopeList(m.scopes).every(validScope)) return tell("工作范围请填写项目内的相对路径。");
        const mode = detail.session.mode || "agent";
        runCommand(jid, "addMember", { member: memberBody(m, mode) });
      }, busy ? "正在提交…" : entry.body ? "重试原请求" : "加入本轮");
      submit.disabled = busy || !open;
      panel.append(submit);
    }
    sheetRefresh = () => {
      const entry = commands.get(key);
      const next = JSON.stringify([!!entry, !!entry?.body, commanding.has(entry), canAddMember(liveTurn(jid))]);
      if (next === drawn) return;
      drawn = next;
      paint();
    };
    sheetRefresh();
  }

  const goalStates = {
    active: ["进行中", "busy"], checking: ["正在验收", "busy"], pausing: ["本轮后暂停", "busy"], paused: ["已暂停", "caution"],
    retrying: ["准备下一轮", "busy"], waiting: ["等待答复", "caution"], blocked: ["需要接手", "error"],
    passed: ["已达成", "good"], cancelled: ["已停止", "meta"]
  };
  const canPause = t => ["active", "checking", "retrying"].includes(t?.goal?.state) && !t.goal.nextJID;
  const canResume = t => ["paused", "blocked"].includes(t?.goal?.state) && (t.goal.canResume === true || t.canResume === true) && !t.goal.nextJID;
  function goalSummary(s) {
    const goal = liny2() && s.goal;
    if (!goal || ["passed", "cancelled"].includes(goal.state)) return "";
    const label = named(goalStates, goal.state, null)?.[0];
    return label ? "目标 · " + label : "";
  }
  // The host listed the split in its answer. Mac sends this only while it still waits for a decision.
  function proposalMembers(t) {
    const members = t?.teamProposal?.members;
    if (t?.running || (t?.phase && t.phase !== "done") || !Array.isArray(members)) return [];
    return members.every(m => typeof m?.provider === "string" && m.provider.trim()) ? members : [];
  }
  function canStartTeam(t) {
    const rows = proposalMembers(t);
    return liny2() && rows.length && rows.every(m => m.enabled !== false);
  }
  function proposalCard(t) {
    const members = proposalMembers(t);
    const names = list => [...new Set(list.map(m => agentName(m.provider)))].join("、");
    const stopped = members.filter(m => m.enabled === false);
    const card = el("section", "goal-card", el("div", "goal-head",
      el("strong", "", "建议 " + members.length + " 位成员协作"), span("meta", names(members))));
    if (stopped.length) {
      card.append(el("p", "meta", names(stopped) + " 已停用。请在电脑的「模型与智能体」中启用，或在电脑上调整这份分工。"));
      return card;
    }
    const entry = commands.get(commandKey(t.id, "startTeam"));
    const busy = commanding.has(entry);
    const start = button("text-action", "", () => runCommand(t.id, "startTeam"),
      icon("team"), busy ? "正在提交…" : entry?.accepted ? "已受理，正在同步进度…" : entry?.body ? "重试开始协作" : "开始协作");
    start.disabled = busy || !!entry?.accepted;
    if (entry?.body && !busy && !entry.accepted) {
      card.append(el("p", "meta", "暂未收到电脑的确认。重新连上后可点「重试开始协作」，沿用同一个请求。"));
    }
    card.append(el("p", "meta", "按回复里的分工派发，完成后由 " + (t.botName || agentName(t.provider)) + " 汇总。要改成员或分工请在电脑上点「调整」。"),
      el("div", "actions", start));
    return card;
  }
  function goalCard(t) {
    const goal = t.goal;
    const [label, tone] = named(goalStates, goal.state, ["状态待确认", "meta"]);
    const card = el("section", "goal-card", el("div", "goal-head",
      el("strong", "", "目标" + (goal.round > 0 ? " · 第 " + goal.round + " 轮" : "")), span(tone, label)));
    if (goal.objective && goal.objective !== t.prompt) card.append(el("p", "", goal.objective));
    if (goal.detail) card.append(el("p", "meta", goal.detail));
    if (goal.command) card.append(span("meta", "验收命令"), el("pre", "check-log", goal.command));
    const bar = el("div", "actions");
    if (canPause(t)) {
      const entry = commands.get(commandKey(t.id, "pauseGoal"));
      const busy = commanding.has(entry);
      const pause = button("text-action", "", () => runCommand(t.id, "pauseGoal"),
        busy ? "正在提交…" : entry?.body ? "重试暂停" : "本轮后暂停");
      pause.disabled = busy;
      bar.append(pause);
    }
    if (canResume(t)) bar.append(button("text-action", "", () => commandPanel({ jid: t.id, action: "resumeGoal",
      title: "继续目标", hint: goal.detail || "从当前进度继续，可以补充新的要求。", label: "继续",
      live: () => canResume(liveTurn(t.id)) }), "继续目标"));
    for (const [title, jid] of [["上一轮", goal.previousJID], ["下一轮", goal.nextJID]]) {
      if (jid && liveTurn(jid)) bar.append(button("text-action", "", () => jumpTo(jid), title));
    }
    if (bar.childElementCount) card.append(bar);
    return card;
  }
  const goalNotices = { passed: "目标已达成", blocked: "目标需要接手", waiting: "目标等待答复", paused: "目标已暂停" };
  // Every state is remembered, but the first index only sets the starting point.
  function noteGoals() {
    const live = new Set();
    for (const s of state.sessions) {
      const goal = s.goal;
      if (!goal || typeof goal.id !== "string") continue;
      const key = JSON.stringify([goal.id, goal.round, goal.state]);
      live.add(key);
      if (goalSeen.has(key)) continue;
      goalSeen.add(key);
      if (goalsPrimed && named(goalNotices, goal.state)) goalAlerts.set(s.id, { key, state: goal.state });
    }
    goalsPrimed = true;
    for (const [sid, alert] of goalAlerts) if (sid === route || !live.has(alert.key)) goalAlerts.delete(sid);
  }
  function renderGoalAlerts() {
    const rows = [...goalAlerts].filter(([sid]) => session(sid)).map(([id, alert]) => ({ id, ...alert, title: session(id).title || "新对话" }));
    visible($("goalAlerts"), rows.length > 0);
    reconcile($("goalAlerts"), rows, alert => {
      const label = named(goalNotices, alert.state);
      return el("div", "goal-alert",
        button("", label + "，进入 " + alert.title, () => navigate(alert.id), el("strong", "", label), span("cut", alert.title), icon("right")),
        button("", "忽略提醒 " + alert.title, () => { goalAlerts.delete(alert.id); renderGoalAlerts(); }, "忽略"));
    });
  }

  // Retry the immutable original request, including the target order and ID.
  // Navigation never redirects an acknowledgement to another conversation.
  function cancelUnsent(body) {
    if (queue.get(body.sid) !== body || !notStarted.delete(body.requestID)) return;
    queue.delete(body.sid);
    saveWork();
    if (loaded) render();
  }
  function submit(event) {
    event.preventDefault();
    const prefs = config();
    const prompt = $("prompt").value.trim();
    if (!prefs || !prompt || queue.has(route) || !prefs.targets.length) return;
    if (staleTarget(prefs)) { destinationPanel(); return; }
    const extra = extras.get(route);
    if (extraIssue(prefs, extra)) { extrasPanel(); return; }
    const preset = !route && prefs.teamPreset;
    const targets = preset ? [] : prefs.targets.map(target);
    const auto = preset ? false : targets.length === 1 ? targets[0].auto ?? prefs.auto : prefs.auto;
    const body = { requestID: requestID(), pid: prefs.pid, sid: route, prompt, auto, targets };
    if (preset) body.teamPreset = { id: preset.id, revision: preset.revision };
    if (extra?.goal) body.goalCommand = extra.goal.command.trim();
    if (extra?.refs) body.sessionRefs = extra.refs.map(ref => ({ ...ref }));
    if (extra?.members) body.collaborators = extra.members.map(m => memberBody(m, targets[0].mode));
    queue.set(route, body);
    const dispatchNow = reachable();
    if (!dispatchNow) notStarted.add(body.requestID);
    if (!saveWork()) tell("浏览器无法保存待发送消息，请先保持本页打开。");
    $("prompt").blur();
    render();
    if (dispatchNow) deliver(body);
  }

  async function deliver(body) {
    const id = body.sid;
    if (sending.has(id) || queue.get(id) !== body) return;
    if (notStarted.has(body.requestID)) {
      const stale = staleTarget(body);
      if (stale) {
        cancelUnsent(body);
        if (id === route) tell(staleReason(stale) + "，任务还未发出。");
        return;
      }
      const issue = extraIssue(body, extras.get(id));
      if (issue) {
        cancelUnsent(body);
        if (id === route) tell(issue + "任务还未发出。");
        return;
      }
      // After this point only the Mac can say whether the job was accepted.
      notStarted.delete(body.requestID);
      saveWork();
    }
    sending.add(id);
    if (id === route) renderComposer();
    let refresh = false;
    try {
      const { sids } = await api.send(body);
      if (queue.get(id) !== body || !api.connected()) return;
      if (!Array.isArray(sids) || !sids.length || !sids.every(sid => typeof sid === "string" && sid)) throw new RequestError("电脑没有返回任务编号，正在确认这条任务是否已经收到。");
      // The Mac may have edited the template since an earlier send was
      // accepted. Open the result for the submitted flow, never its replacement.
      const preset = body.teamPreset && options.get(id)?.teamPreset;
      const result = ["relay", "synthesis", "review"].includes(preset?.flow) ? sids[sids.length - 1] : sids[0];
      if (sids.length > 1) {
        const members = sids.map((sid, i) => ({
          id: sid, name: body.teamPreset ? "成员 " + (i + 1) : targetName(body.targets[i] || {}),
          stage: memberStage(preset?.flow, i, sids.length)
        }));
        for (const member of members) teams.set(member.id, members);
      }
      queue.delete(id);
      drafts.delete(id);
      extras.delete(id);
      saveWork();
      if (id === route) {
        $("prompt").value = "";
        fitPrompt();
        if (!id) navigate(result);
        else bottom();
      } else tell("任务已发送，可在最近对话中查看。");
      refresh = true;
    } catch (e) {
      if (!api.connected() || queue.get(id) !== body) return;
      if (e.transient) connection(e.message);
      else {
        queue.delete(id);
        if (body.prompt && !drafts.has(id)) drafts.set(id, body.prompt);
        saveWork();
        if (body.teamPreset) refresh = true;
        tell(e.message + (e.message.endsWith("。") ? "" : "。") + "任务没有发出，内容还留在输入框里，可以改完再发。");
      }
    } finally {
      sending.delete(id);
      if (id === route && loaded) {
        renderComposer();
        if (!route) renderProviders();
      }
      if (refresh) wake();
    }
  }

  function wake() {
    clearTimeout(timer);
    if (syncing) { repeat = true; return; }
    sync();
  }
  async function sync() {
    if (syncing || document.hidden || needsScan) return;
    syncing = true;
    const stamp = serial;
    try {
      if (pairing) {
        landing("正在配对", "正在连接你的电脑…");
        if (!await api.pair()) tell("浏览器未允许保存配对，下次打开时需要重新扫码。");
      }
      if (!api.connected()) { unpaired(); return; }
      const id = route;
      pollRequest = controller();
      const signal = pollRequest?.signal;
      const current = id && session(id);
      const [index, thread] = await Promise.allSettled([api.state(signal), id ? api.session(id, signal, liny2() || !current || current.groupID) : null]);
      if (stamp !== serial || !api.connected()) return;
      if (index.status === "rejected") throw index.reason;
      if (!["projects", "sessions", "providers", "bots"].every(k => Array.isArray(index.value?.[k]))) {
        throw new RequestError("没有收到完整的设备状态，正在重新同步…");
      }
      if (thread.status === "rejected") {
        if ([400, 403, 404].includes(thread.reason.status)) {
          tell(thread.reason.message);
          navigate("", true);
          return;
        }
        throw thread.reason;
      }
      if (id && (thread.value?.session?.id !== id || !Array.isArray(thread.value?.turns))) {
        throw new RequestError("对话仍在同步，稍后重试。");
      }
      state = index.value;
      detail = thread.value;
      loadQuestions();
      settleCommands();
      if (liny2()) noteGoals();
      else goalAlerts.clear();
      // Never silently change the recipient or mode under an in-progress draft.
      if (!drafts.has(id) && !queue.has(id) && !extras.has(id) && !$("sheet").open) {
        const prefs = options.get(id);
        if (!prefs?.custom) options.delete(id);
        else prefs.targets = prefs.targets.map(t => t.botID && bot(t.botID) ? botTarget(bot(t.botID)) : t);
      }
      const first = !loaded;
      loaded = true;
      failures = 0;
      connection();
      if (first) $("prompt").value = drafts.get(route) || "";
      render();
      if (first) fitPrompt();
      if (window.navigator?.onLine !== false) {
        for (const body of queue.values()) deliver(body);
        for (const body of answers.values()) if (!recheck.delete(body)) deliverAnswer(body);
      }
    } catch (e) {
      if (stamp !== serial) return;
      failures++;
      if (pairing && !e.transient) {
        pairing = null;
        needsScan = true;
        landing("请重新扫码", (e.message || "配对码已失效。") + " 请在电脑上打开手机控制，扫描新二维码。");
        return;
      }
      if (loaded) connection(e.transient
        ? (e.message || "同步中断，正在恢复…") + " 电脑上已开始的任务不受影响，连上后会显示最新进度。"
        : e.message || "同步中断，正在恢复…");
      else if (pairing || api.connected()) {
        const pending = queue.size
          ? "还有 " + queue.size + " 条消息没收到电脑的确认，恢复连接后会自动再确认一次，不会重复发送。" : "";
        landing("暂时无法连接", [e.message || "请检查手机和电脑的网络。", pending].join(" ").trim(), true);
      }
    } finally {
      pollRequest = null;
      syncing = false;
      clearTimeout(timer);
      if (repeat) {
        repeat = false;
        if (pairing || api.connected()) wake();
      } else if (!needsScan && !document.hidden && (pairing || api.connected())) {
        const active = detail?.turns.some(t => t.running || t.verification?.state === "running" || localOperation(t))
          || state.sessions.some(s => s.running || ["active", "checking", "pausing", "retrying"].includes(s.goal?.state))
          || queue.size > 0 || answers.size > 0;
        const delay = failures ? Math.min(15000, 1000 * 2 ** Math.min(failures, 4)) : active ? 1350 : 4500;
        timer = setTimeout(wake, delay);
      }
    }
  }

  function viewport() {
    const v = window.visualViewport;
    const shell = $("shell");
    if ((!v || v.scale === 1) && window.innerHeight) {
      const height = Math.round(v?.height || window.innerHeight);
      shell.style.height = height + "px";
      shell.style.top = (v?.pageTop || 0) + "px";
      $("sheet").style.maxHeight = Math.floor(height * (height < 500 ? .96 : .87)) + "px";
      shell.classList.toggle("keyboard", height < window.innerHeight - 100);
      shell.classList.toggle("compact", height < 430);
      shell.classList.toggle("tight", height < 305);
      shell.classList.toggle("short", height < 220);
    }
    if (loaded) fitPrompt();
    if (route && follow) bottom();
  }
  function search(show) {
    visible($("queryField"), show);
    $("find").setAttribute("aria-expanded", String(show));
    if (show) $("query").focus();
    else { $("query").value = ""; renderList(); }
  }
  function start() {
    document.querySelectorAll("[data-icon]").forEach(node => node.append(icon(node.dataset.icon)));
    if (!pairing && api.connected()) loadWork();
    $("connection").addEventListener("click", devicePanel);
    $("retry").addEventListener("click", wake);
    $("pairRetry").addEventListener("click", wake);
    $("toggleQuestions").addEventListener("click", () => {
      const show = $("questions").hidden;
      visible($("questions"), show);
      $("toggleQuestions").setAttribute("aria-expanded", String(show));
    });
    $("recent").addEventListener("click", () => { onlyRunning = false; renderList(); });
    $("running").addEventListener("click", () => { onlyRunning = true; renderList(); });
    $("find").addEventListener("click", () => search($("queryField").hidden));
    $("clear").addEventListener("click", () => search(false));
    $("query").addEventListener("input", renderList);
    $("presets").addEventListener("click", presetPanel);
    $("parallel").addEventListener("click", agentsPanel);
    $("target").addEventListener("click", destinationPanel);
    $("settings").addEventListener("click", settingsPanel);
    $("project").addEventListener("click", projectPanel);
    $("goalOption").addEventListener("click", goalPanel);
    $("refsOption").addEventListener("click", () => refsPanel());
    $("crewOption").addEventListener("click", crewPanel);
    $("journal").addEventListener("click", journalPanel);
    $("close").addEventListener("click", () => {
      if ($("close").disabled) return;
      sheetCommit?.();
      closePanel();
    });
    $("shade").addEventListener("click", closePanel);
    document.addEventListener("keydown", event => {
      if ($("shade").hidden) return;
      if (event.key === "Escape") {
        event.preventDefault();
        if (sheetReturn) sheetReturn();
        else closePanel();
      } else if (event.key === "Tab") {
        const items = Array.from($("sheet").querySelectorAll("button:not(:disabled):not([hidden]),select,input,textarea"));
        const edge = event.shiftKey ? items[0] : items[items.length - 1];
        if (items.length && document.activeElement === edge) {
          event.preventDefault();
          (event.shiftKey ? items[items.length - 1] : items[0]).focus();
        }
      }
    });
    $("panelBack").addEventListener("click", () => sheetReturn?.());
    $("sheet").addEventListener("cancel", event => {
      event.preventDefault();
      if (sheetReturn) sheetReturn();
      else closePanel();
    });
    $("sheet").addEventListener("click", event => {
      if (event.target !== $("sheet")) return;
      const box = $("sheet").getBoundingClientRect();
      if (event.clientY < box.top || event.clientX < box.left || event.clientX > box.right || event.clientY > box.bottom) closePanel();
    });
    $("back").addEventListener("click", home);
    $("compose").addEventListener("click", () => {
      const prior = config();
      if (prior && !staleTarget(prior) && !drafts.has("") && !queue.has("")) {
        options.set("", { ...prior, custom: true, targets: prior.targets.map(t => ({ ...t })) });
        saveWork();
      }
      navigate("", true);
      $("prompt").focus();
    });
    $("main").addEventListener("scroll", () => {
      if (!route || !detail) return;
      const view = $("main");
      follow = view.scrollHeight - view.scrollTop - view.clientHeight < 76;
      visible($("latest"), !follow);
    }, { passive: true });
    $("latest").addEventListener("click", bottom);
    $("prompt").addEventListener("input", () => {
      if ($("prompt").value) drafts.set(route, $("prompt").value);
      else drafts.delete(route);
      saveWork();
      fitPrompt();
      sendState();
    });
    $("prompt").addEventListener("keydown", event => {
      if (event.key === "Enter" && !event.isComposing && (event.metaKey || event.ctrlKey)) submit(event);
    });
    $("composer").addEventListener("submit", submit);
    window.addEventListener("popstate", event => {
      if (api.connected()) navigate(event.state?.sid || "", true, true);
    });
    window.addEventListener("online", wake);
    window.addEventListener("offline", () => {
      if (!loaded) return;
      serial++;
      pollRequest?.abort();
      connection("手机暂时离线，恢复连接后继续同步。");
    });
    window.addEventListener("pageshow", event => { if (event.persisted) wake(); });
    document.addEventListener("visibilitychange", () => { if (!document.hidden) wake(); else clearTimeout(timer); });
    window.addEventListener("resize", viewport);
    window.visualViewport?.addEventListener("resize", viewport);
    window.visualViewport?.addEventListener("scroll", viewport);
    viewport();
    wake();
  }

  start();
})();
