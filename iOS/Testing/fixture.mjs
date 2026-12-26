// node iOS/Testing/fixture.mjs — loopback-only iPhone simulator peer.
// Synthetic credentials, projects and actions. A repeated pairing always starts
// a fresh workspace, while relaunching with the same token preserves its state.
import { createCipheriv, createDecipheriv, createHash, randomBytes } from "node:crypto";
import { once } from "node:events";
import { fileURLToPath } from "node:url";
import { relay } from "../../Relay/server.mjs";

const hash = bytes => createHash("sha256").update(bytes).digest("hex");
const id = () => randomBytes(16).toString("hex");
const pairing = Buffer.alloc(32, 17);
export const code = pairing.toString("base64url");
// A second synthetic pairing opts into 2.0, keeping the legacy test device unchanged.
const pairing2 = Buffer.alloc(32, 18);
export const code2 = pairing2.toString("base64url");

function open(key, { id, channel, packet }) {
  const bytes = Buffer.from(packet, "base64url");
  const reader = createDecipheriv("aes-256-gcm", key, bytes.subarray(0, 12));
  reader.setAAD(Buffer.from(["minicode1", "in", channel, id].join("|")));
  reader.setAuthTag(bytes.subarray(-16));
  return JSON.parse(Buffer.concat([reader.update(bytes.subarray(12, -16)), reader.final()]).toString());
}

function seal(key, { id, channel }, value) {
  const iv = randomBytes(12);
  const writer = createCipheriv("aes-256-gcm", key, iv);
  writer.setAAD(Buffer.from(["minicode1", "out", channel, id].join("|")));
  const body = writer.update(JSON.stringify(value));
  const packet = Buffer.concat([iv, body, writer.final(), writer.getAuthTag()]).toString("base64url");
  return { id, channel, packet };
}

const projects = ["随手记", "光影相册", "慢跑周报", "山野路线与离线地图"].map(name => ({ id: id(), name }));
const providers = [
  ["claude", "Claude", ["Sonnet", "Opus"]],
  ["codex", "Codex", ["GPT-5", "GPT-5 mini"]],
  ["agy", "Antigravity", ["Gemini Pro", "Gemini Flash"]],
  ["grok", "Grok Build", []],
].map(([id, title, names]) => ({
  id, title, available: names.length > 0, message: names.length ? "已连接" : "尚未登录", version: "",
  models: names.map(title => ({ title, id: title.toLowerCase().replaceAll(" ", "-"), efforts: ["low", "medium", "high"] })),
  defaultModel: names[0]?.toLowerCase().replaceAll(" ", "-") ?? "",
}));
const bots = [{ id: id(), name: "代码审查", provider: "codex", model: "gpt-5", mode: "ask", effort: "high", auto: false }];
// The app sees only the display catalog. The simulated Mac owns all dispatch settings.
const reviewTeam = [
  { provider: "claude", model: "sonnet", assignment: "排查图片缓存问题。", answer: "缩略图可以复用同一份缓存。" },
  { provider: "agy", model: "gemini-pro", assignment: "检查相册浏览体验。", answer: "滚动时应保留当前位置。" },
  { provider: "codex", model: "gpt-5", assignment: "汇总评审意见。", answer: "已汇总两份评审意见，建议复用缓存并保留滚动位置。" },
];
const reviewPreset = {
  id: "review-synthesis", name: "并行评审与汇总", revision: hash(JSON.stringify(reviewTeam)), flow: "synthesis",
  summary: "并行后汇总 · Claude、Antigravity → Codex",
  members: reviewTeam.map(({ provider, model, assignment }) => {
    const agent = providers.find(p => p.id === provider);
    return [agent.title, "问答", agent.models.find(m => m.id === model).title, assignment].join(" · ");
  }),
};
const competitionTeam = [
  { provider: "codex", model: "gpt-5", assignment: "调整内边距", answer: "第一份方案调整了搜索栏内边距。" },
  { provider: "claude", model: "sonnet", assignment: "调整容器布局", answer: "第二份方案调整了搜索栏容器布局。" },
];
const verificationCommand = "swift test --filter SearchBarTests";
const competitionPreset = {
  id: "search-competition", name: "搜索栏方案竞赛", flow: "competition", verificationCommand,
  revision: hash(JSON.stringify([competitionTeam, verificationCommand])),
  summary: "方案竞赛 · Codex、Claude", members: ["Codex · GPT-5 · 调整内边距", "Claude · Sonnet · 调整容器布局"],
};
const presets = [reviewPreset, competitionPreset];
const patch = `--- a/SearchBar.swift
+++ b/SearchBar.swift
@@ -7,5 +7,5 @@
     var body: some View {
         TextField("搜索笔记", text: $query)
-        .padding(.horizontal, 8)
+        .padding(.horizontal, 16)
     }
 }
`;

