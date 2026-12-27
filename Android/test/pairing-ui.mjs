// node Android/test/pairing-ui.mjs emulator-5554
// Run on a disposable, unlocked phone AVD with the test APK, emulated camera,
// no saved pairing and a fresh camera permission state. Never targets a physical device.
// No clipboard reads, project data, permission overrides, package resets or fixture server.
import { execFileSync } from "node:child_process";
import { strict as assert } from "node:assert";
import { setTimeout as delay } from "node:timers/promises";

const serial = process.argv[2];
assert.match(serial || "", /^emulator-[0-9]+$/, "Specify the isolated AVD serial");
const shell = (...args) => execFileSync(process.env.ADB || "adb", ["-s", serial, "shell", ...args], {
  timeout: 12000, encoding: "utf8", maxBuffer: 2 ** 22
}).trim();
assert.ok(["ro.kernel.qemu", "ro.boot.qemu"].some(prop => shell("getprop", prop) === "1"),
  "Only an Android emulator is supported");
const savedRotation = shell("settings", "get", "system", "user_rotation");
const auto = shell("settings", "get", "system", "accelerometer_rotation");
assert.match(savedRotation, /^[0-3]$/);
assert.match(auto, /^[01]$/);

function screen() {
  // Keep XML in memory. Do not print field values to logs on failure.
  const xml = shell("uiautomator", "dump", "/dev/tty");
  const rows = [...xml.matchAll(/<node\b([^>]+)>/g)].map(match =>
    Object.fromEntries([...match[1].matchAll(/([\w-]+)="([^"]*)"/g)].map(m => [m[1], m[2]])));
  return {
    rotation: xml.match(/<hierarchy rotation="([0-3])"/)?.[1],
    id: name => rows.find(row => row["resource-id"] === "org.liny.phone:id/" + name),
    permission: pattern => rows.find(row => /permissioncontroller|packageinstaller/.test(row.package)
      && pattern.test(row["resource-id"])),
    scanBack: rows.find(row => row.package === "org.liny.phone" && row.class === "android.widget.Button"
      && /返回|粘贴/.test(row.text) && !row["resource-id"])
  };
}
async function waitFor(label, predicate) {
  for (let attempt = 0; attempt < 6; attempt++) {
    const value = predicate(screen());
    if (value) return value;
    await delay(300);
  }
  throw Error("Missing expected UI: " + label);
}
function tap(row) {
  assert.equal(row?.enabled, "true", "Control unavailable");
  const [x, y, right, bottom] = row.bounds.match(/-?\d+/g).map(Number);
  assert.ok(right > x && bottom > y, "Empty bounds");
  shell("input", "tap", String((x + right) >> 1), String((y + bottom) >> 1));
}
const rotate = position => shell("wm", "user-rotation", "lock", position);
try {
  rotate("0");
  shell("am", "start", "-W", "-n", "org.liny.phone/.MainActivity");
  const start = await waitFor("unpaired portrait form", s => s.rotation === "0" && s.id("scan") && s);
  assert.ok(!start.id("mode") && !start.id("forget") && !start.id("link")?.text?.includes("#pair="),
    "Use a clean test AVD");
  tap(start.id("scan"));
  tap(await waitFor("camera denial", s => s.permission(/:id\/permission_deny_button$/)));
  const denied = await waitFor("camera denial fallback", s =>
    /相机/.test(s.id("status")?.text) && /粘贴/.test(s.id("status")?.text) && s);
  for (const id of ["link", "paste", "connect", "scan"]) assert.equal(denied.id(id)?.enabled, "true", id);
  console.log("PASS camera denied, paste and manual entry remain available");

  tap(denied.id("link"));
  shell("input", "text", "draftM70");
  if (/mInputShown=true/.test(shell("dumpsys", "input_method"))) shell("input", "keyevent", "BACK");
  const linkDraft = s => s.id("link")?.text === "draftM70";
  tap(await waitFor("scan with partial address", s => linkDraft(s) && s.id("scan")));
  tap(await waitFor("grant camera on retry", s =>
    s.permission(/:id\/permission_allow_(foreground_only_)?button$/)));
  await waitFor("scanner", s => s.scanBack);
  rotate("1");
  // Older APKs lock the scanner to portrait. Verify the request took effect on return.
  await delay(500);
  tap(await waitFor("scanner after rotation request", s => s.scanBack));
  await waitFor("landscape pairing with same draft", s => s.rotation === "1" && linkDraft(s));
  rotate("0");
  await waitFor("portrait pairing with same draft", s => s.rotation === "0" && linkDraft(s));
  console.log("PASS open scanner, request rotation, cancel and retain the unsubmitted address");
} finally {
  rotate(savedRotation);
  if (auto === "1") shell("wm", "user-rotation", "free");
}
