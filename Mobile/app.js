(() => {
  "use strict";

  // Only this boundary handles pairing material and authorization headers.
  function readPairingCode() {
    const code = new URLSearchParams(location.hash.slice(1)).get("pair");
    if (location.hash || location.search) history.replaceState(null, "", "/");
    return code;
  }
  let pairing = readPairingCode();

  // localStorage follows a pairing across tabs. A discarded tab can keep
  // its sessionStorage without ever seeing another tab's storage event.
  // Save the owner and payload in one write. Android already binds the
  // encrypted work in Vault and never exposes the device token to JS.
  let workOwner = "";
  const storage = {
    async owner(token) {
      const data = Uint8Array.from("liny.web.work.v1:" + token, c => c.charCodeAt(0));
      const digest = await crypto.subtle.digest("SHA-256", data);
      return Array.from(new Uint8Array(digest), byte => byte.toString(16).padStart(2, "0")).join("");
    },
    // Keep the original active slot compatible with older clients. Park the
    // entire envelope (including receipts and answer IDs) under its own owner.
    // The previous owner may differ from workOwner after a tab was suspended.
    park(discard = false) {
      try {
        const tab = window.sessionStorage;
        const key = tab.getItem("minicode.work")?.startsWith("[") ? "minicode.scopedWork" : "minicode.work";
        const value = tab.getItem(key);
        const owner = value?.match(/^([0-9a-f]{64}):/)?.[1];
        if (!owner) return;
        const archive = "minicode.computerWork." + owner;
        if (discard && owner === workOwner) tab.removeItem(archive);
        else tab.setItem(archive, value);
        tab.removeItem(key);
      } catch { /* Leave the tagged original intact on storage failure. */ }
    },
    get(area, key, unavailable = null) {
      try {
        if (key === "cancelled") key += "." + workOwner;
        let value = window[area].getItem("minicode." + key);
        if (key === "work" && value?.startsWith("[")) value = window[area].getItem("minicode.scopedWork");
        if (key !== "work") return value;
        if (!workOwner) return null;
        if (!value?.startsWith(workOwner + ":")) {
          if (value) this.park();
          value = window[area].getItem("minicode.computerWork." + workOwner);
          if (!value?.startsWith(workOwner + ":")) return null;
          this.put(area, "work", value.slice(workOwner.length + 1));
        }
        return value.slice(workOwner.length + 1);
      } catch { return unavailable; }
    },
    put(area, key, value) {
      try {
        if (key === "cancelled") key += "." + workOwner;
        if (key === "work" && value != null) {
          if (!workOwner) return false;
          value = workOwner + ":" + value;
        }
        if (key === "work" && window[area].getItem("minicode.work")?.startsWith("[")) key = "scopedWork";
        if (value == null) window[area].removeItem("minicode." + key);
        else window[area].setItem("minicode." + key, value);
        if (value && (key === "work" || key === "scopedWork")) window[area].removeItem("minicode.computerWork." + workOwner);
        return true;
      } catch { return false; }
    }
  };

  const imageRequest = item => !!item && ["imageRefs", "images", "attachments"].some(key => key in item);
  let draftImages;
  const retiredImages = new Set();
  function imageIssue(item, extra) {
    if (!imageRequest(item)) return "";
    return draftImages && Array.isArray(item.imageRefs) && item.imageRefs.length
      ? draftImages.issue(item, extra) : "图片不可用，请在原手机上核对。";
  }
  const requestID = () => Array.from(crypto.getRandomValues(new Uint8Array(16)),
    byte => byte.toString(16).padStart(2, "0")).join("");

  const offlineNotice = "手机暂时离线，恢复连接后继续同步。";
  class RequestError extends Error {
    constructor(message, status = 0) {
      super(message);
      this.status = status;
    }
    get transient() { return !this.status || this.status >= 500 || [408, 429].includes(this.status); }
  }

  const api = (() => {
    let token = storage.get("localStorage", "token"), memoryOnly = false;
    let generation = 0;
    function directory() {
      try {
        return JSON.parse(storage.get("localStorage", "computers") || "[]")
          .filter(row => row?.id && typeof row.token === "string" && row.token);
      } catch { return []; }
    }
    function storeDirectory(rows) {
      return storage.put("localStorage", "computers", rows.length ? JSON.stringify(rows) : null);
    }
    function remember() {
      if (!storage.owner || !token || memoryOnly || storage.get("localStorage", "token") !== token) return;
      const rows = directory();
      if (!rows.some(row => row.token === token)) {
        const number = rows.reduce((last, row) => Math.max(last, row.number || 0), 0) + 1;
        storeDirectory([...rows, { id: requestID(), number, token, alias: "" }]);
      }
    }
    remember();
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
    function adoptPairing(value) {
      if (value === token) return;
      generation++;
      token = value;
      memoryOnly = false;
      storage.park(!value);
      unpaired();
      if (token) needsScan = false;
    }
    window.addEventListener("storage", event => {
      if (!storage.owner || (event.key !== "minicode.token" && event.key !== null)) return;
      // A frozen tab can receive an older event after it has resumed.
      const value = event.storageArea ? storage.get("localStorage", "token", event.newValue) : event.newValue;
      if (value === token) return;
      adoptPairing(value);
      if (token) wake();
    });
    function replace(value) {
      const previous = token;
      generation++;
      token = value;
      if (storage.owner) {
        storage.park(!value);
        if (!value) {
          storeDirectory(directory().filter(row => row.token !== previous));
          if (workOwner) storage.put("sessionStorage", "computerWork." + workOwner, null);
        }
      } else storage.put("sessionStorage", "work", null);
      // Another tab may have paired before this tab sees its storage event.
      // The old desktop can retire only its own saved credential.
      if (value == null && storage.owner && storage.get("localStorage", "token") !== previous) return true;
      memoryOnly = !storage.put("localStorage", "token", value);
      remember();
      return !memoryOnly;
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
        throw new RequestError(window.navigator?.onLine === false ? offlineNotice : "暂时连不上电脑，正在重连…");
      }
      const data = await response.json().catch(() => null);
      if (epoch !== generation || signal?.aborted) throw new RequestError("连接已更新。");
      if (response.linySource === "relay") throw new RequestError(data?.error || "中继暂时无法连接。", 503);
      if (response.status === 401 && path !== "/pair") {
        if (response.linySource !== "desktop" || typeof data?.error !== "string" || !data.error.trim()) {
          throw new RequestError("暂时无法核对配对，请检查连接地址和电脑上的配对列表。", 503);
        }
        replace(null);
        unpaired("配对已失效。请在电脑的 Liny 里打开手机控制，再用相机扫描新二维码。");
        throw new RequestError("请重新扫码配对。", 401);
      }
      if (!response.ok || !data) {
        let message = typeof data?.error === "string" ? data.error
          : response.status === 503 && typeof data?.message === "string" ? data.message : "没有收到完整的响应，请重试。";
        if (response.status === 504 && (path === "/answer" || path === "/action")) {
          message = "等待电脑确认，请刷新并核对原任务。";
        }
        if ((token && message.includes(token)) || (pairing && message.includes(pairing))) message = "连接失败，请重试。";
        // Older Macs used 400 for an unconfirmed engine receipt. Only the
        // original messages from those handlers have the same meaning as 503.
        if (response.status === 400 && (path === "/action" || path === "/answer") && [
          "尚未收到处理回执，请刷新后查看。", "暂未收到处理回执。刷新后可用原请求重试。",
          "连接已断开，重新连接后请刷新问题。", "Mac 正在恢复本地服务，请稍后重试。",
          "本地服务正在连接，请稍后重试。", "本地服务正在连接，恢复后请重试。"
        ].includes(message)) throw new RequestError(message, 503);
        throw new RequestError(message.replace(/\bminicode\b/gi, "Liny"), response.ok ? 0 : response.status);
      }
      return data;
    }
    return {
      connected: () => !!token,
      pairingChanged: () => storage.owner && !memoryOnly && storage.get("localStorage", "token", token) !== token,
      computers() {
        if (!storage.owner) return JSON.parse(window.LinyPhone?.computers?.() || "[]");
        return directory().map(row => ({ id: row.id, number: row.number, alias: row.alias, active: row.token === token }));
      },
      renameComputer(id, alias) {
        if (!storage.owner) return window.LinyPhone.renameComputer(id, alias);
        const rows = directory(), row = rows.find(r => r.id === id);
        if (!row) return false;
        row.alias = alias;
        return storeDirectory(rows);
      },
      async computerState(id, signal) {
        const headers = { Accept: "application/json" };
        if (storage.owner) {
          const row = directory().find(r => r.id === id);
          if (!row) throw new RequestError("电脑已移除。");
          headers.Authorization = "Bearer " + row.token;
        }
        // A read-only catalog request must never revoke or mutate another
        // computer's active connection, or implicitly mark a thread read.
        const response = await window.miniRequest(storage.owner ? "/state" : "/computer/" + id,
          { method: "GET", headers, signal, credentials: "omit", cache: "no-store", referrerPolicy: "no-referrer" });
        if (!response.ok) throw new RequestError("暂时无法连接。");
        const data = await response.json();
        if (!Array.isArray(data?.sessions)) throw new RequestError("缺少任务列表。");
        return data;
      },
      selectComputer(id, sid) {
        if (!storage.owner) {
          window.androidFlushDraft?.();
          return window.LinyPhone.selectComputer(id, sid);
        }
        const row = directory().find(r => r.id === id);
        if (!row) return false;
        replace(row.token);
        unpaired();
        needsScan = false;
        route = sid;
        wake();
        return true;
      },
      resume() {
        // BFCache may restore this entire document before storage events.
        // Retire the old outbox before any state read can release it.
        if (storage.owner && !pairing && !memoryOnly) adoptPairing(storage.get("localStorage", "token", token));
        wake();
      },
      async restoreWork() {
        const epoch = generation;
        const owner = await storage.owner(token);
        if (epoch !== generation) return;
        workOwner = owner;
        if (history.state?.owner && history.state.owner !== owner) {
          route = "";
          history.replaceState(null, "", "/");
        }
        if (route && !history.state) history.replaceState({ sid: route, owner, fromHome: true }, "", "/");
        loadWork();
      },
      async pair() {
        const data = await request("/pair", { code: pairing, name: "手机" });
        if (!data.token || typeof data.token !== "string") throw new RequestError("配对未完成，请重新扫码。", 400);
        pairing = null;
        return replace(data.token);
      },
      state: (signal, known) => request("/state" + (known ? "?knownProviders=" + known : ""), undefined, signal),
      session: (id, signal, details, known, prefix) => request("/session?id=" + encodeURIComponent(id)
        + (details ? "&details=1" : "") + (known ? "&knownTurns=" + known : "")
        + (prefix ? "&knownPrefix=" + prefix : ""), undefined, signal),
      receipt: (id, signal) => request("/receipt?id=" + encodeURIComponent(id), undefined, signal),
      diff: (id, path, signal, metadata = false) => request("/diff?id=" + encodeURIComponent(id) +
        "&path=" + encodeURIComponent(path) + (metadata ? "&meta=1" : ""), undefined, signal),
      sources: (id, signal) => request("/sources?id=" + encodeURIComponent(id), undefined, signal),
      prompts: (body, signal) => request("/prompts", body, signal),
      prompt: (body, signal) => request("/prompt", body, signal),
      // An older Mac would ignore unknown fields, so new options have their own route.
      send: body => request(imageRequest(body) ? "/send-images" : body.steerTo ? "/compose"
        : ["goalCommand", "sessionRefs", "collaborators"].some(key => key in body) ? "/work" : "/send", body),
      answer: body => request("/answer", body),
      action: (id, action) => request("/action", { id, action }),
      command: body => request("/action", body),
      async revoke() {
        const receipt = await request("/revoke", {});
        if (receipt.ok !== true) throw new RequestError("电脑还没有确认断开配对，请重试。");
        replace(null);
      }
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
    image: "M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2Zm-2 14 5-5 4 4 4-5 5 6M9 8a1 1 0 1 1-2 0 1 1 0 0 1 2 0Z",
    down: "m6 9 6 6 6-6", left: "m15 5-7 7 7 7", right: "m9 5 7 7-7 7",
    up: "m6 15 6-6 6 6", close: "M6 6l12 12M18 6 6 18",
    send: "M12 20V4m-7 7 7-7 7 7", bottom: "M12 4v16m-7-7 7 7 7-7",
    expand: "M14 4h6v6m0-6-6 6M4 14v6h6m-6 0 6-6",
    collapse: "M20 10h-6V4m0 6 6-6M4 14h6v6m0-6-6 6",
    search: "M17 10a7 7 0 1 1-14 0 7 7 0 0 1 14 0Zm-2 5 6 6",
    team: "M14 8a4 4 0 1 1-8 0 4 4 0 0 1 8 0ZM2 20a8 6 0 0 1 16 0M17 4a4 4 0 0 1 0 8m2 3q3 1 3 5",
    sliders: "M3 7h3m5 0h10M3 17h10m5 0h3M11 7a2.5 2.5 0 1 1-5 0 2.5 2.5 0 0 1 5 0Zm7 10a2.5 2.5 0 1 1-5 0 2.5 2.5 0 0 1 5 0Z",
    compose: "M11 4H5a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2v-6M8 16l1-4L19 2l3 3-10 10Z",
    folder: "M2 6a2 2 0 0 1 2-2h5l2 2h9a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2ZM2 9h20",
    check: "m5 12 5 5 9-10", circle: "M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0Z",
    bolt: "M14 2 4 14h7l-1 8 10-12h-7Z",
    recover: "M4 10h6M4 10V4m0 6a8.5 8.5 0 1 1 1 7",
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
  // A long conversation contains thousands of identical SVGs. Clone the
  // inert template, never an element that has already joined the live page.
  const iconTemplates = new Map();
  function icon(name) {
    if (!Object.prototype.hasOwnProperty.call(paths, name)) name = "bot";
    const template = iconTemplates.get(name);
    if (template) return template.cloneNode(true);
    const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    const path = document.createElementNS(svg.namespaceURI, "path");
    svg.setAttribute("viewBox", "0 0 24 24");
    svg.setAttribute("aria-hidden", "true");
    svg.setAttribute("fill", name === "stop" ? "currentColor" : "none");
    svg.setAttribute("stroke", "currentColor");
    svg.setAttribute("stroke-width", "1.8");
    svg.setAttribute("stroke-linecap", "round");
    svg.setAttribute("stroke-linejoin", "round");
    path.setAttribute("d", paths[name]);
    svg.append(path);
    if (!svg.cloneNode) return svg;
    iconTemplates.set(name, svg);
    return svg.cloneNode(true);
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

  // Swift dictionaries may arrive in a different order on every poll.
  // Compare immutable wire snapshots directly, retaining array order.
  function sameData(a, b) {
    if (a === b) return true;
    if (!a || !b || typeof a !== "object" || typeof b !== "object") return false;
    if (Array.isArray(a)) return Array.isArray(b) && a.length === b.length && a.every((v, i) => sameData(v, b[i]));
    if (Array.isArray(b)) return false;
    const keys = Object.keys(a);
    return keys.length === Object.keys(b).length && keys.every(key =>
      Object.prototype.hasOwnProperty.call(b, key) && sameData(a[key], b[key]));
  }
  function reconcileRow(item, row, make, signature, refresh) {
    const snapshot = signature(item);
    if (row && sameData(row.snapshot, snapshot)) {
      if (refresh) refresh(row, item);
      return row;
    }
    const next = make(item, row);
    next.rowKey = item.id;
    next.snapshot = snapshot;
    if (row && next !== row) row.replaceWith(next);
    return next;
  }
  // Reuse unchanged rows while polling, so selecting text and scrolling still work.
  function reconcile(host, items, make, signature = JSON.stringify, refresh) {
    // The usual full reply is already in order. Avoid indexing a live
    // HTMLCollection after every insertion, especially on a fresh thread.
    const rows = Array.from(host.children);
    let i = 0;
    while (i < rows.length && i < items.length && rows[i].rowKey === items[i].id) {
      reconcileRow(items[i], rows[i], make, signature, refresh);
      i++;
    }
    if (i === rows.length) {
      if (i === items.length) return;
      const batch = document.createDocumentFragment?.() || host;
      for (; i < items.length; i++) batch.append(reconcileRow(items[i], null, make, signature));
      if (batch !== host) host.append(batch);
      return;
    }
    const old = new Map(rows.slice(i).map(child => [child.rowKey, child]));
    for (; i < items.length; i++) {
      const item = items[i];
      const row = reconcileRow(item, old.get(item.id), make, signature, refresh);
      if (host.children[i] !== row) host.insertBefore(row, host.children[i] || null);
      old.delete(item.id);
    }
    old.forEach(node => node.remove());
  }

  const modes = { agent: "开发", edit: "编辑", ask: "问答" };
  const strengths = { none: "关闭", minimal: "极低", low: "低", medium: "中", high: "高", xhigh: "很高", max: "最高", ultra: "极高" };
  const blank = () => ({ projects: [], sessions: [], providers: [], bots: [] });
  let state = blank(), detail = null, route = history.state?.sid || "";
  let turnsCursor = null, turnIndex = null;
  let online = false, loaded = false, onlyRunning = false, follow = true, listOffset = 0;
  let needsScan = false;
  let serial = 0, timer, syncing = false, repeat = false, failures = 0;
  let toastTimer, sheetVersion = 0, sheetRefresh = null, sheetReturn = null;
  let sheetCommit = null, sheetFocus = null, pollRequest = null, diffRequest = null;
  let promptRevision = 0, cancelPromptRead = null;
  const controller = () => typeof AbortController !== "undefined" ? new AbortController() : null;
  const operations = new Map(), stepRequests = new Map(), sending = new Set();
  const drafts = new Map(), options = new Map(), queue = new Map(), teams = new Map();
  // Navigation state lives only in this tab. Never retain detached articles.
  const readingPlaces = new Map(), draftSelections = new Map();
  // One path per conversation, never the patch itself or a claim about its version.
  // A path can be reused across rounds. Store only the last patch version
  // actually shown in this conversation, never its text or the full directory.
  const viewedPatches = new Map();
  const reviewKey = (pid, sid, path) => JSON.stringify([pid, sid, path]);
  const recentDiffPaths = new Map();
  const notStarted = new Set();
  const questions = new Map(), answerDrafts = new Map(), answers = new Map();
  const answered = new Map();
  const answering = new Set(), recheck = new Set();
  const answerPositions = new Map(), answerCaptions = new Map();
  let answerSheet = null, answerReturn = null;
  let jumpTarget = null, finder = null;
  const readingMarks = new Map();
  let readingTimer, activeReading, pendingReading;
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
  // WebView's online flag can lag a handoff. Override it only after
  // Android reports a network and a fresh native sync has succeeded.
  let androidNetwork = false;
  const networkAvailable = () => (androidNetwork && online) || window.navigator?.onLine !== false;
  const reachable = () => online && networkAvailable();

  // Keep only compact receipts on this pairing. Pending bodies remain in
  // queue/answers/commands, which are the sole authority for sending anything.
  const deliveries = new Map();
  const deliveryTitles = {
    send: "任务", answer: "问题答复", messageMember: "成员消息", addMember: "增派成员",
    startTeam: "开始协作", pauseGoal: "暂停目标", resumeGoal: "继续目标"
  };
  function recordDelivery(body, state, fields = {}) {
    const id = body.requestID;
    const old = deliveries.get(id);
    const kind = body.action || (body.jid ? "answer" : "send");
    const q = kind === "answer" && questions.get(questionKey(body));
    const jid = body.jid || (body.action ? body.id : "");
    const sid = body.sid ?? q?.sid ?? (jid && liveTurn(jid) ? route : undefined);
    const item = { id, kind, time: Date.now() / 1000, jid, sid, pid: body.pid || q?.pid || session(sid)?.pid,
      ...old, state, ...fields };
    if (kind === "answer") item.question = questionKey(body);
    if (state !== "pending") {
      delete item.basis;
      deliveries.delete(id);
      // Never evict an unresolved request to make room for recent history.
      const settled = [...deliveries.values()].filter(row => row.state !== "pending");
      if (settled.length >= 40) deliveries.delete(settled[0].id);
    }
    deliveries.set(id, item);
  }
  function restoreDeliveries(work) {
    const saved = work.slice(9).find(item => Array.isArray(item?.deliveries));
    for (const row of saved?.deliveries || []) {
      if (typeof row?.id === "string" && named(deliveryTitles, row.kind)) deliveries.set(row.id, row);
    }
    // Existing installations have only envelopes. Missing notStarted means
    // the computer may already have the request, never that it is editable.
    for (const map of [queue, answers]) {
      for (const body of map.values()) if (!deliveries.has(body.requestID)) recordDelivery(body, "pending");
    }
    for (const entry of commands.values()) {
      if (entry.body && !deliveries.has(entry.body.requestID)) recordDelivery(entry.body, entry.accepted ? "accepted" : "pending");
    }
  }
  function checkReceipt(body, receipt, task = false) {
    const uncertain = new RequestError("回执不完整或编号不符，正在等电脑确认。");
    if (receipt.requestID !== undefined && receipt.requestID !== body.requestID) throw uncertain;
    if (body.jid && receipt.jid !== undefined && receipt.jid !== body.jid) throw uncertain;
    if (body.id && receipt.id !== undefined && receipt.id !== body.id) throw uncertain;
    if (receipt.ok === false) {
      throw new RequestError(typeof receipt.error === "string" && receipt.error || "电脑未受理这次请求。", 400);
    }
    if (!task) {
      if (receipt.ok !== true) throw uncertain;
      return;
    }
    if (receipt.ok !== undefined && receipt.ok !== true) throw uncertain;
  }
  function rejectedDelivery(body, error) {
    recordDelivery(body, "rejected", { reason: clip(error.message, 150) });
  }
  const guideResults = { sent: "已引导", error: "引导未送达" };
  function guideForReceipt(jid) {
    if (!turnIndex || turnIndex.positions.has(jid)) return;
    return turnIndex.guides?.get(jid) || turnIndex.prefix?.guides?.get(jid);
  }
  function observeDeliveries() {
    let changed = false;
    for (const item of deliveries.values()) {
      // A conversation can have many simultaneous turns. A session-wide
      // status cannot establish what happened to any one of them.
      if (item.kind !== "send" || item.state !== "accepted" || item.sid !== route || !item.jid) continue;
      const t = liveTurn(item.jid);
      const guide = !t && guideForReceipt(item.jid);
      if (!t && !guide) continue;
      const result = guide ? named(guideResults, guide.state, "已受理 · 引导待确认")
        : t.phase === "rejected" ? "电脑未能派发"
        : t.phase === "pending" || t.running ? ""
        : t.running === false || ["done", "error", "cancelled", "failed"].includes(t.phase)
          ? ["error", "failed"].includes(t.phase) ? "已结束 · 失败" : t.phase === "cancelled" ? "已结束 · 已停止" : "已结束"
          : "";
      if ((item.result || "") !== result) {
        item.result = result;
        changed = true;
      }
    }
    if (changed) saveWork();
  }
  function deliveryAccess() {
    const button = $("deliveries");
    visible(button, !route && api.connected() && !!deliveries.size);
    const count = [...deliveries.values()].filter(item => item.state === "pending").length;
    text("deliveries", count ? "发送记录 · " + count : "发送记录");
  }
  // A failed disk transition must never turn a possibly sent request into
  // one the user can still cancel, or resurrect a cancelled one on reload.
  const unsavedDeliveries = new Set(), cancelled = new Set();
  function saveDelivery(body) {
    const id = body.requestID;
    if (saveWork()) return true;
    if (deliveries.get(id)?.state === "cancelled" || deliveries.get(id)?.state === "invalid") {
      cancelled.add(id);
      if (storage.put("sessionStorage", "cancelled", JSON.stringify([...cancelled]))) return true;
      tell("取消尚未保存。请重试保存，重开后旧记录可能仍在。");
    }
    unsavedDeliveries.add(id);
    return false;
  }
  function restoreCancellations() {
    const data = storage.get("sessionStorage", "cancelled");
    if (data == null) return;
    let ids;
    try { ids = JSON.parse(data); } catch {}
    if (Array.isArray(ids)) for (const id of ids) cancelled.add(id);
    for (const map of [queue, answers]) for (const [key, body] of map) {
      if (!notStarted.has(body.requestID)) continue;
      if (!Array.isArray(ids)) {
        unsavedDeliveries.add(body.requestID);
        continue;
      }
      if (!cancelled.has(body.requestID)) continue;
      map.delete(key);
      notStarted.delete(body.requestID);
      recordDelivery(body, "cancelled");
    }
  }
  function readyToPost(body) {
    if (unsavedDeliveries.has(body.requestID)) return false;
    if (!notStarted.delete(body.requestID)) return true;
    if (saveWork()) return true;
    notStarted.add(body.requestID);
    // Also replace the native writer's in-memory frame with the real state.
    saveDelivery(body);
    if (!unsavedDeliveries.has(body.requestID)) wake();
    return false;
  }
  function retrySaving() {
    if (saveWork()) wake();
    else tell("保存失败，请检查手机可用空间。");
    if (loaded) render();
    if (sheetRefresh === renderDeliveries) renderDeliveries();
  }
  // Keep negative lookups short-lived. The dispatcher may be committing
  // while a first, read-only lookup is already on the wire.
  const lookups = new WeakMap();
  const canLookup = () => state.receiptLookup === true;
  function retryTask(body) {
    if (!body || queue.get(body.sid) !== body || sending.has(body.sid) || notStarted.has(body.requestID)) return;
    if (!networkAvailable()) return tell(offlineNotice);
    deliver(body);
  }
  function forgetTask(body) {
    if (!body || queue.get(body.sid) !== body || sending.has(body.sid) || notStarted.has(body.requestID)) return;
    queue.delete(body.sid);
    recordDelivery(body, "unknown", { reason: "已停止核对，电脑上可能仍在执行。" });
    if (!drafts.has(body.sid) && !editedAfterSend.has(body.requestID)) drafts.set(body.sid, body.prompt);
    saveDelivery(body);
    if (body.sid === route) restorePrompt();
    if (loaded) render();
    if (sheetRefresh === renderDeliveries) renderDeliveries();
  }
  function checkTask(body, manual = false) {
    if (!body || !canLookup() || notStarted.has(body.requestID) || sending.has(body.sid)) return;
    if (!networkAvailable()) return manual && tell(offlineNotice);
    const previous = lookups.get(body);
    if (!manual && previous && previous.next > Date.now()) return;
    const delay = Math.min(60000, (previous?.delay || 2500) * 2);
    const lookup = { next: Date.now() + delay, delay, read: controller() };
    lookups.set(body, lookup);
    deliver(body, lookup);
  }
  // A lookup can outlive the poll which started it. Only retire reads,
  // never the original POST or its persisted request ID.
  function resetReceiptLookups() {
    for (const body of queue.values()) {
      const lookup = lookups.get(body);
      if (!lookup) continue;
      lookup.next = 0;
      if (!sending.has(body.sid)) continue;
      lookups.delete(body);
      sending.delete(body.sid);
      lookup.read?.abort();
    }
  }
  function deliveryStatus(item, s) {
    if (unsavedDeliveries.has(item.id)) {
      if (item.state === "cancelled" || item.state === "invalid") return "取消尚未保存";
      if (item.state === "accepted") return "已受理 · 回执未保存";
      if (notStarted.has(item.id)) return "尚未发出 · 保存失败";
      return "发送记录未保存";
    }
    if (item.state === "pending") {
      if (notStarted.has(item.id)) return "尚未发出 · 恢复连接后发送";
      if (item.kind === "send" && lookups.get(queue.get(item.sid))?.missing) return "电脑暂时没有这条回执";
      return "等待电脑确认";
    }
    if (item.state === "rejected") return "电脑未受理";
    if (item.state === "cancelled") return "已取消 · 没有发出";
    if (item.state === "invalid") return "未发出 · 选项已变更";
    if (item.state === "closed") return "问题已关闭 · 送达未确认";
    if (item.state === "unknown") return "任务状态已变 · 送达未确认";
    if (item.state !== "accepted") return "送达未确认";
    if (item.kind !== "send") return "已受理";
    if (item.result) return item.result;
    const t = item.sid === route && item.jid && liveTurn(item.jid);
    if (t?.phase === "pending" || t?.phase === "queued") return "已受理 · 等待执行";
    if (t?.running || (item.jid && s?.activeID === item.jid && s.running)) return "执行中";
    return "已受理";
  }
  function openDelivery(item) {
    if (!deliveries.has(item.id) || !item.sid) return;
    if (item.sid === route && item.jid && liveTurn(item.jid)) {
      jumpTo(item.jid);
      wake();
    } else navigate(item.sid, false, false, item.jid ? { jid: item.jid, receipt: true } : null);
  }
  function deliveryCard(item) {
    const card = el("article", "ask-card delivery-card");
    const badge = item.state === "rejected" ? "error" : item.state === "pending" ? "busy" : "";
    const head = el("div", "ask-head", el("strong", badge, item.status), span("meta", item.when));
    card.append(head, el("p", "", item.title));
    if (item.reason) card.append(el("p", "error", item.reason));
    const ids = [["请求", item.id], ["项目", item.pid], ["对话", item.sid], ["任务", item.jid]];
    const more = el("details", "", el("summary", "meta", "核对编号 · " + item.id.slice(-6)));
    for (const [label, value] of ids) if (value) more.append(el("p", "meta", label + " " + value));
    card.append(more);
    const bar = el("div", "ask-actions");
    if (item.unsaved) bar.append(button("text-action", "", retrySaving, "重试保存"));
    if (item.state === "pending" && item.unsent) {
      bar.append(button("text-action", "", () => {
        const answer = item.kind === "answer";
        const body = answer ? answers.get(item.question) : queue.get(item.sid);
        if (body?.requestID !== item.id) return;
        if (answer) cancelUnsentAnswer(body);
        else cancelUnsent(body);
        if (!loaded) { deliveryAccess(); renderDeliveries(); }
      }, "取消发送"));
    } else if (item.state === "pending" && item.kind === "send") {
      const body = queue.get(item.sid);
      if (body?.requestID === item.id && !item.sending) {
        if (item.lookup) bar.append(button("text-action", "", () => checkTask(body, true), "核对回执"));
        const hint = item.lookup === null ? "重连后，如果电脑支持，手机会自动查询回执。"
          : item.lookup ? "点「核对回执」只查询，不会补发。" : "这台电脑暂不支持单独查询回执。";
        card.append(el("p", "meta", hint +
          "点「按原编号重试」会重新提交原请求，电脑未受理才会执行。放弃核对会保留草稿，不会停止电脑上的任务。"));
        bar.append(button("text-action", "", () => retryTask(body), "按原编号重试"),
          button("text-action", "", () => forgetTask(body), "放弃核对"));
      }
    } else if (item.state === "pending" && item.kind === "answer") {
      bar.append(button("text-action", "", () => {
        const body = answers.get(item.question);
        if (body?.requestID === item.id && reachable()) deliverAnswer(body);
        else wake();
      }, "重试答复"));
    }
    if (item.editable) bar.append(button("text-action", "", () => {
      if (!deliveries.has(item.id) || !drafts.has(item.sid) || queue.has(item.sid)) return;
      if (item.sid !== route) navigate(item.sid);
      else closePanel();
      $("prompt").focus();
    }, "继续编辑"));
    if (item.sid && !item.editable) {
      bar.append(button("text-action", "", () => openDelivery(item), item.jid ? "查看原任务" : "查看原对话"));
    }
    if (bar.childElementCount) card.append(bar);
    return card;
  }
  function renderDeliveries() {
    const list = $("panel");
    const rows = [...deliveries.values()].reverse().map(item => {
      const s = session(item.sid);
      const title = [named(deliveryTitles, item.kind), projectName(item.pid || s?.pid), s?.title || ""].filter(Boolean).join(" · ");
      const editable = loaded && item.kind === "send" && item.state !== "accepted" && drafts.has(item.sid) &&
        !queue.has(item.sid) && options.get(item.sid)?.pid === item.pid;
      return { ...item, when: relative(item.time), title, editable, status: deliveryStatus(item, s),
        unsent: notStarted.has(item.id), unsaved: unsavedDeliveries.has(item.id),
        // A cold start has no catalog yet. Repaint an open card even if the first host lacks lookup.
        sending: sending.has(item.sid), lookup: loaded ? canLookup() : null };
    });
    rows.sort((a, b) => Number(b.state === "pending") - Number(a.state === "pending"));
    reconcile(list, rows, deliveryCard);
  }
  function deliveryPanel() {
    openPanel("发送记录");
    sheetRefresh = renderDeliveries;
    renderDeliveries();
  }

  // This tab keeps drafts and exact send envelopes, never a copy of the chat log.
  const workParts = [drafts, options, queue, teams, notStarted, answerDrafts, answers, extras, commands];
  const promptPositions = new Map(), editedAfterSend = new Set();
  const draftLabels = new Map();
  const draftFields = new WeakMap();
  let saveFailed = false;
  function workSnapshot() {
    const work = workParts.map(map => [...map]);
    if (storage.stageDraft) {
      // Older clients read each row's first two items. Offsets use the DOM's UTF-16 units.
      for (const [map, positions] of [[drafts, promptPositions], [answerDrafts, answerPositions]]) {
        for (const row of work[workParts.indexOf(map)]) if (positions.has(row[0])) row.push(positions.get(row[0]));
      }
    }
    work.push([...answered]);
    if (homeDigest.snapshot) work.push(homeDigest.snapshot);
    if (activeReading || readingMarks.size) {
      work.push({ readingVersion: 1, current: activeReading, marks: [...readingMarks] });
    }
    if (deliveries.size) work.push({ deliveries: [...deliveries.values()] });
    if (editedAfterSend.size) work.push({ editedDrafts: [...editedAfterSend] });
    // Only the labels needed to identify local drafts survive a cold start.
    // Do not snapshot a project directory or cache transcript contents.
    const labels = [];
    for (const [map, kind] of [[drafts, "task:"], [answerDrafts, "answer:"]]) {
      for (const [key] of map) {
        const id = kind + key;
        const caption = draftCaption(map, key) || draftLabels.get(id);
        if (caption) labels.push([id, caption]);
      }
    }
    if (labels.length) work.push({ draftLabels: labels });
    if (viewedPatches.size) work.push({ viewedPatches: [...viewedPatches] });
    if (retiredImages.size) work.push({ retiredImages: [...retiredImages] });
    return work;
  }
  function savedWork(ok) {
    if (!ok && !saveFailed) tell("草稿未能保存，请检查可用空间，先保持本页打开。");
    saveFailed = !ok;
    return ok;
  }
  function saveWork() {
    // Never debounce an envelope, receipt, deletion or target change.
    if (editedAfterSend.size) {
      const live = new Set([...queue.values(), ...answers.values()].map(body => body.requestID));
      for (const id of editedAfterSend) if (!live.has(id)) editedAfterSend.delete(id);
    }
    if (!savedWork(storage.put("sessionStorage", "work", JSON.stringify(workSnapshot())))) return false;
    unsavedDeliveries.clear();
    draftImages?.saved?.();
    if (cancelled.size && storage.put("sessionStorage", "cancelled", null)) cancelled.clear();
    return true;
  }
  function saveDraft(map, key) {
    // An edit is significant even if the user retypes exactly the same text.
    const pending = map === answerDrafts ? answers.get(key) : map === drafts || map === extras ? queue.get(key) : null;
    if (pending) editedAfterSend.add(pending.requestID);
    if (!storage.stageDraft || !map.has(key)) return saveWork();
    const row = [key, map.get(key)];
    const selection = map === drafts ? promptPositions.get(key) : map === answerDrafts ? answerPositions.get(key) : null;
    if (selection) row.push(selection);
    return savedWork(storage.stageDraft(workParts.indexOf(map), row, workSnapshot));
  }
  function draftInput(field, edit) {
    if (!storage.stageDraft) return field.addEventListener("input", edit);
    let last = field.value;
    const changed = () => { last = field.value; edit(); };
    const finish = () => { if (last !== field.value) changed(); };
    draftFields.set(field, finish);
    field.addEventListener("input", changed);
    field.addEventListener("compositionend", finish);
    field.addEventListener("blur", finish);
  }
  function rememberPosition(field, positions, key) {
    if (!field.value) positions.delete(key);
    else if (Number.isInteger(field.selectionStart) && Number.isInteger(field.selectionEnd)) {
      positions.set(key, [field.selectionStart, field.selectionEnd]);
    }
  }
  function restorePrompt() {
    promptRevision++;
    const input = $("prompt");
    input.value = drafts.get(route) || "";
    const selection = promptPositions.get(route);
    if (input.value && selection) input.setSelectionRange?.(...selection);
  }
  function capturePrompt() {
    promptRevision++;
    pendingShortcut = null;
    const input = $("prompt");
    const hadText = !route && !!drafts.get("")?.trim();
    if (input.value) drafts.set(route, input.value);
    else drafts.delete(route);
    rememberPosition(input, promptPositions, route);
    saveDraft(drafts, route);
    fitPrompt();
    sendState();
    if (!route && hadText !== !!drafts.get("")?.trim()) renderDraftShortcut();
  }
  function finishPrompt() {
    if (loaded && $("prompt").value !== (drafts.get(route) || "")) capturePrompt();
  }
  function flushDraft() {
    if (!api.connected()) return;
    answerSheet?.flush?.();
    if (storage.stageDraft) {
      finishPrompt();
      draftFields.get(document.activeElement)?.();
    }
    if (saveFailed) saveWork();
    if (storage.flushDraft && !storage.flushDraft()) savedWork(false);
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
      for (const [key, sid] of Array.isArray(work[9]) ? work[9] : []) answered.set(key, sid);
      homeDigest.reset(work.find(item => item?.digestVersion === 1));
      const saved = work.find(item => item?.readingVersion === 1);
      if (Array.isArray(saved?.marks)) for (const entry of saved.marks) {
        if (!Array.isArray(entry)) continue;
        const [sid, mark] = entry;
        if (typeof sid !== "string" || typeof mark?.pid !== "string" ||
            typeof mark.id !== "string" || !Number.isFinite(mark.offset)) continue;
        if (!Number.isFinite(mark.answer?.offset)) delete mark.answer;
        if (!Number.isFinite(mark.member?.offset)) delete mark.member;
        readingMarks.set(sid, mark);
      }
      if (window.androidStorage && !history.state && typeof saved?.current?.sid === "string") {
        activeReading = saved.current;
      }
      pendingReading = readingMarks.get(route);
      const edited = work.find(part => Array.isArray(part?.editedDrafts))?.editedDrafts;
      for (const id of edited || []) if (typeof id === "string") editedAfterSend.add(id);
      const labels = work.find(item => Array.isArray(item?.draftLabels))?.draftLabels;
      for (const row of labels || []) {
        if (Array.isArray(row) && typeof row[0] === "string" && typeof row[1] === "string") {
          draftLabels.set(row[0], row[1]);
        }
      }
      const viewed = work.find(part => Array.isArray(part?.viewedPatches))?.viewedPatches;
      for (const pair of viewed || []) {
        if (Array.isArray(pair) && typeof pair[0] === "string" && /^[0-9a-f]{64}$/.test(pair[1])) {
          viewedPatches.set(pair[0], pair[1]);
        }
      }
      const retired = work.find(part => Array.isArray(part?.retiredImages))?.retiredImages;
      for (const id of retired || []) if (typeof id === "string" && /^[a-f0-9]{32}$/.test(id)) retiredImages.add(id);
      if (storage.stageDraft) {
        for (const [rows, positions] of [[work[0], promptPositions], [work[5], answerPositions]]) {
          for (const [key, value, pos] of rows || []) {
            if (Array.isArray(pos) && pos.length === 2 && pos.every(n => Number.isInteger(n) && n >= 0 && n <= value?.length)) {
              positions.set(key, pos);
            }
          }
        }
      }
      restoreDeliveries(work);
      restoreCancellations();
    } catch { storage.put("sessionStorage", "work", null); }
  }
  // A poll installs fresh directory arrays. Keep lookup tables scoped to
  // those arrays, including the provider list shared by a validated delta.
  const directoryIndexes = new WeakMap();
  function byID(rows, id) {
    let index = directoryIndexes.get(rows);
    if (!index) {
      index = new Map();
      for (const row of rows) if (!index.has(row.id)) index.set(row.id, row);
      directoryIndexes.set(rows, index);
    }
    return index.get(id);
  }
  const provider = id => byID(state.providers, id);
  const shortNames = { claude: "Claude", codex: "ChatGPT", agy: "Antigravity", grok: "Grok", deepseek: "DeepSeek" };
  const bot = id => byID(state.bots, id);
  const session = id => byID(state.sessions, id);
  const project = id => state.projects.find(item => item.id === id);
  // A phone can answer before opening the thread. Keep same-named projects
  // distinct even in a truncated label and across changes in directory order.
  const projectLabels = new WeakMap();
  function projectName(pid, fallback) {
    if (pid === "scratch") return fallback || "无项目";
    let labels = projectLabels.get(state);
    if (!labels) {
      labels = new Map();
      const groups = new Map();
      for (const { id, name } of state.projects) {
        if (id !== "scratch" && typeof id === "string" && id) labels.set(id, name || "未命名项目");
      }
      for (const q of Array.isArray(state.questions) ? state.questions : []) {
        if (typeof q?.pid === "string" && q.pid && q.pid !== "scratch" && typeof q.project === "string"
          && q.project && !labels.has(q.pid)) labels.set(q.pid, q.project);
      }
      for (const { pid } of state.sessions) {
        if (pid !== "scratch" && typeof pid === "string" && pid && !labels.has(pid)) labels.set(pid, "原项目");
      }
      for (const [id, name] of labels) {
        if (!groups.has(name)) groups.set(name, []);
        groups.get(name).push(id);
      }
      for (const [name, ids] of groups) {
        if (ids.length === 1 && !["无项目", "无项目对话", "自由对话"].includes(name)) continue;
        ids.sort();
        ids.forEach((id, i) => {
          let n = 6;
          while (n < id.length && (ids[i - 1]?.startsWith(id.slice(0, n)) || ids[i + 1]?.startsWith(id.slice(0, n)))) n++;
          labels.set(id, id.slice(0, n) + " · " + name);
        });
      }
      projectLabels.set(state, labels);
    }
    return labels.get(pid) || fallback || "原项目";
  }
  const agentName = id => provider(id)?.title || named(shortNames, id) || id || "智能体";
  const targetName = t => t.botName || bot(t.botID)?.name || (t.botID ? "原 Bot" : agentName(t.provider));
  const targetKey = t => t.botID ? "bot:" + t.botID : "agent:" + t.provider;
  const speedControl = t => t.provider === "codex" && !t.botID && provider(t.provider)?.supportsCodexFast === true;
  const canUseFast = t => speedControl(t) && selectedModel(t)?.supportsFast !== false;
  function target(t) {
    const result = { provider: t.provider, model: t.model || "", mode: t.mode || "agent", effort: t.effort || "", botID: t.botID || "" };
    if (t.botID && typeof t.auto === "boolean") result.auto = t.auto;
    // Explicit Standard overrides a host whose Codex default is priority.
    if (t.provider === "codex" && !t.botID && !t.followUpJID && (t.codexAccount || provider(t.provider)?.accounts))
      result.codexAccount = t.codexAccount || provider(t.provider).defaultAccount || "default";
    if (speedControl(t)) result.codexFast = t.codexFast === true && selectedModel(t)?.supportsFast !== false;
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
  function direct(id, { pid, targets, savedModels }) {
    const saved = savedModels?.[targetKey({ provider: id })];
    // A Bot's own access mode must not replace a direct choice when switching back.
    const previous = targets?.find(t => !t.botID) || (saved?.mode ? saved : targets?.[0]);
    const inferred = !previous || previous.inferred === true;
    const requested = inferred ? (pid === "scratch" ? "ask" : "agent") : previous.requestedMode || previous.mode;
    const mode = supportedMode(id, requested);
    const next = { ...target({ provider: id, model: saved?.model, effort: saved?.effort, codexFast: saved?.codexFast, codexAccount: saved?.codexAccount, mode }), inferred };
    // A capability fallback is temporary. An explicit selection supersedes it.
    if (!inferred && mode !== requested) next.requestedMode = requested;
    return next;
  }
  function selectTargets(prefs, targets) {
    // Only keep inactive direct models in this draft. Bot settings come from the Mac.
    const saved = prefs.savedModels || {};
    for (const t of prefs.targets) {
      if (!t.botID) {
        saved[targetKey(t)] = { model: t.model, effort: t.effort, codexFast: t.codexFast, codexAccount: t.codexAccount,
          mode: t.requestedMode || t.mode, inferred: t.inferred };
      }
    }
    for (const t of targets) delete saved[targetKey(t)];
    if (Object.keys(saved).length) prefs.savedModels = saved;
    else delete prefs.savedModels;
    delete prefs.teamPreset;
    prefs.targets = targets;
    changeConfig();
  }
  function clearDraftChoices(prefs, newSession) {
    if (!prefs) return;
    if (prefs.custom) prefs.reusable = true;
    delete prefs.savedModels;
    for (const t of prefs.targets) {
      delete t.requestedMode;
      if (newSession) delete t.codexFast;
    }
  }
  function config() {
    if (!options.has(route)) {
      const s = route ? detail?.session || session(route) : session(state.selected);
      const pid = route ? s?.pid : project(s?.pid)?.id || "scratch";
      const inherit = s && (route || provider(s.provider));
      const initial = inherit ? (s.botID && bot(s.botID) ? botTarget(bot(s.botID)) : target(s)) : null;
      if (!route && initial) delete initial.codexFast;
      const targets = initial ? [initial] : (!route && firstProvider() ? [direct(firstProvider(), { pid })] : []);
      if (pid && targets.length) options.set(route, { pid, targets, auto: s?.auto !== false });
    }
    return options.get(route);
  }
  function changeConfig() {
    const current = config();
    if (current) {
      current.custom = true;
      delete current.reusable;
    }
    saveWork();
    renderComposer();
    if (!route) { renderProviders(); renderDraftShortcut(); }
  }
  function hasTaskDraft(id) {
    // A manual selection can be the first edit, before any text is entered.
    // Copied or acknowledged preferences are defaults for the next draft.
    const prefs = options.get(id);
    return drafts.has(id) || queue.has(id) || extras.has(id) || imageRequest(prefs) || (prefs?.custom && !prefs.reusable);
  }
  function chooseProject(pid) {
    const prefs = config();
    prefs.pid = pid;
    for (const t of prefs.targets) {
      if (!t.botID && t.inferred) t.mode = supportedMode(t.provider, pid === "scratch" ? "ask" : "agent");
    }
    changeConfig();
  }
  function relative(time, clock = { now: Date.now() }) {
    const date = new Date(Number(time) * 1000);
    if (!Number.isFinite(date.getTime())) return "";
    const age = Math.max(0, clock.now - date);
    if (age < 3600000) {
      const minutes = Math.floor(age / 60000);
      clock.next = Math.min(clock.next ?? Infinity, date.getTime() + (minutes + 1) * 60000);
      return minutes ? minutes + " 分钟" : "刚刚";
    }
    // One formatter per paint. Do not pin a time zone across a resume.
    if (!clock.today) clock.today = new Date(clock.now).toDateString();
    if (date.toDateString() === clock.today) {
      if (!clock.format) clock.format = new Intl.DateTimeFormat("zh-CN", { hour: "2-digit", minute: "2-digit", hour12: false });
      return clock.format.format(date);
    }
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
    deliveryAccess();
    visible($("welcome"), true);
    text("welcomeTitle", title);
    text("welcomeBody", body);
    visible($("pairRetry"), retry);
    visible($("otherComputers"), api.computers().length > 0);
    offlineAccess(retry);
  }
  function unpaired(reason) {
    pendingShortcut = null;
    shortcutRequestID = undefined;
    workOwner = "";
    draftLabels.clear();
    closeTurnSearch(false);
    resetPromptEditor();
    clearTimeout(readingTimer);
    activeReading = pendingReading = null;
    readingMarks.clear();
    clearTimeout(timer);
    serial++;
    pollRequest?.abort();
    pairing = null;
    needsScan = true;
    loaded = online = androidNetwork = false;
    state = blank();
    detail = null;
    turnsCursor = null;
    turnIndex = null;
    route = "";
    listOffset = 0;
    readingPlaces.clear();
    draftSelections.clear();
    jumpTarget = null;
    history.replaceState(null, "", "/");
    saveFailed = false;
    for (const m of [deliveries, editedAfterSend, promptPositions, unsavedDeliveries, cancelled, retiredImages]) m.clear();
    for (const m of [drafts, options, queue, teams, operations, stepRequests, sending, notStarted, recentDiffPaths, viewedPatches]) m.clear();
    for (const m of [questions, answerDrafts, answers, answered, answering, recheck, answerPositions, answerCaptions]) m.clear();
    answerReturn = null;
    $("savedAnswers").replaceChildren();
    for (const m of [extras, commands, commanding, openCards, goalSeen, goalAlerts]) m.clear();
    goalsPrimed = false;
    homeDigest.reset();
    lastList = null;
    $("progress").snapshot = $("progress").guide = null;
    closePanel();
    for (const id of ["goalAlerts", "providers", "questions", "sessions", "turns", "team", "panel", "progress", "dispatch", "targetNotice"]) $(id).replaceChildren();
    for (const id of ["subject", "subtitle", "folder", "targetText", "toast", "resumeDrafts"]) text(id, "");
    $("prompt").value = $("query").value = "";
    landing("连接到 Liny", reason || "在电脑的 Liny 里打开手机控制，用手机相机扫描配对二维码。");
  }
  // A failed sync skips render(). Keep the connection sheet current without
  // refreshing unrelated sheets that may contain unsubmitted form input.
  let refreshDevicePanel = null;
  function connection(error = "") {
    online = !error;
    if (error) cancelPromptRead?.(error);
    if (error) finishFileCheck(error);
    if (!online) turnsCursor = null;
    text("linkState", online ? "电脑已连接" : "正在重连");
    $("connection").dataset.state = online ? "ok" : "offline";
    visible($("notice"), !online);
    text("noticeText", error);
    if (finder && !online) renderTurnSearchStatus();
    refreshDevicePanel?.();
    // Successful sync immediately paints the entire route.
    if (error && loaded && !route) { renderProviders(); homeDigest.showTime(); }
  }
  function retireAnswerSheet() {
    // Back and “稍后处理” can detach a textarea before the IME's final
    // input event. Finish the old editor while its version is still valid.
    if (loaded) answerSheet?.flush?.(true);
    answerSheet = null;
  }
  function openPanel(title, back = null) {
    retireAnswerSheet();
    cancelPromptRead?.();
    const version = ++sheetVersion;
    diffRequest?.abort();
    diffRequest = null;
    sheetReturn = back;
    sheetRefresh = sheetCommit = refreshDevicePanel = null;
    visible($("panelBack"), !!back);
    visible($("panelMessage"), false);
    visible($("toast"), false);
    text("panelTitle", title);
    text("close", "完成");
    $("close").disabled = false;
    $("panel").replaceChildren();
    const sheet = $("sheet");
    if (!sheet.open) {
      // showModal remembers the focused opener for native focus restoration.
      if (typeof sheet.showModal === "function") sheet.showModal();
      else {
        sheetFocus = document.activeElement;
        sheet.setAttribute("open", "");
        sheet.open = true;
        visible($("shade"), true);
        $("close").focus();
        $("shell").setAttribute("aria-hidden", "true");
      }
    }
    $("panel").scrollTop = 0;
    return version;
  }
  function closePanel() {
    retireAnswerSheet();
    cancelPromptRead?.();
    ++sheetVersion;
    diffRequest?.abort();
    diffRequest = sheetRefresh = sheetReturn = sheetCommit = refreshDevicePanel = null;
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
        selectTargets(current, [existing || direct(p.id, current)]);
        $("prompt").focus({ preventScroll: true });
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
  function groupNames(sessions = state.sessions) {
    const slots = new Map();
    const names = new Map();
    for (const row of sessions) {
      if (!row.groupID) continue;
      const key = JSON.stringify([row.pid, row.groupID, targetName(row)]);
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
  // IDs can survive a host migration. A queued approval applies only to
  // the operation and choices the user actually saw. Keep this snapshot
  // off the wire and out of the long-lived delivery history.
  function questionBasis(q) {
    return JSON.stringify([q.pid, q.sid, q.groupID, q.member, q.kind, q.title, q.detail,
      q.acceptsText, q.choices.map(c => [c.id, c.label, c.detail])]);
  }
  function validAnswer(q, intent) {
    if (intent.choice) return q.choices.some(c => c.id === intent.choice);
    if (intent.dismiss) return q.kind === "clarification";
    return q.acceptsText && !!intent.answer;
  }
  function loadQuestions() {
    // Updating a Map in place keeps existing cards in reading order even when
    // a poll sorts them differently. Newly arriving questions join the end.
    const seen = new Set();
    // An explicit empty index takes precedence over a slower session poll.
    const indexed = Array.isArray(state.questions);
    const rows = indexed ? state.questions : turnIndex?.questions || [];
    for (const q of rows) {
      if (!q || !["approval", "clarification"].includes(q.kind) ||
          ![q.jid, q.id, q.sid, q.title].every(v => typeof v === "string" && v)) continue;
      const choices = (Array.isArray(q.choices) ? q.choices : []).filter(c =>
        c && typeof c.id === "string" && c.id && typeof c.label === "string" && c.label);
      const key = questionKey(q);
      seen.add(key);
      questions.set(key, { ...q, choices, acceptsText: q.kind === "clarification" && q.acceptsText === true });
    }
    for (const key of questions.keys()) if (!seen.has(key)) questions.delete(key);
    // An acknowledged question can linger in a stale poll. On older hosts
    // only its own conversation can confirm that the question disappeared.
    const acknowledged = answered.size;
    for (const [key, ack] of answered) {
      const q = questions.get(key);
      const sid = ack?.sid ?? ack; // Earlier installations stored the sid alone.
      if (q && ack?.basis && ack.basis !== questionBasis(q)) answered.delete(key);
      else if (!questions.delete(key) && (indexed || (detail && route === sid))) answered.delete(key);
    }
    if (acknowledged !== answered.size) saveWork();
    for (const [key, body] of answers) {
      const live = questions.get(key);
      const item = deliveries.get(body.requestID);
      if (live && item && !item.sid) Object.assign(item, { sid: live.sid, pid: live.pid });
      // Without a question index, visiting home or another conversation
      // cannot establish that the original job no longer needs this answer.
      if (!live && !indexed && !turnIndex?.positions.has(body.jid)) continue;
      if (answering.has(body)) continue;
      if (live && (!item?.sid || item.sid === live.sid)
          && (!item?.basis || item.basis === questionBasis(live)) && validAnswer(live, body)) continue;
      recordDelivery(body, notStarted.has(body.requestID) ? "invalid" : live ? "unknown" : "closed");
      answers.delete(key);
      recheck.delete(body);
      notStarted.delete(body.requestID);
      saveWork();
      if (live) tell("问题或可用选项已更改，请重新选择。");
    }
  }
  function replyStatus(body) {
    if (!body) return "";
    if (notStarted.has(body.requestID)) return "恢复连接后发送";
    return answering.has(body) ? "正在提交…" : "正在等电脑确认";
  }
  function questionOrigin(q) {
    const name = projectName(q.pid, q.project);
    return [name, q.member].filter(Boolean).join(" · ");
  }
  function questionItems() {
    const items = [];
    for (const [id, q] of questions) {
      if (route && q.sid !== route) continue;
      items.push({ id, q, origin: questionOrigin(q), status: replyStatus(answers.get(id)), draft: answerDrafts.has(id) });
    }
    if (!route && items.filter(item => !item.status).length > 1) {
      for (const item of items) item.canDefer = !item.status;
    }
    return items;
  }
  function nextQuestion(key) {
    const available = [...questions.keys()].filter(id => !answers.has(id) || id === key);
    if (available.length === 1 && available[0] === key) return;
    return available[available.indexOf(key) + 1] || available[0];
  }
  function advanceQuestion(key, fromSheet) {
    const next = nextQuestion(key);
    if (route || !next) return;
    if (fromSheet) answerPanel(next, { readFirst: true });
    // Deferring is local navigation. It never dismisses or answers anything.
    const q = questions.get(key);
    if (q && !answers.has(key)) {
      questions.delete(key);
      questions.set(key, q);
      renderInbox();
    }
    if (!fromSheet) {
      const card = Array.from($("questions").children).find(row => row.questionKey === next);
      card?.focus({ preventScroll: true });
      card?.scrollIntoView({ block: "start" });
    }
  }
  function questionChoices(bar, id, q, version) {
    for (const c of q.choices) bar.append(button("secondary", "", () => {
      if (version == null ? $("sheet").open : version !== sheetVersion) return;
      if (sameData(q, questions.get(id))) answer(id, { choice: c.id });
    }, c.label));
  }
  // Identically named choices can belong to different projects. Reference
  // the live text so refreshing a question never leaves a stale description.
  let questionLabel = 0;
  function describeQuestion(origin, title, ...groups) {
    if (!origin.id) {
      const prefix = "ask-" + ++questionLabel;
      origin.id = prefix + "-origin";
      title.id = prefix + "-title";
    }
    const description = origin.id + " " + title.id;
    for (const group of groups) {
      for (const control of group.children) {
        if (control.type === "button") control.setAttribute("aria-describedby", description);
      }
    }
    return description;
  }
  function questionCard({ id, q, origin, status, draft, canDefer }) {
    const clarification = q.kind === "clarification";
    const source = span("meta ask-origin", origin), title = el("h3", "", q.title);
    const head = el("div", "ask-head", span("busy", clarification ? "待答复" : "Codex 请求"), source);
    if (!route) head.append(button("text-action", "查看原对话", () => navigate(q.sid, false, false, { jid: q.jid, question: id }), "原对话", icon("right")));
    const card = el("article", "ask-card", head, title);
    card.tabIndex = -1;
    card.questionKey = id;
    if (q.detail && q.detail !== q.title) card.append(el("p", "ask-context", q.detail));
    const bar = el("div", "ask-actions");
    if (status) {
      bar.append(span("meta", status));
      const body = answers.get(id);
      if (notStarted.has(body.requestID)) bar.append(button("text-action", "", () => cancelUnsentAnswer(body), "取消发送"));
      else if (!answering.has(body)) bar.append(button("text-action", "", wake, "重试"));
    } else {
      questionChoices(bar, id, q);
      if (q.acceptsText) {
        card.write = button("text-action", "", () => answerPanel(id), draft ? "继续答复" : "写答复");
        bar.append(card.write);
      }
      if (canDefer) bar.append(button("text-action", "", () => advanceQuestion(id, false), "稍后处理"));
      if (clarification) bar.append(button("text-action handled", "", () => {
        if (!$("sheet").open && sameData(q, questions.get(id))) answer(id, { dismiss: true });
      }, "标为已处理"));
    }
    describeQuestion(source, title, head, bar);
    card.append(bar);
    return card;
  }
  function renderInbox() {
    renderDraftShortcut();
    visible($("inbox"), questions.size > 0);
    text("questionCount", String(questions.size));
    const rows = $("questions");
    const activeCard = () => Array.from(rows.children).find(row => row.questionKey === answerSheet?.key);
    const top = answerSheet && activeCard()?.getBoundingClientRect().top;
    reconcile(rows, questionItems(), questionCard, ({ draft, ...item }) => item, (row, item) => {
      const label = item.draft ? "继续答复" : "写答复";
      if (row.write && row.write.textContent !== label) row.write.textContent = label;
    });
    // The main scroller has overflow-anchor disabled. Compensate for cards
    // above the open draft being removed or resized by a concurrent Mac edit.
    if (top != null) {
      const card = activeCard();
      if (card) $("main").scrollTop += card.getBoundingClientRect().top - top;
    }
    const saved = [];
    for (const [id, value] of answerDrafts) {
      const q = questions.get(id);
      // Retain a label for this session only. Do not persist the Mac's text.
      if (q?.acceptsText) answerCaptions.set(id, questionOrigin(q) + " · " + clip(q.title, 60));
      else if (!answers.has(id)) saved.push({ id, value, caption: answerCaptions.get(id) });
    }
    visible($("answerRecovery"), !!saved.length);
    reconcile($("savedAnswers"), saved, ({ id, value, caption }) => el("div", "",
      span("meta", caption || "原问题不在待答列表中"), el("p", "", value),
      el("div", "ask-actions", button("text-action", "", () => copy(value), "复制草稿"),
        button("text-action handled", "", () => {
          if (answerDrafts.get(id) !== value || questions.get(id)?.acceptsText || answers.has(id)) return;
          answerDrafts.delete(id);
          answerPositions.delete(id);
          answerCaptions.delete(id);
          if (!saveWork()) tell("未能保存更改，草稿可能会再次出现。");
          renderInbox();
        }, "删除草稿"))), item => item);
  }
  function answerPanel(key, { acknowledged = false, readFirst = false } = {}) {
    const q = questions.get(key);
    if (!q || answers.has(key)) return;
    const heading = q.kind === "approval" ? "Codex 请求" : "答复问题";
    const version = openPanel(acknowledged ? heading + " · 上一条已提交" : heading);
    answerSheet = { key };
    text("close", "收起");
    const origin = span("meta", questionOrigin(q));
    const nav = el("div", "ask-nav", origin);
    if (!route) nav.append(button("text-action", "查看原对话", () => {
      if (version !== sheetVersion) return;
      answerReturn = { key, sid: q.sid };
      navigate(q.sid, false, false, { jid: q.jid, question: key });
    }, "原对话", icon("right")));
    const title = el("h3", "ask-title", q.title);
    const context = el("p", "ask-context", q.detail || "");
    const choices = el("div", "ask-actions");
    const notice = note("");
    const input = el("textarea", "ask-input");
    input.rows = 3;
    input.placeholder = "输入答复…";
    input.setAttribute("aria-label", "问题答复");
    input.value = q.acceptsText ? answerDrafts.get(key) || "" : "";
    let composing = false, renderedChoices;
    function rememberPosition() {
      if (version === sheetVersion && input.value && Number.isInteger(input.selectionStart)) {
        answerPositions.set(key, [input.selectionStart, input.selectionEnd]);
      }
    }
    const submit = button("primary", "", () => {
      if (version === sheetVersion && !input.readOnly && !composing) answer(key, { answer: input.value.trim() });
    }, "发送答复");
    const skip = button("text-action", "", () => {
      if (version !== sheetVersion) return;
      rememberPosition();
      advanceQuestion(key, true);
    }, "稍后处理");
    const copyDraft = button("text-action", "", () => copy(input.value), "复制草稿");
    const actions = el("div", "ask-submit", skip, copyDraft);
    if (q.acceptsText) actions.append(submit);
    input.setAttribute("aria-describedby", describeQuestion(origin, title, actions, nav));
    const panel = $("panel");
    panel.append(nav, title, context, choices, notice);
    if (q.acceptsText) panel.append(input);
    panel.append(actions);
    sheetRefresh = () => {
      const current = questions.get(key), pending = answers.get(key);
      const live = current && current.sid === q.sid && current.pid === q.pid && current.kind === q.kind
        && current.acceptsText === q.acceptsText;
      const draft = q.acceptsText && answerDrafts.has(key);
      if (!live && !pending && !draft && !composing) return closePanel();
      if (live && !sameData(renderedChoices, current)) {
        renderedChoices = current;
        title.textContent = current.title;
        context.textContent = current.detail || "";
        choices.replaceChildren();
        if (current.acceptsText && current.choices.length) choices.append(span("meta", "直接提交选项"));
        questionChoices(choices, key, current, version);
        if (current.kind === "clarification" && !current.acceptsText) {
          choices.append(button("text-action handled", "", () => {
            if (version === sheetVersion && sameData(current, questions.get(key))) answer(key, { dismiss: true });
          }, "标为已处理"));
        }
        describeQuestion(origin, title, choices);
      }
      const caption = live && questionOrigin(current);
      if (caption && origin.textContent !== caption) origin.textContent = caption;
      visible(context, !!context.textContent && context.textContent !== title.textContent);
      visible(choices, live && !pending && !!choices.childElementCount);
      visible(input, q.acceptsText);
      visible(submit, live || !!pending);
      visible(copyDraft, !live && !pending && !!draft);
      visible(skip, !route && !!nextQuestion(key));
      const label = live && !pending ? "稍后处理" : "下一条";
      if (skip.textContent !== label) skip.textContent = label;
      const status = replyStatus(pending);
      const message = !live && !pending ? "原问题已不在待答列表，草稿仍可复制。" : q.acceptsText ? "" : status;
      if (notice.textContent !== message) notice.textContent = message;
      visible(notice, !!message);
      input.readOnly = (!live && !composing) || !!pending;
      submit.disabled = input.readOnly || composing || !input.value.trim();
      if (submit.textContent !== (status || "发送答复")) submit.textContent = status || "发送答复";
    };
    function keepDraft() {
      if (version !== sheetVersion || (input.readOnly && !answers.has(key))) return;
      const hadDraft = answerDrafts.has(key);
      if (input.value) answerDrafts.set(key, input.value);
      else {
        answerDrafts.delete(key);
        answerPositions.delete(key);
        answerCaptions.delete(key);
      }
      rememberPosition();
      saveDraft(answerDrafts, key);
      submit.disabled = composing || !input.value.trim();
      if (hadDraft === answerDrafts.has(key) && questions.has(key)) return;
      if (!route) renderInbox();
      else renderTurns();
    }
    answerSheet.flush = (leaving = false) => {
      if (!q.acceptsText || input.readOnly) return;
      if (leaving && document.activeElement === input) input.blur();
      if (input.value !== (answerDrafts.get(key) || "")) keepDraft();
    };
    input.addEventListener("input", keepDraft);
    input.addEventListener("compositionstart", () => { composing = true; submit.disabled = true; });
    input.addEventListener("compositionend", () => {
      if (version !== sheetVersion) return;
      composing = false;
      keepDraft();
      sheetRefresh();
    });
    for (const event of ["select", "blur", "keyup", "click"]) input.addEventListener(event, rememberPosition);
    sheetRefresh();
    // A shortcut or automatic advance is a request to see the question.
    // A keyboard over a one-tap answer would hide the question on small phones.
    if (q.acceptsText && !(readFirst && q.choices.length)) {
      input.focus();
    } else {
      title.tabIndex = -1;
      title.focus({ preventScroll: true });
      panel.scrollTop = 0;
    }
    const saved = q.acceptsText && answerPositions.get(key);
    if (saved) input.setSelectionRange?.(...saved);
  }
  function cancelUnsentAnswer(body) {
    const key = questionKey(body);
    if (answers.get(key) !== body || !notStarted.delete(body.requestID)) return;
    recordDelivery(body, "cancelled");
    answers.delete(key);
    saveDelivery(body);
    render();
  }
  function answer(key, fields) {
    const q = questions.get(key);
    if (!q || answers.has(key) || !validAnswer(q, fields)) return;
    const body = { jid: q.jid, id: q.id, requestID: requestID(), ...fields };
    answers.set(key, body);
    recordDelivery(body, "pending", { basis: questionBasis(q) });
    if (!reachable()) notStarted.add(body.requestID);
    if (!saveDelivery(body)) notStarted.add(body.requestID);
    if (notStarted.has(body.requestID)) render();
    else deliverAnswer(body);
  }
  async function deliverAnswer(body) {
    const key = questionKey(body);
    if (answers.get(key) !== body || answering.has(body) || !questions.has(key)) return;
    const sid = questions.get(key).sid;
    const basis = questionBasis(questions.get(key));
    const origin = questionOrigin(questions.get(key));
    if (!readyToPost(body)) { render(); return; }
    answering.add(body);
    render();
    let message = "", next;
    try {
      const receipt = await api.answer(body);
      if (answers.get(key) !== body || !api.connected()) return;
      checkReceipt(body, receipt);
      recordDelivery(body, "accepted");
      answers.delete(key);
      const live = questions.get(key);
      if (live && questionBasis(live) !== basis) {
        message = "原问题已答复，当前问题有变化。";
        return;
      }
      next = !route && answerSheet?.key === key && nextQuestion(key);
      answered.set(key, { sid, basis });
      if (body.answer && !editedAfterSend.has(body.requestID) && answerDrafts.get(key)?.trim() === body.answer) {
        answerDrafts.delete(key);
        answerPositions.delete(key);
        answerCaptions.delete(key);
      }
      questions.delete(key);
      message = body.dismiss ? "已处理此问题" : "已提交答复";
    } catch (e) {
      if (answers.get(key) !== body || !api.connected()) return;
      // Check the live index first. Retry the same envelope only if the
      // question remains open, without spinning on repeated network errors.
      if (e.transient !== false) recheck.add(body);
      else {
        rejectedDelivery(body, e);
        answers.delete(key);
      }
      message = e.message || "答复未提交，请重试。";
    } finally {
      answering.delete(body);
      if (message) {
        saveDelivery(body);
        serial++;
        if (next) answerPanel(next, { acknowledged: true, readFirst: true });
        render();
        // A delayed receipt must never replace a different draft's error.
        if (!$("sheet").open) tell(origin + " · " + message);
        else if (answerSheet?.key === key) tell(message);
        wake();
      }
    }
  }

  // Resolving one patch can expose an earlier review with the same time,
  // active job and tail. A late /session must not consume the new attention
  // marker or clear unread. Legacy peers omit the same fields on both reads.
  function sameInboxRevision(listed, opened) {
    return !!opened && opened.id === listed.id && opened.pid === listed.pid && opened.updated === listed.updated
      && opened.activeID === listed.activeID && opened.lastTurnID === listed.lastTurnID
      && opened.lastPhase === listed.lastPhase && opened.attentionID === listed.attentionID
      && opened.attentionReason === listed.attentionReason;
  }

  // Home only consumes the accepted /state snapshot. Requesting /session here
  // would mark conversations read on the computer before anyone opened them.
  const homeDigest = (() => {
    const lanes = ["待答", "失败", "待审", "完成"];
    let snapshot = null, synced = 0, expanded = false, rows = [];
    let inputs, prior = new Set(), fresh = new Set();
    function reset(saved) {
      snapshot = saved?.digestVersion === 1 && Array.isArray(saved.ids) && Array.isArray(saved.fresh) ? saved : null;
      inputs = null;
      prior = new Set(snapshot?.ids);
      fresh = new Set(snapshot?.fresh);
      synced = Number.isFinite(snapshot?.synced) ? snapshot.synced : 0;
      expanded = false;
      rows = [];
      $("digestRows").replaceChildren();
      text("syncStamp", "");
      visible($("digestAll"), false);
      visible($("digestTitle"), false);
    }
    function stamp() {
      if (!synced) return "";
      const date = new Date(synced);
      const pad = n => String(n).padStart(2, "0");
      const day = date.toDateString() === new Date().toDateString() ? "" :
        (date.getMonth() + 1) + " 月 " + date.getDate() + " 日 ";
      return "上次同步 " + day + pad(date.getHours()) + ":" + pad(date.getMinutes());
    }
    function showTime() {
      text("syncStamp", (reachable() ? "" : "离线 · ") + stamp());
    }
    function classify(reason) {
      if (["等我回答", "等待你批准", "请在 Mac 上批准", "等待答复"].includes(reason)) return "待答";
      if (["未完成", "任务失败", "未发出", "已中断", "合并出错", "合并未完成", "目标需要处理"].includes(reason) || reason.startsWith("请求中断")) return "失败";
      if (["待合并", "部分合并", "撤回未完成"].includes(reason) || /冲突|待处理/.test(reason)) return "待审";
      return "";
    }
    // Compare the fields used to classify an event, independent of server
    // order and revision. Its current labels and read status still come from
    // this poll. Keep only one accepted index and clear it on pairing changes.
    function sameEvents(indexed) {
      if (!inputs || inputs.indexed !== indexed || inputs.sessions.length !== state.sessions.length
          || inputs.questions.size !== questions.size) return false;
      for (const [key, sid] of inputs.questions) if (questions.get(key)?.sid !== sid) return false;
      for (const old of inputs.sessions) {
        const s = session(old.id);
        if (!s || s.status !== old.status || s.attentionReason !== old.attentionReason || s.attentionID !== old.attentionID
            || s.lastTurnID !== old.lastTurnID || s.lastPhase !== old.lastPhase || s.running !== old.running) return false;
      }
      return true;
    }
    function events() {
      const items = new Map(), asking = new Map();
      function add(s, lane, jid, reason, q) {
        const id = JSON.stringify([s.id, jid, lane, q?.id]);
        items.set(id, { id, s, lane, jid, reason, question: q && questionKey(q), q });
      }
      // A turn can contain several distinct questions. Its attentionReason
      // mirrors the first one. Count each indexed question exactly once.
      for (const q of questions.values()) {
        const s = session(q.sid);
        if (!s) continue;
        if (!asking.has(q.sid)) asking.set(q.sid, new Set());
        asking.get(q.sid).add(q.jid);
        add(s, "待答", q.jid, "", q);
      }
      for (const s of state.sessions) {
        const status = typeof s.status === "string" ? s.status : "";
        const legacy = typeof s.attentionReason !== "string";
        const reason = legacy ? status : s.attentionReason;
        const jid = !legacy && reason && s.attentionID || "";
        const lane = classify(reason);
        const hasQuestion = id => id ? asking.get(s.id)?.has(id) : asking.has(s.id);
        const indexed = Array.isArray(state.questions) || hasQuestion(jid);
        if (lane && !(lane === "待答" && indexed)) {
          add(s, lane, jid, reason);
        }
        // An earlier review and a newer failure can coexist. Without a last
        // turn ID the attention pointer must never be used for the newer job.
        const last = s.lastTurnID || "";
        if ((lane && (!last || !jid || last === jid)) || hasQuestion(last)) continue;
        if (["error", "failed", "interrupted"].includes(s.lastPhase) || status === "已中断") {
          add(s, "失败", last, classify(status) === "失败" ? status : "任务失败");
          continue;
        }
        // A goal can refer to an older turn. Don't infer the latest result
        // from its state or from unread alone. Exclude pauses and undo, too.
        if (s.running || classify(status) || /暂停|停止|撤回|接续|验收中|正在|^已结束 · 未交付/.test(status)) continue;
        const finished = ["已完成", "已回复", "已合并到本机", "已合并", "本机已有相同内容", "目标验收通过"].includes(status)
          || status.startsWith("已汇总");
        if (s.lastPhase === "done" || (!s.lastPhase && finished)) add(s, "完成", last, status);
      }
      return [...items.values()];
    }
    function accept() {
      synced = Date.now();
      const indexed = Array.isArray(state.questions);
      if (sameEvents(indexed)) {
        inputs.sessions = state.sessions;
        for (const row of rows) {
          row.s = session(row.s.id);
          if (row.question) row.q = questions.get(row.question);
        }
      } else {
        rows = events();
        inputs = { indexed, sessions: state.sessions, questions: new Map() };
        for (const [key, q] of questions) inputs.questions.set(key, q.sid);
      }
      let changed = !snapshot || rows.length !== prior.size, count = 0;
      for (const row of rows) {
        // Only a successfully opened conversation consumes its own badge.
        // A stale detail response cannot consume a newer index entry.
        const opened = !document.hidden && sameInboxRevision(row.s, detail?.session)
          && (!row.jid || turnIndex?.positions.has(row.jid));
        const added = !prior.has(row.id), wasFresh = fresh.has(row.id);
        row.fresh = !!snapshot && !opened && (wasFresh || added);
        if (row.fresh) count++;
        if (added || wasFresh !== row.fresh) changed = true;
      }
      // events() has unique IDs. Equal size plus membership proves equality
      // without sorting and serializing the full list on every streamed reply.
      if (changed || count !== fresh.size) {
        const ids = rows.map(row => row.id).sort();
        const added = rows.filter(row => row.fresh).map(row => row.id).sort();
        prior = new Set(ids);
        fresh = new Set(added);
        snapshot = { digestVersion: 1, synced, ids, fresh: added };
        saveWork();
      }
    }
    function checkpoint() {
      if (!snapshot || !api.connected() || Math.floor(snapshot.synced / 60000) === Math.floor(synced / 60000)) return;
      snapshot = { ...snapshot, synced };
      saveWork();
    }
    function open(row) {
      if (route || !rows.some(item => item.id === row.id)) return;
      // Indexed questions already have their choices and draft. Only an explicit
      // “原对话” opens the transcript, which can mark it read on the computer.
      if (row.question) {
        if ($("sheet").open || questions.get(row.question)?.sid !== row.sid || answers.has(row.question)) return;
        return answerPanel(row.question, { readFirst: true });
      }
      navigate(row.sid, false, false, row.jid ? { jid: row.jid } : null);
    }
    function make(row) {
      const tag = span("digest-lane", row.lane + (row.count > 1 ? " " + row.count : ""));
      const context = span("meta cut", row.context);
      const title = span("cut", row.title);
      const b = button("digest-row", "", () => open(row), tag, span("digest-body", title, context));
      b.dataset.lane = row.lane;
      if (row.unread) {
        const dot = span("unread");
        dot.setAttribute("role", "img");
        dot.setAttribute("aria-label", "未读");
        b.append(dot);
      }
      if (row.fresh) b.append(span("digest-new", "新增"));
      if (row.question) {
        b.setAttribute("aria-haspopup", "dialog");
        b.append(span("digest-action", row.approval ? "查看" : "答复"));
      } else b.append(icon("right"));
      return b;
    }
    function render() {
      showTime();
      const visibleRows = rows.filter(row => row.question ? questions.has(row.question) && !answers.has(row.question)
        : row.lane !== "完成" || row.fresh || row.s.unread);
      const order = (a, b) => lanes.indexOf(a.lane) - lanes.indexOf(b.lane) || Number(b.fresh) - Number(a.fresh)
        || b.s.updated - a.s.updated || a.id.localeCompare(b.id);
      const done = visibleRows.filter(row => row.lane === "完成").length;
      const mixed = done > 0 && visibleRows.length > done;
      const more = mixed || visibleRows.length > lanes.length;
      if (!more) expanded = false;
      visible($("digestTitle"), !!visibleRows.length);
      visible($("digestAll"), more);
      text("digestAll", expanded ? "收起" : (mixed ? "完成 " + done + " · " : "") + "全部 " + visibleRows.length);
      $("digestAll").setAttribute("aria-expanded", String(expanded));
      const collapsed = more && !expanded;
      const top = new Map(), counts = new Map();
      if (collapsed) for (const row of visibleRows) {
        const best = top.get(row.lane);
        if (!best || order(row, best) < 0) top.set(row.lane, row);
        counts.set(row.lane, (counts.get(row.lane) || 0) + 1);
      }
      const shown = collapsed ? lanes.map(lane => top.get(lane)).filter(row => row && (!mixed || row.lane !== "完成"))
        : visibleRows.sort(order);
      reconcile($("digestRows"), shown.map(({ id, s, lane, jid, reason, question, q, fresh }) => ({
        id, lane, sid: s.id, jid, question, approval: q?.kind === "approval", fresh, unread: s.unread,
        count: counts.get(lane) || 1,
        title: q?.title || s.title || "新对话",
        context: [projectName(s.pid, q?.project), q?.member || targetName(s),
          ["已完成", "任务失败", "未完成", "待合并"].includes(reason) ? "" : reason].filter(Boolean).join(" · ")
      })), make);
    }
    return { reset, accept, render, showTime, stamp, checkpoint, classify, get snapshot() { return snapshot; },
      toggle() { expanded = !expanded; render(); } };
  })();

  function homeSessionStatus(s) {
    const current = goalSummary(s) || s.status || (s.running ? "进行中" : "");
    const reason = typeof s.attentionReason === "string" ? s.attentionReason : "";
    if (!reason || reason === current) return current;
    if (!current || (reason === "任务失败" && current === "未完成")) return reason;
    // A later running job does not resolve earlier unmerged changes.
    if (s.running && s.activeID && s.attentionID && s.activeID !== s.attentionID) {
      return reason + " · 另一轮" + current;
    }
    return reason + " · " + current;
  }

  // Project the existing editors, never the submission queue, into the home shortcut.
  // Browsing drafts is local. Only an explicit session selection can mark it read.
  function localDrafts() {
    const items = [];
    const imageDrafts = [...options].filter(([, prefs]) => imageRequest(prefs)).map(([sid]) => sid);
    for (const key of new Set([...drafts.keys(), ...extras.keys(), ...imageDrafts])) {
      const pending = queue.get(key);
      const value = typeof drafts.get(key) === "string" ? drafts.get(key) : "";
      if (pending && (!value || value.trim() === pending.prompt)) continue;
      if (!value.trim() && !extras.has(key) && !imageRequest(options.get(key))) continue;
      items.push({ id: "task:" + key, key, kind: key ? "续聊" : "新任务", value });
    }
    for (const [key, value] of answerDrafts) {
      if (typeof value !== "string" || !value.trim() || answers.get(key)?.answer === value.trim()) continue;
      items.push({ id: "answer:" + key, key, kind: "答复", value });
    }
    return items;
  }

  function draftCaption(map, key) {
    if (!loaded) return "";
    if (map === answerDrafts) {
      const q = questions.get(key);
      return q ? questionOrigin(q) + " · " + clip(q.title, 60) : answerCaptions.get(key);
    }
    const prefs = options.get(key), s = key && session(key);
    if (!prefs?.pid || (key && s?.pid !== prefs.pid)) return "";
    return [projectName(prefs.pid), s?.title || prefs.targets?.map(targetName).join("、")].filter(Boolean)
      .map(part => clip(part, 60)).join(" · ");
  }
  function offlineAccess(show) {
    const items = show && !loaded && api.connected() && !pairing && !needsScan ? localDrafts() : [];
    visible($("offlineDrafts"), items.length > 0);
    text("offlineDrafts", !items.length ? "" : items.length > 1 ? "本机草稿 · " + items.length
      : [items[0].kind + "草稿", draftLabels.get(items[0].id)].filter(Boolean).join(" · "));
  }
  function editOffline(item, fromList) {
    const { key, kind, id, value } = item;
    const reply = kind === "答复";
    const map = reply ? answerDrafts : drafts, positions = reply ? answerPositions : promptPositions;
    const pending = reply ? answers : queue;
    const version = openPanel("接着写" + kind, fromList ? draftPicker : null);
    sheetCommit = () => { field.blur(); draftFields.get(field)?.(); };
    pendingShortcut = null;
    // Opening one local draft must not mark the last, unrelated thread read.
    activeReading = null;
    const field = el("textarea", "ask-input offline-draft");
    field.setAttribute("aria-label", kind + "草稿");
    field.value = value;
    const caption = draftLabels.get(id);
    if (caption) $("panel").append(note(caption));
    const status = note("");
    const resume = button("primary", "", () => {
      if (version !== sheetVersion || !loaded) return;
      field.blur();
      if (!map.has(key) || !map.get(key).trim()) { closePanel(); return; }
      resumeDraft(id, false);
    }, reply ? "回到原问题" : key ? "回到原对话" : "打开新任务");
    const same = () => version === sheetVersion && api.connected() && !pairing && !pending.has(key);
    draftInput(field, () => {
      if (!same()) return;
      if (field.value) map.set(key, field.value);
      else map.delete(key);
      rememberPosition(field, positions, key);
      if (!reply && loaded && key === route) restorePrompt();
      if (caption) draftLabels.set(id, caption);
      saveDraft(map, key);
      if (!loaded) offlineAccess(true);
      else {
        renderDraftShortcut();
        if (!reply && key === route) { fitPrompt(); sendState(); }
      }
    });
    // A second connection failure skips render(). Update this label in place
    // without replacing the field or losing the user's composition.
    sheetRefresh = refreshDevicePanel = () => {
      const reason = loaded && draftInfo(item).reason;
      const message = !online ? "离线编辑，连上电脑后可继续。" : reason || "电脑已连接";
      if (status.textContent !== message) status.textContent = message;
      visible(resume, loaded && !reason);
    };
    $("panel").append(field, status, resume,
      button("text-action", "", () => copy(field.value), "复制原文"));
    sheetRefresh();
    field.focus();
    field.setSelectionRange?.(...(positions.get(key) || [value.length, value.length]));
  }

  function draftInfo(item) {
    const { key, kind, value } = item;
    const question = kind === "答复";
    const q = question && questions.get(key);
    const s = !question && key && session(key);
    const prefs = !question && options.get(key);
    const pid = q?.pid || prefs?.pid || s?.pid;
    let projectLabel = q?.project || (pid && projectName(pid));
    if (pid && state.projects.some(p => p.id !== pid && p.name === projectLabel)) projectLabel += " · " + pid;
    const pending = question ? answers.has(key) : queue.has(key);
    const missing = question ? !q?.acceptsText : !!key && (!s || (prefs && prefs.pid !== s.pid));
    const reason = pending ? "原请求尚未确认" : loaded && missing ? (question ? "原问题暂不可答" : "原对话暂不可用") : "";
    const context = !loaded && draftLabels.get(item.id) ||
      [projectLabel, q?.member, q?.title || s?.title].filter(Boolean).join(" · ");
    const label = [kind, context, reason].filter(Boolean).join(" · ");
    const preview = clip(value.trimStart().slice(0, 160), 54)
      || (prefs?.imageRefs?.length ? "图片 · " + prefs.imageRefs.length + " 张" : "已设置目标、引用或协作");
    return { ...item, reason, context, label, preview };
  }

  function renderDraftShortcut() {
    if (route) return;
    const items = localDrafts();
    // The new-task editor is already visible at home. Keep the shortcut
    // for other drafts or when the editor is unavailable during reconnect.
    const inView = loaded && items.length === 1 && items[0].id === "task:" && !queue.has("");
    visible($("resumeDrafts"), items.length > 0 && !inView);
    if (!items.length || inView) return;
    if (items.length === 1) {
      const item = draftInfo(items[0]);
      text("resumeDrafts", [item.reason ? "取回" : "接着写", item.kind + "草稿", clip(item.context, 18)]
        .filter(Boolean).join(" · "));
    } else text("resumeDrafts", "查看 " + items.length + " 份草稿");
  }

  function draftPicker() {
    openPanel("本机草稿");
    const list = el("div");
    $("panel").append(list);
    sheetRefresh = () => {
      const items = localDrafts().map(draftInfo);
      if (!items.length) return closePanel();
      reconcile(list, items, item => button("row", "", () => resumeDraft(item.id, true),
        span("info", span("title", item.label), span("description", item.preview)),
        span("accent", item.reason ? "取回" : "接着写")),
        row => [row.label, row.preview]);
    };
    sheetRefresh();
  }

  function resumeDraft(id, fromList) {
    const current = localDrafts().find(item => item.id === id);
    if (!current) return sheetRefresh?.();
    const { key, kind, reason, value } = draftInfo(current);
    if (!loaded && !reason) return editOffline(current, fromList);
    if (reason) {
      openPanel("取回" + kind + "草稿", fromList ? draftPicker : null);
      const input = el("textarea", "ask-input");
      input.setAttribute("aria-label", kind + "草稿");
      input.readOnly = true;
      const extra = kind !== "答复" && extras.get(key);
      const content = value.trim() ? value : [
        extra?.goal?.command,
        ...(extra?.refs || []).map(ref => "引用 · " + (ref.title || ref.sid)),
        ...(extra?.members || []).map(m => [targetName(m), m.assignment].filter(Boolean).join(" · "))
      ].filter(Boolean).join("\n");
      input.value = content;
      $("panel").append(note(reason + "，可复制后使用。"), input,
        button("secondary", "", () => copy(content), "复制原文"));
      if (kind === "答复" && !answers.has(key)) {
        $("panel").append(button("text-action", "", () => {
          if (answerDrafts.get(key) !== value || answers.has(key) || questions.get(key)?.acceptsText) {
            return tell("问题状态已更新，请返回草稿列表查看。");
          }
          answerDrafts.delete(key);
          if (!saveWork()) {
            answerDrafts.set(key, value);
            return tell("未能删除本机草稿，请稍后重试。");
          }
          closePanel();
          renderDraftShortcut();
        }, "删除本机答复草稿"));
      }
    } else if (kind === "答复") answerPanel(key);
    else {
      if (key) navigate(key);
      else closePanel();
      $("prompt").focus();
    }
  }


  // Once dispatch has started, only the computer can confirm acceptance.
  function pendingTaskLabel(id) {
    const body = queue.get(id);
    if (!body) return "";
    return notStarted.has(body.requestID) ? "尚未发出" : "等待电脑确认";
  }
  function pendingTaskSummary() {
    let unsent = 0;
    for (const body of queue.values()) if (notStarted.has(body.requestID)) unsent++;
    const waiting = queue.size - unsent;
    return [
      unsent && unsent + " 条消息尚未发出，恢复连接后自动发送。",
      waiting && waiting + " 条消息没收到电脑的确认。重连后不会重复发送，可在首页查看「发送记录」。"
    ].filter(Boolean).join(" ");
  }

  let lastList;
  function renderList() {
    const clock = { now: Date.now(), next: Infinity };
    const today = new Date(clock.now);
    const term = $("query").value.trim().toLocaleLowerCase();
    // Skip only this list. Questions, receipts, alerts, sync time and the
    // composer still render from every response, even with an old revision.
    const inputs = { term, onlyRunning, rich: liny2(), day: today.toDateString(), zone: today.getTimezoneOffset(),
      sessions: state.sessions, projects: state.projects,
      providers: state.providers.map(p => [p.id, p.title]), bots: state.bots.map(b => [b.id, b.name]),
      labels: Array.isArray(state.questions) ? state.questions.map(q => [q?.pid, q?.project]) : [],
      pending: Array.from(queue.keys(), sid => [sid, pendingTaskLabel(sid)]) };
    if (lastList && clock.now >= lastList.now && clock.now < lastList.next && sameData(inputs, lastList.inputs)) {
      lastList.inputs = inputs;
      lastList.now = clock.now;
      return;
    }
    const names = groupNames();
    const active = state.sessions.filter(s => s.running || queue.has(s.id));
    text("count", String(active.length));
    pressed($("recent"), !onlyRunning);
    pressed($("running"), onlyRunning);
    const items = (onlyRunning ? active : state.sessions).map(s => ({
      id: s.id, title: s.title || "新对话", folder: projectName(s.pid), agent: names.get(s.id) || targetName(s),
      mark: s.botID ? "bot" : s.provider, status: homeSessionStatus(s), rawStatus: s.status, running: s.running,
      unread: s.unread, updated: s.updated, pending: pendingTaskLabel(s.id)
    })).filter(s => !term || [s.title, s.folder, s.agent, s.status, s.rawStatus, s.pending]
      .some(x => typeof x === "string" && x.toLocaleLowerCase().includes(term)))
      .sort((a, b) => b.updated - a.updated);
    reconcile($("sessions"), items, s => {
      const mark = span("mark", icon(s.mark));
      if (s.unread) mark.append(span("unread"));
      const meta = span("meta", span("cut", s.folder + " · " + s.agent));
      if (s.status || s.running || s.pending) meta.append(span("cut" + (s.running || s.pending ? " busy" : ""),
        s.pending || s.status || "进行中"));
      const label = [s.unread && "未读", s.title, s.folder, s.agent, s.pending, s.status].filter(Boolean).join("，");
      return button("row", label,
        () => navigate(s.id), mark, span("info", span("title cut", s.title), meta), span("time", relative(s.updated, clock)));
    }, s => [s.title, s.folder, s.agent, s.mark, s.status, s.running, s.unread, s.pending], (row, s) => {
      // A clock tick should not detach the button under a finger or keyboard focus.
      const label = relative(s.updated, clock);
      if (row.lastChild.textContent !== label) row.lastChild.textContent = label;
    });
    visible($("noResults"), !items.length);
    const scope = onlyRunning ? "「进行中」列表" : "当前列表";
    text("noResults", term ? scope + "中没有匹配项。要查找正文，请先打开对话。"
      : onlyRunning ? "目前没有进行中的任务" : "从下方发出第一条消息，之后可以在这里继续对话。");
    lastList = { inputs, now: clock.now, next: clock.next };
  }

  function leaveConversation() {
    lastList = null;
    const field = $("prompt"), focused = document.activeElement === field;
    // Blur can commit an IME edit synchronously. Keep it with the old route.
    field.blur();
    if (loaded && field.value !== (drafts.get(route) || "")) {
      if (field.value) drafts.set(route, field.value);
      else drafts.delete(route);
      saveWork();
    }
    if (field.value && field.value === drafts.get(route) && field.setSelectionRange) {
      draftSelections.set(route, { start: field.selectionStart, end: field.selectionEnd,
        direction: field.selectionDirection, top: field.scrollTop, focused });
    } else draftSelections.delete(route);
    if (!route) listOffset = $("main").scrollTop;
    else if (detail && !jumpTarget && !finder?.jumpTarget) {
      if (finder ? finder.follow : follow) readingPlaces.delete(route);
      else readingPlaces.set(route, finder ? { top: finder.top, position: finder.position }
        : { top: $("main").scrollTop, position: readingPosition(true) });
    }
  }
  // A launcher shortcut is explicit navigation, never a request to submit.
  // Switch to home before reading /state so restoring an old thread cannot
  // consume an unread marker. Late syncs must not interrupt new user input.
  let pendingShortcut = null, shortcutRequestID;
  function androidShortcut(action) {
    if (!api.connected() || (action !== "inbox" && action !== "compose")) return false;
    if (loaded) {
      document.activeElement?.blur?.();
      flushDraft();
    } else if (activeReading) {
      activeReading = null;
      saveWork();
    }
    shortcutRequestID = queue.get("")?.requestID;
    navigate("", true);
    window.LinyPhone?.rememberSession?.("");
    pendingShortcut = { action, sheetVersion };
    if (action === "compose" && loaded) finishShortcut();
    if (action === "inbox") {
      visible($("questions"), true);
      $("toggleQuestions").setAttribute("aria-expanded", "true");
      $("main").scrollTop = 0;
      $("prompt").blur();
    }
    return true;
  }
  function finishShortcut() {
    const pending = pendingShortcut;
    pendingShortcut = null;
    if (!pending || route || pending.sheetVersion !== sheetVersion) return;
    if (pending.action === "compose") {
      if ($("dock").hidden) return tell("请先在电脑上启用智能体。");
      if ($("prompt").readOnly) return tell("上一条任务" + pendingTaskLabel("") + "，请查看发送记录。");
      $("prompt").focus();
    } else {
      if (!Array.isArray(state.questions)) return tell("这台电脑暂不提供待处理列表，请在原对话查看。");
      const key = nextQuestion();
      if (!key) return tell(questions.size ? "答复进度可在发送记录中查看。" : "目前没有待处理的问题。");
      answerPanel(key, { readFirst: true });
    }
    const field = document.activeElement;
    if (!field?.matches?.("textarea:enabled:not([readonly])")) return;
    const showKeyboard = () => {
      if (field === document.activeElement && !field.readOnly) window.LinyPhone?.showShortcutKeyboard?.();
    };
    // On a warm launch the WebView can resume before the window regains focus.
    if (document.hasFocus?.() === false) window.addEventListener("focus", showKeyboard, { once: true });
    else showKeyboard();
  }

  function navigate(id, replace = false, fromHistory = false, destination = null) {
    pendingShortcut = null;
    const returning = fromHistory && !id && route === answerReturn?.sid && answerReturn;
    if (route) answerReturn = null;
    rememberReading(id);
    closePanel();
    leaveConversation();
    resetPromptEditor();
    closeTurnSearch(false);
    if (!fromHistory) {
      // A reference opens a new history entry. Switching team tabs keeps
      // the previous entry, so Back returns directly to the original reader.
      const linked = route && id && id !== route && !replace;
      const method = replace || !id || (route && !linked) ? "replaceState" : "pushState";
      const previousSID = linked ? route : id && route && history.state?.previousSID;
      history[method]({ sid: id, owner: workOwner, fromHome: !!id && (!route || history.state?.fromHome),
        ...(previousSID ? { previousSID } : {}) }, "", "/");
    }
    route = id;
    updateBackLabel();
    pendingReading = !destination && readingMarks.get(id);
    goalAlerts.delete(id);
    jumpTarget = destination;
    serial++;
    pollRequest?.abort();
    detail = null;
    turnsCursor = null;
    turnIndex = null;
    if (destination) readingPlaces.delete(route);
    follow = !readingPlaces.has(route);
    turnWindow.reset();
    $("turns").replaceChildren();
    const field = $("prompt"), selection = draftSelections.get(route);
    restorePrompt();
    render();
    fitPrompt();
    $("main").scrollTop = route ? 0 : listOffset;
    if (selection && field.value) {
      if (selection.focused && !destination && !field.readOnly && !$("dock").hidden) field.focus({ preventScroll: true });
      field.setSelectionRange(selection.start, selection.end, selection.direction);
      field.scrollTop = selection.top;
    }
    if (returning && questions.get(returning.key)?.sid === returning.sid) answerPanel(returning.key);
    wake();
  }
  function updateBackLabel() {
    $("back").setAttribute("aria-label", history.state?.previousSID ? "返回上一段对话" : "返回对话列表");
  }
  function home() {
    // The Android bridge also routes the system Back action here.
    if (finder) return closeTurnSearch();
    if (history.state?.previousSID || history.state?.fromHome) history.back();
    else navigate("", true);
  }
  function render() {
    if (!loaded) return;
    for (const id of ["brand", "connection", "home"]) visible($(id), !route);
    for (const id of ["navigation", "thread"]) visible($(id), !!route);
    visible($("welcome"), false);
    visible($("offlineDrafts"), false);
    visible($("latest"), !!route && !follow && !finder);
    visible($("team"), false);
    if (route) $("shell").classList.toggle("list-search", false);
    deliveryAccess();
    renderGoalAlerts();
    if (route) {
      visible($("journal"), liny2() && !!detail?.journal?.summary);
      const info = detail?.session || session(route);
      text("subject", info?.title || "新对话");
      text("subtitle", info ? projectName(info.pid) + " · " + targetName(info) : "正在同步");
      renderTeam();
      renderTurns();
    } else {
      homeDigest.render();
      renderInbox();
      renderProviders();
      renderList();
    }
    renderComposer();
    if (sheetRefresh) sheetRefresh();
  }

  function computers() {
    return api.computers().map((row, index) => ({ ...row, name: row.alias || "电脑 " + (row.number || index + 1) }));
  }
  function computerLabel() {
    const active = computers().find(row => row.active);
    text("computers", active ? "全部电脑 · 当前 " + active.name : "全部电脑");
  }
  function computerPanel(filter = "") {
    const stamp = openPanel("全部电脑");
    const hosts = computers(), panel = $("panel"), tasks = el("div");
    const back = () => computerPanel(filter);
    const signal = (diffRequest = controller())?.signal;
    const current = () => stamp === sheetVersion && !signal?.aborted;
    function select(host, sid = "") {
      if (!current()) return;
      if (host.active && loaded && online) return sid ? navigate(sid) : closePanel();
      if (!api.selectComputer(host.id, sid)) tell("未能切换电脑，请刷新后重试。");
    }
    function rename(host) {
      openPanel("电脑备注", back);
      const field = el("input", "computer-name");
      field.placeholder = "输入容易辨认的名称";
      field.setAttribute("aria-label", "电脑备注");
      field.value = host.alias || "";
      panel.append(field, button("primary", "", () => {
        if (!api.renameComputer(host.id, field.value.trim())) return tell("未能保存备注。");
        computerLabel();
        back();
      }, "保存"));
      field.focus();
    }
    function add() {
      if (window.LinyPhone?.addComputer) {
        window.androidFlushDraft?.();
        return window.LinyPhone.addComputer();
      }
      openPanel("添加电脑", back);
      panel.append(note("在另一台电脑打开 Liny 的手机控制，用相机扫码，在同一浏览器打开链接。原配对会保留。网页可汇总同一中继网址下的电脑。"));
    }
    function renderTasks() {
      const rows = [];
      for (const host of hosts) {
        if ((filter && host.id !== filter) || !host.data) continue;
        const data = host.data;
        const projects = new Map((data.projects || []).map(p => [p.id, p.name]));
        const asking = new Set((data.questions || []).map(q => q.sid));
        for (const s of data.sessions) {
          const reason = s.attentionReason || s.status || "";
          const pending = asking.has(s.id) || homeDigest.classify(reason);
          rows.push({ host, s, project: projects.get(s.pid) || "自由对话", reason: asking.has(s.id) ? "待答" : reason,
            lane: pending ? "待处理" : s.running ? "运行中" : "完成" });
        }
      }
      rows.sort((a, b) => (b.s.updated || 0) - (a.s.updated || 0));
      tasks.replaceChildren();
      for (const lane of ["待处理", "运行中", "完成"]) {
        const group = rows.filter(row => row.lane === lane);
        if (!group.length) continue;
        tasks.append(el("h3", "", lane + " · " + group.length));
        for (const { s, host, project, reason } of group) {
          tasks.append(button("row computer-task", "", () => select(host, s.id),
            span("info", span("title", s.title || "未命名对话"),
              span("description", [host.name, project, reason, s.unread && "未读", host.offline && "离线快照"].filter(Boolean).join(" · "))),
            icon("right")));
        }
      }
      if (!rows.length) tasks.append(note(hosts.some(h => !h.data && !h.offline) ? "正在读取任务…" : "暂无可显示的任务。"));
    }
    async function refresh(host, status) {
      if (!current()) return;
      if (!document.hidden) {
        try {
          host.data = await api.computerState(host.id, signal);
          host.offline = false;
        } catch { host.offline = true; }
        if (!current()) return;
        status.textContent = host.offline ? "离线 · 等待重连" : host.data.sessions.length + " 个任务";
        renderTasks();
      }
      setTimeout(() => refresh(host, status), 5000);
    }
    panel.append(el("div", "preset-tools",
      button("text-action", "", add, "添加电脑"), button("text-action", "", back, "刷新")));
    for (const host of hosts) {
      const status = span("description", "连接中…");
      const scoped = host.id === filter;
      panel.append(el("div", "computer-tools",
        button("row", "", () => select(host), span("info",
          span("title", host.name + (host.active ? " · 当前" : "")), status)),
        button("text-action", "", () => computerPanel(scoped ? "" : host.id), scoped ? "查看全部" : "只看这台"),
        button("text-action", "", () => rename(host), "备注")));
      if (host.active && loaded) host.data = state;
      refresh(host, status);
    }
    panel.append(tasks);
    renderTasks();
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
        // Android can confirm remote revocation but fail to remove the local
        // pairing. Keep the settings entry and the draft available for recovery.
        if (api.connected() && window.androidStorage && e.status === 507) {
          serial++;
          pollRequest?.abort();
          connection(e.message);
        } else if (api.connected()) tell(e.message);
        revoke.disabled = false;
      }
    }, "断开本机配对");
    panel.append(status, list, button("secondary", "", wake, "刷新连接"), revoke);
    status.setAttribute("role", "status");
    refreshDevicePanel = () => {
      const message = online ? "已连接电脑，任务由电脑上的智能体执行。" : $("noticeText").textContent;
      if (status.textContent !== message) status.textContent = message;
      // Connection details never display a provider's potentially huge model catalog.
      reconcile(list, state.providers.map(p => ({ id: p.id, title: p.title, available: p.available,
        version: p.version, message: p.message, capabilities: capabilities(p), online })), p =>
        el("div", "row", span("mark", icon(p.id)), span("info", span("title", p.title),
          span("description", [p.version, p.message, p.capabilities].filter(Boolean).join(" · "))), availability(p)));
    };
    refreshDevicePanel();
  }
  function projectPanel() {
    openPanel("选择项目");
    const prefs = config();
    const choices = [{ id: "scratch", name: "无项目对话" }, ...state.projects.filter(p => p.id !== "scratch")];
    for (const p of choices) {
      const b = button("row", "", () => {
        chooseProject(p.id);
        closePanel();
      }, icon(p.id === "scratch" ? "compose" : "folder"), span("info", span("title", projectName(p.id, p.name))));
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
      // Keep the original size for receipt checks even after a template edit,
      // without persisting a second copy of the members.
      const { id, revision, name, flow } = selected;
      prefs.teamPreset = { id, revision, name, flow, count: selected.members.length };
      changeConfig();
    };
    update();
  }
  function unavailableReason(id) {
    const live = provider(id);
    if (!live) return agentName(id) + " 已停用";
    return live.available === false ? live.message || "这个智能体现在用不了。请先在电脑上检查它的连接，再回来选。" : "";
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
      selectTargets(prefs, Array.from(chosen.values()));
    };
    const add = (t, label, summary, available) => {
      const key = targetKey(t);
      const b = button("row", "", () => {
        if (!route && chosen.has(key)) chosen.delete(key);
        else {
          const reason = unavailableReason(t.provider);
          if (reason) return tell(reason);
          if (route) chosen.clear();
          chosen.set(key, t);
        }
        update();
      }, span("mark", icon(t.botID ? "bot" : t.provider)),
      span("info", span("title", label), span("description", summary)), availability(available), span("check"));
      rows.set(key, b);
      panel.append(b);
    };
    if (stale) panel.append(note(staleReason(stale) + "，请重新选择。"));
    panel.append(caption);
    for (const p of state.providers) {
      const t = chosen.get("agent:" + p.id) || direct(p.id, prefs);
      const host = p.host || "由电脑调用";
      add(t, p.title, p.available ? host : p.message || "暂不可用", p);
    }
    panel.append(el("h3", "", "Bot"));
    if (!state.bots.length) panel.append(note("在电脑上创建 Bot 后，可在这里选择。"));
    for (const b of state.bots) {
      const p = provider(b.provider);
      const t = botTarget(b);
      add(t, b.name, [p?.title || t.provider, modelName(p, t.model), modes[t.mode],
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
    return el("label", "field choice", span("", label), select);
  }
  const modelTitle = m => m.title?.trim() || m.id;
  const labeledModel = (title, id, duplicate) => duplicate && title !== id ? title + "（" + id + "）" : title;
  const modelIndexes = new WeakMap();
  function modelIndex(models) {
    const cached = modelIndexes.get(models);
    if (cached) return cached;
    const byID = new Map(), counts = new Map();
    for (const m of models) {
      if (byID.has(m.id)) continue;
      byID.set(m.id, m);
      if (!m.id) continue;
      const title = modelTitle(m);
      counts.set(title, (counts.get(title) || 0) + 1);
    }
    const index = { byID, label(m) {
      const title = modelTitle(m);
      return labeledModel(title, m.id, m.id && counts.get(title) > 1);
    } };
    modelIndexes.set(models, index);
    return index;
  }
  function modelName(p, id) {
    if (!p?.models?.length) return id;
    const { byID, label } = modelIndex(p.models);
    const model = byID.get(id);
    if (!model) return id;
    return label(model);
  }
  function selectedModel(t) {
    const p = provider(t.provider);
    if (!p?.models?.length) return undefined;
    const { byID } = modelIndex(p.models);
    return byID.get(t.model) || (!t.model && byID.get(p.defaultModel));
  }
  // A native select is convenient for a short list. For large directories,
  // don't create thousands of options when opening a draft or adding a peer.
  function searchableModels(t, defaultLabel, change) {
    const value = span("model-current");
    const toggle = button("field model-toggle", "", () => show(panel.hidden), span("", "模型"), value, icon("down"));
    const query = el("input");
    query.type = "search";
    query.autocomplete = "off";
    query.spellcheck = false;
    query.placeholder = "搜索模型名称或 ID";
    query.setAttribute("aria-label", query.placeholder);
    const status = span("meta");
    status.setAttribute("role", "status");
    const list = el("div", "model-results");
    const more = button("text-action", "", append, "显示更多");
    const panel = el("div", "model-directory", el("div", "search", icon("search"), query, status), list, more);
    let results = [], shown = 0, composing = false;
    function show(open) {
      visible(panel, open);
      toggle.setAttribute("aria-expanded", String(open));
      value.textContent = t.model ? modelName(provider(t.provider), t.model) : defaultLabel;
      if (open) {
        query.value = "";
        search();
        query.focus();
      } else {
        list.replaceChildren();
        results = [];
      }
    }
    function choose(id) {
      if (id !== t.model) change(id);
      show(false);
      toggle.focus();
    }
    function append() {
      const end = Math.min(shown + 32, results.length);
      for (; shown < end; shown++) {
        const m = results[shown], title = modelTitle(m);
        const info = span("info", span("title", title));
        if (m.id && m.id !== title) info.append(span("description mono", m.id));
        const row = button("row", "", () => choose(m.id), info);
        pressed(row, m.id === t.model);
        if (m.id === t.model) row.append(icon("check"));
        list.append(row);
      }
      visible(more, shown < results.length);
    }
    function search() {
      const text = query.value.trim(), term = text.toLowerCase();
      const models = provider(t.provider)?.models || [];
      const index = modelIndex(models);
      if (!index.entries) index.entries = Array.from(index.byID.values()).filter(m => m.id)
        .map(m => ({ m, name: modelTitle(m).toLowerCase(), id: m.id.toLowerCase() }));
      results = [];
      let exact;
      for (const { m, name, id } of index.entries) {
        if (m.id === text) exact = m;
        else if (name.includes(term) || id.includes(term)) results.push(m);
      }
      if (exact) results.unshift(exact);
      status.textContent = results.length ? results.length + " 个" : "无匹配";
      if (!text) results.unshift({ id: "", title: defaultLabel });
      shown = 0;
      list.replaceChildren();
      list.scrollTop = 0;
      append();
    }
    list.addEventListener("scroll", () => {
      if (shown < results.length && list.scrollTop + list.clientHeight + 56 >= list.scrollHeight) append();
    });
    query.addEventListener("compositionstart", () => { composing = true; });
    query.addEventListener("compositionend", () => { composing = false; search(); });
    query.addEventListener("input", event => { if (!composing && !event.isComposing) search(); });
    query.addEventListener("keydown", event => {
      if (composing || event.isComposing || event.keyCode === 229) return;
      if (event.key === "Enter") {
        event.preventDefault();
        if (!event.repeat && query.value.trim() && results.length) choose(results[0].id);
      } else if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        show(false);
        toggle.focus();
      }
    });
    show(false);
    return el("div", "", toggle, panel);
  }
  function modelFields(t, done) {
    const p = provider(t.provider);
    const models = p?.models || [];
    const { byID, label } = modelIndex(models);
    const preferred = p?.defaultModel && byID.get(p.defaultModel);
    const defaultLabel = preferred ? "默认 · " + label(preferred) : "跟随智能体";
    function effortField() {
      const efforts = selectedModel(t)?.efforts || [];
      if (!efforts.length && !t.effort) return null;
      const levels = [["", "自动"], ...efforts.filter(Boolean).map(id => [id, strengths[id] || id])];
      return selectField("思考强度", levels, t.effort, value => { t.effort = value; }, done);
    }
    function speedField() {
      if (!canUseFast(t)) return null;
      const toggle = el("input", "switch");
      toggle.type = "checkbox";
      toggle.role = "switch";
      toggle.checked = t.codexFast === true;
      toggle.addEventListener("change", () => { t.codexFast = toggle.checked; done(); });
      return el("label", "field fast-mode", span("", icon("bolt"), "快速模式"),
        span("description", "消耗更多额度"), toggle);
    }
    let effort = effortField(), speed = speedField(), model, legacy;
    function change(value) {
      if (legacy && value !== legacy.value) legacy.remove();
      const transferable = selectedModel(t)?.efforts?.includes(t.effort);
      t.model = value;
      if (!transferable || !selectedModel(t)?.efforts?.includes(t.effort)) t.effort = "";
      effort?.remove();
      speed?.remove();
      effort = effortField();
      speed = speedField();
      if (!speed) delete t.codexFast;
      if (effort) model.after(effort);
      if (speed) (effort || model).after(speed);
    }
    if (byID.size > 64) model = searchableModels(t, defaultLabel, value => { change(value); done(); });
    else {
      const choices = [["", defaultLabel], ...models.filter(m => m.id).map(m => [m.id, label(m)])];
      model = selectField("模型", choices, t.model, change, done);
      // Keep an unlisted saved model until the user switches away.
      legacy = model.lastChild.childElementCount > choices.length ? model.lastChild.lastChild : null;
    }
    const account = p?.accounts?.length && !t.botID && !t.followUpJID
      ? selectField("账号", p.accounts.map(a => [a.id, a.title]), t.codexAccount || p.defaultAccount || "default",
          value => { t.codexAccount = value; }, done) : null;
    return [account, model, effort, speed].filter(Boolean);
  }
  function settingsPanel() {
    const prefs = config();
    if (!prefs) return;
    if (prefs.teamPreset || staleTarget(prefs)) return destinationPanel();
    openPanel("任务设置");
    const panel = $("panel");
    const merge = el("div");
    function updateMerge() {
      if (!prefs.targets.some(t => !t.botID && t.mode !== "ask")) return merge.replaceChildren();
      if (merge.childElementCount) return;
      const toggle = el("input", "switch");
      toggle.type = "checkbox";
      toggle.role = "switch";
      toggle.checked = prefs.auto;
      toggle.addEventListener("change", () => { prefs.auto = toggle.checked; changeConfig(); });
      merge.append(el("label", "field", span("", "自动合并无冲突的修改"), toggle),
        note("关闭后可先查看差异，再手动合并。已写回的修改可以撤回。" +
          (prefs.targets.some(t => t.botID) ? "Bot 使用各自保存的配置。" : "")));
    }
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
        panel.append(...modelFields(t, changeConfig));
        const allowed = Array.isArray(p?.modes) && p.modes.length ? p.modes : null;
        const roles = [["agent", "开发 · 编辑与运行"], ["edit", "编辑 · 仅修改文件"], ["ask", "问答 · 只读"]]
          .filter(([key]) => !allowed || allowed.includes(key) || key === t.mode);
        const field = selectField("工作模式", roles, t.mode, value => {
          // Drop a legacy mode only after the user has chosen a supported one.
          if (allowed && !allowed.includes(t.mode) && allowed.includes(value)) {
            Array.from(field.lastChild.children).find(option => option.value === t.mode)?.remove();
          }
          t.mode = value;
          t.inferred = false;
          delete t.requestedMode;
          updateMerge();
        });
        panel.append(field);
        if (!p?.available) panel.append(note(p?.message || "智能体暂不可用，请检查电脑上的连接。"));
      }
      updateMerge();
      panel.append(merge);
      if (route) panel.append(note("续聊会保留原智能体。要换智能体或并行派任务，请新建对话。"));
    }
    paint();
  }

  let promptExpanded = false, promptComposing = false;
  function setPromptExpanded(expanded) {
    if (promptExpanded === expanded) return;
    if (expanded && finder) closeTurnSearch();
    promptExpanded = expanded;
    $("shell").classList.toggle("prompt-expanded", expanded);
    $("expandPrompt").setAttribute("aria-expanded", String(expanded));
    $("expandPrompt").setAttribute("aria-label", expanded ? "收起输入框" : "展开输入框");
    // Keep the same field, range and undo stack. A Back action must not reopen the keyboard.
    if (expanded) {
      // A previous seven-line measurement must not set the minimum size in landscape.
      $("prompt").rows = 1;
      $("prompt").focus({ preventScroll: true });
    } else fitPrompt();
    revealPrompt();
    if (route && follow) bottom();
  }
  function resetPromptEditor() {
    promptComposing = false;
    setPromptExpanded(false);
  }
  function revealPrompt() {
    const dock = $("dock");
    if (!dock.hidden && (promptExpanded || document.activeElement === $("prompt"))) {
      // Only move the dock. scrollIntoView can also move the transcript or page.
      dock.scrollTop = dock.scrollHeight;
    }
  }
  function fitPrompt() {
    const field = $("prompt");
    if (promptExpanded || $("dock").hidden || !field.clientWidth) return;
    const previousRows = field.rows;
    field.rows = 1;
    const css = getComputedStyle(field);
    const extra = parseFloat(css.paddingTop) + parseFloat(css.paddingBottom);
    const line = parseFloat(css.lineHeight);
    field.rows = Math.min(7, Math.max(1, Math.round((field.scrollHeight - extra) / line)));
    if (field.rows !== previousRows) revealPrompt();
  }
  function mergeLabel(t, prefs) {
    if (t.mode === "ask") return "";
    return (t.auto ?? prefs.auto) ? "自动合并" : "手动合并";
  }
  // A validated last-turn update preserves all IDs and positions. Keep the
  // counts and questions *before* that turn so its old state cannot leak.
  function indexTurns(turns, prefix) {
    const positions = prefix?.positions || new Map(), questions = prefix ? prefix.questions.slice() : [];
    const promotions = prefix ? prefix.promotions.slice() : [];
    let guides;
    let { running = 0, first, executing, busy = false, groupID } = prefix || {};
    for (let i = prefix ? turns.length - 1 : 0; i < turns.length; i++) {
      if (!prefix && i > 0 && i === turns.length - 1) {
        prefix = { positions, questions: questions.slice(), promotions: promotions.slice(), guides, running, first, executing, busy, groupID };
        guides = undefined;
      }
      const t = turns[i];
      if (!positions.has(t.id)) positions.set(t.id, i);
      if (t.running) {
        running++;
        if (!first) first = t;
        if (!executing && t.phase !== "queued") executing = t;
      }
      if (t.promoteTo) promotions.push(t.id);
      // A direct or promoted guide keeps its receipt JID as a nested step ID.
      // Keep the frozen prefix separate from a replaceable last turn.
      if (Array.isArray(t.steps)) for (const step of t.steps) {
        if (step?.kind !== "steer" || !step.id) continue;
        if (!guides) guides = new Map();
        guides.set(step.id, { parent: t.id, state: step.state });
      }
      if (!groupID && t.groupID) groupID = t.groupID;
      if (t.verification?.state === "running" || ["apply", "undo", "cancel"].includes(t.localOp)) busy = true;
      if (Array.isArray(t.questions)) {
        for (const q of t.questions) if (q?.jid === t.id && q.sid === route) questions.push(q);
      }
    }
    return { positions, questions, promotions, guides, running, active: executing || first, busy: !!running || busy, groupID, prefix };
  }
  function activeTurn() {
    if (!turnIndex) return null;
    const activeID = detail.session.activeID || session(route)?.activeID;
    const active = liveTurn(activeID);
    return active?.running ? active : turnIndex.active;
  }
  function canGuide(run, prefs) {
    const to = run?.steerTarget, selected = prefs?.targets?.[0];
    if (state.orchestration !== true || !run?.running || run.phase === "queued" || run.recoverable ||
        !to || !selected || !route || detail?.session?.id !== route || detail.session.pid !== prefs.pid ||
        prefs.teamPreset || prefs.targets.length !== 1 || extras.has(route) || imageRequest(prefs)) return false;
    const model = selected.model || (to.model ? provider(selected.provider)?.defaultModel : "");
    return to.provider === selected.provider && to.model === model && to.botID === (selected.botID || "");
  }
  function sendState() {
    const pending = queue.has(route);
    const prefs = config();
    if ($("prompt").readOnly !== pending) $("prompt").readOnly = pending;
    $("send").disabled = pending || (!$("prompt").value.trim() && !imageRequest(prefs))
      || !!imageIssue(prefs, extras.get(route)) || !prefs?.targets.length || !!staleTarget(prefs)
      || !!extraIssue(prefs, extras.get(route));
    const guide = $("progress").guide;
    if (guide) visible(guide, !$("send").disabled);
    $("send").setAttribute("aria-label", pendingTaskLabel(route) || (guide ? "排队发送" : route ? "发送消息" : "发送任务"));
  }
  function renderComposer() {
    const prefs = config();
    visible($("dock"), !!prefs);
    if (!prefs) return;
    const locked = queue.has(route);
    draftImages?.render(prefs, locked);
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
    const workTools = liny2() || !!extra;
    visible($("extras"), workTools || state.promptTemplates === true);
    visible($("promptOption"), state.promptTemplates === true);
    $("promptOption").disabled = locked;
    text("goalOption", extra?.goal ? "目标 · 已设置" : "目标");
    text("refsOption", extra?.refs ? "引用 " + extra.refs.length : "引用会话");
    text("crewOption", asked ? "追问 " + agentName(asked.provider) : members.length ? "协作 " + members.length : "邀请协作");
    for (const [id, on] of [["goalOption", !!extra?.goal], ["refsOption", !!extra?.refs], ["crewOption", !!members.length]]) {
      visible($(id), workTools);
      pressed($(id), on);
      $(id).disabled = locked;
    }
    const targets = prefs.targets;
    const t = targets[0];
    const preset = prefs.teamPreset;
    const group = targets.length > 1;
    const model = modelName(provider(t.provider), t.model);
    const fast = t.codexFast === true && canUseFast(t);
    const title = preset ? preset.name : group ? targets.length + " 位并行" :
      [targetName(t), fast && "快速", model, strengths[t.effort]].filter(Boolean).join(" · ");
    text("targetText", title);
    const mark = preset || group ? "team" : t.botID ? "bot" : t.provider;
    const host = $("agentIcon");
    if (!host.firstChild || host.iconName !== mark) {
      host.iconName = mark;
      host.replaceChildren(icon(mark));
    }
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
    renderProgress(run, locked, prefs);
    visible($("dispatch"), locked);
    if (locked) {
      const body = queue.get(route);
      const cancellable = notStarted.has(body.requestID);
      const inFlight = sending.has(route);
      const lookup = canLookup(), missing = lookups.get(body)?.missing;
      const status = unsavedDeliveries.has(body.requestID) ? "尚未发出，点此重试保存"
        : cancellable ? "尚未发出，恢复连接后自动发送"
        : inFlight ? (lookup && lookups.has(body) ? "正在核对回执…" : "正在发送…")
        : missing ? "电脑暂未查到回执"
        : lookup ? "正在等电脑确认，只查询回执"
        : "正在等电脑确认，重试时未收到才执行";
      $("dispatch").replaceChildren(button("cut", status + "，查看发送记录",
        unsavedDeliveries.has(body.requestID) ? retrySaving : deliveryPanel, status));
      if (cancellable) $("dispatch").append(button("", "", () => cancelUnsent(body), "取消发送"));
      else if (!inFlight) $("dispatch").append(lookup && !missing
        ? button("", "", () => checkTask(body, true), "核对回执")
        : button("", "", () => retryTask(body), "按原编号重试"));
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
  // /session already includes the other members' public results. Do not
  // fetch their conversations (which would clear their unread markers).
  function teamProgress() {
    const team = detail?.team, current = detail?.session;
    if (!team?.id || team.id !== current.groupID || current.id !== route || !current.pid ||
        !Array.isArray(team.members) || team.members.length < 2) return;
    const slots = new Map(), jobs = new Set(), stages = new Map();
    for (const m of team.members) {
      const peer = m && session(m.sid);
      if (peer?.pid !== current.pid || peer.groupID !== team.id || slots.has(m.sid) || typeof m.id !== "string" || !m.id || jobs.has(m.id) ||
          typeof m.running !== "boolean" || typeof m.delivered !== "boolean") return;
      jobs.add(m.id);
      const stage = m.stage || "成员";
      stages.set(stage, (stages.get(stage) || 0) + 1);
      slots.set(m.sid, { ...m, role: stage, index: stages.get(stage) });
    }
    if (!slots.has(route)) return;
    const pending = new Map();
    for (const [key, q] of questions) {
      if (slots.get(q.sid)?.id === q.jid && (!q.pid || q.pid === current.pid) && (!q.groupID || q.groupID === team.id)) {
        pending.set(q.sid, key);
      }
    }
    const members = [...slots.values()];
    for (const m of members) {
      if (stages.get(m.role) > 1) m.role += " " + m.index;
      m.label = [m.role, m.name || targetName(session(m.sid)), m.model !== m.name && m.model].filter(Boolean).join(" · ");
      m.question = pending.get(m.sid);
      m.ask = !!m.question || m.needsReply === true || /^(待批准|等我回答|等待你批准|等待答复)/.test(m.status);
      m.waiting = !m.ask && m.running && (["waiting", "queued"].includes(m.phase) || /^(等待|排队)/.test(m.status));
      // Missing inputs describe the saved brief, even after a producer recovers.
      // Only a current dependency hint explains why this step cannot be retried.
      m.blocked = !m.running && !m.delivered && !m.ask && !!m.hint;
      m.failed = !m.ask && !m.running && !m.delivered && !m.blocked && m.recoverable !== true &&
        (m.phase === "error" || /^(未完成|任务失败|请求中断)/.test(m.status));
      // A recovered download keeps its jid. Only the Mac can offer a fresh
      // attempt, after checking the input versions of this particular step.
      if (!m.running && !m.ask && state.orchestration === true) {
        if (m.recoverable === true) m.collect = !m.delivered && (!m.phase || m.phase === "error");
        else if (!m.hint && ["重试此步", "按新结果重跑", "重新汇总", "重跑候选"].includes(m.retry)) m.rerun = m.retry;
      }
      // A summary can retain its ID and label when its inputs are replaced
      // or a peer's download finishes in place. Refresh the associated tap.
      if (m.rerun && Array.isArray(m.inputSIDs)) m.inputVersions = m.inputSIDs.map(sid => {
        const input = slots.get(sid);
        return [sid, input?.id, input?.delivered];
      });
    }
    const count = members.filter(m => m.delivered).length, waiting = members.filter(m => m.waiting).length;
    const asked = members.find(m => m.ask), failed = members.filter(m => m.failed);
    const blocked = members.find(m => m.blocked);
    const failedStep = failed.find(m => m.rerun) || failed[0];
    const next = failedStep || members.find(m => m.collect || m.rerun);
    const action = next?.collect ? "可收取" : next?.rerun ? "可" + (next.rerun === "重试此步" ? "重试" : next.rerun) : "";
    const summary = [count + "/" + members.length + " 已交付", asked && asked.role + "待答",
      failedStep && failedStep.role + (failed.length > 1 ? "等 " + failed.length + " 人" : "") + "失败",
      next && action && (failedStep ? action : next.role + action), waiting && waiting + " 人等待",
      blocked && !next && blocked.role + "需核对前序"].filter(Boolean).join(" · ");
    return { id: team.id, pid: current.pid, flow: team.flow, members, summary };
  }

  function flowButton(title, task, open) {
    const caption = span("", title);
    if (task && !title.includes(task)) caption.append(el("small", "meta cut", task));
    return button("flow-summary", [title, task].filter(Boolean).join("，"), open, caption, icon("right"));
  }
  function progressGoal(task) {
    const goal = detail?.session?.goal;
    if (!liny2() || !goal?.id || !goalSummary(detail.session) || !Number.isInteger(goal.round)) return;
    const key = goalEventKey(route, goal);
    if (goalEventKey(route, session(route)?.goal) !== key ||
        (task && goalEventKey(route, activeTurn()?.goal) !== key)) return;
    return { key, title: "目标 · 第 " + goal.round + " 轮 · " + goalStates[goal.state][0] };
  }
  function goalShortcut(task, goal = progressGoal(task)) {
    if (!goal) return;
    const { title, key } = goal;
    return flowButton(title, task, () => {
      if (key !== goalEventKey(route, detail?.session?.goal)) return;
      closePanel();
      closeTurnSearch(false);
      pendingReading = null;
      jumpTarget = { goalKey: key };
      renderTurns();
    });
  }
  function renderProgress(run, locked, prefs) {
    const progress = $("progress"), running = turnIndex?.running;
    const task = run && (running > 1 ? running + " 条任务 · " : "") + (run.activity || run.status || "执行中");
    const team = route && teamProgress();
    const goal = !team && route && progressGoal(task);
    const role = team && task && team.members.find(m => m.id === run.id && m.sid === route)?.role;
    // The panel itself always reads the latest roster. Retain only the
    // visible summary and identity here, never the members' reply texts.
    const origin = team && { id: team.id, pid: team.pid, flow: team.flow, summary: team.summary };
    const guiding = run && !locked && canGuide(run, prefs);
    const busy = run && localOperation(run);
    const snapshot = [route, run?.id, task, origin, role, goal, guiding, run?.canCancel,
      run?.phase === "queued", busy, busy === "cancel" && statusLabel(run)];
    if (sameData(progress.snapshot, snapshot)) return;
    progress.snapshot = snapshot;
    visible(progress, !!(team || goal || run));
    progress.replaceChildren();
    progress.guide = null;
    if (team) {
      const link = flowButton(origin.summary, task && (role || "当前任务") + " · " + task, () => teamProgressPanel(origin));
      link.setAttribute("aria-label", "查看团队进展，" + link.getAttribute("aria-label"));
      link.prepend(icon("team"));
      progress.append(link);
    } else if (goal) progress.append(goalShortcut(task, goal));
    else if (run) progress.append(span("dot busy"), span("cut", task));
    if (guiding) {
      const jid = run.id;
      const guide = button("guide", "引导本轮", event => {
        if (progress.guide === guide && !guide.hidden) submit(event, jid);
      }, "引导本轮");
      progress.guide = guide;
      progress.append(guide);
    }
    if (run?.canCancel) progress.append(actionButton(run, "cancel"));
  }
  function teamProgressPanel(origin) {
    const version = openPanel(named(flowNames, origin.flow, "团队进展"));
    const panel = $("panel"), head = el("div", "team-head"), list = el("div");
    panel.append(head, list);
    function current() {
      const team = sheetVersion === version && teamProgress();
      return team?.id === origin.id && team.pid === origin.pid && team.flow === origin.flow ? team : null;
    }
    function live(row) {
      return current()?.members.find(m => m.id === row.id && m.sid === row.sid);
    }
    function memberRow(row, prior) {
      const m = row.member;
      const empty = !m.ask && !m.running && !m.delivered;
      const status = empty && /^(已完成|已汇总|已结束)(?: · |$)/.test(m.status)
        ? m.status.replace(/^(已完成|已汇总|已结束)(?: · 未交付)?/, "已结束 · 未交付")
        : [m.ask ? "待答" : m.delivered ? "已交付" : empty ? "未交付" : "", m.status].filter(Boolean).join(" · ");
      const info = span("info", span("title", m.label), span("meta", status));
      const section = el("section", "team-step", button("row", "", () => {
        const latest = live(m);
        if (!latest) return;
        const target = { jid: latest.id, question: latest.question, receipt: true };
        if (route !== m.sid) return navigate(m.sid, true, false, target);
        closePanel();
        closeTurnSearch(false);
        pendingReading = null;
        jumpTarget = target;
        renderTurns();
      }, info, icon("right")));
      const plan = [m.planStage && "阶段 " + m.planStage, m.attempt && "第 " + m.attempt + " 次",
        m.executionHost, m.revisionOf && "续改自 " + m.revisionOf.slice(0, 8)].filter(Boolean);
      if (plan.length) section.append(el("p", "meta", plan.join(" · ")));
      if (m.affectedBy?.length) section.append(el("p", "caution", "受影响 · " + m.affectedBy.join("、")));
      if (m.previousInputs?.length) section.append(el("p", "meta", "沿用旧版 · " + m.previousInputs.join("、")));
      if (m.changedFiles?.length) section.append(el("p", "meta", "改动 · " + m.changedFiles.join("、")));
      if (m.issue) section.append(el("p", "error", m.issue));
      if (m.verification) {
        const [label, tone] = checkStatus(m.verification);
        section.append(el("p", tone, label));
      }
      for (const text of [row.before, row.missing, m.notice, m.hint]) {
        if (text) section.append(el("p", "meta", text));
      }
      if (m.collect) section.append(stepButton("继续收取原任务", { id: m.id, action: "recover" },
        () => live(m)?.collect === true, m.label));
      if (m.rerun) section.append(stepButton(m.rerun === "重跑候选" ? "从头重做" : m.rerun, { id: m.id, action: "retryTeam" }, () => {
        const next = live(m);
        return next?.rerun === m.rerun && sameData(next.inputVersions, m.inputVersions);
      }, m.label));
      if (m.canRevise && state.orchestration === true) {
        if (m.revisionCheckID) section.append(stepButton("仅重测", {
          id: m.id, action: "retestDelivery", checkID: m.revisionCheckID
        }, () => live(m)?.canRevise && live(m)?.revisionCheckID === m.revisionCheckID, m.label));
        const draft = prior?.revision?.draft;
        const body = draft && draft.checkID === m.revisionCheckID ? draft : {
          id: m.id, action: "reviseDelivery", requestID: requestID(), text: draft?.text || "", handoff: draft?.handoff || "", checkID: m.revisionCheckID
        };
        if (body.notes) body.notes = body.notes.filter(label => m.revisionNotes?.includes(label));
        const targets = [["", "原成员 · " + m.name], ...(m.revisionTargets || []).map(id => [id, "转交 · " + agentName(id)])];
        const form = el("details", "", el("summary", "", "退回续改"),
          note("基于交付 " + m.id.slice(0, 8) + " 的副本修正，保留旧版，手动合并。" +
            (m.revisionCheckID ? "带入最近验收记录，修改后重测。" : "")),
          selectField("交给", targets, body.handoff, value => { body.handoff = value; }, () => {}),
          textArea("需要修正的问题", body.text, "说明问题或补充要求", value => { body.text = value; }),
          stepButton("发送续改", body, () => live(m)?.canRevise && live(m)?.revisionCheckID === body.checkID, m.label));
        if (m.revisionNotes?.length) {
          const notes = el("div");
          for (const label of m.revisionNotes) {
            const toggle = el("input", "switch");
            toggle.type = "checkbox";
            toggle.checked = !!body.notes?.includes(label);
            toggle.addEventListener("change", () => {
              body.notes = (body.notes || []).filter(value => value !== label);
              if (toggle.checked) body.notes.push(label);
            });
            notes.append(el("label", "field", span("", label), toggle));
          }
          form.insertBefore(notes, form.lastChild);
        }
        form.open = !!prior?.revision?.open;
        form.draft = body;
        section.revision = form;
        section.append(form);
      }
      const details = [m.assignment && "分工 · " + m.assignment, m.preview, m.timing,
        m.usage && (m.attempts > 1 ? m.attempts + " 次用量合计 · " : "用量 · ") + m.usage].filter(Boolean);
      if (details.length) {
        const more = el("details", "", el("summary", "", "分工与记录"), ...details.map(line => el("p", "meta", line)));
        more.open = !!prior?.more?.open;
        section.more = more;
        section.append(more);
      }
      return section;
    }
    sheetRefresh = () => {
      const team = current();
      if (!team) return closePanel();
      const goal = goalShortcut();
      head.replaceChildren(el("strong", "", team.summary));
      if (goal) head.append(goal);
      const roles = new Map(team.members.map(m => [m.sid, m.role]));
      const labels = (ids, prefix) => {
        const names = Array.isArray(ids) && ids.map(id => roles.get(id)).filter(Boolean);
        return names?.length ? prefix + names.join("、") : "";
      };
      reconcile(list, team.members.map(member => ({ id: member.id, member,
        busy: stepRequests.has(stepKey({ id: member.id, action: member.collect ? "recover" : "retryTeam" })) ||
          stepRequests.has(stepKey({ id: member.id, action: "reviseDelivery" })) ||
          stepRequests.has(stepKey({ id: member.id, action: "retestDelivery" })) || operations.has(member.id),
        before: labels(member.inputSIDs, "前序 · "), missing: labels(member.missingSIDs, "本次缺少 · ")
      })), memberRow, row => row);
    };
    sheetRefresh();
  }
  // These actions lack request-ID replay. Refresh the source snapshot after
  // every response, including a lost response. Never put them in the outbox.
  const stepKey = body => JSON.stringify([body.id, body.action, body.member || body.steerTo]);
  function stepButton(label, body, available, subject = "") {
    const { id } = body, key = stepKey(body), sid = route, owner = workOwner;
    const busy = stepRequests.has(key) || operations.has(id);
    const control = button("text-action", [label, subject].filter(Boolean).join("，"), async () => {
      if (control.disabled || control.isConnected === false || stepRequests.has(key) || operations.has(id) ||
          sid !== route || owner !== workOwner ||
          state.orchestration !== true || !available()) return;
      if (!reachable()) return tell("还未连上电脑，恢复连接后再试。");
      control.disabled = true;
      const version = sheetVersion;
      stepRequests.set(key, body);
      render();
      try {
        const reply = await api.command(body);
        if (stepRequests.get(key) !== body) return;
        checkReceipt(body, reply);
        if (route === sid && version === sheetVersion) tell("已请求" + label + "，正在同步进度。");
      } catch (error) {
        if (stepRequests.get(key) === body && route === sid && version === sheetVersion && api.connected()) {
          tell(error.transient !== false ? "等待电脑确认，正在核对原任务。" : error.message);
        }
      } finally {
        if (stepRequests.get(key) === body) {
          stepRequests.delete(key);
          if (route === sid) serial++;
          wake();
        }
      }
    }, busy ? "正在提交…" : label);
    control.disabled = busy;
    return control;
  }
  function renderTeam() {
    const current = session(route) || detail?.session;
    if (!current?.pid) return;
    const declared = current.groupID || detail?.session?.groupID;
    const id = declared || turnIndex?.groupID;
    // Scope both the cached receipt and the live roster. A legacy receipt can
    // still supply tabs when the host omits group IDs from its sessions.
    let group = teams.get(route)?.filter(member => {
      const row = session(member.id);
      return row?.pid === current.pid && (row.id === route || (row.groupID ? row.groupID === id : !declared));
    });
    if (id) {
      const peers = state.sessions.filter(s => s.pid === current.pid && (s.groupID === id || s.id === route));
      if (peers.length > 1) {
        // Match the Mac's candidate numbering even after a reload or a retry.
        const roster = competitionTeam() || teamProgress();
        if (roster) group = roster.members.map(m => ({ id: m.sid, stage: m.role || m.stage }));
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
    const names = groupNames(group.map(member => session(member.id)).filter(Boolean));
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
  let clipboardWrite = 0;
  async function copy(value) {
    const serial = ++clipboardWrite;
    try {
      if (window.androidStorage && window.LinyPhone?.copyText) {
        if (!window.LinyPhone.copyText(value)) throw new Error("clipboard");
      } else await navigator.clipboard.writeText(value);
      if (serial === clipboardWrite) tell("已复制");
    } catch {
      if (serial === clipboardWrite) tell("未能复制，请长按选中文字。");
    }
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
  const specialLine = /[\r\n#~\x60*]/;
  function answerText(body, answer = el("div", "answer")) {
    // Normalize only the rendered copy. “Copy reply” retains the exact wire text.
    if (body.includes("\r")) body = body.replace(/\r\n|\r(?=.)/g, "\n");
    if (body === answer.source) return answer;
    // The last line (or an unfinished fence) may still change meaning.
    // Leave all complete Markdown before it in the DOM, including selections.
    let appended = false, tail;
    let offset = 0, snippet;
    if (answer.source && body.startsWith(answer.source)) {
      // Appending plain text cannot reinterpret a plain line. Keep the
      // actual text node, including a selection on that unfinished line.
      const suffix = body.slice(answer.source.length);
      if (answer.plainTail && answer.lastChild?.appendData && !specialLine.test(suffix)) {
        answer.lastChild.appendData(suffix);
        answer.source = body;
        return answer;
      }
      offset = answer.resume;
      appended = true;
    } else if (answer.source && body.startsWith(answer.source.slice(0, answer.resume))) {
      // An equal-length correction to the final line can also reuse this prefix.
      offset = answer.resume;
    } else if (answer.source) answer.replaceChildren();
    if (answer.source && answer.childNodes.length) {
      // Once the opening fence has a newline, its language is fixed. Keep
      // the scrolling <pre> even while the code itself is still arriving.
      const matches = end => appended || body.startsWith(answer.source.slice(0, end));
      const header = answer.source.indexOf("\n", offset);
      if (answer.lastChild?.className === "snippet" && header >= 0 && matches(header + 1)) {
        snippet = answer.lastChild;
        // A later chunk can complete or invalidate a closing fence. Reparse
        // only its last line, leaving earlier lines and their selection intact.
        if (answer.fenceTail && matches(answer.fenceTail.start)) {
          tail = answer.fenceTail;
          offset = tail.start;
        }
      } else {
        while (answer.childNodes.length > answer.keep) answer.removeChild(answer.lastChild);
      }
    }
    answer.source = body;
    answer.plainTail = false;
    let opening = tail?.opening || null;
    answer.fenceTail = null;
    let code = [];
    function flush() {
      const value = (tail?.hasPrefix && code.length ? "\n" : "") + code.join("\n");
      if (snippet) {
        const pre = snippet.lastChild, previous = tail ? tail.text : pre.textContent;
        if (value !== previous) {
          const node = pre.firstChild;
          if (!node) pre.textContent = value;
          else if (value.startsWith(previous)) node.appendData(value.slice(previous.length));
          else {
            let keep = 0;
            while (keep < value.length && value[keep] === previous[keep]) keep++;
            const removed = previous.length - keep;
            node.replaceData(node.length - removed, removed, value.slice(keep));
          }
        }
        snippet = tail = null;
      } else {
        const pre = el("pre", "", value);
        answer.append(el("div", "snippet", el("div", "meta", span("cut", opening[2].trim() || "代码"),
          button("icon", "复制代码", () => copy(pre.textContent), icon("copy"))), pre));
      }
      opening = null;
      code = [];
    }
    const lines = body.slice(offset).split("\n");
    lines.forEach((raw, i) => {
      if (!opening) {
        answer.keep = answer.childNodes.length - (snippet ? 1 : 0);
        answer.resume = offset;
      }
      const start = offset;
      offset += raw.length + 1;
      // Only up to three leading spaces introduce a fence. When the opening
      // fence is indented, remove that same container indent from code lines.
      const fence = /^ {0,3}(\x60{3,}|~{3,})([^\n]*)$/.exec(raw);
      let line = raw;
      if (opening?.indent && raw[0] === " ") {
        let n = 0;
        while (n < opening.indent && raw[n] === " ") n++;
        line = raw.slice(n);
      }
      if (opening) {
        // Shorter runs or a different marker are literal code inside the block.
        const closed = fence && fence[1].startsWith(opening[1]) && !fence[2].trim();
        if (i === lines.length - 1) {
          const hasPrefix = tail?.hasPrefix || code.length > 0;
          answer.fenceTail = { start, opening, hasPrefix, text: closed ? "" : (hasPrefix ? "\n" : "") + line };
        }
        if (closed) flush();
        else code.push(line);
        return;
      }
      if (fence && (fence[1][0] === "~" || !fence[2].includes("\x60"))) {
        opening = fence;
        opening.indent = raw.indexOf(fence[1]);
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
        else answer.plainTail = !specialLine.test(line);
      }
    });
    if (opening) flush();
    return answer;
  }
  function delta(files) {
    const plus = files.reduce((sum, file) => sum + file.plus, 0);
    const minus = files.reduce((sum, file) => sum + file.minus, 0);
    const counts = span("changes", span("add", "+" + plus), span("remove", "−" + minus));
    counts.setAttribute("role", "img");
    counts.setAttribute("aria-label", "新增 " + plus + " 行，删除 " + minus + " 行");
    return counts;
  }
  const actions = {
    cancel: ["停止", "正在停止", "stop"],
    recover: ["继续收取原任务", "正在请求收取", "recover"],
    undo: ["撤回", "正在撤回", "undo"],
    apply: ["合并", "正在合并", "check"]
  };
  // Recovery continues a job the Mac already knows. It never resubmits its prompt.
  function teamRecoveryID() {
    // A replacement attempt can arrive in team even when turnsUnchanged.
    // Hosts without this roster still supply permission on the turn itself.
    if (!detail?.team) return null;
    const team = detail.team;
    if (team.id !== detail.session.groupID || !Array.isArray(team.members)) return "";
    const owner = session(route);
    if (owner?.pid !== detail.session.pid || owner?.groupID !== team.id) return "";
    const m = team.members.find(row => row?.sid === route);
    if (!m || m.recoverable !== true || m.running || m.delivered || m.needsReply || (m.phase && m.phase !== "error")) return "";
    return m.id || "";
  }
  function canRecoverTurn(t) {
    if (state.orchestration !== true || t.phase !== "error" || t.recoverable !== true || t.running ||
        (t.localOp && t.localOp !== "recover")) return false;
    return !t.groupID || !detail?.team || (t.groupID === detail.team.id && t.id === teamRecoveryID());
  }
  function localOperation(t) {
    if (t.recoverable && stepRequests.has(stepKey({ id: t.id, action: "recover" }))) return "recover";
    const entry = operations.get(t.id);
    const op = t.localOp || (typeof entry === "string" ? entry : !entry?.checked && entry?.action);
    return op === "apply" || op === "undo" || op === "cancel" || op === "recover" ? op : "";
  }
  function statusLabel(t) {
    const op = localOperation(t), entry = operations.get(t.id);
    if (op && !t.localOp && (entry?.result || newerFileState(t, entry))) {
      return !entry.result || entry.result === "unknown" ? "等待电脑确认" : "正在核对原轮";
    }
    return op ? actions[op][1] : t.status || (t.running ? "执行中" : "");
  }
  // Newer hosts report path sets. Legacy clients must never infer individual
  // file outcomes from a turn's status, its diff counts or a verification.
  const filePaths = value => Array.isArray(value) ? value.filter(path => typeof path === "string" && path) : [];
  const conflicted = turn => !!filePaths(turn.conflicts).length || turn.merge === "conflict"
    || (!Array.isArray(turn.conflicts) && /冲突/.test([turn.status, turn.error, turn.mergeError].join(" ").replace(/无冲突|没有冲突/g, "")));
  const undoIssue = t => t.merge === "undoConflict" || /撤回.*(?:未完成|失败|冲突)/.test(t.status)
    || (t.canUndo && !t.canApply && conflicted(t));

  function fileSnapshot(t) {
    return [t.status, t.canApply, t.canUndo, t.merge, t.written, t.conflicts, t.pendingPaths,
      t.revertedPaths, t.mergeError, t.error, t.files];
  }
  // A /session read can overtake the POST. Keep the action in flight without
  // hiding a newer settled result (including a partial rollback or conflict).
  function newerFileState(t, entry) {
    return entry?.before && !t.localOp && !sameData(entry.before, fileSnapshot(t));
  }
  // /action has no replay key. The receipt only acknowledges the request.
  // Keep both buttons in sync until a post-receipt /session for this turn.
  async function requestFileAction(t, action) {
    const id = t.id, sid = route, sheet = sheetVersion;
    if (!(action === "apply" ? t.canApply : t.canUndo)) return;
    const entry = { action, sid, pid: detail.session.pid, before: fileSnapshot(t) };
    operations.set(id, entry);
    render();
    let result, message;
    try {
      const reply = await api.action(id, action);
      if (reply.ok !== true) throw new RequestError("没收到电脑的确认，请核对原轮。");
      result = "accepted";
      message = actionSent(action, t);
    } catch (e) {
      result = e.transient ? "unknown" : "rejected";
      message = e.transient ? "等待电脑确认，正在核对原轮，不会自动重发。" : e.message;
    }
    if (!api.connected() || operations.get(id) !== entry) return;
    operations.set(id, { ...entry, result, message });
    if (route === sid) {
      serial++;
      pollRequest?.abort();
      if (detail?.session.pid === entry.pid) {
        render();
        if (sheet === sheetVersion && liveTurn(id)) tell(message);
      }
      turnsCursor = null;
    }
    wake();
  }
  function settleFileActions() {
    if (!detail) return;
    finishFileCheck();
    for (const [id, entry] of operations) {
      if (entry.sid !== route || !entry.result) continue;
      const t = liveTurn(id);
      if (!t || entry.pid !== detail.session.pid || t.localOp || !sameData(entry.before, fileSnapshot(t))) {
        operations.delete(id);
      } else if (!entry.checked) {
        // The host still offers the same action. Expose that choice again,
        // preserving ambiguous or rejected receipts until its status changes.
        operations.set(id, { ...entry, checked: true });
      }
    }
  }
  let checkingFiles;
  function finishFileCheck(error) {
    const check = checkingFiles;
    checkingFiles = null;
    if (check?.stamp !== serial || check.sheet !== sheetVersion) return;
    const current = liveTurn(check.id);
    if (error) tell("暂时无法核对原轮，保留上次同步的内容。");
    else tell(current ? "已同步原轮的文件状态。" : "电脑没有返回原轮，请核对会话。");
  }
  function checkOriginalTurn(t) {
    if (!liveTurn(t.id)) return;
    checkingFiles = { id: t.id, stamp: ++serial, sheet: sheetVersion };
    turnsCursor = null;
    pollRequest?.abort();
    tell("正在核对原轮的文件状态…");
    wake();
  }
  function fileNotice(t, panel = false) {
    const entry = operations.get(t.id), op = localOperation(t);
    const note = el("div", "file-result");
    if (panel && t.verification) note.append(checkSummary(t.verification));
    if (entry?.result && !t.localOp) {
      const label = actions[entry.action][0];
      const message = entry.result === "unknown" ? label + "等待电脑确认，不会自动重发。"
        : entry.result === "accepted" ? "电脑已受理" + label + "，" + (entry.checked ? "原轮暂无新结果。" : "正在核对原轮。")
        : label + "未完成。" + entry.message;
      note.append(el("p", entry.result === "accepted" ? "busy" : "caution", message));
    }
    if (op) {
      if (panel && (!entry?.result || t.localOp)) note.append(el("p", "busy", statusLabel(t)));
      if (!newerFileState(t, entry)) return note;
      note.append(el("p", "meta", "电脑最近同步的文件状态"));
    }
    const paths = filePaths(t.conflicts);
    const written = filePaths(t.written).length;
    const failedUndo = undoIssue(t);
    const partial = t.merge === "partial" || (t.canApply && t.canUndo);
    const summary = [];
    if (written) summary.push((failedUndo ? "仍待撤回 " : "已写回 ") + written + " 个文件");
    else if (partial) summary.push("部分合并");
    else if (t.merge === "unchanged") summary.push("内容已一致，无需写回");
    else if (t.merge === "reverted") summary.push("本轮已撤回");
    else if (t.merge === "applied") summary.push("本轮已合并");
    if (paths.length) summary.push((failedUndo ? "撤回冲突 " : "冲突 ") + paths.length + " 个");
    if (partial && Array.isArray(t.pendingPaths)) {
      const conflicts = new Set(paths);
      const pending = filePaths(t.pendingPaths).filter(path => !conflicts.has(path)).length;
      if (pending) summary.push("待合并 " + pending + " 个");
    }
    if (panel && t.status && (!summary.length || !t.merge)) note.append(el("p", "meta", t.status));
    else if (summary.length) note.append(el("p", "file-counts", summary.join(" · ")));
    if (failedUndo) note.append(el("p", "caution", "撤回未完成。请在电脑上核对当前文件和后续修改，再决定是否重试。"));
    else if (conflicted(t)) note.append(el("p", "caution", "有冲突的文件需要先在电脑上处理。"
      + (partial ? "撤回只针对本轮已写回的改动。" : "")));
    else if (partial) note.append(el("p", "caution", "还有修改待处理。撤回只针对本轮已写回的改动。"));
    if (!panel && paths.length) {
      const path = paths[0];
      const file = t.files?.find(f => f.path === path);
      if (file) note.append(button("text-action file-path", "查看冲突差异，" + path, () => {
        const current = liveTurn(t.id)?.files?.find(f => f.path === path);
        if (current) return diffPanel(t.id, current, { path, top: 0, recent: recentDiffPaths.get(route) });
      }, "查看冲突差异 · " + path, icon("right")));
      else note.append(el("p", "file-path", path));
    }
    if (panel && t.error) note.append(el("p", "error", t.error));
    if (t.mergeError && t.mergeError !== t.error) note.append(el("p", "error", t.mergeError));
    return note;
  }
  function fileRows(t) {
    const written = new Set(filePaths(t.written)), conflicts = new Set(filePaths(t.conflicts));
    const pending = new Set(filePaths(t.pendingPaths)), reverted = new Set(filePaths(t.revertedPaths));
    const undo = undoIssue(t);
    return t.files.map(file => {
      const id = file.path;
      const outcome = conflicts.has(id) ? [undo ? "撤回冲突" : "合并冲突", "caution"]
        : written.has(id) ? [undo ? "仍待撤回" : "已写回", ""]
        : reverted.has(id) ? ["已撤回", ""]
        : pending.has(id) ? [t.merge === "reverted" ? "可重新合并" : "待合并", ""]
        : t.merge === "unchanged" || (t.merge === "applied" && written.size > 0) ? ["无需写回", ""] : null;
      return { id, file, outcome };
    });
  }
  function actionTitle(turn, action) {
    if (action === "apply" && conflicted(turn)) return "重新合并";
    return actions[action][0];
  }
  function actionSent(action, turn) {
    if (action === "recover") return "已请求继续收取原任务，进度会在这里更新。";
    if (action === "cancel") return "已请求停止，停止后这条任务的状态会更新。";
    if (action === "undo") return "已请求撤回，撤回后会在这条任务上显示结果。";
    return conflicted(turn)
      ? "已请求重新合并；有冲突的文件仍要在电脑上处理。"
      : "已请求合并到电脑，合并结果会显示在这条任务上。";
  }
  function actionButton(turn, action) {
    const symbol = actions[action][2];
    const busy = localOperation(turn);
    const title = action === "cancel" && turn.phase === "queued" ? "取消排队" : actionTitle(turn, action);
    const fileAction = action === "apply" || action === "undo";
    const sid = route, pid = detail?.session.pid;
    const b = button("text-action", "", () => {
      if (fileAction) {
        const live = liveTurn(turn.id);
        if (!live || b.disabled || b.isConnected === false || route !== sid || detail?.session.pid !== pid
            || !sameData(fileSnapshot(turn), fileSnapshot(live)) || !sameData(turn.verification, live.verification)) return;
      }
      return runAction(turn.id, action);
    }, icon(symbol), busy === action ? statusLabel(turn) : title);
    b.disabled = !!busy;
    return b;
  }
  async function runAction(id, action) {
    const current = liveTurn(id);
    if (!current || localOperation(current)) return;
    if (action === "apply" || action === "undo") return requestFileAction(current, action);
    if (action === "recover" && !canRecoverTurn(current)) return;
    if (action === "recover" && !reachable()) return tell("还未连上电脑，恢复连接后再试。");
    const origin = route;
    operations.set(id, action);
    render();
    try {
      const reply = await api.action(id, action);
      if (reply.ok !== true) throw new RequestError("没收到电脑的确认，请刷新后核对任务状态。");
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
      const check = liveTurn(id)?.verification;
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
  // Only the public text can change without rebuilding controls and their handlers.
  function turnLayout(t) {
    const layout = { ...t, answer: !!t.answer };
    if (Array.isArray(t.steps)) layout.steps = t.steps.map(step =>
      step?.kind === "text" ? { ...step, body: !!step.body } : step);
    return layout;
  }
  function refreshAnswer(article, t) {
    article.reply = replyText(t);
    for (const { block, index } of article.parts) {
      answerText(index == null ? article.reply : t.steps[index].body, block);
    }
  }
  function makeTurn(t, primary, pending = [], result, previous, article = el("article", "turn")) {
    article.parts = [];
    article.cards = [];
    article.reply = replyText(t);
    function addAnswer(body, index) {
      // Finishing a turn rebuilds its controls. Keep the matching answer and
      // its scrolled code blocks when the last chunk arrives with that change.
      const prior = previous?.parts[article.parts.length];
      const block = answerText(body, prior && prior.index === index ? prior.block : undefined);
      article.parts.push({ block, index });
      article.append(block);
    }
    if (t.prompt) article.append(el("p", "question", t.prompt));
    if (Number.isInteger(t.imageCount) && t.imageCount > 0) article.append(el("p", "meta", "图片 · " + t.imageCount + " 张"));
    const rich = liny2();
    const steps = (rich || state.orchestration === true) && Array.isArray(t.steps) ? t.steps : [];
    if (rich && Array.isArray(t.sessionRefs) && t.sessionRefs.length) article.append(el("div", "ref-list",
      ...t.sessionRefs.filter(Boolean).map(ref => button("", "", () => refPanel(ref), span("cut", "引用 · " + (ref.title || "原会话"))))));
    const who = t.botName || agentName(t.provider);
    article.append(el("div", "byline", icon(t.botName ? "bot" : t.provider),
      el("h3", "cut", [who, t.model].filter(Boolean).join(" · ")),
      span("meta cut" + (t.running || localOperation(t) ? " busy" : ""), statusLabel(t))));
    if (t.assignment) article.append(el("p", "activity", "分工 · " + t.assignment));
    if (t.activity) article.append(el("p", "activity", t.activity));
    // In detailed responses Mac sends the public answer in ordered text steps.
    if (rich && t.goal) article.append(goalCard(t));
    for (const [index, step] of steps.entries()) {
      if (!step) continue;
      if (step.kind === "text" && step.body && !t.answer) addAnswer(step.body, index);
      else if (step.kind === "steer") article.append(steerNote(step));
      else if (step.kind === "subagent" || step.kind === "consult") article.append(memberCard(t, step, article));
    }
    if (rich) {
      const cards = new Set(memberSteps(t).map(s => s.memberID));
      for (const m of crewMessages(t)) if (!cards.has(m.memberID)) article.append(crewMessage(t, m));
    }
    if (article.reply && (t.answer || !steps.length)) addAnswer(article.reply);
    if (t.error) article.append(el("p", "error", t.error));
    for (const item of pending) article.append(questionCard(item));
    if (rich && proposalMembers(t).length) article.append(proposalCard(t));
    if (t.verification) article.append(button("row verification", "", () => verificationPanel(t.id),
      checkSummary(t.verification), "详情", icon("right")));
    const bar = el("div", "actions");
    if (article.reply) bar.append(button("icon", "复制回复", () => copy(article.reply), icon("copy")));
    if (t.files?.length) bar.append(button("files", "查看文件差异", () => filesPanel(t.id),
      icon("file"), t.files.length + " 个文件", delta(t.files), icon("right")));
    if (rich && canAddMember(t)) bar.append(button("text-action", "", () => addMemberPanel(t.id), icon("team"), "增派成员"));
    if (canPromote(t)) bar.append(stepButton("立即引导", { id: t.id, action: "promote", steerTo: t.promoteTo },
      () => canPromote(liveTurn(t.id)) && liveTurn(t.id).promoteTo === t.promoteTo));
    if (t.canCancel && t.id !== primary) bar.append(actionButton(t, "cancel"));
    if (canRecoverTurn(t)) bar.append(actionButton(t, "recover"));
    if (t.canUndo) bar.append(actionButton(t, "undo"));
    if (t.canApply) bar.append(actionButton(t, "apply"));
    if (bar.childElementCount) article.append(bar);
    if (t.files?.length || operations.get(t.id)?.result) {
      const notice = fileNotice(t);
      if (operations.get(t.id)?.result) notice.append(button("text-action", "", () => checkOriginalTurn(t), "核对原轮"));
      if (notice.childElementCount) article.append(notice);
    }
    // Keep this turn's merge action with its own diff, above any peer link.
    if (result) article.append(comparisonCard(result));
    return article;
  }
  // Leave one position per turn in the scroll view, with full data in the
  // timeline. Only the Android WebView opts in. TalkBack gets complete rows.
  const turnWindow = (() => {
    const mounted = new Set();
    let enabled = false, pending = false, exploring;
    function reset() {
      mounted.clear();
      enabled = false;
      exploring = undefined;
    }
    function configure(count) {
      if (!window.androidStorage || !window.LinyPhone?.touchExploration || count < 160) {
        enabled = false;
        return;
      }
      if (exploring === undefined) exploring = window.LinyPhone.touchExploration();
      enabled = !exploring;
    }
    function eligible(t, pending, compared) {
      // Keep actions, nested disclosure state and the streaming tail live.
      if (!enabled || turnIndex.positions.get(t.id) >= detail.turns.length - 8 ||
          pending || compared || t.running || t.id === detail.session.activeID ||
          t.goal || t.crewMessages?.length || t.teamProposal || operations.has(t.id)) return false;
      return !Array.isArray(t.steps) || !t.steps.some(step =>
        ["steer", "subagent", "consult"].includes(step?.kind));
    }
    function create(t, previous) {
      if (previous && !previous.deferred) {
        const row = makeTurn(t, null, [], null, previous);
        mounted.add(row);
        return row;
      }
      const row = el("article", "turn");
      row.reply = replyText(t);
      row.parts = row.cards = [];
      row.deferred = true;
      // The first visit replaces this estimate with the real height. Reuse it
      // on eviction, so a trip to search and back cannot move nearby text.
      const length = row.reply.length + (t.prompt?.length || 0);
      row.style.height = (previous?.style.height || (146 + 25 * Math.ceil(length / 30)) + "px");
      row.setAttribute("aria-hidden", "true");
      return row;
    }
    function show(row) {
      if (!row?.deferred) return row;
      const turn = liveTurn(row.rowKey);
      if (!turn) return row;
      row.deferred = false;
      row.style.height = "";
      row.removeAttribute("aria-hidden");
      makeTurn(turn, null, [], null, undefined, row);
      mounted.add(row);
      if (row.columns) {
        const blocks = row.querySelectorAll("pre");
        row.columns.forEach((left, i) => { if (blocks[i]) blocks[i].scrollLeft = left; });
        row.columns = null;
      }
      const item = finder?.cache.get(row);
      if (item) {
        let i = 0;
        for (const block of row.children) {
          if (isSearchBlock(block) && item.parts[i]) item.parts[i++].node = block;
        }
      }
      return row;
    }
    function release(row, height) {
      if (!(height > 0)) return;
      const columns = Array.from(row.querySelectorAll("pre"), pre => pre.scrollLeft);
      if (columns.some(Boolean)) row.columns = columns;
      for (const part of finder?.cache.get(row)?.parts || []) part.node = null;
      row.parts = row.cards = [];
      row.deferred = true;
      row.style.height = height + "px";
      row.setAttribute("aria-hidden", "true");
      row.replaceChildren();
      mounted.delete(row);
    }
    function update() {
      pending = false;
      if (!enabled || !route || !detail || document.hidden) return;
      const host = $("turns"), rows = host.children, view = $("main");
      const { top, bottom, height } = view.getBoundingClientRect();
      if (!rows.length || !height) return;
      const find = y => firstVisible(rows.length, i => rows[i], y);
      const reach = Math.max(800, height * 2);
      const start = find(top - reach), end = Math.min(rows.length, find(bottom + reach) + 1);
      const visible = rows[Math.min(find(top), rows.length - 1)];
      const before = visible.getBoundingClientRect().top;
      const selected = window.getSelection?.();
      const remove = [];
      for (const row of mounted) {
        if (row.parentNode !== host) { mounted.delete(row); continue; }
        const i = turnIndex.positions.get(row.rowKey);
        if (i >= start - 6 && i < end + 6) continue;
        if (row === finder?.current || row.contains(document.activeElement) ||
            (selected && !selected.isCollapsed && selected.containsNode?.(row, true))) continue;
        remove.push([row, row.getBoundingClientRect().height]);
      }
      // Batch the reads above before changing any heights. Correct against
      // the same visible ID even if WebView also applied scroll anchoring.
      for (const [row, height] of remove) release(row, height);
      let changed = false;
      for (let i = start; i < end; i++) if (rows[i].deferred) { show(rows[i]); changed = true; }
      if (!changed && !remove.length) return;
      if (follow && !finder) view.scrollTop = view.scrollHeight;
      else {
        const delta = visible.getBoundingClientRect().top - before;
        if (Math.abs(delta) > 0.5) view.scrollTop += delta;
      }
      // Short rows can expose another placeholder in the same viewport.
      if (changed) schedule();
    }
    function schedule() {
      if (!enabled || pending) return;
      pending = true;
      requestAnimationFrame(update);
    }
    function accessibilityChanged() {
      exploring = undefined;
      if (!route || !detail?.turns.length) return;
      const active = enabled;
      configure(detail.turns.length);
      if (active && !enabled) {
        const position = readingPosition();
        for (const row of $("turns").children) show(row);
        mounted.clear();
        if (follow && !finder) bottom();
        else restorePosition(position);
      }
    }
    return { reset, configure, eligible, create, show, schedule, accessibilityChanged };
  })();

  function atThreadEnd(view) {
    // Dimensions round to pixels but scrollTop can be fractional. Reading even
    // one line above the end should pause a streaming answer.
    return view.scrollHeight - view.clientHeight - view.scrollTop <= 1;
  }
  function bottom() {
    if (finder) return;
    readingPlaces.delete(route);
    follow = true;
    visible($("latest"), false);
    $("main").scrollTop = $("main").scrollHeight;
  }
  function firstVisible(length, node, top) {
    let low = 0, high = length;
    while (low < high) {
      const mid = (low + high) >> 1;
      if (node(mid).getBoundingClientRect().bottom <= top) low = mid + 1;
      else high = mid;
    }
    return low;
  }
  // A status or member card above the text can grow within the same turn.
  // Prefer the visible answer, falling back to the turn if its steps change.
  function readingPosition(keepCode = false) {
    if (follow || jumpTarget) return;
    const rows = $("turns").children, top = $("main").getBoundingClientRect().top;
    const anchor = rows[firstVisible(rows.length, i => rows[i], top)];
    if (!anchor) return;
    const position = { id: anchor.rowKey, offset: anchor.getBoundingClientRect().top - top };
    if (keepCode && anchor.querySelectorAll) {
      position.code = Array.from(anchor.querySelectorAll("pre"), block => block.scrollLeft);
    }
    const parts = anchor.parts;
    const part = firstVisible(parts.length, i => parts[i].block, top);
    if (part < parts.length) {
      const offset = parts[part].block.getBoundingClientRect().top - top;
      if (offset <= 0) position.answer = { part, step: parts[part].index, offset };
    }
    if (!position.answer) for (const card of anchor.cards) {
      if (card.body.hidden || !card.id) continue;
      const box = card.body.getBoundingClientRect();
      if (box.top <= top && box.bottom > top) {
        position.member = { id: card.id, offset: box.top - top };
        break;
      }
    }
    return position;
  }
  function restorePosition(position, reopen = false) {
    if (!position || !detail) return;
    const anchor = turnWindow.show($("turns").children[turnIndex.positions.get(position.id)]);
    if (!anchor) return;
    if (position.code?.length) {
      const blocks = anchor.querySelectorAll("pre");
      position.code.forEach((left, i) => { if (blocks[i]) blocks[i].scrollLeft = left; });
    }
    const view = $("main");
    const answer = position.answer, part = answer && anchor.parts[answer.part];
    const same = part && part.index === answer.step;
    const member = position.member && anchor.cards.find(c => c.id === position.member.id);
    if (reopen && member?.body.hidden) member.expand(true, true);
    const inside = member && !member.body.hidden;
    const target = same ? part.block : inside ? member.body : anchor;
    const delta = target.getBoundingClientRect().top - view.getBoundingClientRect().top
      - (same ? answer.offset : inside ? position.member.offset : position.offset);
    if (delta) view.scrollTop += delta;
    return true;
  }
  // Only IDs and geometry go into the pairing-scoped work envelope. A
  // temporary match is never the reader's location. Do no layout or storage
  // work per scroll event, but flush the last movement before leaving.
  function rememberReading(next = route) {
    clearTimeout(readingTimer);
    if (!api.connected() || !loaded) return;
    const nextSession = window.androidStorage && next && session(next);
    const current = nextSession ? { sid: next, pid: nextSession.pid } : null;
    let changed = !sameData(current, activeReading || null);
    activeReading = current;
    if (route && detail?.session?.id === route && !jumpTarget && !pendingReading && !finder?.jumpTarget) {
      const position = finder ? finder.position : readingPosition();
      if (position) {
        const mark = { ...position, pid: detail.session.pid };
        if (!sameData(mark, readingMarks.get(route))) {
          readingMarks.set(route, mark);
          changed = true;
        }
      } else if ((finder ? finder.follow : follow) && readingMarks.delete(route)) changed = true;
    }
    if (changed && !saveWork()) tell("未能保存阅读位置。");
  }
  function resumeReading() {
    if (!pendingReading || !detail?.turns?.length) return;
    const mark = pendingReading;
    pendingReading = null;
    if (jumpTarget || finder?.jumpTarget || mark.pid !== detail.session.pid || !turnIndex.positions.has(mark.id)) return;
    if (finder) {
      finder.position = mark;
      finder.follow = false;
    } else if (restorePosition(mark, true)) {
      follow = false;
      visible($("latest"), true);
    }
  }
  // A checked delta preserves all indices. Controls can still move to a
  // different turn, so revisit both their previous and current owners.
  function changedTurnIDs(cursor, context, rows) {
    const before = cursor.rendered || cursor.previousContext;
    if (!before || before.rich !== context.rich || before.orchestration !== context.orchestration
        || before.names !== context.names || turnIndex.positions.size !== rows.length) return;
    const ids = new Set();
    if (!cursor.rendered) ids.add(rows[rows.length - 1].id);
    if (before.first !== context.first || before.promotable !== context.promotable) {
      ids.add(before.first);
      ids.add(context.first);
      for (const id of turnIndex.promotions) ids.add(id);
    }
    if (before.recovery !== context.recovery) {
      if (before.recovery === null || context.recovery === null) return;
      ids.add(before.recovery);
      ids.add(context.recovery);
    }
    if (!sameData(before.result, context.result)) { ids.add(before.result?.id); ids.add(context.result?.id); }
    if (!sameData(before.items, context.items)) {
      for (const item of before.items) ids.add(item.q.jid);
      for (const item of context.items) ids.add(item.q.jid);
    }
    for (const key of ["operations", "commands"]) if (!sameData(before[key], context[key])) {
      for (const [id] of before[key]) ids.add(id);
      for (const [id] of context[key]) ids.add(id);
    }
    ids.delete(undefined);
    return ids;
  }
  function pauseTurnFollow() {
    if (!route || !follow || finder || jumpTarget) return;
    follow = false;
    visible($("latest"), true);
  }
  // Reparenting an answer during a status change collapses its native range.
  // Keep the direction and offsets only while the original text nodes survive.
  function keepTurnSelection() {
    const selection = window.getSelection?.();
    if (!selection || selection.isCollapsed) return;
    const { anchorNode, anchorOffset, focusNode, focusOffset } = selection;
    const host = $("turns");
    if (!host.contains(anchorNode) || !host.contains(focusNode)) return;
    pauseTurnFollow();
    if (anchorNode.nodeType !== 3 || focusNode.nodeType !== 3 || !selection.setBaseAndExtent) return;
    const anchor = anchorNode.data.slice(0, anchorOffset), focus = focusNode.data.slice(0, focusOffset);
    return () => {
      if (selection.anchorNode === anchorNode && selection.focusNode === focusNode) return;
      if (host.contains(anchorNode) && host.contains(focusNode)
          && anchorNode.data.startsWith(anchor) && focusNode.data.startsWith(focus)) {
        selection.setBaseAndExtent(anchorNode, anchorOffset, focusNode, focusOffset);
      }
    };
  }
  function renderTurns() {
    const restoreSelection = keepTurnSelection();
    const active = activeTurn(), first = active?.id, items = questionItems(), result = comparison();
    // A history tag covers turns only. The visible provider names and the
    // current job's eligibility for steering can change independently.
    const names = JSON.stringify(state.providers.map(p => [p.id, p.title])
      .sort(([a], [b]) => a === b ? 0 : a < b ? -1 : 1));
    const commands = commandState();
    const cursor = turnsCursor?.turns === detail?.turns ? turnsCursor : null;
    const rows = detail?.turns || [];
    let context, changed;
    // The Mac can change the active job, questions or comparison without a new
    // transcript. Local action and command receipts also affect row controls.
    if (cursor) {
      context = { first, items, result, rich: liny2(), orchestration: state.orchestration === true,
        names, promotable: acceptsPromotion(active), recovery: teamRecoveryID(), operations: [...operations], commands };
      // The journal, team strip and composer can resize even on an idle poll.
      if (sameData(cursor.rendered, context)) return finishTurnScroll(true);
      changed = changedTurnIDs(cursor, context, rows);
    }
    const position = readingPosition();
    visible($("loading"), !rows.length);
    text("loading", detail ? "还没有消息，可以从下方开始。" : "正在读取对话…");
    const pending = new Map();
    for (const item of items) {
      if (!pending.has(item.q.jid)) pending.set(item.q.jid, []);
      pending.get(item.q.jid).push(item);
    }
    const commandsByTurn = new Map();
    for (const entry of commands) {
      if (!commandsByTurn.has(entry[0])) commandsByTurn.set(entry[0], []);
      commandsByTurn.get(entry[0]).push(entry);
    }
    const forTurn = t => result?.id === t.id ? result : null;
    const host = $("turns");
    turnWindow.configure(rows.length);
    const deferred = t => turnWindow.eligible(t, pending.has(t.id), forTurn(t));
    const make = (t, row) => deferred(t) ? turnWindow.create(t, row)
      : makeTurn(t, first, pending.get(t.id), forTurn(t), row);
    const signature = t => [turnLayout(t), operations.get(t.id), first === t.id, pending.get(t.id), deferred(t),
      forTurn(t), liny2(), state.orchestration === true, canRecoverTurn(t), canPromote(t), commandsByTurn.get(t.id),
      t.botName || agentName(t.provider), (t.teamProposal || (Array.isArray(t.steps)
        && t.steps.some(step => step?.kind === "subagent" || step?.kind === "consult"))) ? names : null];
    let updateLast = false;
    if (changed && host.childElementCount === rows.length) {
      updateLast = changed.size === 1 && changed.has(host.lastChild?.rowKey);
      for (const id of changed) {
        const i = turnIndex.positions.get(id);
        if (i === undefined) continue;
        const row = i === rows.length - 1 ? host.lastChild : host.children[i];
        if (row?.rowKey !== id) { changed = null; updateLast = false; break; }
        reconcileRow(rows[i], row, make, signature, refreshAnswer);
      }
    } else changed = null;
    if (!changed) reconcile(host, rows, make, signature, refreshAnswer);
    if (detail && readingPlaces.has(route)) {
      const place = readingPlaces.get(route);
      readingPlaces.delete(route);
      if (finder) {
        finder.top = place.top;
        finder.position = place.position;
      }
      if (!finder?.term) {
        $("main").scrollTop = place.top;
        restorePosition(place.position);
      }
    }
    if (cursor) {
      cursor.rendered = context;
      cursor.previousContext = null;
    }
    restoreSelection?.();
    restorePosition(position);
    resumeReading();
    if (finder?.term) {
      if (updateLast) refreshLastMatch(host.lastChild, rows[rows.length - 1]);
      else refreshMatches();
    }
    finishTurnScroll();
    turnWindow.schedule();
  }
  function finishTurnScroll(idle = false) {
    if (detail && jumpTarget) {
      const { jid, question, memberStep, goalKey, receipt } = jumpTarget;
      const guide = receipt && guideForReceipt(jid);
      const turn = turnWindow.show($("turns").children[turnIndex.positions.get(guide?.parent || jid)]);
      const note = guide && turn && Array.from(turn.children).find(row => row.guideID === jid);
      const member = memberStep && turn?.cards.find(c => c.id === memberStep);
      if (member) member.expand(true, true);
      const card = goalKey ? goalDestination(goalKey)
        : turn && question ? Array.from(turn.children).find(row => row.questionKey === question) : note || member?.body || turn;
      if (goalKey && !card) tell("目标状态可能已更新，未定位到原轮次。");
      jumpTarget = null;
      if (!card && receipt) tell("已打开原对话，暂未找到这条任务。");
      if (card) {
        card.scrollIntoView({ block: question || goalKey || note ? "center" : member ? "start" : "end" });
        const view = $("main");
        follow = atThreadEnd(view);
        visible($("latest"), !follow);
      }
    }
    if (!follow || !route || !detail) return;
    const stamp = serial;
    requestAnimationFrame(() => {
      if (stamp !== serial || !follow || finder || jumpTarget) return;
      const view = $("main");
      if (!idle || !atThreadEnd(view)) bottom();
    });
  }
  async function readPatchVersion(reply, origin) {
    // Legacy hosts return the full text even for a version request. If no
    // text is present all four source fields must explicitly match the tap.
    const hasText = typeof reply?.text === "string";
    if (!reply || typeof reply !== "object" ||
        ["pid", "sid", "jid", "path"].some(key => (!hasText || key in reply) && reply[key] !== origin[key])) {
      throw new RequestError("差异来源与原任务不一致，请重新读取。");
    }
    if (!hasText) {
      if (typeof reply.revision !== "string" || !/^[a-f0-9]{64}$/.test(reply.revision)) throw new RequestError("暂时无法核对补丁。");
      return reply.revision;
    }
    const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(reply.text));
    const revision = Array.from(new Uint8Array(hash), b => b.toString(16).padStart(2, "0")).join("");
    if ("revision" in reply && revision !== reply.revision) throw new RequestError("补丁版本与内容不一致，请重新读取。");
    return revision;
  }

  function filesPanel(id, restore) {
    if (!liveTurn(id)?.files?.length) return closePanel();
    const version = openPanel("文件差异");
    const pid = detail.session.pid, sid = route;
    const viewed = path => viewedPatches.get(reviewKey(pid, sid, path));
    const list = el("div");
    const bar = el("div", "actions");
    const panel = $("panel");
    panel.append(list, bar);
    // Keep the same shortcut and scroll position when Back returns from a different file.
    const recent = restore ? restore.recent : recentDiffPaths.get(route);
    const openFile = (file, viaShortcut = false) =>
      diffPanel(id, file, { path: file.path, top: panel.scrollTop, recent, viaShortcut });
    let rows, shortcut, controls, comparison;
    const progress = span("meta");
    progress.setAttribute("role", "status");
    const filter = button("text-action", "", toggleComparison, "只看变化");
    const header = el("div", "review-filter", progress, filter);

    function clearComparison() {
      comparison = null;
      diffRequest?.abort();
      diffRequest = null;
      controls = null;
    }
    async function toggleComparison() {
      if (sheetVersion !== version) return;
      if (comparison) {
        clearComparison();
        return sheetRefresh();
      }
      const files = liveTurn(id)?.files;
      if (!files?.length) return;
      const jobs = files.filter(file => !file.binary && viewed(file.path));
      const run = comparison = { files, statuses: new Map(), remaining: jobs.length };
      const request = diffRequest = controller();
      const current = () => sheetVersion === version && comparison === run && sid === route;
      controls = null;
      sheetRefresh();
      let index = 0;
      async function readNext() {
        while (current() && index < jobs.length) {
          const { path } = jobs[index++];
          let status;
          try {
            const reply = await api.diff(id, path, request?.signal, true);
            if (!current()) return;
            const revision = await readPatchVersion(reply, { pid, sid, jid: id, path });
            status = revision === viewed(path) ? "未变化" : "已变化";
          } catch { status = "未能核对"; }
          if (!current()) return;
          run.statuses.set(path, status);
          run.remaining--;
          if (run.remaining) progress.textContent = "核对中 " + run.statuses.size + "/" + jobs.length;
        }
      }
      // Only an explicit tap triggers reads. Keep the existing list still
      // under the thumb until both readers finish, including on weak links.
      await Promise.all([readNext(), readNext()]);
      if (!current()) return;
      diffRequest = null;
      controls = null;
      sheetRefresh();
    }

    sheetRefresh = () => {
      const current = liveTurn(id);
      if (!current?.files?.length) return closePanel();
      text("panelTitle", "文件差异 · 第 " + (turnIndex.positions.get(id) + 1) + " 轮");
      const next = [fileSnapshot(current), current.localOp, current.verification, operations.get(id)];
      if (sameData(controls, next)) return;
      controls = next;
      const files = current.files;
      if (comparison && !sameData(comparison.files, files)) clearComparison();
      const seen = files.filter(file => !file.binary && viewed(file.path)).length;
      const checked = comparison && !comparison.remaining;
      const updated = [];
      for (const row of fileRows(current)) {
        const status = checked ? comparison.statuses.get(row.file.path) : null;
        if (status === "未变化" && row.outcome?.[1] !== "caution") continue;
        const badge = status || (checked && !viewed(row.file.path) ? "未查看" : "");
        updated.push({ ...row, badge });
      }
      if (seen) {
        if (!panel.contains(header)) panel.prepend(header);
        filter.textContent = comparison ? "显示全部" : "只看变化";
        filter.setAttribute("aria-pressed", String(!!comparison));
        progress.textContent = !comparison ? "看过 " + seen + " 个文件" : checked
          ? (updated.length ? "已隐藏 " + (files.length - updated.length) + " 个未变化文件" : "与上次查看的补丁相同")
          : "正在核对 " + seen + " 个文件…";
      } else if (panel.contains(header)) header.remove();
      if (!sameData(rows, updated)) {
        rows = updated;
        const position = !checked && recent?.pid === detail.session.pid
          ? files.findIndex(file => file.path === recent.path) : -1;
        if (position >= 3 && !shortcut) {
          // Resolve against this turn at click time. A basename or matching +/− counts
          // do not identify a path or prove that a new patch matches the old one.
          shortcut = button("row file-row", "核对本轮差异，" + recent.path, () => {
            const file = liveTurn(id)?.files?.find(item => item.path === recent.path);
            if (file) return openFile(file, true);
          }, icon("file"), span("info", span("title accent", "核对本轮差异 · 上次看过"), span("path", recent.path)), icon("right"));
          panel.prepend(shortcut);
        } else if (position < 3 && shortcut) {
          shortcut.remove();
          shortcut = null;
        }
        reconcile(list, rows, ({ file, outcome, badge }) => {
          const info = span("info", span("path", file.path));
          const kind = named({ added: "新增", deleted: "删除", modified: "修改" }, file.kind);
          const state = [badge, kind, file.binary && "二进制", outcome?.[0]].filter(Boolean).join(" · ");
          if (state) info.append(span("meta " + (outcome?.[1] || ""), state));
          return button("row file-row", "", () => openFile(file), icon("file"), info, delta([file]), icon("right"));
        }, row => row);
      }
      const notice = fileNotice(current, true);
      if (checked && updated.length < files.length && (current.canUndo || current.canApply)) {
        const label = current.canApply && current.canUndo ? "合并、撤回" : current.canUndo ? "撤回" : "合并";
        notice.append(el("p", "meta", "筛选只影响显示，" + label + "仍按整轮处理。"));
      }
      notice.setAttribute("role", "status");
      bar.replaceChildren(notice, button("text-action", "", () => checkOriginalTurn(current), "核对原轮"));
      if (current.canUndo) bar.append(actionButton(current, "undo"));
      if (current.canApply) bar.append(actionButton(current, "apply"));
    };
    sheetRefresh();
    if (restore) {
      const row = Array.from(list.children).find(item => item.rowKey === restore.path);
      (restore.viaShortcut && shortcut || row)?.focus({ preventScroll: true });
      panel.scrollTop = restore.top;
    }
  }
  // Only number lines consumed by a valid unified hunk. A source line can
  // itself begin with "---"/"+++" and a missing-final-LF marker consumes neither side.
  async function diffLines(patch, version) {
    const rows = [], hunks = [];
    const separator = patch.includes("\n") ? "\n" : "\r";
    let old = 0, next = 0, oldEnd = 0, nextEnd = 0, priorPath = "", digits = 2;
    for (let offset = 0; offset < patch.length;) {
      const end = patch.indexOf(separator, offset);
      const crlf = separator === "\n" && end > offset && patch[end - 1] === "\r";
      const text = patch.slice(offset, end < 0 ? patch.length : crlf ? end - 1 : end);
      offset = end < 0 ? patch.length : end + 1;
      const row = { text, cls: "" };
      if (text.startsWith("@@")) {
        old = next = oldEnd = nextEnd = 0;
        const match = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(?:[ \t]|$)/.exec(text);
        if (match) {
          const a = Number(match[1]), b = Number(match[2] ?? 1);
          const c = Number(match[3]), d = Number(match[4] ?? 1);
          const left = a + b, right = c + d;
          if (Number.isSafeInteger(left) && Number.isSafeInteger(right) &&
              (a > 0 || b === 0) && (c > 0 || d === 0) && (b > 0 || d > 0)) {
            old = a; oldEnd = left;
            next = c; nextEnd = right;
            row.cls = "hunk";
            hunks.push(rows.length);
            digits = Math.max(digits, String(Math.max(left, right) - 1).length);
          }
        }
      } else if (old < oldEnd || next < nextEnd) {
        if (text[0] === "-" && old < oldEnd) { row.old = old++; row.cls = "minus"; }
        else if (text[0] === "+" && next < nextEnd) { row.next = next++; row.cls = "plus"; }
        else if (text[0] === " " && old < oldEnd && next < nextEnd) { row.old = old++; row.next = next++; }
        else if (text[0] !== "\\") { old = oldEnd; next = nextEnd; }
      } else if (!hunks.length) {
        if (text.startsWith("rename from ")) priorPath = text.slice(12);
        else if (!priorPath && text.startsWith("--- a/")) priorPath = text.slice(6).split("\t")[0];
      }
      rows.push(row);
      if (rows.length % 2048 === 0 && offset < patch.length) {
        await new Promise(resolve => requestAnimationFrame(resolve));
        if (sheetVersion !== version) return;
      }
    }
    return { rows, hunks, priorPath, digits };
  }

  function diffLocation(row) {
    return [row.old && "旧行 " + row.old, row.next && "新行 " + row.next].filter(Boolean).join(" → ");
  }

  let quoteTail;
  function revealQuoteTail() {
    if (!quoteTail) return;
    const field = $("prompt");
    if (route !== quoteTail.sid || field.value.length !== quoteTail.end || document.activeElement !== field
        || field.selectionStart !== quoteTail.end || field.selectionEnd !== quoteTail.end) {
      quoteTail = null;
      return;
    }
    field.scrollTop = field.scrollHeight;
  }
  function appendDiffQuote(origin, snapshot, selected) {
    const { sid, pid, jid, path } = origin;
    if (route !== sid || detail?.session?.id !== sid || detail.session.pid !== pid || config()?.pid !== pid) {
      return tell("原项目或会话已变，未改动草稿。");
    }
    const pending = queue.get(sid);
    if (pending) return tell(notStarted.has(pending.requestID)
      ? "上一条消息尚未发出，选行已保留。"
      : "上一条消息还在等电脑确认，选行已保留。");
    const lines = ["【差异引用】项目 " + origin.project + "（" + pid + "）",
      "会话 " + origin.title + "（" + sid + "） · 任务 " + jid + " · " + origin.agent,
      "文件 " + path, "补丁版本 SHA-256 " + snapshot.revision];
    if (snapshot.priorPath && snapshot.priorPath !== path) lines.push("原路径 " + snapshot.priorPath);
    for (const index of [...selected].sort((a, b) => a - b)) {
      const row = snapshot.rows[index];
      lines.push(diffLocation(row) + "  " + row.text);
    }
    lines.push("我的意见：");
    const field = $("prompt");
    const draft = field.value || drafts.get(sid) || "";
    // A later turn may have changed the session default. Never retarget existing work.
    if (!draft && !hasTaskDraft(sid) && origin.reviewTarget) {
      config().targets = [target(origin.reviewTarget)];
    }
    field.value = (draft ? draft + "\n\n" : "") + lines.join("\n");
    drafts.set(sid, field.value);
    promptPositions.set(sid, [field.value.length, field.value.length]);
    draftSelections.delete(sid);
    closePanel();
    closeTurnSearch(false);
    fitPrompt();
    renderComposer();
    field.focus();
    field.setSelectionRange?.(field.value.length, field.value.length);
    field.scrollTop = field.scrollHeight;
    const tail = quoteTail = { sid, end: field.value.length };
    requestAnimationFrame(revealQuoteTail);
    setTimeout(() => { if (quoteTail === tail) quoteTail = null; }, 900);
    if (!saveWork()) tell("引用已放入输入框，本机保存失败，请保持本页打开。");
  }

  function showDiff(snapshot, origin, file, patch, version, notice) {
    const { rows, hunks, digits } = snapshot;
    const panel = $("panel"), body = el("div"), view = el("div", "diff", body);
    const selected = new Set();
    // Keep the button's accessible name in sync with the visible selection count.
    const quote = button("diffQuote", "", () => {
      if (sheetVersion === version && selected.size) appendDiffQuote(origin, snapshot, selected);
    }, "点行号追问");
    quote.setAttribute("aria-live", "polite");
    quote.setAttribute("aria-atomic", "true");
    quote.disabled = true;
    const rowView = (row, index) => {
      const line = el("div", "line " + row.cls);
      if (!row.old && !row.next) { line.append(row.text); return line; }
      const pick = button("diffPick", "选择" + diffLocation(row), () => {
        if (selected.has(index)) selected.delete(index);
        else selected.add(index);
        paint();
        quote.disabled = !selected.size;
        quote.textContent = selected.size ? "引用 " + selected.size + " 行追问" : "点行号追问";
      });
      pick.dataset.oldLine = String(row.old || "");
      pick.dataset.newLine = String(row.next || "");
      pick.append(pick.dataset.oldLine.padStart(digits) + " " + pick.dataset.newLine.padStart(digits));
      function paint() {
        pressed(pick, selected.has(index));
        line.classList.toggle("chosen", selected.has(index));
      }
      paint();
      line.classList.toggle("numbered", true);
      line.append(pick, span("diffCode", row.text));
      return line;
    };

    // Grow the visible range while scrolling. A jump to a distant hunk need
    // not allocate the intervening buttons. Picks are absolute patch indices.
    const pageSize = 400;
    let pageStart = 0, pageEnd = 0, left = 0, active = 0;
    const previous = button("text-action diffPage", "", () => extend(true), "查看前一段");
    const more = button("text-action diffPage", "", () => extend(false), "查看下一段");
    const section = (start, end) => rows.slice(start, end).map((row, i) => rowView(row, start + i));
    function edges() {
      visible(previous, pageStart > 0);
      visible(more, pageEnd < rows.length);
    }
    function page(start) {
      pageStart = start;
      pageEnd = Math.min(start + pageSize, rows.length);
      body.replaceChildren(...section(pageStart, pageEnd));
      edges();
    }
    function extend(before) {
      if (sheetVersion !== version) return;
      if (before && pageStart > 0) {
        const anchor = body.children[0], top = anchor.getBoundingClientRect().top;
        const start = Math.max(0, pageStart - pageSize);
        body.prepend(...section(start, pageStart));
        pageStart = start;
        edges();
        panel.scrollTop += anchor.getBoundingClientRect().top - top;
      } else if (!before && pageEnd < rows.length) {
        const end = Math.min(pageEnd + pageSize, rows.length);
        body.append(...section(pageEnd, end));
        pageEnd = end;
        edges();
      }
    }
    const wrap = button("", "", () => {
      const before = Math.max(panel.getBoundingClientRect().top, tools.getBoundingClientRect().bottom);
      const anchor = body.children[firstVisible(body.childElementCount, i => body.children[i], before)];
      const top = anchor?.getBoundingClientRect().top;
      if (!view.classList.contains("wrap")) left = view.scrollLeft;
      const on = view.classList.toggle("wrap");
      pressed(wrap, on);
      wrap.textContent = on ? "取消换行" : "自动换行";
      if (!on) view.scrollLeft = left;
      if (anchor) panel.scrollTop += anchor.getBoundingClientRect().top - top;
    }, "自动换行");
    pressed(wrap, false);
    const tools = el("div", "diffTools", delta([file]), wrap, copyButton(patch, "复制补丁"));
    const bar = el("div", "diffBar");
    const count = el("select", "diffJump");
    count.setAttribute("aria-label", "跳到改动块");
    function updateHunk(index) {
      active = index;
      count.value = String(index);
    }
    function jump(index) {
      const at = hunks[index];
      if (at < pageStart || at >= pageEnd) page(Math.max(0, at - 20));
      if (at + 20 >= pageEnd) extend(false);
      updateHunk(index);
      view.scrollLeft = 0;
      body.children[at - pageStart].scrollIntoView({ block: "start", inline: "nearest" });
    }
    if (hunks.length > 1) {
      hunks.forEach((at, i) => {
        const range = rows[at].text.slice(3).split(" @@")[0];
        count.add(new Option((i + 1) + "/" + hunks.length + " · " + range, String(i)));
      });
      count.addEventListener("change", () => jump(Number(count.value)));
      updateHunk(0);
      if (diffRequest) {
        const trackHunk = () => {
          const top = Math.max(panel.getBoundingClientRect().top, tools.getBoundingClientRect().bottom);
          const index = firstVisible(body.childElementCount, i => body.children[i], top);
          if (index >= body.childElementCount) return;
          const first = pageStart + index;
          // A jump near the end may not place its heading all the way at the top.
          if (hunks[active] >= first && hunks[active] < pageEnd &&
              body.children[hunks[active] - pageStart].getBoundingClientRect().top < bar.getBoundingClientRect().top) return;
          let low = 0, high = hunks.length;
          while (low + 1 < high) {
            const mid = (low + high) >> 1;
            if (hunks[mid] <= first) low = mid;
            else high = mid;
          }
          if (active !== low) updateHunk(low);
        };
        panel.addEventListener("scroll", trackHunk, { passive: true });
        diffRequest.signal.addEventListener("abort", () => panel.removeEventListener?.("scroll", trackHunk), { once: true });
      }
      bar.append(button("icon", "上一处改动", () => jump((active + hunks.length - 1) % hunks.length), icon("up")), count,
        button("icon", "下一处改动", () => jump((active + 1) % hunks.length), icon("down")));
    }
    if (hunks.length) bar.append(quote);
    // A file can carry thousands of untouched context lines. Open it at
    // the first edit, with a few lines above it, keeping the prefix accessible.
    const firstEdit = rows.findIndex(row => row.cls === "minus" || row.cls === "plus");
    page(firstEdit >= pageSize ? firstEdit - 5 : 0);
    panel.replaceChildren(tools, notice, previous, view, more);
    if (bar.childElementCount) panel.append(bar);
    if (rows.length > pageSize && diffRequest && typeof IntersectionObserver === "function") {
      const observer = new IntersectionObserver(entries => {
        for (const item of entries) if (item.isIntersecting) extend(item.target === previous);
      }, { root: panel, rootMargin: "200px 0px" });
      observer.observe(previous);
      observer.observe(more);
      diffRequest.signal.addEventListener("abort", () => observer.disconnect(), { once: true });
    }
  }

  async function diffPanel(id, file, restore) {
    const back = () => filesPanel(id, restore);
    const turn = liveTurn(id);
    if (!turn || !route || detail.session.id !== route) return;
    const pid = detail.session.pid;
    const origin = { pid, sid: route, jid: id, path: file.path, project: projectName(pid),
      title: detail.session.title || "原会话",
      reviewTarget: turn.reviewTarget?.provider === turn.provider ? turn.reviewTarget : null,
      agent: [turn.botName, turn.provider, turn.model].filter(Boolean).join(" · ") };
    const version = openPanel(file.path, back);
    const panel = $("panel");
    const notice = note("文件已更新，当前引用保留打开时的补丁版本。");
    sheetRefresh = () => {
      const current = liveTurn(id)?.files?.find(item => item.path === origin.path);
      visible(notice, !current || current.plus !== file.plus || current.minus !== file.minus ||
        current.revision !== file.revision);
    };
    sheetRefresh();
    panel.append(note("正在读取差异…"));
    try {
      diffRequest = controller();
      const reply = await api.diff(id, file.path, diffRequest?.signal);
      if (sheetVersion !== version) return;
      const patch = reply?.text;
      if (typeof patch !== "string") throw new RequestError("没有收到文件差异。");
      if (["pid", "sid", "jid", "path"].some(key => key in reply && reply[key] !== origin[key])) {
        throw new RequestError("差异来源与原任务不一致，请重新读取。");
      }
      if (!patch) return panel.replaceChildren(note("这个文件没有可显示的文本差异。"));
      const snapshot = await diffLines(patch, version);
      if (sheetVersion !== version) return;
      if (snapshot.hunks.length) {
        // The original bytes, including CRLF and any final LF, define this
        // version. Legacy hosts return just text and get the same local digest.
        snapshot.revision = await readPatchVersion(reply, origin);
        if (sheetVersion !== version) return;
      }
      showDiff(snapshot, origin, file, patch, version, notice);
      const key = reviewKey(pid, origin.sid, file.path);
      if (snapshot.revision && viewedPatches.get(key) !== snapshot.revision) {
        viewedPatches.set(key, snapshot.revision);
        saveWork();
      }
      recentDiffPaths.set(route, { pid: detail.session.pid, path: file.path });
    } catch (e) {
      if (sheetVersion === version) panel.replaceChildren(note(e.message), button("secondary", "", () => diffPanel(id, file, restore), "重试"));
    }
  }

  // Liny 2.0. New options live beside the draft until its receipt arrives.
  function editExtra(change, typing = false) {
    const value = { ...extras.get(route) };
    change(value);
    for (const key of ["refs", "members"]) if (!value[key]?.length) delete value[key];
    if (Object.keys(value).length) extras.set(route, value);
    else extras.delete(route);
    if (typing) saveDraft(extras, route);
    else saveWork();
    renderComposer();
    renderDraftShortcut();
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
    const row = { ...target({ provider: m.provider, model: m.model, effort: m.effort, codexFast: m.codexFast, codexAccount: m.codexAccount, mode }), memberID: m.memberID };
    if (m.assignment?.trim()) row.assignment = m.assignment.trim();
    if (m.dependencies?.length) row.dependencies = [...m.dependencies];
    const scopes = scopeList(m.scopes);
    if (scopes.length) row.writeScopes = scopes;
    if (m.followUpJID) row.followUpJID = m.followUpJID;
    return row;
  }
  // Both requests are side-effect free. Keep them out of the send queue and
  // invalidate late responses even on WebViews that cannot abort transport.
  function promptPanel() {
    if (!loaded || state.promptTemplates !== true || queue.has(route)) return;
    finishPrompt();
    const field = $("prompt"), draft = field.value, revision = promptRevision;
    const prefs = config(), sid = route, pid = prefs?.pid;
    if (!pid) return;
    const slash = /^(\/[^\s/\\]*)(?:[ \t]([^\r\n]*))?$/.exec(draft);
    const panel = $("panel"), parameters = new Map();
    let items, query = "", limit = 40, scroll = 0;
    const kind = item => item.kind === "skill" ? "技能" : "模板";

    function show(title, back) {
      const version = openPanel(title, back);
      text("close", "取消");
      const current = () => {
        if (sheetVersion !== version) return false;
        // Another tab can replace the pairing before the storage event arrives.
        if (api.pairingChanged()) { api.resume(); return false; }
        if (state.promptTemplates === true && sid === route && options.get(sid) === prefs && prefs.pid === pid
            && (pid === "scratch" || project(pid)) && (!sid || (session(sid)?.pid === pid && (!detail || detail.session.pid === pid)))
            && !queue.has(sid) && revision === promptRevision && field.value === draft) return true;
        closePanel();
        tell("项目、会话或草稿已更新，请重新选择技能与模板。");
        return false;
      };
      sheetRefresh = current;
      return current;
    }
    async function read(current, request, receive, failed) {
      if (!current()) return;
      cancelPromptRead?.();
      if (!networkAvailable()) return failed(offlineNotice);
      const transport = controller();
      const cancel = message => {
        cancelPromptRead = null;
        transport?.abort();
        if (message && current()) failed(message);
      };
      cancelPromptRead = cancel;
      try {
        const data = await request(transport?.signal);
        if (cancelPromptRead === cancel && current()) receive(data);
      } catch (error) {
        if (cancelPromptRead === cancel && current()) failed(error.message);
      } finally {
        if (cancelPromptRead === cancel) cancelPromptRead = null;
      }
    }

    function catalog(autoSelect = false) {
      const current = show("技能与模板");
      const search = el("input"), status = note(""), list = el("div");
      search.type = "search";
      search.placeholder = "搜索名称、用途或来源";
      search.setAttribute("aria-label", "搜索技能与模板");
      search.value = query;
      status.setAttribute("role", "status");
      const more = button("secondary", "", () => { limit += 40; paint(); }, "显示更多");
      const refresh = button("text-action", "刷新目录", () => load(false), "刷新");
      const paint = () => {
        if (!items) return;
        const term = query.trim().toLocaleLowerCase();
        const found = items.filter(item => [item.command, item.description, item.hint, item.source, kind(item)]
          .some(value => value.toLocaleLowerCase().includes(term)));
        status.textContent = !items.length ? "这台电脑还没有可用的技能或模板。"
          : !found.length ? "没有匹配的技能或模板，请换个关键词。"
          : projectName(pid) + " · " + found.length + " 项";
        list.replaceChildren(...found.slice(0, limit).map(item => {
          const info = span("info", span("title", item.command));
          if (item.description) info.append(span("description", item.description));
          info.append(span("description", item.source));
          return button("row", "", () => {
            if (!current()) return;
            scroll = panel.scrollTop;
            edit(item);
          }, span("prompt-kind", kind(item)), info, icon("right"));
        }));
        visible(more, found.length > limit);
      };
      function load(first) {
        items = null;
        list.replaceChildren();
        visible(more, false);
        status.textContent = "正在从电脑读取目录…";
        read(current, signal => api.prompts({ pid, sid }, signal), data => {
          if (!Array.isArray(data.items) || !data.items.every(item => item && ["skill", "prompt"].includes(item.kind)
              && ["id", "version", "command", "description", "hint", "source"].every(key => typeof item[key] === "string")
              && item.id && item.version && item.command.startsWith("/"))) {
            throw new RequestError("目录不完整，请刷新重试。");
          }
          items = data.items;
          if (first && autoSelect && slash) {
            const exact = items.filter(item => item.command === slash[1]);
            if (exact.length === 1) return edit(exact[0]);
            if (slash[1] !== "/" && items.some(item => item.command.startsWith(slash[1]))) search.value = query = slash[1];
          }
          paint();
        }, message => { status.textContent = message; });
      }
      search.addEventListener("input", () => {
        autoSelect = false;
        query = search.value;
        limit = 40;
        paint();
      });
      panel.append(el("div", "prompt-catalog", el("div", "search", icon("search"), search), refresh),
        status, list, more);
      if (!items) return load(autoSelect);
      paint();
      panel.scrollTop = scroll;
    }

    function edit(item) {
      const replace = slash && (slash[1] === item.command || draft === "/");
      const args = el("textarea", "ask-input");
      args.rows = 3;
      args.setAttribute("aria-label", "参数");
      args.placeholder = item.hint ? "输入参数" : "可留空";
      args.value = parameters.get(item.command) ?? (replace ? slash[2] || "" : "");
      const back = refresh => {
        if (!current()) return;
        parameters.set(item.command, args.value);
        if (refresh) items = null;
        catalog();
      };
      const current = show(item.command, () => back(false));
      const hint = draft && !replace ? "内容会追加到现有草稿末尾，发送前可以编辑。" : "填入后可以编辑，点发送才会发出。";
      const status = note(hint);
      status.setAttribute("role", "status");
      const update = button("text-action", "", () => back(true), "刷新目录");
      visible(update, false);
      const fill = button("primary", "", () => {
        if (!current() || fill.disabled) return;
        const value = args.value;
        fill.disabled = true;
        status.textContent = "正在从电脑展开…";
        read(current, signal => api.prompt({ pid, sid, id: item.id, version: item.version, args: value }, signal), data => {
          if (typeof data.text !== "string" || !data.text.trim()) throw new RequestError("未收到展开内容，请重试。");
          if (value !== args.value) return changed();
          closePanel();
          field.value = draft && !replace ? draft + "\n\n" + data.text : data.text;
          field.setSelectionRange?.(field.value.length, field.value.length);
          capturePrompt();
          field.focus({ preventScroll: true });
        }, message => {
          fill.disabled = false;
          status.textContent = message;
          visible(update, true);
        });
      }, "填入草稿");
      function changed() {
        if (!current()) return;
        cancelPromptRead?.();
        fill.disabled = false;
        status.textContent = hint;
      }
      args.addEventListener("input", changed);
      panel.append(note(kind(item) + " · " + item.source), el("p", "description", item.description),
        el("label", "stack prompt-args", span("", item.hint ? "参数 · " + item.hint : "参数（可选）"), args),
        status, el("div", "ask-submit", update, fill));
    }
    catalog(true);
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
    draftInput(input, () => change(input.value));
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
      }, true);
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
  function refsPanel(query = "", limit = 60, anchor = "") {
    openPanel("引用其他会话");
    const selected = el("div");
    const list = el("div");
    const more = note("");
    const next = button("secondary", "", () => { limit += 60; paint(); }, "显示更多会话");
    const input = el("input");
    input.type = "search";
    input.placeholder = "搜索会话或项目";
    input.setAttribute("aria-label", "搜索要引用的会话");
    input.value = query;
    const paint = () => {
      reconcile(selected, (extras.get(route)?.refs || []).map(ref => ({ id: refKey(ref), ref, missing: !session(ref.sid) })),
        ({ ref, missing }) => el("div", "ref-row", span("row", span("info", span("title", ref.title),
          span(missing ? "error" : "description", missing ? "来源已移除或归档" : named(refKinds, ref.kind)))),
          button("text-action", "移除引用 " + ref.title, () => { toggleRef(ref); paint(); }, "移除")));
      const term = input.value.trim().toLocaleLowerCase();
      const found = state.sessions.filter(s => s.id !== route
        && [s.title || "", projectName(s.pid)].some(v => v.toLocaleLowerCase().includes(term)))
        .sort((a, b) => b.updated - a.updated);
      // A poll while viewing the source may have pushed it onto the next page.
      if (anchor) {
        const index = found.findIndex(s => s.id === anchor);
        if (index >= limit) limit = (Math.floor(index / 60) + 1) * 60;
      }
      const rows = found.slice(0, limit).map(s => ({ id: s.id, title: s.title, imported: s.imported,
        folder: projectName(s.pid), chosen: hasRef(wholeSession(s)) }));
      reconcile(list, rows, s => {
        const row = refRow(wholeSession(s), s.title || "新对话", s.folder + " · " + (s.imported ? "导入会话" : "近期问答与进展"), paint);
        return el("div", "ref-row", row, button("text-action", "选择具体内容 " + (s.title || "新对话"),
          () => sourcesPanel(s, input.value, limit), "具体内容"));
      });
      visible(next, found.length > rows.length);
      more.textContent = !found.length ? (term ? "没有匹配的其他会话。" : "没有可引用的会话。")
        : found.length > rows.length ? "已显示 " + rows.length + " / " + found.length + " 个会话。"
        : "正文由电脑在发送时读取并保存快照。";
    };
    input.addEventListener("input", () => { limit = 60; paint(); });
    $("panel").append(selected, el("div", "search", icon("search"), input), list, next, more);
    sheetRefresh = paint;
    paint();
    if (anchor) {
      const row = Array.from(list.children).find(item => item.rowKey === anchor);
      anchor = "";
      row?.lastChild?.focus({ preventScroll: true });
      row?.scrollIntoView({ block: "nearest" });
    }
  }
  async function sourcesPanel(s, query, limit) {
    const back = () => refsPanel(query, limit, s.id);
    const version = openPanel(s.title || "会话内容", back);
    const panel = $("panel");
    panel.append(note("正在读取会话…"));
    sheetRefresh = () => {
      if (!session(s.id)) {
        back();
        tell("来源已移除或归档，请选择其他会话。");
      }
    };
    try {
      diffRequest = controller();
      const data = await api.sources(s.id, diffRequest?.signal);
      if (sheetVersion !== version) return;
      if (data.session?.id !== s.id || !Array.isArray(data.turns)) throw new RequestError("会话内容还不完整，请重试。");
      panel.replaceChildren();
      text("panelTitle", data.session.title || "会话内容");
      const base = clip(data.session.title, 40) || "新对话";
      const add = (host, kind, label, summary, fields) => host.append(refRow(
        { sid: s.id, kind, title: base + " · " + label, ...fields }, label, clip(summary, 160)));
      if (data.journal?.summary) panel.append(el("h3", "", "关键进展"), el("pre", "check-log", data.journal.summary));
      for (const t of [...data.turns].reverse()) {
        if (!t?.id || t.running || t.phase === "pending" || t.phase === "rejected") continue;
        const group = el("section", "source-turn", el("h3", "", clip(t.prompt, 100) || "本轮任务"));
        const answer = replyText(t).trim();
        if (answer) add(group, "reply", "回复", answer, { jid: t.id });
        for (const step of memberSteps(t)) {
          if (step.id && replied(step) && step.detail?.trim()) add(group, "member", memberName(step, t) + " 的答复", step.detail, { jid: t.id, itemID: step.id });
        }
        for (const file of t.files || []) add(group, "change", clip(file.path, 100), "+" + file.plus + " −" + file.minus, { jid: t.id, path: file.path });
        for (const check of [t.verification, ...(t.earlierVerifications || [])]) {
          if (check?.id && check.state !== "running") add(group, "check", checkStatus(check)[0], check.command, { jid: t.id, itemID: check.id });
        }
        if (data.session.imported !== true && (t.phase === "done" || answer)) {
          add(group, "session", "截至这一轮的会话", "包含此前的近期问答与关键进展", { jid: t.id });
        }
        if (group.childElementCount > 1) panel.append(group);
      }
      if (!panel.childElementCount) panel.append(note("这段会话还没有可单独引用的内容。"));
    } catch (e) {
      if (sheetVersion === version) panel.replaceChildren(note(e.message), button("secondary", "", () => sourcesPanel(s, query, limit), "重试"));
    }
  }
  function refPanel(ref) {
    openPanel(ref.title || "引用内容");
    const panel = $("panel");
    panel.append(note([named(refKinds, ref.kind, "引用"), ref.path, "发送时的快照"].filter(Boolean).join(" · ")),
      el("pre", "check-log", ref.excerpt || "没有保存正文。"));
    if (ref.excerpt) panel.append(copyButton(ref.excerpt, "复制引用内容"));
    const open = button("secondary", "", () => {
      if (!session(ref.sid)) return sheetRefresh?.();
      const memberStep = ref.kind === "member" ? ref.itemID : undefined;
      if (ref.sid === route) {
        if (ref.jid && !liveTurn(ref.jid)) return tell("原轮次已移除，快照仍可阅读。");
        if (ref.jid) jumpTo(ref.jid, memberStep);
        else closePanel();
      } else navigate(ref.sid, false, false, ref.jid ? { jid: ref.jid, memberStep } : null);
    }, "打开原对话");
    const missing = note("原对话已移除或归档，快照仍可阅读。");
    const action = el("div");
    panel.append(action);
    sheetRefresh = () => {
      const current = session(ref.sid) ? open : missing;
      if (action.firstChild !== current) action.replaceChildren(current);
    };
    sheetRefresh();
  }
  function jumpTo(jid, memberStep) {
    closePanel();
    closeTurnSearch(false);
    pendingReading = null;
    jumpTarget = { jid, memberStep };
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
    merged: ["已并入主持人副本", "good"], ok: ["已并入主持人副本", "good"], conflict: ["有冲突", "caution"], error: ["合并失败", "error"],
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

  const acceptsPromotion = active => !!active && active.phase !== "queued" && !active.recoverable;
  function canPromote(t) {
    if (state.orchestration !== true || t?.phase !== "queued" || !t.promoteTo || t.id === t.promoteTo ||
        t.groupID || t.assignment || t.recoverable || t.localOp) return false;
    const active = activeTurn();
    return active?.id === t.promoteTo && acceptsPromotion(active);
  }
  function canStopStep(t, step) {
    return state.orchestration === true && t?.running && t.phase === "run" && t.canCancel !== false &&
      !t.localOp && step?.kind === "subagent" && step.id && step.state === "busy" && step.canStop === true;
  }
  function steerNote(step) {
    const failed = step.state === "error";
    const node = el("div", "steer-note", el("p", "question", step.body || ""),
      span(failed ? "error" : "meta", step.state === "sent" ? "已引导" : failed ? step.detail || "未能送达引导" : "正在引导"));
    node.guideID = step.id;
    return node;
  }
  function crewMessage(t, m) {
    const sender = memberSteps(t).some(s => s.memberID === m.senderID) ? "来自 " + memberLabel(t, m.senderID) : "";
    const failed = ["error", "failed"].includes(m.state);
    return el("div", "crew-message", el("p", "", m.text || ""),
      span(failed ? "error" : "meta", [sender, named(deliveryNames, m.state, "等待电脑确认"), m.detail].filter(Boolean).join(" · ")));
  }
  function memberCard(t, step, article) {
    const key = JSON.stringify([route, t.id, step.id]);
    const conflict = legacyConflict(step);
    const states = { busy: ["进行中", "busy"], ok: ["已回复", "good"], error: ["未完成", "error"], stopped: ["已停止", "meta"], cancelled: ["已停止", "meta"] };
    let [label, tone] = conflict ? states.ok : named(states, step.state, ["协作中", "meta"]);
    // Show wording from the Mac, but never an untranslated internal code.
    if (/[^\x00-\x7f]/.test(step.crewStatus || "")) label = step.crewStatus;
    const body = el("div", "member-body");
    function expand(open, remember = false) {
      if (open) showBody();
      visible(body, open);
      head.setAttribute("aria-expanded", String(open));
      if (remember) {
        if (open) openCards.add(key);
        else openCards.delete(key);
      }
    }
    const head = button("member-head", "", () => {
      expand(body.hidden, true);
      if (finder) {
        if (finder.temporary?.body === body) finder.temporary = null;
        finder.cache.delete(article);
        if (finder.term) refreshMatches();
      }
    }, icon(step.provider || "codex"), span("cut", memberName(step, t)), span(tone, label), icon("down"));
    visible(body, openCards.has(key));
    head.setAttribute("aria-expanded", String(!body.hidden));
    const card = el("section", "member-card", head);
    if (step.body) card.append(el("p", "member-brief", step.body));
    if (conflict || (step.mergeState && !(step.mergeState === "none" && step.state === "busy"))) {
      const [merge, mergeTone] = conflict ? mergeNames.conflict
        : step.mergeState === "unchanged" && step.changedPaths?.length ? ["主持人副本中已包含相同内容", "meta"]
        : named(mergeNames, step.mergeState, ["状态待确认", "meta"]);
      const note = step.mergeDetail;
      card.append(el("p", "", "合并 · ", span(mergeTone, merge), note && note !== merge + "。" ? " · " + note : ""));
    }
    const issue = named({ failed: "联合验收未通过", error: "未能执行联合验收", interrupted: "联合验收中断" }, step.checkState);
    if ((step.checkDetail || issue) && step.checkState !== "none") card.append(
      el("p", issue ? "caution" : "meta", step.checkDetail || issue));
    if (step.scopeWarning) card.append(el("p", "caution", step.scopeWarning.replace(/^工作范围重叠，/, "预计重叠，")));
    if (step.changedPaths?.length) {
      const peers = memberSteps(t).filter(other => other.id !== step.id);
      const same = new Set(peers.flatMap(peer => peer.changedPaths || []).map(name => name.normalize().toLowerCase()));
      const overlap = step.changedPaths.filter(name => same.has(name.normalize().toLowerCase()));
      if (overlap.length) card.append(el("p", "meta", "实际重叠 · " + overlap.join("、")));
    }
    const failed = step.state === "error" && !conflict;
    card.member = { key, id: step.id, body, expand, reply: !failed && step.detail };
    article.cards.push(card.member);
    if (failed && step.detail) card.append(el("p", "error", step.detail));
    const messages = step.memberID ? crewMessages(t).filter(m => m.memberID === step.memberID) : [];
    const deliveryFailed = m => m.state === "error" || m.state === "failed";
    for (const m of messages) if (deliveryFailed(m)) card.append(crewMessage(t, m));
    // Errors stay visible. Parse long replies only when first opened, then
    // keep the reader's code scroll position and the original copy target.
    function showBody() {
      if (body.childElementCount) return;
      if (step.checkDetail && step.checkState === "none") body.append(el("p", "meta", step.checkDetail));
      if (!failed && step.detail) {
        card.member.answer = answerText(step.detail);
        body.append(card.member.answer, copyButton(step.detail, "复制成员答复"));
      }
      if (step.body) {
        card.member.assignment = el("p", "meta", "分工 · " + step.body);
        body.append(card.member.assignment);
      }
      const lists = [["前置成员", (step.dependencies || []).map(id => memberLabel(t, id))],
        ["工作范围", step.writeScopes || []], ["实际改动", step.changedPaths || []]];
      for (const [title, values] of lists) if (values.length) body.append(el("p", "meta", title + " · " + values.join("、")));
      for (const m of messages) if (!deliveryFailed(m)) body.append(crewMessage(t, m));
      if (!body.childElementCount) body.append(el("p", "meta", "还没有更多内容。"));
    }
    if (!body.hidden) showBody();
    card.append(body);
    const bar = el("div", "actions");
    if (liny2() && activeMember(t, step)) {
      const pending = commands.get(commandKey(t.id, "messageMember", step.memberID))?.body;
      bar.append(button("text-action", "", () => messagePanel(t.id, step), pending ? "核对消息" : "发消息"));
    }
    if (canStopStep(t, step)) bar.append(stepButton("只停这位", { id: t.id, action: "cancelMember", member: step.id }, () => {
      const latest = liveTurn(t.id);
      return canStopStep(latest, memberSteps(latest).find(s => s.id === step.id && s.memberID === step.memberID));
    }, memberName(step, t)));
    if (liny2() && step.kind === "subagent" && step.memberID && step.provider && replied(step)) {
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
    closeTurnSearch();
    $("prompt").focus();
  }

  function memberFields(m, peers, saveScopes, updateDependencies) {
    const fields = el("div", "", ...modelFields(m, saveWork),
      textArea("分工（可选）", m.assignment, "这位成员负责什么", value => { m.assignment = value; saveScopes(); }),
      textArea("工作范围（可选，每行一个）", m.scopes, "例如：Sources/Editor", value => { m.scopes = value; saveScopes(); }));
    if (peers.length) fields.append(note("等待哪些成员完成后再开始"));
    for (const peer of peers) {
      const toggle = el("input", "switch");
      toggle.type = "checkbox";
      toggle.checked = !!m.dependencies?.includes(peer.id);
      peer.toggle = toggle;
      toggle.addEventListener("change", () => {
        const rest = (m.dependencies || []).filter(id => id !== peer.id);
        m.dependencies = toggle.checked ? [...rest, peer.id] : rest;
        saveWork();
        updateDependencies?.();
      });
      fields.append(el("label", "field", span("", peer.label), toggle));
    }
    return fields;
  }
  function scopeSummary(rows) {
    const byID = new Map(rows.map(m => [m.memberID, m]));
    const writers = [], lines = [];
    for (const m of rows) {
      if (m.readOnly || /^[\s【[（(]*只读/.test(m.assignment || "")) continue;
      const waits = new Set(m.dependencies);
      for (const id of waits) for (const parent of byID.get(id)?.dependencies || []) waits.add(parent);
      const paths = scopeList(m.scopes).filter(validScope).map(name => ({
        name, parts: name.normalize().toLowerCase().split("/").filter(part => part && part !== ".")
      }));
      if (!paths.length) lines.push("未声明范围 · " + m.label);
      for (const other of writers) {
        if (waits.has(other.id) || other.waits.has(m.memberID)) continue;
        const shared = new Set();
        for (const left of other.paths) for (const right of paths) {
          const [a, b] = left.parts.length < right.parts.length ? [left, right] : [right, left];
          if (a.parts.every((part, i) => b.parts[i] === part)) shared.add(b.name);
        }
        for (const path of shared) lines.push("预计重叠 · " + path + "　" + other.label + "、" + m.label);
      }
      writers.push({ paths, waits, label: m.label, id: m.memberID });
    }
    return lines.join("\n");
  }
  function crewPanel() {
    openPanel("本轮协作");
    const panel = $("panel");
    function paint() {
      const members = extras.get(route)?.members || [];
      const asked = members.some(m => m.followUpJID);
      const label = m => "成员 " + (members.indexOf(m) + 1) + " · " + agentName(m.provider);
      const host = config()?.targets[0];
      const advisory = el("p", "caution");
      const preview = () => {
        advisory.textContent = host?.mode === "ask" ? "" : scopeSummary(members.map(m => ({ ...m, label: label(m) })));
        visible(advisory, !!advisory.textContent);
      };
      const saveScopes = () => { editExtra(() => {}, true); preview(); };
      const rows = new Map(members.map(m => [m.memberID, { member: m, waiters: [] }]));
      function updateDependencies() {
        preview();
        // A member cannot wait on anyone who already depends on it, even indirectly.
        for (const { member, waiters } of rows.values()) {
          const required = new Set(member.dependencies);
          for (const id of required) {
            for (const parent of rows.get(id)?.member.dependencies || []) required.add(parent);
          }
          for (const { id, toggle } of waiters) {
            const blocked = required.has(id);
            if (toggle.disabled !== blocked) toggle.disabled = blocked;
          }
        }
      }
      panel.replaceChildren(note(asked ? "只向原成员追问，会带上其原答复。" :
        (host ? targetName(host) + " 主持并汇总。" : "") + "成员沿用主持人的工作模式和合并偏好。"));
      if (!asked) panel.append(advisory);
      for (const m of members) {
        panel.append(el("div", "ref-row", el("h3", "row", label(m)), button("text-action", "移除 " + label(m), () => {
          editExtra(value => {
            value.members = members.filter(item => item !== m);
            for (const item of value.members) item.dependencies = item.dependencies?.filter(id => id !== m.memberID);
          });
          paint();
        }, "移除")));
        if (asked) continue;
        const peers = members.filter(item => item !== m).map(item => ({ id: item.memberID, label: label(item) }));
        panel.append(memberFields(m, peers, saveScopes, updateDependencies));
        for (const peer of peers) rows.get(peer.id).waiters.push({ id: m.memberID, toggle: peer.toggle });
      }
      if (asked) return;
      updateDependencies();
      panel.append(el("h3", "", "添加成员"), el("div", "invite", ...state.providers.map(p =>
        button("secondary", "添加 " + p.title, () => {
          const reason = unavailableReason(p.id);
          if (reason) return tell(reason);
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
  function commandState() {
    const items = [];
    for (const entry of commands.values()) {
      if (entry.body) {
        items.push([entry.body.id, entry.body.requestID, commanding.has(entry), entry.accepted]);
      }
    }
    for (const [key, body] of stepRequests) items.push([body.id, key]);
    return items;
  }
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
    recordDelivery(entry.body, "pending", { sid: route, pid: session(route)?.pid });
    commanding.add(entry);
    if (!saveDelivery(entry.body)) {
      commanding.delete(entry);
      recordDelivery(entry.body, "invalid", { reason: "未能保存操作，尚未发出。请重试。" });
      dropCommandBody(key, entry);
      render();
      return;
    }
    render();
    let message = "";
    try {
      const reply = await api.command(entry.body);
      if (commands.get(key) !== entry || !api.connected()) return;
      checkReceipt(entry.body, reply);
      recordDelivery(entry.body, "accepted");
      if (action === "startTeam") entry.accepted = true;
      else commands.delete(key);
      message = commandNotes[action];
    } catch (e) {
      if (commands.get(key) !== entry || !api.connected()) return;
      if (e.transient === false) {
        rejectedDelivery(entry.body, e);
        dropCommandBody(key, entry);
      }
      message = e.transient !== false ? "没有收到电脑的确认，可以重试，同一条请求不会重复执行。" : e.message;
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
      const t = body && !commanding.has(entry) && liveTurn(body.id);
      if (!t) continue;
      const item = deliveries.get(body.requestID);
      if (item && !item.sid) {
        Object.assign(item, { sid: route, pid: session(route)?.pid });
        changed = true;
      }
      if (item?.sid && item.sid !== route) continue;
      let accepted;
      if (body.action === "messageMember") accepted = crewMessages(t).some(m => String(m.requestID).endsWith(body.requestID));
      else if (body.action === "addMember") accepted = memberSteps(t).some(s => s.memberID === body.member.memberID);
      else if (body.action === "startTeam") accepted = !canStartTeam(t);
      else accepted = !(body.action === "pauseGoal" ? canPause(t) : canResume(t));
      if (accepted) {
        // Goal or proposal changes can also be initiated on the computer.
        // Only a matching member/request identifier confirms our command.
        const confirmed = entry.accepted || ["messageMember", "addMember"].includes(body.action);
        recordDelivery(body, confirmed ? "accepted" : "unknown");
        commands.delete(key);
      } else if (!t.running && ["messageMember", "addMember"].includes(body.action)) {
        recordDelivery(body, "unknown");
        dropCommandBody(key, entry);
      } else continue;
      changed = true;
    }
    if (changed) saveWork();
  }
  const liveTurn = jid => detail?.turns[turnIndex.positions.get(jid)];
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
    draftInput(input, () => {
      const entry = commands.get(key) || {};
      entry.text = input.value;
      if (input.value) commands.set(key, entry);
      else commands.delete(key);
      // Editing after an explicit rejection starts a new, still unsent message.
      submitted = false;
      saveDraft(commands, key);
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
          delete m.codexFast;
          paint();
        }, save), memberFields(m, peers, () => saveDraft(commands, key)));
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
  function proposalScopes(t) {
    const members = proposalMembers(t);
    const rows = t.teamProposal.scopePlan.map((row, index) => ({
      ...row, memberID: index, label: (index + 1) + " · " + agentName(members[index].provider),
      scopes: row.writeScopes.join("\n")
    }));
    openPanel("调整工作范围与顺序");
    const panel = $("panel"), advisory = el("p", "caution");
    const preview = () => { advisory.textContent = scopeSummary(rows) || "范围已分开，可直接执行。"; };
    panel.append(advisory);
    for (const m of rows) {
      panel.append(textArea(m.label, m.scopes, "每行一个相对路径", value => { m.scopes = value; preview(); }));
      for (const peer of rows) if (peer !== m) {
        const toggle = el("input", "switch");
        toggle.type = "checkbox";
        toggle.checked = m.dependencies.includes(peer.memberID);
        toggle.addEventListener("change", () => {
          m.dependencies = m.dependencies.filter(id => id !== peer.memberID);
          if (toggle.checked) m.dependencies.push(peer.memberID);
          preview();
        });
        panel.append(el("label", "field", span("", "等待 " + peer.label), toggle));
      }
    }
    panel.append(button("secondary", "", () => {
      if (!sameData(liveTurn(t.id)?.teamProposal, t.teamProposal)) return tell("分工已变化，请刷新。");
      const scopePlan = rows.map(m => ({ writeScopes: scopeList(m.scopes), dependencies: m.dependencies }));
      if (scopePlan.some(row => !row.writeScopes.every(validScope))) return tell("请使用项目内的相对路径。");
      closePanel();
      runCommand(t.id, "startTeam", { scopePlan });
    }, "按调整后的分工开始"));
    preview();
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
    const actions = el("div", "actions", start);
    if (t.teamProposal.writePlan) card.append(el("p", "caution", t.teamProposal.writePlan));
    if (!entry?.body && t.teamProposal.scopePlan?.length === members.length) {
      actions.append(button("text-action", "", () => proposalScopes(t), "调整范围与顺序"));
    }
    card.append(el("p", "meta", "按回复里的分工派发，完成后由 " + (t.botName || agentName(t.provider)) + " 汇总。"),
      actions);
    return card;
  }
  function goalCard(t) {
    const goal = t.goal;
    const [label, tone] = named(goalStates, goal.state, ["状态待确认", "meta"]);
    const card = el("section", "goal-card", el("div", "goal-head",
      el("strong", "", "目标" + (goal.round > 0 ? " · 第 " + goal.round + " 轮" : "")), span(tone, label)));
    card.goalKey = goalEventKey(route, goal);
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
  const goalPriority = { waiting: 0, blocked: 1, paused: 2, passed: 3 };
  const goalEventKey = (sid, goal, state = goal?.state, pid = session(sid)?.pid) =>
    goal && JSON.stringify([pid, sid, goal.id, goal.round, state]);
  // The index names the last goal, not necessarily the last turn. Validate
  // both snapshots before revealing a card, even when the old round survives.
  function goalDestination(key) {
    const listed = session(route);
    if (!listed || listed.pid !== detail.session.pid || goalEventKey(route, listed.goal) !== key ||
        goalEventKey(route, detail.session.goal) !== key) return;
    for (let i = detail.turns.length - 1; i >= 0; i--) {
      const goal = detail.turns[i].goal;
      if (!goal) continue;
      if (goalEventKey(route, goal) !== key) return;
      const cards = Array.from($("turns").children[i].children);
      if (goal.state === "waiting") {
        const ask = cards.find(card => card.questionKey && !answers.has(card.questionKey));
        if (ask) return ask;
      }
      return cards.find(card => card.goalKey === key);
    }
  }
  // Every state is remembered, but the first index only sets the starting point.
  function noteGoals() {
    const live = new Set();
    for (const s of state.sessions) {
      const goal = s.goal;
      if (!goal || typeof goal.id !== "string") continue;
      const key = goalEventKey(s.id, goal, goal.state, s.pid);
      live.add(key);
      if (goalSeen.has(key)) continue;
      goalSeen.add(key);
      if (goal.state === "paused" && goalSeen.has(goalEventKey(s.id, goal, "pausing", s.pid))) continue;
      if (goalsPrimed && named(goalNotices, goal.state)) goalAlerts.set(s.id, { key, state: goal.state });
    }
    goalsPrimed = true;
    for (const [sid, alert] of goalAlerts) if (sid === route || !live.has(alert.key)) goalAlerts.delete(sid);
  }
  function renderGoalAlerts() {
    const rows = [...goalAlerts].filter(([sid]) => session(sid)).map(([id, alert]) => ({ id, ...alert, title: session(id).title || "新对话" }));
    rows.sort((a, b) => goalPriority[a.state] - goalPriority[b.state]);
    visible($("goalAlerts"), rows.length > 0);
    reconcile($("goalAlerts"), rows, alert => {
      const label = named(goalNotices, alert.state);
      return el("div", "goal-alert",
        button("", label + "，进入 " + alert.title, () => {
          if (goalAlerts.get(alert.id)?.key === alert.key) navigate(alert.id, false, false, { goalKey: alert.key });
        }, el("strong", "", label), span("cut", alert.title), icon("right")),
        button("", "忽略提醒 " + alert.title, () => {
          if (goalAlerts.get(alert.id)?.key !== alert.key) return;
          goalAlerts.delete(alert.id);
          renderGoalAlerts();
        }, "忽略"));
    });
  }

  // Retry the immutable original request, including the target order and ID.
  // Navigation never redirects an acknowledgement to another conversation.
  function cancelUnsent(body, reason = "") {
    if (queue.get(body.sid) !== body || !notStarted.delete(body.requestID)) return;
    queue.delete(body.sid);
    recordDelivery(body, reason ? "invalid" : "cancelled", { reason });
    if (!drafts.has(body.sid) && !editedAfterSend.has(body.requestID)) drafts.set(body.sid, body.prompt);
    if (body.sid === route && !$("prompt").value) {
      restorePrompt();
      fitPrompt();
    }
    saveDelivery(body);
    if (loaded) render();
  }
  function submit(event, steerTo = "") {
    event.preventDefault();
    if (promptComposing || event.isComposing || event.keyCode === 229 || event.repeat) return;
    const prefs = config();
    const prompt = $("prompt").value.trim();
    if (!prefs || (!prompt && !imageRequest(prefs)) || queue.has(route) || !prefs.targets.length) return;
    if (steerTo) {
      const run = activeTurn();
      if (!reachable()) return tell("手机离线，补充内容已留在输入框里。");
      if (run?.id !== steerTo || !canGuide(run, prefs)) return tell("引导目标已更新，请核对当前任务。");
    }
    const warning = imageIssue(prefs, extras.get(route));
    if (warning) return tell(warning);
    if (staleTarget(prefs)) { destinationPanel(); return; }
    const extra = extras.get(route);
    if (extraIssue(prefs, extra)) { extrasPanel(); return; }
    const preset = !route && prefs.teamPreset;
    const targets = preset ? [] : prefs.targets.map(target);
    const auto = preset ? false : targets.length === 1 ? targets[0].auto ?? prefs.auto : prefs.auto;
    const body = { requestID: requestID(), pid: prefs.pid, sid: route, prompt, auto, targets };
    if (steerTo) body.steerTo = steerTo;
    if (imageRequest(prefs)) body.imageRefs = [...prefs.imageRefs];
    if (preset) body.teamPreset = { id: preset.id, revision: preset.revision };
    if (extra?.goal) body.goalCommand = extra.goal.command.trim();
    if (extra?.refs) body.sessionRefs = extra.refs.map(ref => ({ ...ref }));
    if (extra?.members) body.collaborators = extra.members.map(m => memberBody(m, targets[0].mode));
    // The last input event can lag behind a mobile keyboard's submit action.
    drafts.set(route, $("prompt").value);
    queue.set(route, body);
    recordDelivery(body, "pending");
    const dispatchNow = reachable();
    if (!dispatchNow) notStarted.add(body.requestID);
    if (!saveDelivery(body)) notStarted.add(body.requestID);
    $("prompt").blur();
    setPromptExpanded(false);
    render();
    if (dispatchNow && !notStarted.has(body.requestID)) deliver(body);
  }

  function validReceipt({ sids, jids, ok }, body, preset) {
    const uniqueIDs = ids => Array.isArray(ids) && ids.length && new Set(ids).size === ids.length
      && ids.every(id => typeof id === "string" && id.trim());
    if (ok === false || !uniqueIDs(sids)) return false;
    if (imageRequest(body) && !uniqueIDs(jids)) return false;
    // Legacy hosts return only sids. A supplied job list must be complete.
    if (jids !== undefined && (!uniqueIDs(jids) || jids.length !== sids.length)) return false;
    if (body.sid && (sids.length !== 1 || sids[0] !== body.sid)) return false;
    if (!body.teamPreset) return sids.length === body.targets.length;
    const count = preset?.count ?? presets().find(p => matchesPreset(p, body.teamPreset))?.members.length;
    return count === undefined || sids.length === count;
  }
  async function deliver(body, lookup = false) {
    const id = body.sid;
    if (sending.has(id) || queue.get(id) !== body) return;
    // Never downgrade or edit an uncertain image request after reconnect.
    if (!lookup && !notStarted.has(body.requestID)) {
      const warning = imageIssue(body, extras.get(id));
      if (warning) return tell(warning);
    }
    if (notStarted.has(body.requestID)) {
      if (body.steerTo && (route !== id || activeTurn()?.id !== body.steerTo || !canGuide(activeTurn(), body))) {
        return cancelUnsent(body, "引导目标已更新，内容保留在原会话。");
      }
      const stale = staleTarget(body);
      if (stale) {
        cancelUnsent(body, staleReason(stale));
        if (id === route) tell(staleReason(stale) + "，任务还未发出。");
        return;
      }
      const issue = imageIssue(body, extras.get(id)) || extraIssue(body, extras.get(id));
      if (issue) {
        cancelUnsent(body, issue);
        if (id === route) tell(issue + "任务还未发出。");
        return;
      }
      // After this point only the Mac can say whether the job was accepted.
      if (!readyToPost(body)) { if (id === route) renderComposer(); return; }
    }
    if (!lookup) lookups.delete(body);
    sending.add(id);
    if (id === route) renderComposer();
    let refresh = false;
    try {
      const receipt = lookup ? await api.receipt(body.requestID, lookup.read?.signal) : await api.send(body);
      if (queue.get(id) !== body || !api.connected() || (lookup && lookups.get(body) !== lookup)) return;
      if (lookup) {
        if (receipt.requestID !== body.requestID || typeof receipt.found !== "boolean") {
          throw new RequestError("核对结果与原请求不符，仍在等待电脑确认。");
        }
        if (!receipt.found) {
          lookup.missing = true;
          return;
        }
        if (receipt.hasImages !== imageRequest(body) || !Array.isArray(receipt.jids)) {
          throw new RequestError("回执内容与原任务不符，仍在等待电脑确认。");
        }
      }
      // The Mac may have edited the template since an earlier send was
      // accepted. Open the result for the submitted flow, never its replacement.
      const saved = options.get(id)?.teamPreset;
      const preset = saved && matchesPreset(saved, body.teamPreset) ? saved : null;
      checkReceipt(body, receipt, true);
      if (!validReceipt(receipt, body, preset)) throw new RequestError("电脑返回的任务编号与本次发送不符，正在重新确认。");
      const { sids, jids } = receipt;
      const result = ["relay", "synthesis", "review"].includes(preset?.flow) ? sids[sids.length - 1] : sids[0];
      if (sids.length > 1) {
        const members = sids.map((sid, i) => ({
          id: sid, name: body.teamPreset ? "成员 " + (i + 1) : targetName(body.targets[i] || {}),
          stage: memberStage(preset?.flow, i, sids.length)
        }));
        for (const member of members) teams.set(member.id, members);
      }
      // A composition committed on blur can update the draft after dispatch.
      // Only consume text that belongs to the acknowledged request.
      const draft = drafts.get(id);
      const edited = editedAfterSend.has(body.requestID) || (!!draft && draft.trim() !== body.prompt);
      recordDelivery(body, "accepted", { sid: result, jid: jids?.[sids.indexOf(result)] || "" });
      queue.delete(id);
      if (!edited) {
        drafts.delete(id);
        promptPositions.delete(id);
        draftSelections.delete(id);
        extras.delete(id);
        clearDraftChoices(options.get(id), !id);
      }
      if (body.imageRefs && draftImages) draftImages.accepted(body, () => saveDelivery(body));
      else saveDelivery(body);
      if (id === route && edited) {
        tell("任务已发送，后续输入已保留在草稿里。");
      } else if (id === route) {
        $("prompt").value = "";
        fitPrompt();
        // A home task acknowledged after a shortcut must not displace the
        // question the user is answering, or the new-task editor.
        if (!id && shortcutRequestID !== body.requestID) navigate(result);
        else if (id && follow) bottom();
      } else tell("任务已发送，可在最近对话中查看。");
      refresh = true;
    } catch (e) {
      if (!api.connected() || queue.get(id) !== body || (lookup && lookups.get(body) !== lookup)) return;
      if (lookup) {
        // A failed read says nothing about whether the original write arrived.
        if (id === route || sheetRefresh === renderDeliveries) tell(e.message || "暂时查不到原回执。");
      } else if (e.transient !== false) connection(e.message);
      else {
        rejectedDelivery(body, e);
        queue.delete(id);
        if (body.prompt && !drafts.has(id) && !editedAfterSend.has(body.requestID)) drafts.set(id, body.prompt);
        if (id === route && !$("prompt").value) {
          $("prompt").value = drafts.get(id) || "";
          fitPrompt();
        }
        saveDelivery(body);
        if (body.teamPreset) refresh = true;
        const message = e.message || "电脑未接收任务";
        const where = id === route ? "输入框" : id ? "原对话的草稿" : "首页的草稿";
        tell(message + (message.endsWith("。") ? "" : "。") + "任务没有发出，内容还留在" + where + "里，可以改完再发。");
      }
    } finally {
      // Re-pairing can start a new request under the same (often empty) sid.
      // A late completion must not unlock it for another polling attempt.
      if ((!lookup || lookups.get(body) === lookup) && (!queue.has(id) || queue.get(id) === body)) {
        sending.delete(id);
        deliveryAccess();
        if (loaded && !route) renderList();
        if (sheetRefresh === renderDeliveries) renderDeliveries();
        if (id === route && loaded) {
          renderComposer();
          if (!route) renderProviders();
        }
      }
      if (refresh) wake();
    }
  }

  // An uncertain submission can remain queued until the user retries it.
  // Reuse the catalog timer for read-only receipt checks, respecting their
  // existing backoff. Legacy hosts have no receipt endpoint to poll.
  function pollDelay(active) {
    const busy = 1350, idle = 4500;
    if (active) return busy;
    if (!queue.size || !canLookup() || !networkAvailable()) return idle;
    const now = Date.now();
    let delay = idle;
    for (const body of queue.values()) {
      const due = lookups.get(body)?.next;
      if (due == null || due <= now) continue;
      // If the deadline is just beyond the idle interval, leave room for
      // one more tick without going faster than an active conversation.
      const remaining = due - now;
      delay = Math.min(delay, Math.max(busy, remaining > idle ? remaining - busy : remaining));
    }
    return delay;
  }
  function wake() {
    clearTimeout(timer);
    if (syncing) { repeat = true; return; }
    sync();
  }
  // Only exact wire snapshots may be reused. Keep transient UI state in the
  // separate maps above, including for nested steps and questions.
  function freezeHistory(value) {
    if (!value || typeof value !== "object" || Object.isFrozen(value)) return;
    for (const child of Object.values(value)) freezeHistory(child);
    Object.freeze(value);
  }
  function snapshotTag(value) {
    return typeof value === "string" && /^[0-9a-f]{32}$/.test(value) ? value : "";
  }
  function completeLastTurn(next, prior) {
    if (next?.id !== prior.id || typeof next.answer !== "string" || typeof next.prompt !== "string") return false;
    // Keep compact legacy payloads compatible. Losing fields that this host
    // supplied on the full turn can hide running work and its controls.
    for (const key of ["provider", "botName", "model", "status", "activity", "error"]) {
      if (typeof prior[key] === "string" && typeof next[key] !== "string") return false;
    }
    for (const key of ["running", "canCancel", "canApply", "canUndo"]) {
      if (typeof prior[key] === "boolean" && typeof next[key] !== "boolean") return false;
    }
    return ["files", "steps"].every(key => !Array.isArray(prior[key]) || Array.isArray(next[key]));
  }
  async function readSession(id, signal, details, stamp) {
    const prior = turnsCursor;
    const known = prior?.id === id && detail?.session?.id === id
      && prior.details === details && prior.turns === detail.turns ? prior.tag : "";
    let data;
    try {
      data = await api.session(id, signal, details, known, known && prior.prefix);
    } catch (e) {
      // An older host may reject the optional query after a downgrade.
      if (!known || e.status !== 400) throw e;
    }
    if (stamp !== serial) return;
    if (known && prior === turnsCursor && prior.turns === detail?.turns && data?.session?.id === id
        && data.turns === undefined) {
      if (data.turnsUnchanged === true && data.turnsTag === known && data.lastTurn === undefined
          && (data.turnCount === undefined || data.turnCount === prior.turns.length)) {
        return { ...data, turns: prior.turns };
      }
      if (prior.prefix && data.prefixTag === prior.prefix && snapshotTag(data.turnsTag)
          && data.turnsTag !== known && data.turnsUnchanged === undefined
          && data.turnCount === prior.turns.length
          && completeLastTurn(data.lastTurn, prior.turns[prior.turns.length - 1])) {
        const turns = prior.turns.slice();
        turns[turns.length - 1] = data.lastTurn;
        return { ...data, turns };
      }
    }
    const complete = page => page?.session?.id === id && Array.isArray(page.turns)
      && page.lastTurn === undefined
      && (page.turnCount === undefined || page.turnCount === page.turns.length)
      && (page.turnsUnchanged === undefined || page.turnsUnchanged === false)
      && page.turns.every(t => typeof t?.id === "string" && t.id);
    if (known && !complete(data)) {
      turnsCursor = null;
      data = await api.session(id, signal, details);
    }
    if (!complete(data)) throw new RequestError("对话仍在同步，稍后重试。");
    return data;
  }
  // Model directories can dwarf all the live state combined. Only reuse this
  // connection's last complete list. Sessions, questions and Bots stay live.
  async function readState(signal, stamp) {
    const prior = state;
    const known = online && snapshotTag(prior.providersTag);
    let data;
    try { data = await api.state(signal, known); }
    catch (error) { if (!known || error.status !== 400) throw error; }
    if (stamp !== serial) return;
    const directory = page => ["projects", "sessions", "providers", "bots"].every(k => Array.isArray(page?.[k]));
    if (known && prior === state && data?.providersUnchanged === true && data.providersTag === known
        && directory(data) && !data.providers.length) {
      return { ...data, providers: prior.providers };
    }
    const complete = page => directory(page) &&
      (page.providersUnchanged === undefined || page.providersUnchanged === false);
    if (known && !complete(data)) data = await api.state(signal);
    if (!complete(data)) throw new RequestError("没有收到完整的设备状态，正在重新同步…");
    return data;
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
      if (storage.owner && !workOwner) {
        await api.restoreWork();
        if (stamp !== serial) return;
      }
      // A one-time pairing can finish while hidden. Keep the credential,
      // but wait for visibilitychange before reading any conversation.
      if (document.hidden) return;
      const id = route;
      pollRequest = controller();
      const signal = pollRequest?.signal;
      const current = id && session(id);
      const details = liny2() || state.orchestration === true || !current || !!current.groupID;
      const [index, thread] = await Promise.allSettled([readState(signal, stamp), id ? readSession(id, signal, details, stamp) : null]);
      if (stamp !== serial || !api.connected()) return;
      if (index.status === "rejected") throw index.reason;
      if (thread.status === "rejected") {
        if ([400, 403, 404].includes(thread.reason.status)) {
          tell(thread.reason.message);
          navigate("", true);
          return;
        }
        throw thread.reason;
      }
      // A queued banner tap may outlive its project even when every other ID
      // is reused. Don't render the replacement thread before checking both reads.
      if (id && (jumpTarget?.goalKey || finder?.jumpTarget?.goalKey)) {
        const next = byID(index.value.sessions, id);
        if (!current || !next || current.pid !== next.pid || current.pid !== thread.value?.session?.pid) {
          tell("目标所属项目已更新，请从首页重新选择。");
          navigate("", true);
          return;
        }
      }
      state = index.value;
      detail = thread.value;
      // /state can run just before /session marks this revision as read.
      // Keep a newer inbox notification if the task finished between requests.
      if (detail?.session?.unread === false && Number.isFinite(detail.session.updated)) {
        const listed = session(id);
        if (listed?.unread && sameInboxRevision(listed, detail.session)) listed.unread = false;
      }
      if (detail?.turnsUnchanged !== true) {
        // Only readSession's checked partial reply has lastTurn. Full replies
        // always rebuild, even if the server retained the same prefix tag.
        const prior = detail?.lastTurn && turnsCursor && turnIndex?.positions.size === detail.turns.length
          ? turnsCursor : null;
        turnIndex = detail ? indexTurns(detail.turns, prior && turnIndex.prefix) : null;
        const tag = snapshotTag(detail?.turnsTag);
        turnsCursor = null;
        if (tag) {
          if (prior) {
            freezeHistory(detail.lastTurn);
            Object.freeze(detail.turns);
          } else freezeHistory(detail.turns);
          const prefix = detail.turns.length > 1 ? snapshotTag(detail.prefixTag) : "";
          turnsCursor = { id, details, tag, prefix, turns: detail.turns, previousContext: prior?.rendered };
        }
      }
      loadQuestions();
      homeDigest.accept();
      settleCommands();
      settleFileActions();
      observeDeliveries();
      if (liny2()) noteGoals();
      else goalAlerts.clear();
      // Never silently change the recipient or mode under an in-progress draft.
      if (!hasTaskDraft(id) && !$("sheet").open) {
        const prefs = options.get(id);
        if (!prefs?.custom) options.delete(id);
        else prefs.targets = prefs.targets.map(t => t.botID && bot(t.botID) ? botTarget(bot(t.botID)) : t);
      }
      const first = !loaded;
      loaded = true;
      failures = 0;
      connection();
      if (first) { restorePrompt(); computerLabel(); }
      if (first && !route && activeReading && !$("sheet").open) {
        // Android has no history after a fresh WebView. Check both IDs in
        // /state before opening anything that could mark messages as read.
        const saved = activeReading;
        if (session(saved.sid)?.pid === saved.pid && saved.pid) return navigate(saved.sid);
        activeReading = null;
      }
      render();
      if (first) fitPrompt();
      if (pendingShortcut) finishShortcut();
      if (networkAvailable()) {
        const updateList = !route && queue.size && notStarted.size;
        for (const body of queue.values()) {
          if (notStarted.has(body.requestID)) deliver(body);
          else checkTask(body);
        }
        if (updateList) renderList();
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
      if (loaded) {
        const reason = e.message || "同步中断，正在恢复…";
        connection(e.transient && reason !== offlineNotice ? reason + " 连上后可查看最新进度。" : reason);
      } else if (pairing || api.connected()) {
        const pending = pendingTaskSummary();
        landing("暂时无法连接", [e.message || "请检查手机和电脑的网络。", pending, homeDigest.stamp()].filter(Boolean).join(" ").trim(), true);
      }
    } finally {
      pollRequest = null;
      syncing = false;
      clearTimeout(timer);
      if (repeat) {
        repeat = false;
        if (pairing || api.connected()) wake();
      } else if (!needsScan && !document.hidden && (pairing || api.connected())) {
        const active = turnIndex?.busy || (operations.size && [...operations.keys()].some(id => liveTurn(id) && !operations.get(id).checked))
          || state.sessions.some(s => s.running || ["active", "checking", "pausing", "retrying"].includes(s.goal?.state))
          || [...answers.keys()].some(key => questions.has(key));
        const delay = failures ? Math.min(15000, 1000 * 2 ** Math.min(failures, 4)) : pollDelay(active);
        timer = setTimeout(wake, delay);
      }
    }
  }

  let viewportWidth = 0, restingHeight = 0;
  function viewport(event) {
    repaintMatch();
    turnWindow.schedule();
    const v = window.visualViewport;
    const shell = $("shell");
    if ((!v || v.scale === 1) && window.innerHeight) {
      const height = Math.round(v?.height || window.innerHeight);
      const sheet = $("sheet");
      // Fixed dialogs use the layout viewport. iOS can pan the visible
      // viewport upward as well as shrink it when a field gains focus.
      const top = Math.max(0, v?.offsetTop || 0);
      const inset = Math.max(0, window.innerHeight - height - top);
      shell.style.height = height + "px";
      shell.style.top = (v?.pageTop || 0) + "px";
      sheet.style.setProperty?.("--keyboard-inset", inset + "px");
      sheet.style.setProperty?.("--viewport-top", top + "px");
      sheet.style.maxHeight = Math.floor(height * (height < 500 ? .96 : .87)) + "px";
      // Android adjustResize shrinks the layout and visual viewport together.
      // Compare to the height before typing only at the same window width.
      const editing = document.activeElement;
      if (viewportWidth !== window.innerWidth ||
          (editing !== $("prompt") && editing !== $("query") && editing !== $("turnQuery") &&
            !(sheet.open && editing?.matches?.("input, textarea, select")))) {
        viewportWidth = window.innerWidth;
        restingHeight = window.innerHeight;
      } else restingHeight = Math.max(restingHeight, window.innerHeight);
      const keyboard = height < restingHeight - 100;
      const compact = height < 430;
      // A keyboard makes the dock scrollable even above the compact breakpoint.
      // A floating button above its bounds would be clipped.
      const inHeader = compact || keyboard;
      if ((shell.classList.contains("compact") || shell.classList.contains("keyboard")) !== inHeader) {
        if (inHeader) $("navigation").insertBefore($("latest"), $("findTurn"));
        else $("dock").prepend($("latest"));
      }
      shell.classList.toggle("keyboard", keyboard);
      shell.classList.toggle("compact", compact);
      shell.classList.toggle("tight", height < 305);
      shell.classList.toggle("short", height < 220);
      if (sheet.open && event?.type !== "scroll") {
        const field = document.activeElement, panel = $("panel");
        if (field?.matches?.("input, textarea, select") && panel.contains(field)) {
          const box = panel.getBoundingClientRect(), rect = field.getBoundingClientRect();
          const send = field.classList.contains("ask-input") && field.nextElementSibling?.getBoundingClientRect();
          // Reveal the action together with the answer whenever both fit.
          const bottom = send && send.bottom - rect.top <= box.bottom - box.top ? send.bottom : rect.bottom;
          if (rect.top < box.top) panel.scrollTop += rect.top - box.top;
          else if (bottom > box.bottom) panel.scrollTop += Math.min(rect.top - box.top, bottom - box.bottom);
        }
      }
    }
    if (loaded && event?.type !== "scroll") {
      fitPrompt();
      if (!$("sheet").open) revealPrompt();
      if (quoteTail) revealQuoteTail();
    }
    if (route && follow) bottom();
  }
  function search(show) {
    visible($("queryField"), show);
    if (!show) $("shell").classList.toggle("list-search", false);
    $("find").setAttribute("aria-expanded", String(show));
    if (show) $("query").focus();
    else { $("query").value = ""; renderList(); }
  }
  function searchText(value) {
    // Chinese keyboards can enter full-width ASCII, including path separators.
    return value.replace(/[！-～]/g, c => String.fromCharCode(c.charCodeAt(0) - 0xfee0)).toLocaleLowerCase();
  }
  // The DOM range counts UTF-16 units in the original string. Case folding
  // can expand a character (for example, İ), shifting every following hit.
  function sourceOffset(value, foldedLength, offset, end = false) {
    if (value.length === foldedLength) return offset;
    let index = 0;
    for (const character of value) {
      if (offset <= 0) return index;
      const length = searchText(character).length;
      if (offset < length) return end ? index + character.length : index;
      index += character.length;
      offset -= length;
    }
    return value.length;
  }
  // Index an unopened member's public reply without toggling any card.
  // Plain replies need no DOM. For Markdown, use exactly the same text as
  // the visible answer so the range offsets still work after expansion.
  function memberSearchText(member) {
    if (member.answer) return member.answer.textContent;
    const source = member.reply;
    return /[\x60*#~]/.test(source) ? answerText(source).textContent : source.replace(/\r\n/g, "\n");
  }
  const isSearchBlock = block =>
    ["question", "activity", "answer", "steer-note", "crew-message", "error"].includes(block.className);

  // Mirror the searchable blocks of a simple off-screen turn. The Markdown
  // renderer defines visible text for headings, emphasis and fences. Search
  // the actual text, not a lower-fidelity concatenation or a truncated preview.
  function deferredText(t, reply) {
    const parts = [];
    const add = text => { if (text) parts.push({ text: searchText(text) }); };
    const answer = body => add(/[\x60*#~\r]/.test(body) ? answerText(body).textContent : body);
    add(t.prompt);
    if (t.assignment) add("分工 · " + t.assignment);
    add(t.activity);
    const steps = (liny2() || state.orchestration === true) && Array.isArray(t.steps) ? t.steps : [];
    if (!t.answer) for (const step of steps) if (step?.kind === "text" && step.body) answer(step.body);
    if (reply && (t.answer || !steps.length)) answer(reply);
    add(t.error);
    return parts;
  }
  function appendTurnMatches(row, turn) {
    if (!row) return;
    let item = finder.cache.get(row);
    if (!item || item.reply !== row.reply) {
      const parts = row.deferred ? deferredText(turn, row.reply) : [];
      const collect = node => parts.push({ node, text: searchText(node.textContent) });
      for (const block of row.children) {
        if (block.className === "member-card" || block.className === "ask-card") {
          for (const child of block.children) {
            const member = block.member;
            if (member && child === member.body) {
              if (member.reply) parts.push({ member, text: searchText(memberSearchText(member)) });
              // Assignment and answer are already indexed once. Details
              // explicitly opened by the user may include other messages.
              if (openCards.has(member.key)) for (const field of child.children) {
                if (field !== member.answer && field !== member.assignment && field.className !== "icon") collect(field);
              }
            } else if (!child.hidden && !["actions", "ask-head", "ask-actions"].includes(child.className)) collect(child);
          }
        } else if (isSearchBlock(block)) {
          collect(block);
        }
      }
      if (turn.files?.length) parts.push({ text: searchText(turn.files.map(file => file.path).join("\n")) });
      item = { reply: row.reply, parts };
      finder.cache.set(row, item);
    }
    // One entry per matching block, including in a long repeated code dump.
    // Resolve an occurrence's exact offset only when the user selects it.
    const { term, matches } = finder;
    item.parts.forEach((part, index) => {
      if (part.term !== term) {
        part.term = term;
        part.count = 0;
        for (let i = part.text.indexOf(term); i >= 0; i = part.text.indexOf(term, i + term.length)) part.count++;
      }
      if (!part.count) return;
      const start = matches[matches.length - 1]?.end || 0;
      matches.push({ row, part, key: part.member?.key ?? index, start, end: start + part.count });
    });
  }
  // Search may pan a wide snippet. Undo only the movement we requested,
  // keeping any horizontal scroll the reader made after the jump.
  function revealCodeColumn(pre, hit) {
    const box = pre.getBoundingClientRect();
    if (hit.left >= box.left && hit.right <= box.right) return;
    const before = pre.scrollLeft;
    pre.scrollLeft = before + hit.left - box.left - 14;
    const after = pre.scrollLeft;
    if (after === before) return;
    if (!finder.columns) finder.columns = new Map();
    const prior = finder.columns.get(pre);
    finder.columns.set(pre, { origin: prior?.after === before ? prior.origin : before, after });
  }
  function restoreCodeColumns(search) {
    if (!search.columns) return;
    for (const [pre, { origin, after }] of search.columns) {
      if (pre.isConnected !== false && pre.scrollLeft === after) pre.scrollLeft = origin;
    }
    search.columns.clear();
  }
  // Older Android WebViews have ranges but no Highlight API. Paint outside
  // the text, preserving the actual selection, copy data and Markdown nodes.
  function markRange(row, line, pre) {
    if (!line.getClientRects || !line.commonAncestorContainer || !row.contains(line.commonAncestorContainer)) return;
    const base = row.getBoundingClientRect(), clip = (pre || row).getBoundingClientRect();
    const ink = [];
    for (const rect of line.getClientRects()) {
      const left = Math.max(clip.left, rect.left), right = Math.min(clip.right, rect.right);
      if (!(rect.height > 0 && right > left)) continue;
      const dot = span("match-ink");
      dot.setAttribute("aria-hidden", "true");
      Object.assign(dot.style, { left: (left - base.left) + "px", top: (rect.top - base.top) + "px",
        width: (right - left) + "px", height: rect.height + "px" });
      ink.push(dot);
    }
    for (const dot of finder.ink || []) dot.remove();
    finder.ink = ink;
    if (ink.length) row.append(...ink);
    finder.trace = { row, line, pre };
  }
  function repaintMatch() {
    const trace = finder?.trace;
    if (!trace || trace.pending) return;
    trace.pending = true;
    requestAnimationFrame(() => {
      trace.pending = false;
      if (trace === finder?.trace) markRange(trace.row, trace.line, trace.pre);
    });
  }
  // Resolve against the current turn, not a folded search string. For a
  // multi-step reply, copy exactly the message block containing the hit.
  function matchedSource(match) {
    if (!match) return;
    const { row, part } = match, turn = liveTurn(row.rowKey);
    if (!turn || !$("turns").contains(row)) return;
    if (part.member) return ["成员回复", part.member.reply];
    const block = part.node;
    if (block?.className === "question") return ["提问", turn.prompt];
    if (block?.className === "answer") {
      const source = row.parts.find(item => item.block === block);
      if (!source) return;
      return ["回复", source.index == null ? row.reply : turn.steps[source.index].body];
    }
    if (!block && turn.files?.length) return ["路径", turn.files.map(file => file.path).join("\n")];
    if (block) return ["原文", block.textContent];
  }
  function revealMatch({ row, part, start }, scroll) {
    // A turn can span many screens. Locate the matching line without
    // modifying Markdown nodes, text selections or the streaming cursor.
    const view = $("main"), block = part.member?.answer || part.node;
    const highlight = window.CSS?.highlights && window.Highlight;
    const paint = !highlight && !!window.androidStorage && !!document.createRange;
    if (!scroll && !highlight && !paint) return;
    if (part.member?.body.hidden) return;
    const tall = row.getBoundingClientRect().height > view.clientHeight;
    // Even a one-line snippet can hide a hit beyond its horizontal viewport.
    if ((tall || highlight || paint || block?.querySelector("pre")) && document.createTreeWalker && document.createRange) {
      if (!block) return scroll && (row.querySelector(".files") || row).scrollIntoView({ block: "center" });
      let offset = part.text.indexOf(finder.term);
      for (let i = start; i < finder.index; i++) offset = part.text.indexOf(finder.term, offset + finder.term.length);
      const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        const length = searchText(node.data).length;
        if (offset < length) {
          const line = document.createRange();
          line.setStart(node, sourceOffset(node.data, length, offset));
          let last = node, units = length, stop = offset + finder.term.length;
          while (stop > units) {
            const next = walker.nextNode();
            if (!next) { stop = units; break; }
            stop -= units;
            last = next;
            units = searchText(last.data).length;
          }
          line.setEnd(last, sourceOffset(last.data, units, stop, true));
          if (highlight) window.CSS.highlights.set("liny-find", new window.Highlight(line));
          const pre = node.parentElement.closest("pre");
          if (!scroll) {
            if (paint) markRange(row, line, pre);
            return;
          }
          const hit = line.getClientRects()[0] || line.getBoundingClientRect();
          if (!hit.height) break;
          if (pre) revealCodeColumn(pre, hit);
          if (paint) markRange(row, line, pre);
          if (!tall) return row.scrollIntoView({ block: "start", inline: "nearest" });
          view.scrollTop += hit.top - view.getBoundingClientRect().top - view.clientHeight / 3;
          return;
        }
        offset -= length;
      }
      return scroll && block.scrollIntoView({ block: "start", inline: "nearest" });
    }
    if (scroll) row.scrollIntoView({ block: "start", inline: "nearest" });
  }
  function clearMatchEffects(nextMember) {
    window.CSS?.highlights?.delete("liny-find");
    for (const dot of finder.ink || []) dot.remove();
    finder.ink = finder.trace = null;
    if (finder.temporary && finder.temporary !== nextMember) {
      finder.temporary.expand(false);
      finder.temporary = null;
    }
  }
  function renderTurnSearchStatus() {
    const { term, matches, index } = finder;
    const scope = online ? "已加载内容" : "上次同步";
    const empty = !detail ? (online ? "读取中" : "待同步") : !detail.turns.length ? "暂无消息" : "无匹配";
    text("turnScope", term && detail ? scope : "");
    const count = matches[matches.length - 1]?.end || 0;
    text("turnCount", !term ? "" : count ? (index + 1) + "/" + count : empty);
  }
  function selectMatch(index, scroll = true) {
    const { matches, current, term } = finder;
    const count = matches[matches.length - 1]?.end || 0;
    finder.index = count ? (index + count) % count : -1;
    let low = 0, high = matches.length;
    while (low < high) {
      const mid = (low + high) >> 1;
      if (matches[mid].end <= finder.index) low = mid + 1;
      else high = mid;
    }
    const active = matches[low], next = turnWindow.show(active?.row);
    const unchanged = !scroll && active?.part === finder.active?.part;
    finder.active = active;
    const source = matchedSource(active);
    visible($("turnCopy"), !!source?.[1]);
    if (source) {
      text("turnCopy", "复制" + source[0]);
      $("turnCopy").setAttribute("aria-label", "复制命中的" + source[0]);
    }
    if (current !== next) {
      current?.classList.toggle("find-current", false);
      next?.classList.toggle("find-current", true);
      finder.current = next;
    }
    renderTurnSearchStatus();
    $("turnPrevious").disabled = $("turnNext").disabled = !count;
    if (unchanged) return;
    const member = active?.part.member;
    const reopening = member && finder.temporary?.key === member.key;
    clearMatchEffects(member);
    if (member?.body.hidden && (scroll || reopening)) {
      member.expand(true);
      finder.temporary = member;
    }
    if (active) revealMatch(active, scroll);
    turnWindow.schedule();
  }
  function keepMatch() {
    const { matches, index, active } = finder;
    if (!active) return selectMatch(0);
    const same = matches.find(m => m.row.rowKey === active.row.rowKey && m.key === active.key);
    if (same) return selectMatch(Math.min(same.start + index - active.start, same.end - 1), false);
    const count = matches[matches.length - 1]?.end || 0;
    selectMatch(Math.min(index, count - 1));
  }
  function refreshLastMatch(row, turn) {
    const { matches, current, index } = finder;
    while (matches.length && matches[matches.length - 1].row.rowKey === turn.id) matches.pop();
    appendTurnMatches(row, turn);
    if (current && current.rowKey !== turn.id) selectMatch(index, false);
    else keepMatch();
  }
  function refreshMatches(reset = false) {
    const { term } = finder;
    const rows = $("turns").children;
    finder.matches = [];
    if (term && detail) detail.turns.forEach((turn, i) => appendTurnMatches(rows[i], turn));
    // Sync may replace or reorder rows. Keep the same turn without moving a
    // reader who has scrolled within a long answer.
    if (reset) selectMatch(0);
    else keepMatch();
  }
  function readTurnQuery(event) {
    if (!finder || finder.composing || event.isComposing) return;
    const term = searchText($("turnQuery").value.trim());
    if (term === finder.term) return;
    finder.term = term;
    refreshMatches(true);
    if (!term) {
      const view = $("main");
      restoreCodeColumns(finder);
      view.scrollTop = finder.follow ? view.scrollHeight : finder.top;
      restorePosition(finder.position);
    }
  }
  function openTurnSearch() {
    if (!route || finder) return;
    setPromptExpanded(false);
    finder = { term: "", cache: new WeakMap(), matches: [], index: -1,
      follow, jumpTarget, top: $("main").scrollTop, position: readingPosition(true) };
    // A source link may still be loading. Resume its jump only when restoring this view.
    jumpTarget = null;
    follow = false;
    visible($("latest"), false);
    $("shell").classList.toggle("finding", true);
    $("findTurn").setAttribute("aria-expanded", "true");
    $("back").setAttribute("aria-label", "关闭查找");
    visible($("turnSearch"), true);
    selectMatch(0);
    $("turnQuery").focus();
  }
  function closeTurnSearch(restore = true) {
    if (!finder) return;
    const origin = finder;
    clearMatchEffects();
    finder = null;
    origin.current?.classList.toggle("find-current", false);
    $("turnQuery").blur();
    $("turnQuery").value = "";
    text("turnScope", "");
    text("turnCount", "");
    visible($("turnCopy"), false);
    visible($("turnSearch"), false);
    $("shell").classList.toggle("finding", false);
    $("findTurn").setAttribute("aria-expanded", "false");
    updateBackLabel();
    if (!restore) return;
    restoreCodeColumns(origin);
    $("findTurn").focus({ preventScroll: true });
    fitPrompt();
    if (origin.jumpTarget) {
      jumpTarget = origin.jumpTarget;
      follow = origin.follow;
      return finishTurnScroll();
    }
    if (origin.follow) bottom();
    else {
      $("main").scrollTop = origin.top;
      restorePosition(origin.position, true);
      visible($("latest"), true);
    }
  }
  function start() {
    document.querySelectorAll("[data-icon]").forEach(node => node.append(icon(node.dataset.icon)));
    if (!storage.owner && !pairing && api.connected()) loadWork();
    updateBackLabel();
    $("deliveries").addEventListener("click", deliveryPanel);
    draftImages = window.androidImages?.({
      $, el, button, route: () => route, directory: () => state, config, queue, options, extras,
      provider, saveWork, retiredImages, renderComposer: () => { renderComposer(); renderDraftShortcut(); }, requestID, tell, openPanel, active: () => loaded
    });
    $("connection").addEventListener("click", devicePanel);
    for (const id of ["computers", "otherComputers"]) $(id).addEventListener("click", () => computerPanel());
    $("retry").addEventListener("click", wake);
    $("pairRetry").addEventListener("click", wake);
    $("digestAll").addEventListener("click", homeDigest.toggle);
    window.addEventListener("pagehide", homeDigest.checkpoint);
    $("toggleQuestions").addEventListener("click", () => {
      const show = $("questions").hidden;
      visible($("questions"), show);
      $("toggleQuestions").setAttribute("aria-expanded", String(show));
    });
    $("recent").addEventListener("click", () => { onlyRunning = false; renderList(); });
    $("running").addEventListener("click", () => { onlyRunning = true; renderList(); });
    $("find").addEventListener("click", () => search($("queryField").hidden));
    $("clear").addEventListener("click", () => search(false));
    // Opening the composer while a list filter is applied must leave the
    // draft visible. Reserve the space for results only during filter input.
    $("query").addEventListener("focus", () => $("shell").classList.toggle("list-search", !route));
    $("query").addEventListener("blur", () => $("shell").classList.toggle("list-search", false));
    $("query").addEventListener("input", renderList);
    $("findTurn").addEventListener("click", () => finder ? closeTurnSearch() : openTurnSearch());
    $("turnCopy").addEventListener("click", () => {
      const source = matchedSource(finder?.active);
      if (source?.[1]) return copy(source[1]);
    });
    $("turnClose").addEventListener("click", () => closeTurnSearch());
    $("turnPrevious").addEventListener("click", () => selectMatch(finder.index - 1));
    $("turnNext").addEventListener("click", () => selectMatch(finder.index + 1));
    $("turnQuery").addEventListener("compositionstart", () => { if (finder) finder.composing = true; });
    $("turnQuery").addEventListener("compositionend", event => {
      if (finder) finder.composing = false;
      readTurnQuery(event);
    });
    $("turnQuery").addEventListener("input", readTurnQuery);
    $("turnQuery").addEventListener("keydown", event => {
      if (!finder || finder.composing || event.isComposing || event.keyCode === 229) return;
      if (event.key === "Enter") {
        event.preventDefault();
        selectMatch(finder.index + (event.shiftKey ? -1 : 1));
      } else if (event.key === "Escape") {
        event.preventDefault();
        closeTurnSearch();
      }
    });
    $("presets").addEventListener("click", presetPanel);
    $("parallel").addEventListener("click", agentsPanel);
    $("target").addEventListener("click", destinationPanel);
    $("settings").addEventListener("click", settingsPanel);
    $("project").addEventListener("click", projectPanel);
    $("promptOption").addEventListener("click", promptPanel);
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
      if (event.key === "Escape" && promptExpanded && !$("sheet").open && !finder &&
          !promptComposing && !event.isComposing && event.keyCode !== 229) {
        event.preventDefault();
        setPromptExpanded(false);
        return;
      }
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
    for (const id of ["resumeDrafts", "offlineDrafts"]) $(id).addEventListener("click", () => {
      const items = localDrafts();
      if (items.length === 1) resumeDraft(items[0].id, false);
      else if (items.length) draftPicker();
    });
    $("compose").addEventListener("click", () => {
      const prior = config();
      if (prior && !staleTarget(prior) && !hasTaskDraft("")) {
        const copy = { ...prior, custom: true, targets: prior.targets.map(t => ({ ...t })) };
        delete copy.imageRefs;
        clearDraftChoices(copy, true);
        options.set("", copy);
        saveWork();
      }
      navigate("", true);
      $("prompt").focus();
    });
    window.addEventListener("liny-exploration", turnWindow.accessibilityChanged);
    $("main").addEventListener("scroll", () => {
      if (!route || !detail) return;
      if (finder) return turnWindow.schedule();
      const view = $("main");
      follow = atThreadEnd(view);
      turnWindow.schedule();
      visible($("latest"), !follow);
      clearTimeout(readingTimer);
      if (!follow || readingMarks.has(route)) readingTimer = setTimeout(rememberReading, 280);
    }, { passive: true });
    // Native horizontal scrolling also signals reading intent at the bottom.
    // Observe the nested scroller without cancelling touch or selection.
    $("turns").addEventListener("scroll", ({ target }) => {
      if (target === finder?.trace?.pre) repaintMatch();
      if (follow && target.scrollLeft && target.matches?.(".snippet pre")) pauseTurnFollow();
    }, { capture: true, passive: true });
    $("latest").addEventListener("click", () => { bottom(); rememberReading(); });
    $("expandPrompt").addEventListener("mousedown", event => {
      if (document.activeElement === $("prompt")) event.preventDefault();
    });
    $("expandPrompt").addEventListener("click", () => setPromptExpanded(!promptExpanded));
    $("prompt").addEventListener("focus", revealPrompt);
    $("prompt").addEventListener("compositionstart", () => { promptComposing = true; });
    const endComposition = () => {
      promptComposing = false;
      if (storage.stageDraft) finishPrompt();
    };
    $("prompt").addEventListener("compositionend", endComposition);
    $("prompt").addEventListener("blur", endComposition);
    for (const event of ["pointerdown", "wheel", "input", "blur"]) {
      $("prompt").addEventListener(event, () => { quoteTail = null; });
    }
    $("prompt").addEventListener("input", capturePrompt);
    if (storage.stageDraft) {
      window.androidFlushDraft = flushDraft;
      window.addEventListener("blur", flushDraft);
    }
    $("prompt").addEventListener("keydown", event => {
      if (event.key === "Enter" && !promptComposing && !event.isComposing && (event.metaKey || event.ctrlKey)) submit(event);
    });
    $("composer").addEventListener("submit", submit);
    window.addEventListener("popstate", event => {
      if (api.connected()) {
        const samePairing = !event.state?.owner || event.state.owner === workOwner;
        navigate(samePairing ? event.state?.sid || "" : "", true, true);
      }
    });
    window.addEventListener("online", () => {
      if (window.androidStorage) androidNetwork = window.navigator?.onLine === false;
      api.resume();
    });
    function offline() {
      if (!loaded && !window.androidStorage) return;
      androidNetwork = false;
      resetReceiptLookups();
      serial++;
      pollRequest?.abort();
      if (!loaded) {
        landing("暂时无法连接", [offlineNotice, pendingTaskSummary(), homeDigest.stamp()].filter(Boolean).join(" "), true);
        return;
      }
      homeDigest.checkpoint();
      connection(offlineNotice);
    }
    window.addEventListener("offline", offline);
    if (window.androidStorage) window.addEventListener("liny-network", event => {
      if (!event.detail) return offline();
      androidNetwork = true;
      resetReceiptLookups();
      if (loaded && online) connection("网络已切换，正在重新连接电脑。");
      // Wi-Fi -> cellular may be a continuous "online" transition. A
      // response from the old read must not replace the new snapshot.
      if (syncing) {
        serial++;
        pollRequest?.abort();
      }
      wake();
    });
    window.addEventListener("pageshow", event => {
      if (event.persisted) { viewport(); api.resume(); }
    });
    window.addEventListener("pagehide", () => { flushDraft(); rememberReading(); });
    document.addEventListener("visibilitychange", () => {
      if (!document.hidden) return window.androidTakeShortcut?.() || api.resume();
      clearTimeout(timer);
      resetReceiptLookups();
      flushDraft();
      rememberReading();
      homeDigest.checkpoint();
      // WebView may deliver a suspended poll after resume, before the next
      // index arrives. Discard it without interrupting pairing or submissions.
      if (syncing && !pairing) {
        serial++;
        pollRequest?.abort();
      }
    });
    window.addEventListener("resize", viewport);
    window.visualViewport?.addEventListener("resize", viewport);
    window.visualViewport?.addEventListener("scroll", viewport);
    viewport();
    if (window.androidStorage) {
      window.androidShortcut = androidShortcut;
      window.androidTakeShortcut = () => androidShortcut(window.LinyPhone?.takeShortcut?.());
      document.addEventListener("pointerdown", () => { pendingShortcut = null; }, true);
      if (window.androidTakeShortcut()) return;
    }
    wake();
  }

  start();
})();
