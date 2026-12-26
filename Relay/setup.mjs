// Install the desktop host's SHA-256 verifier, never the host credential or pairing code.
import { randomUUID } from "node:crypto";
import { mkdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { serve } from "./server.mjs";

const local = fileURLToPath(new URL("./private/host.sha256", import.meta.url));

export function configure(digest, file = process.env.MINICODE_DIGEST || local) {
  if (typeof digest !== "string" || !/^[a-f0-9]{64}$/.test(digest))
    throw Error("请提供电脑「手机控制」里复制的 64 位密钥摘要，不要粘贴主机密钥。");
  mkdirSync(dirname(file), { recursive: true });
  const tmp = file + "." + randomUUID();
  try {
    writeFileSync(tmp, digest + "\n", { flag: "wx", mode: 0o644 });
    renameSync(tmp, file);
  } finally {
    rmSync(tmp, { force: true });
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [, , digest, mode] = process.argv;
  if ((mode && mode !== "--serve") || process.argv.length > 4)
    throw Error("用法：node Relay/setup.mjs 摘要 [--serve]");
  configure(digest);
  if (mode === "--serve") {
    const server = serve();
    server.on("listening", () => console.log("Liny 中继已启动，端口", server.address().port));
  } else {
    console.log("密钥摘要已保存，请启动或重启中继。");
  }
}
