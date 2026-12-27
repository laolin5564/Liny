// Package the shared UI as local assets, keeping the Android boundary explicit.
// Fail the build on a changed integration point, rather than silently shipping the browser bridge.
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const output = process.argv[2];
mkdirSync(output, { recursive: true });
const mobile = new URL("../../Mobile/", import.meta.url);
for (const file of ["index.html", "app.css", "touch.png"]) copyFileSync(new URL(file, mobile), join(output, file));
// Older system WebViews can report a light media preference in a dark Activity.
const css = readFileSync(new URL("app.css", mobile), "utf8");
writeFileSync(join(output, "app-night.css"), css.replace("@media (prefers-color-scheme: dark)", "@media all")
  .replace("color-scheme: light dark", "color-scheme: dark"));
writeFileSync(join(output, "bridge.js"), ["bridge.js", "images.js"]
  .map(file => readFileSync(new URL(file, import.meta.url), "utf8")).join("\n"));
let code = readFileSync(new URL("app.js", mobile), "utf8");
function replaceOnce(before, after) {
  if (code.split(before).length !== 2) throw Error("请检查 Android 和 Mobile 的接入点：" + before.slice(0, 32));
  code = code.replace(before, () => after);
}
replaceOnce('const storage = {', 'const storage = window.androidStorage || {');
replaceOnce('panel.append(status, list,', 'panel.append(status, list, window.connectionSettingsButton(),');
writeFileSync(join(output, "app.js"), code);