// Archived replies exercise the same raw Markdown as a newly delivered answer.
const exportReport = `已导出 **120 张照片**，全部通过校验。

| 检查项 | 结果 |
|---|---|
| 原始照片 | 120 张 |
| 已导出 | **120 张** |
| 输出格式 | JPEG |
| 文件总大小 | 286 MB |
| 拍摄时间和地点 | 已保留 |
| 缩略图完整性校验 | 通过 |

照片已保存到 \`Exports\`，原图保持不变。`;

const runningReport = `## 近两周里程

周次 | 周一 | 周二 | 周三 | 周四 | 周五 | 周六 | 周日
---|---:|---:|---:|---:|---:|---:|---:
上周 | 3.2 km | 休息 | 5.1 km | 休息 | 4.8 km | 休息 | 8.4 km
本周 | 3.6 km | 休息 | 5.3 km | 休息 | 5.2 km | 休息 | 10.2 km

> 本周共 **24.3 km**，比上周多 2.8 km。`;

function member(target, auto) {
  if (target.botID) {
    const bot = bots.find(b => b.id === target.botID);
    if (!bot) throw Error("这个 Bot 已被移除。");
    const { id, name, ...options } = bot;
    if (typeof target.auto === "boolean") {
      if (Object.keys(options).some(key => target[key] !== options[key])) {
        throw Error("Bot 配置已变更，请刷新后再发送。");
      }
    } else options.auto = auto;
    return { ...options, botID: id };
  }
  const { provider, mode = "agent", model = "", effort = "" } = target;
  const agent = providers.find(p => p.id === provider);
  if (!agent?.available || !["agent", "edit", "ask"].includes(mode)) throw Error("请重新选择智能体。");
  if (model && !agent.models.some(m => m.id === model)) throw Error("此模型不在当前列表里，请重新选择。");
  return { provider, mode, model, effort, botID: "", auto };
}

function turn(options, prompt, answer, extra = {}) {
  const { provider, model, botID } = options;
  return {
    id: id(), provider, model, botName: bots.find(b => b.id === botID)?.name ?? "",
    prompt, answer, status: "已完成", phase: "done", localOp: "", running: false,
    canCancel: false, canApply: false, canUndo: false, error: "", activity: "",
    files: [], groupID: "", assignment: "", ...extra,
  };
}

function stage(flow, index, count) {
  if (flow === "competition") return "方案 " + (index + 1);
  if (flow === "relay") return `第 ${index + 1} 步`;
  if (flow !== "parallel" && index === count - 1) return "汇总";
  if (flow === "review") return index === 0 ? "执行" : "复核";
  return "并行";
}

function steer(row, text, messageID) {
  row.steps ??= [{ id: id(), kind: "text", body: row.answer }];
  row.steps.push({ id: messageID, kind: "steer", state: "sent", body: text });
}

function hosted(guests, prompt) {
  const answer = "## 缓存检查\n\n建议**复用已解码的缩略图**，滚动时保留当前位置。\n\n```swift\nlet preview = cache[key]\n```";
  const steps = guests.map((guest, index) => {
    const { model, provider } = member(guest, false);
    const busy = index === 1;
    return {
      kind: "subagent", id: id(), name: model, provider, body: guest.assignment?.trim() || prompt,
      state: busy ? "busy" : "ok", canStop: busy, detail: busy ? "" : "缩略图只需解码一次，后续可直接读取缓存。",
    };
  });
  steps.push({ id: id(), kind: "text", body: answer });
  return { answer, steps, ...(guests.length > 1 && {
    phase: "run", status: "协作中", running: true, canCancel: true, activity: "等待成员答复",
  }) };
}

