// Authenticated encryption is performed in the browser and Liny. QR
// fragments are not sent to nginx. The relay routes by a one-way identifier.
(() => {
  "use strict";
  const utf = new TextEncoder();
  const bytes = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), ch => ch.charCodeAt(0));
  function url64(data) {
    const a = new Uint8Array(data);
    let raw = "";
    for (let i = 0; i < a.length; i += 16384) raw += String.fromCharCode(...a.subarray(i, i + 16384));
    return btoa(raw).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  }
  const hex = (a) => Array.from(new Uint8Array(a), (b) => b.toString(16).padStart(2, "0")).join("");
  const error = (status, message) => new Response(JSON.stringify({error:message}), {status,
    headers:{"Content-Type":"application/json"}});
  window.miniRequest = async (path, options={}) => {
    const body = typeof options.body === "string" ? JSON.parse(options.body) : {};
    const bearer = new Headers(options.headers).get("authorization") || "";
    const secret = path === "/pair" ? body.code : bearer.replace(/^Bearer /, "");
    if (!/^[\w-]{43}$/.test(secret || "")) return error(401, "请重新扫描配对码。");
    const raw = bytes(secret);
    const channel = hex(await crypto.subtle.digest("SHA-256", raw));
    const id = hex(crypto.getRandomValues(new Uint8Array(16)));
    const key = await crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt","decrypt"]);
    const parameters = (direction, iv) => ({ name:"AES-GCM", iv, tagLength:128,
      additionalData:utf.encode(["minicode1",direction,channel,id].join("|")) });
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const data = utf.encode(JSON.stringify({path,method: options.method || "GET", body}));
    const cipher = await crypto.subtle.encrypt(parameters("in",iv),key,data);
    const combined = new Uint8Array(iv.length+cipher.byteLength);
    combined.set(iv); combined.set(new Uint8Array(cipher),iv.length);
    const reply = await fetch("/link/request",{
      method:"POST",signal:options.signal,cache:"no-store",credentials:"omit",redirect:"error",
      headers:{"Content-Type":"application/json"},
      body:JSON.stringify({id,channel,packet:url64(combined)})
    });
    // Keep HTTP status for existing bridge callers. A proxy or a relay
    // missing this route cannot attest to a desktop rejection or revocation.
    if ([400, 401, 403, 404, 409, 429].includes(reply.status)) {
      let message = "中继暂时无法转发，请核对连接地址和电脑上的 Liny。";
      if (reply.status === 401) message = path === "/pair"
        ? "中继未找到配对码，请核对电脑上的二维码或稍后重试。"
        : "中继未识别这台设备，请核对连接地址和电脑上的配对列表。";
      if (reply.status === 409 || reply.status === 429) message = "中继繁忙，请稍后重试。";
      return Object.assign(error(reply.status, message), { linySource: "relay" });
    }
    if (!reply.ok) return reply;
    const result = await reply.json();
    if (result.channel !== channel || result.id !== id) return error(502,"回复不匹配，请再试一次。");
    const sealed = bytes(result.packet);
    let message;
    try {
      const plain = await crypto.subtle.decrypt(parameters("out",sealed.slice(0,12)),key,sealed.slice(12));
      message = JSON.parse(new TextDecoder().decode(plain));
    } catch { return error(502,"未能验证电脑的回复，请重试。"); }
    // Set provenance locally, after verifying the request ID and envelope.
    // Never take it from the network's headers or response body.
    if (!Number.isInteger(message?.status)) return error(502,"电脑回复不完整，请重试。");
    const response = new Response(JSON.stringify(message.body),{status:message.status,headers:{"Content-Type":"application/json"}});
    return Object.assign(response, { linySource: "desktop" });
  };
})();
