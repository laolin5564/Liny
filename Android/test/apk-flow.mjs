// Run on one *unpaired disposable emulator* with the test APK already installed.
// node Android/test/apk-flow.mjs emulator-5554 .dist/android-flow
// ADB may be an absolute path. No WebView debugging, install, pm clear, real host
// or network settings changes. Screens and report.json are written per run.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { card, listen, scenario } from "./apk-flow-peer.mjs";

const pkg = "org.liny.phone";
const run = promisify(execFile);
const decode = value => (value ?? "").replace(/&(amp|lt|gt|apos|quot|#\d+);/g, (_, key) =>
  key.startsWith("#") ? String.fromCodePoint(Number(key.slice(1))) :
    ({ amp: "&", lt: "<", gt: ">", apos: "'", quot: '"' })[key]);

// UIAutomator dumps can include keyboard suggestions and zero-sized nodes.
export function visibleNodes(xml) {
  const nodes = [];
  for (const [tag] of xml.matchAll(/<node\s[^>]*>/g)) {
    const a = Object.fromEntries(Array.from(tag.matchAll(/([\w-]+)="([^"]*)"/g), m => [m[1], decode(m[2])]));
    const box = a.bounds?.match(/\[(\d+),(\d+)\]\[(\d+),(\d+)\]/);
    if (a.package !== pkg || !box || a["visible-to-user"] === "false") continue;
    const [, left, top, right, bottom] = box.map(Number);
    if (right <= left || bottom <= top) continue;
    nodes.push({ id: a["resource-id"]?.split("/").at(-1), name: [...new Set([a.text, a["content-desc"]].filter(Boolean))].join(" "),
      text: a.text, editable: a.class === "android.widget.EditText", enabled: a.enabled !== "false",
      x: Math.floor((left + right) / 2), y: Math.floor((top + bottom) / 2) });
  }
  return nodes;
}
const label = pattern => node => pattern.test(node.name);
const resource = id => node => node.id === id;
const input = node => node.editable || node.id === "prompt";
const thread = node => node.id === "back" || /返回对话列表|查找当前对话/.test(node.name);
const offline = label(/暂时无法连接|正在重连|暂时连不上|连接中断|同步中断|离线|连接失败|重新连接|无法连接电脑/);
const fileButton = node => /查看文件差异|查看变更|1\s*个文件/.test(node.name);
const session = node => node.name.includes(card.title);
const home = node => node.id === "recent" || /最近对话|搜索对话/.test(node.name);

function device(serial, dir, report, peer) {
  const gestures = report.gestures;
  async function adb(...args) {
    const binary = args[0] === "exec-out";
    try {
      const { stdout } = await run(process.env.ADB || "adb", ["-s", serial, ...args],
        { encoding: "buffer", maxBuffer: 24 * 1024 * 1024, timeout: 30000 });
      return binary ? stdout : stdout.toString("utf8").trim();
    } catch (err) {
      // execFile's full exception can contain the one-use synthetic pairing URI.
      throw Error("adb " + args[0] + " 执行失败 " + err.code);
    }
  }
  const shell = command => adb("shell", command);
  const xml = "/data/local/tmp/liny-flow-" + process.pid + ".xml";
  async function view() {
    const dump = await shell(`uiautomator dump ${xml} >/dev/null && cat ${xml}; rm -f ${xml}`);
    peer.check();
    return visibleNodes(dump);
  }
  async function wait(description, predicate) {
    report.step = description;
    const start = performance.now();
    let nodes;
    do {
      nodes = await view();
      if (predicate(nodes)) {
        report.checks.push({ description, elapsedMs: Math.round(performance.now() - start), gestures: gestures.length });
        return nodes;
      }
      await delay(300);
    } while (performance.now() - start < 30000);
    // Never print an unrelated screen or a pairing form.
    if (report.host.states && !nodes.some(resource("link"))) {
      report.lastLabels = nodes.map(n => n.name).filter(Boolean).slice(0, 40);
    }
    throw Error(description + " 未满足，检查模拟器前台、系统 WebView 无障碍树与界面文案");
  }
  async function shot(name) {
    const bytes = await adb("exec-out", "screencap", "-p");
    assert.equal(bytes.subarray(1, 4).toString(), "PNG");
    writeFileSync(join(dir, name + ".png"), bytes);
  }
  async function tap(nodes, selector, name) {
    const target = nodes.find(n => n.enabled && selector(n));
    assert.ok(target, "未找到可用的" + name);
    gestures.push(name);
    await shell(`input tap ${target.x} ${target.y}`);
  }
  async function key(name) {
    gestures.push(name);
    await shell("input keyevent KEYCODE_" + name);
  }
  async function launch() {
    gestures.push("启动");
    await shell(`am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -f 0x10200000 -n ${pkg}/.MainActivity`);
  }
  async function restart(mode) {
    const pid = () => shell(`pidof ${pkg} || true`);
    const before = await pid();
    assert.match(before, /^\d+$/);
    await key("HOME");
    await delay(900);
    await shell(`am ${mode} --user current ${pkg}`);
    for (let i = 0; i < 20 && await pid(); i++) await delay(200);
    assert.equal(await pid(), "", "原进程仍在，不计为进程重建");
    await launch();
    const after = await pid();
    assert.match(after, /^\d+$/);
    assert.notEqual(before, after);
    report.restarts.push({ mode, before, after });
  }
  return { adb, shell, wait, shot, tap, key, launch, restart };
}

async function exercise(d, peer, flow, report, disk) {
  const { shell, wait, shot, tap, key, launch, restart } = d;
  const { report: host } = flow;
  const show = (name, selector) => wait(name, nodes => nodes.some(selector));
  const type = async text => {
    const start = performance.now();
    await shell("input text '" + text + "'");
    report.typingMs.push(Math.round(performance.now() - start));
  };
  async function focusThread(name) {
    let nodes = await wait(name, n => n.some(thread) || n.some(session));
    const auto = nodes.some(thread);
    if (!auto) {
      assert.ok(!nodes.some(n => input(n) && n.name.includes(card.draft)), "续聊草稿串入新任务");
      await tap(nodes, session, "打开原会话");
      nodes = await show("进入原会话", thread);
    }
    report.opened.push({ name, auto });
    return nodes;
  }
  async function resume(name, mode) {
    const prior = host.offlineRequests;
    await restart(mode);
    await wait("断线重开仍提示离线", n => host.offlineRequests > prior && n.some(offline));
    await shot(name + "-offline");
    const start = performance.now();
    const states = host.states;
    flow.resume();
    await wait("原配对恢复同步", n => host.states > states && (n.some(thread) || n.some(session)));
    await focusThread(name);
    return start;
  }
  await launch();
  let page = await wait("首次配对", n => n.some(resource("link")) && n.some(label(/^连接电脑$/)));
  await tap(page, resource("link"), "测试配对");
  await type(peer.link);
  await key("ENTER");
  await show("连接测试电脑", home);
  assert.ok(host.states > 0);
  await key("HOME");
  flow.leave(); // Advance the fixture's revision by 1,790 s without altering the device clock.
  const warm = performance.now();
  await launch();
  page = await wait("回前台可回答", n => n.some(label(/导出时保留备注吗/)) && n.some(label(/^保留备注$/)));
  report.warmToQuestionMs = Math.round(performance.now() - warm);
  await shot("01-question");
  assert.equal(host.answers.length, 0);
  await tap(page, label(/^保留备注$/), "答复原问题");
  await wait("答复已确认", n => host.answers.length === 1 && n.length && !n.some(label(/^保留备注$/)));
  await focusThread("答复后查看原会话");
  await show("电脑回传原答复", label(/已确认保留备注/));
  flow.disconnect();
  page = await wait("断线保留已读内容", n => host.offlineRequests > 0 && n.some(offline)
    && n.some(label(/已确认保留备注/)) && n.some(input));
  await tap(page, input, "写续聊");
  await type(card.draft);
  await show("断线可输入", n => input(n) && n.name.includes(card.draft));
  await shot("02-draft");
  const draftStart = await resume("03-draft", "kill");
  page = await wait("原稿可继续编辑", n => n.some(thread) && n.some(x => input(x) && x.name.includes(card.draft)));
  report.draftRecoveryMs = Math.round(performance.now() - draftStart);
  await shot("04-recovered");
  assert.equal(host.sends.length, 0, "未主动发送就发出了草稿");
  await tap(page, input, "继续编辑");
  await key("MOVE_END");
  await type(card.tail);
  page = await wait("末字与原稿均保留", n => n.some(x => input(x) && x.name.includes(card.draft + card.tail))
    && n.some(x => x.enabled && (x.id === "send" || x.name === "发送消息")));
  await tap(page, n => n.id === "send" || n.name === "发送消息", "发送续聊");
  page = await wait("回执丢失后提示等待确认", n => host.executions === 1 &&
    n.some(label(/等.*电脑确认|等待.*确认|待确认|正在核对|正在确认/)));
  assert.ok(!page.some(label(/尚未发出|取消发送/)));
  await shot("05-receipt-lost");
  await key("BACK");
  page = await wait("等待确认时返回首页", n => n.some(home) && n.some(session) && !n.some(thread));
  // Some WebViews expose only the row's aria-label. Preserve the screen in that case.
  report.pendingOnHome = page.find(label(/^(待发送|尚未发出|未发出)$|等.*电脑确认|待确认|正在核对/))?.name || null;
  await shot("05b-home");
  await tap(page, session, "回到待确认会话");
  await show("回到原会话仍在等回执", label(/等.*电脑确认|等待.*确认|待确认|正在核对|正在确认/));
  const ackStart = await resume("06-receipt", "force-stop");
  page = await wait("核对原请求并看到文件结果", n => host.lookups.length > 0 && n.some(label(/已生成备注补丁/))
    && n.some(fileButton) && n.some(input) && !n.some(x => input(x) && x.name.includes(card.draft)));
  report.ackRecoveryMs = Math.round(performance.now() - ackStart);
  assert.equal(host.sends.length, 1, "不得自动重发已受理的任务");
  assert.deepEqual(host.lookups, host.sends, "恢复时只按原编号核对回执");
  assert.equal(host.executions, 1);
  assert.equal(disk(), card.before);
  await shot("07-receipt");
  await tap(page, fileButton, "查看文件结果");
  page = await show("原轮次文件列表", label(/Note\.kt/));
  await tap(page, label(/Note\.kt/), "查看补丁");
  await wait("原文件修改前后", n => n.some(label(/keep\s*=\s*false/)) && n.some(label(/keep\s*=\s*true/)));
  await shot("08-diff");
  await key("BACK");
  await wait("返回文件列表", n => n.some(label(/文件差异|变更文件/)) && n.some(label(/Note\.kt/))
    && !n.some(label(/keep\s*=\s*true/)));
  await key("BACK");
  page = await wait("返回原会话", n => n.some(thread) && n.some(fileButton) && n.some(label(/^合并(到电脑)?$/)));
  assert.equal(disk(), card.before);
  await tap(page, label(/^合并(到电脑)?$/), "合并模拟文件");
  await wait("模拟电脑完成写回", n => host.writes === 1 && n.some(label(/已合并|已写回/)) && n.some(label(/撤回/)));
  assert.equal(disk(), card.after);
  await shot("09-applied");
  await key("BACK");
  await wait("返回首页", n => n.some(home) && !n.some(thread));
  assert.equal(host.answers.length, 1);
  assert.equal(host.writes, 1);
  assert.equal(host.executions, 1);
  peer.check();
  assert.doesNotMatch(report.pendingOnHome || "", /^(待发送|尚未发出|未发出)$/, "首页把待确认误报为未发出");
}

export async function runApk(serial, output) {
  assert.match(serial || "", /^emulator-\d+$/, "指定隔离测试模拟器，如 emulator-5554");
  mkdirSync(output, { recursive: true });
  const dir = mkdtempSync(join(output, "flow-"));
  const source = join(dir, card.path);
  writeFileSync(source, card.before);
  const flow = scenario(next => writeFileSync(source, next));
  const report = { serial, started: new Date().toISOString(), ok: false, transport: "loopback-tcp",
    gestures: [], checks: [], typingMs: [], restarts: [], opened: [], host: flow.report };
  const peer = await listen(flow);
  const d = device(serial, dir, report, peer);
  let reverse = false;
  console.log("Android APK 回归记录", dir);
  try {
    assert.ok((await d.shell("getprop ro.kernel.qemu; getprop ro.boot.qemu")).split("\n").includes("1"),
      "需要独立 Android 模拟器");
    const info = await d.shell("dumpsys package " + pkg);
    report.apk = { version: info.match(/versionName=(\S+)/)?.[1], code: info.match(/versionCode=(\d+)/)?.[1],
      model: await d.shell("getprop ro.product.model"), api: await d.shell("getprop ro.build.version.sdk") };
    assert.ok(report.apk.version, "未找到已安装测试 APK");
    const apk = (await d.shell("pm path " + pkg)).match(/^package:([\w./=+~-]+\.apk)$/m)?.[1];
    if (apk) report.apk.sha256 = (await d.shell("sha256sum " + apk)).split(" ")[0];
    await d.adb("reverse", "--no-rebind", "tcp:" + peer.port, "tcp:" + peer.port);
    reverse = true;
    await exercise(d, peer, flow, report, () => readFileSync(source, "utf8"));
    report.ok = true;
  } catch (error) {
    report.error = error.message;
    throw error;
  } finally {
    if (reverse) await d.adb("reverse", "--remove", "tcp:" + peer.port).catch(() => {
      report.cleanupError = "未能移除本次端口转发 tcp:" + peer.port;
    });
    await peer.close();
    report.finished = new Date().toISOString();
    writeFileSync(join(dir, "report.json"), JSON.stringify(report, null, 2) + "\n");
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  runApk(process.argv[2], process.argv[3] || ".dist/android-flow").catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