function workspace(liny2 = false) {
  const controls = new Map();
  const threads = new Map();
  const receipts = new Map();
  const answers = new Map();
  const queued = new Map();
  function append(pid, sid, title, options, row, age = 0) {
    const session = threads.get(sid)?.session ?? { id: sid, pid, title, groupID: row.groupID };
    const turns = threads.get(sid)?.turns ?? [];
    Object.assign(session, options, { updated: Date.now() / 1000 - age, unread: !row.running });
    turns.push(row);
    threads.set(sid, { session, turns });
  }
  const edit = member({ provider: "codex", model: "gpt-5", mode: "edit" }, false);
  const dev = member({ provider: "claude", model: "sonnet" }, true);
  const review = member({ botID: bots[0].id }, false);
  const ask = member({ provider: "agy", model: "gemini-pro", mode: "ask" }, false);
  const selected = id();
  append(projects[0].id, selected, "调整搜索栏间距", edit, turn(edit,
    "把搜索栏左右的留白加大，和下面的笔记列表对齐。", "已将两侧间距从 8 点调整为 16 点，搜索栏现在与列表左侧对齐。",
    { files: [{ path: "SearchBar.swift", plus: 1, minus: 1 }], canApply: true, status: "待合并" }), 70);
  append(projects[1].id, id(), "检查图片缓存", dev, turn(dev,
    "相册来回滑动会卡，帮我看看缩略图有没有重复解码。", "正在对比首次加载与再次打开相册的内存占用。",
    { running: true, canCancel: true, status: "Claude 正在工作", phase: "run", activity: "读取 ImageCache.swift",
      steerTarget: { provider: dev.provider, model: dev.model, botID: "" } }), 240);
  append(projects[0].id, id(), "审查离线同步逻辑", review, turn(review,
    "检查断网后同时在两台设备编辑一条笔记的情况。", "两端都改了标题时，较晚同步的设备会覆盖另一端的修改。建议在写入前对比版本号，并保留冲突副本。"), 3300);
  append("scratch", id(), "整理插画配色", ask, turn(ask,
    "海边的日落适合什么样的配色？", "试试灰蓝色的海面，把暖橙色留给落日和水面反光。天空靠近地平线的地方可以用淡粉色过渡。"), 7400);
  append(projects[1].id, id(), "核对照片导出结果", dev, turn(dev,
    "帮我核对这批照片的导出结果。", exportReport), 86500);

  const done = id();
  append(projects[0].id, done, "导出带标签的笔记", ask, turn(ask,
    "保留笔记标签，导出为 Markdown。", "每篇笔记的标签已经放在文档开头。"), 9800);
  threads.get(done).session.unread = false;
  const weekly = id();
  append(projects[2].id, weekly, "按周汇总跑步里程", edit, turn(edit,
    "按周一到周日列出最近两周每天的跑步里程。", runningReport), 13500);
  threads.get(weekly).session.unread = false;

  const activeTurn = thread => thread?.turns.find(t => t.running && t.phase !== "queued");
  function questions(thread, row) {
    const card = row.approval ?? row.clarification;
    if (!card) return [];
    const { id: sid, pid, groupID } = thread.session;
    return [{ ...card, jid: row.id, sid, pid, groupID,
      kind: row.approval ? "approval" : "clarification", acceptsText: !row.approval,
      member: row.botName || providers.find(p => p.id === row.provider).title,
      project: projects.find(p => p.id === pid)?.name ?? "自由对话" }];
  }
  function summary(thread) {
    const { session, turns } = thread;
    const active = activeTurn(thread) ?? turns.find(t => t.running);
    const review = turns.findLast(t => t.status === "待合并" && t.canApply);
    const attention = active?.approval ? active : turns.find(t => t.clarification) ?? review;
    return { ...session, goal: turns.findLast(t => t.goal)?.goal,
      activeID: active?.id ?? "", running: !!active, status: (active ?? turns.at(-1)).status,
      attentionID: attention?.id ?? "", attentionReason: attention?.status ?? "" };
  }

  // Read the original group attempts without marking sibling sessions as read.
  function overview({ groupID, pid }) {
    if (!groupID) return;
    const rows = [...threads.values()].filter(t => t.session.pid === pid && t.session.groupID === groupID)
      .map(({ session, turns }) => ({ sid: session.id, row: turns.findLast(r => r.groupID === groupID) }));
    const members = rows.map(({ sid, row }, index) => ({
      sid, id: row.id, model: row.model, stage: row.stage, status: row.status,
      name: row.botName || providers.find(p => p.id === row.provider).title,
      running: row.running, delivered: row.phase === "done", assignment: row.assignment, preview: row.answer,
      verification: row.verification,
      attempts: 1, timing: `启动前 1 秒   启动后 ${index + 4} 秒`,
      usage: `输入 ${120 + index * 10} · 输出 ${48 + index * 2}\n缓存读 16 · 缓存写 0`,
    }));
    const flow = rows[0].row.flow;
    const comparison = flow === "competition" ?
      { recommendedID: members[0].id, passed: 1, explanation: "唯一通过验收且提交改动的方案。" } : {};
    return { id: groupID, flow, members, ...comparison };
  }

  function send({ requestID, pid, sid, prompt, targets, auto = true, teamPreset, teamFlow, collaborators, steerTo }, advanced) {
    if (receipts.has(requestID)) return receipts.get(requestID);
    const usingPreset = teamPreset !== undefined;
    if (!/^[a-f0-9]{32}$/.test(requestID) || !prompt?.trim() || !Array.isArray(targets) ||
        (usingPreset ? targets.length || sid !== "" || auto !== false : !targets.length) ||
        (sid && (targets.length !== 1 || threads.get(sid)?.session.pid !== pid))) {
      throw Error("请检查项目和任务内容。");
    }
    if (pid !== "scratch" && !projects.some(p => p.id === pid)) throw Error("找不到指定项目，请在 Mac 上打开。");
    const preset = presets.find(p => p.id === teamPreset?.id);
    if (usingPreset && (!preset || teamPreset.revision !== preset.revision ||
        Object.keys(teamPreset).length !== 2)) {
      throw Error("分工模板已变更，请刷新后再发送。");
    }
    const kinds = [teamFlow, collaborators, steerTo].filter(v => v !== undefined).length;
    if (kinds !== Number(advanced) || (advanced && usingPreset) ||
        targets.some(t => t.assignment !== undefined && (!teamFlow || typeof t.assignment !== "string")) ||
        (teamFlow !== undefined && (sid || !["parallel", "synthesis", "relay", "review"].includes(teamFlow)
          || targets.length < (teamFlow === "review" ? 3 : 2))) ||
        (collaborators !== undefined && (targets.length !== 1 || !Array.isArray(collaborators)
          || !collaborators.length || collaborators.some(g => g.botID))) ||
        (steerTo !== undefined && (!sid || !steerTo))) throw Error("请检查分工、协作成员和引导目标。");
    const competing = preset?.flow === "competition";
    const roster = competing ? competitionTeam : reviewTeam;
    const members = usingPreset
      ? roster.map(t => member({ ...t, mode: competing ? "edit" : "ask" }, false))
      : targets.map(t => member(t, auto));
    const active = activeTurn(threads.get(sid));
    const matches = active?.steerTarget && ["provider", "model", "botID"]
      .every(k => active.steerTarget[k] === members[0][k]);
    if (steerTo) {
      if (!matches || active.id !== steerTo) throw Error("原任务已无法接收这条引导。");
      const messageID = id();
      steer(active, prompt, messageID);
      const receipt = { sids: [sid], jids: [messageID] };
      receipts.set(requestID, receipt);
      return receipt;
    }
    const flow = usingPreset ? preset.flow : teamFlow ?? "parallel";
    const groupID = members.length > 1 ? id() : "";
    const receipt = { sids: [], jids: [] };
    for (const [index, options] of members.entries()) {
      const key = sid || id();
      const role = usingPreset ? roster[index] : targets[index];
      const answer = usingPreset ? role.answer : sid ? "已收到补充说明，继续处理这段对话。" : "已收到任务，正在本机联调环境中验证。";
      let row = turn(options, prompt, answer, { groupID, assignment: role.assignment?.trim() ?? "" });
      if (groupID) {
        row.flow = flow;
        row.stage = stage(flow, index, members.length);
        if (competing) {
          row.files = [{ path: "SearchBar.swift", plus: 1, minus: 1 }];
          row.canApply = true;
          row.status = "待合并";
          row.verification = { id: id(), state: index ? "failed" : "passed", exitCode: index ? 1 : 0,
            command: verificationCommand, source: hash(row.id), host: "演示 Mac", started: 120, ended: 121,
            output: index ? "SearchBarTests failed" : "SearchBarTests passed" };
        }
      } else if (collaborators) {
        Object.assign(row, hosted(collaborators, prompt));
      } else if (prompt === "Request clarification") {
        Object.assign(row, { answer: "请确认导出格式。", status: "等你回答",
          clarification: { id: "format:1", title: "笔记要导出为什么格式？", detail: "整理并导出笔记",
            choices: [{ id: "markdown", label: "Markdown" }] } });
      } else if (prompt === "Request approval") {
        Object.assign(row, { answer: "", phase: "run", running: true, status: "请在 Mac 上批准", canCancel: true,
          approval: { id: id(), title: "运行项目测试", detail: "执行 swift test",
            choices: [{ id: "accept", label: "允许一次" }, { id: "decline", label: "拒绝" }] } });
      }
      if (active) {
        queued.set(row.id, row);
        row = turn(options, prompt, "", { id: row.id, running: true, phase: "queued", status: "等待上一轮完成",
          canCancel: true, promoteTo: matches && !collaborators ? active.id : undefined });
      }
      append(pid, key, [...prompt.trim()].slice(0, 32).join(""), options, row);
      receipt.sids.push(key);
      receipt.jids.push(row.id);
    }
    receipts.set(requestID, receipt);
    return receipt;
  }

  function referenceSnapshot({ sid, kind, jid }) {
    const source = threads.get(sid);
    const last = source?.turns.findLast(t => !t.running && (!jid || jid === t.id));
    if (!last || !["session", "reply"].includes(kind) || (kind === "reply" && !jid)) {
      throw Error("引用来源已失效。");
    }
    const rows = source.turns.slice(0, source.turns.indexOf(last) + 1).filter(t => !t.running);
    const excerpt = kind === "reply" ? last.answer : rows.map(t => t.prompt + "\n" + t.answer).join("\n\n");
    return { sid, kind, jid: last.id, title: source.session.title, excerpt };
  }

  // Exercise the same /work route as the app. The fixture never executes a command.
  function work(body) {
    const { requestID, targets, pid, sid, goalCommand, sessionRefs } = body;
    if (!liny2) throw Error("当前设备不支持目标和引用。");
    if (receipts.has(requestID)) return receipts.get(requestID);
    const hasGoal = goalCommand !== undefined;
    if (targets?.length !== 1 || body.teamPreset || body.teamFlow || body.steerTo || body.collaborators ||
        (!hasGoal && !sessionRefs) || activeTurn(threads.get(sid)) ||
        (hasGoal && (pid === "scratch" || targets[0].mode === "ask" ||
          typeof goalCommand !== "string" || !goalCommand.trim())) ||
        (sessionRefs !== undefined && (!Array.isArray(sessionRefs) || !sessionRefs.length))) {
      throw Error("请检查目标和引用设置。");
    }
    const refs = sessionRefs?.map(referenceSnapshot);
    const receipt = send(body, false);
    const thread = threads.get(receipt.sids[0]);
    const row = thread.turns.at(-1);
    if (refs) {
      row.sessionRefs = refs;
      row.answer = "已按发送时保存的引用继续处理。";
    }
    if (hasGoal) {
      thread.session.unread = false;
      Object.assign(row, {
        answer: "", status: "正在推进", phase: "run", running: true, canCancel: true,
        goal: { id: row.id, objective: row.prompt, command: goalCommand, state: "active", round: 1,
          detail: "正在检查第一轮改动。" },
      });
    }
    return receipt;
  }

  return function handle({ method, path, body }) {
    const { pathname, searchParams } = new URL(path, "http://127.0.0.1");
    const getTurn = id => {
      const item = [...threads.values()].flatMap(t => t.turns).find(row => row.id === id);
      if (!item) throw Error("找不到这项任务。");
      return item;
    };
    switch (method + " " + pathname) {
      case "GET /state": {
        const sessions = [...threads.values()].map(summary).sort((a, b) => b.updated - a.updated);
        return { sessions, selected, projects, providers, bots, orchestration: true, liny2: liny2 || undefined,
          questions: [...threads.values()].flatMap(t => t.turns.flatMap(r => questions(t, r))),
          teamPresets: presets, revision: Date.now() };
      }
      case "GET /sources":
      case "GET /session": {
        const source = pathname === "/sources";
        if (source && !liny2) throw Error("当前设备不支持引用。");
        const thread = threads.get(searchParams.get("id"));
        if (!thread) throw Error("这段对话已归档或不存在。");
        if (!source) thread.session.unread = false;
        const details = source || searchParams.get("details") === "1";
        const turns = thread.turns.map(({ flow, steps, steerTarget, promoteTo, approval, stage, clarification, ...row }) => {
          if (!details) return row;
          return { ...row, answer: steps ? "" : row.answer, steps, steerTarget, promoteTo, approval, stage,
            teamFlow: flow, questions: questions(thread, { ...row, approval, clarification }) };
        });
        const rounds = turns.filter(t => t.goal);
        const journal = details && rounds.length ? {
          summary: rounds.at(-1).goal.state === "passed" ? "保留第一轮成果，第二轮验收通过。" : "正在推进首轮改动。",
          sources: rounds.map(t => t.id),
        } : undefined;
        return { session: summary(thread), turns, journal, team: details ? overview(thread.session) : undefined };
      }
      case "GET /diff": {
        const row = getTurn(searchParams.get("id"));
        if (!row.files.some(f => f.path === searchParams.get("path"))) throw Error("此文件不在本轮变更里。");
        return { text: patch };
      }
      case "POST /work": return work(body);
      case "POST /send": return send(body, false);
      case "POST /compose": return send(body, true);
      case "POST /answer": {
        const { jid, id: qid, requestID, choice, answer, dismiss } = body;
        const keys = ["choice", "answer", "dismiss"].filter(key => Object.hasOwn(body, key));
        if (!/^[a-f0-9]{32}$/.test(requestID) || keys.length !== 1 || Object.keys(body).length !== 4) {
          throw Error("请检查问题和答复。");
        }
        const intent = JSON.stringify([jid, qid, keys[0], body[keys[0]]]);
        if (answers.has(requestID)) {
          if (intent !== answers.get(requestID)) throw Error("答复与原请求不符。");
          return { ok: true };
        }
        const row = getTurn(jid);
        const thread = [...threads.values()].find(t => t.turns.includes(row));
        const question = questions(thread, row).find(q => q.id === qid);
        if (!question) throw Error("问题已处理。");
        const selected = question.choices.find(c => c.id === choice);
        if (row.approval) {
          if (!selected) throw Error("请从原选项中选择。");
          handle({ method, path: "/action", body: { action: "codexApproval", id: jid, requestId: qid, choice } });
        } else {
          const text = selected?.label ?? (typeof answer === "string" ? answer.trim() : "");
          if (!text && dismiss !== true) throw Error("请选择选项或填写答复。");
          delete row.clarification;
          row.status = "已处理";
          if (text) {
            const { session } = thread;
            append(session.pid, session.id, session.title, {}, turn(session, text, "已选导出格式 " + text));
          }
        }
        answers.set(requestID, intent);
        return { ok: true };
      }
      case "POST /action": {
        const row = getTurn(body.id);
        const thread = [...threads.values()].find(t => t.turns.includes(row));
        const active = activeTurn(thread);
        function finish(status = "已完成", phase = "done") {
          queued.delete(row.id);
          Object.assign(row, { status, phase, running: false, canCancel: false, activity: "",
            steerTarget: undefined, promoteTo: undefined, approval: undefined });
          if (row !== active) return;
          for (const next of thread.turns) {
            if (next.phase !== "queued") continue;
            delete next.promoteTo;
            if (activeTurn(thread)) continue;
            Object.assign(next, queued.get(next.id));
            queued.delete(next.id);
          }
        }
        if (body.action === "pauseGoal" || body.action === "resumeGoal") {
          const { action, requestID, text = "" } = body;
          const intent = JSON.stringify([action, row.id, text]);
          if (!liny2 || !row.goal || !/^[a-f0-9]{32}$/.test(requestID) || typeof text !== "string") {
            throw Error("请检查目标操作。");
          }
          if (controls.has(requestID)) {
            if (controls.get(requestID) !== intent) throw Error("目标请求编号已使用。");
            return { ok: true };
          }
          if (action === "pauseGoal" && row.goal.state === "active") {
            Object.assign(row.goal, { state: "paused", canResume: true, detail: "已保留本轮成果。" });
            finish("已暂停");
          } else if (action === "resumeGoal" && row.goal.state === "paused" && row.goal.canResume) {
            const session = thread.session;
            const goal = { ...row.goal, previousJID: row.id, round: row.goal.round + 1, canResume: false,
              state: "passed", detail: "已根据补充说明完成验收。" };
            const next = turn(session, text.trim() || "继续目标", "第二轮已通过验收。", {
              goal, sessionRefs: row.sessionRefs,
              verification: { id: id(), state: "passed", exitCode: 0, command: goal.command,
                source: hash(row.id), host: "演示 Mac", started: 202, ended: 203, output: "Checks passed" },
            });
            Object.assign(row.goal, { state: "retrying", canResume: false, nextJID: next.id, detail: "已转入第二轮。" });
            append(session.pid, session.id, session.title, {}, next);
          } else throw Error("目标状态已更新。");
          controls.set(requestID, intent);
          return { ok: true };
        }
        if (body.action === "cancel" && row.canCancel) {
          for (const step of row.steps ?? []) {
            if (step.canStop) Object.assign(step, { canStop: false, state: "stopped", detail: "已停止。" });
          }
          finish("已停止", "cancelled");
        } else if (body.action === "promote" && row.phase === "queued" && active?.steerTarget &&
                   row.promoteTo === active.id && body.steerTo === active.id) {
          steer(active, row.prompt, row.id);
          queued.delete(row.id);
          thread.turns.splice(thread.turns.indexOf(row), 1);
        } else if (body.action === "cancelMember" && row.running) {
          const guest = row.steps?.find(s => s.kind === "subagent" && s.id === body.member && s.canStop);
          if (!guest) throw Error("成员状态已更新。");
          Object.assign(guest, { canStop: false, state: "stopped", detail: "已停止。" });
          if (!row.steps.some(s => s.canStop)) finish();
        } else if (body.action === "codexApproval" && row.approval && row.approval.id === body.requestId &&
                   row.approval.choices.some(c => c.id === body.choice)) {
          row.answer = body.choice === "accept" ? "已批准，测试已完成。" : "已拒绝执行测试。";
          finish();
        } else if (body.action === "apply" && row.canApply) {
          Object.assign(row, { status: "已合并到 Mac", canApply: false, canUndo: true });
        } else if (body.action === "undo" && row.canUndo) {
          Object.assign(row, { status: "已撤回", canApply: true, canUndo: false });
        } else throw Error("任务状态已更新，请刷新后重试。");
        return { ok: true };
      }
      default: throw Error("手机端暂不支持这项操作。");
    }
  };
}

