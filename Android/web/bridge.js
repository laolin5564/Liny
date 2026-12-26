(() => {
  "use strict";
  // Credentials never enter JavaScript. This value only signals that the native
  // activity has a paired session. Drafts and pending request IDs stay encrypted.
  const phone = window.LinyPhone;
  window.androidStorage = {
    get(_area, key) {
      if (key === "token") return "native";
      return key === "work" ? phone.readWork() : null;
    },
    put(_area, key, value) {
      if (key === "work") return phone.writeWork(value || "");
      if (key === "token" && value == null) phone.disconnected();
      return true;
    }
  };
  window.miniRequest = async (path, options = {}) => {
    const id = Array.from(crypto.getRandomValues(new Uint8Array(16)),
      b => b.toString(16).padStart(2, "0")).join("");
    if (!phone.prepare(id, options.method || "GET", path, options.body || "{}")) {
      throw Error("无法发送这条请求。");
    }
    try {
      // Android WebView cannot read a fetch POST body in shouldInterceptRequest.
      // Exchange the body once by random ID, never via a URL or executable JS.
      return await fetch("/native/" + id, { signal: options.signal, cache: "no-store",
        credentials: "omit", redirect: "error" });
    } finally {
      phone.discard(id);
    }
  };

  window.connectionSettingsButton = () => {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "secondary";
    button.style.marginInlineEnd = "8px";
    button.textContent = "连接地址与配对";
    button.addEventListener("click", () => phone.settings());
    return button;
  };
  document.getElementById("pairRetry").after(window.connectionSettingsButton());

  window.androidBack = () => {
    const el = id => document.getElementById(id);
    if (el("sheet").open) {
      el(el("panelBack").hidden ? "shade" : "panelBack").click();
    } else if (!el("navigation").hidden) {
      el("back").click();
    } else if (!el("queryField").hidden) {
      el("clear").click();
    } else return false;
    return true;
  };
})();