export async function startFixture(port = 18973) {
  const hostToken = randomBytes(32).toString("base64url");
  const server = relay(hash(hostToken));
  server.listen(port, "127.0.0.1");
  await once(server, "listening");
  const origin = "http://127.0.0.1:" + server.address().port;
  const devices = new Map([[hash(pairing), { key: pairing }], [hash(pairing2), { key: pairing2 }]]);
  const channels = () => [...devices.keys()];
  const stop = new AbortController();
  const post = async (route, value) => {
    const response = await fetch(origin + "/link/" + route, {
      method: "POST", signal: stop.signal,
      headers: { "Content-Type": "application/json", Authorization: "Bearer " + hostToken },
      body: JSON.stringify(value),
    });
    if (!response.ok && response.status !== 410) throw Error("Relay " + route + ": " + response.status);
    return response.json();
  };
  function dispatch(device, call, channel) {
    if (device.key === pairing || device.key === pairing2) {
      if (call.method !== "POST" || call.path !== "/pair" || call.body?.code !== device.key.toString("base64url")) {
        throw Error("请扫描最新二维码。");
      }
      const key = randomBytes(32);
      devices.set(hash(key), { key, respond: workspace(device.key === pairing2) });
      return { token: key.toString("base64url") };
    }
    if (call.method === "POST" && call.path === "/revoke") {
      devices.delete(channel);
      return { ok: true };
    }
    return device.respond(call);
  }
  async function poll() {
    while (!stop.signal.aborted) {
      const envelope = await post("poll", { channels: channels() });
      if (!envelope.id) continue;
      const device = devices.get(envelope.channel);
      if (!device) continue;
      let call, result;
      try { call = open(device.key, envelope); } catch { continue; }
      try { result = { status: 200, body: dispatch(device, call, envelope.channel) }; }
      catch (error) { result = { status: 400, body: { error: error.message } }; }
      await post("reply", { ...seal(device.key, envelope, result), channels: channels() });
    }
  }
  await post("poll", { channels: channels(), hello: true });
  const listening = poll().catch(error => {
    if (!stop.signal.aborted) {
      server.close();
      console.error(error);
      process.exitCode = 1;
    }
  });
  return {
    origin,
    async close() {
      stop.abort();
      const closed = once(server, "close");
      server.close();
      server.closeAllConnections();
      await Promise.all([closed, listening]);
    },
  };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const fixture = await startFixture();
  console.log("iPhone test peer ready at", fixture.origin);
}
