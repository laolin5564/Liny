(() => {
  "use strict";
  // Older system WebViews can append nodes but lack replaceChildren.
  if (window.Element && !window.Element.prototype.replaceChildren) {
    Object.defineProperty(window.Element.prototype, "replaceChildren", {
      configurable: true, writable: true,
      value(...nodes) {
        this.textContent = "";
        this.append(...nodes);
      }
    });
  }
  // Credentials never enter JavaScript. This value only signals that the native
  // activity has a paired session. Drafts and pending request IDs stay encrypted.
  const phone = window.LinyPhone;
  // Keep the legacy encrypted JSON array intact. During a typing burst the
  // native writer needs only the changed row, even with many long drafts.
  let editing = null;
  window.androidStorage = {
    stageDraft(slot, row, snapshot) {
      if (typeof phone.stageDraft !== "function" || typeof phone.flushDraft !== "function") {
        return this.put("sessionStorage", "work", JSON.stringify(snapshot()));
      }
      const key = row[0];
      const current = JSON.stringify(row);
      if (editing?.slot === slot && editing.key === key && phone.stageDraft("", current, "")) return true;
      const work = snapshot();
      const rows = work[slot];
      const index = rows.findIndex(item => item[0] === key);
      if (index < 0) return this.put("sessionStorage", "work", JSON.stringify(work));
      // Each side is a valid array ending/starting with its inner row list.
      // Remove only the two outer brackets, preserving order and JSON escaping.
      const left = [...work.slice(0, slot), rows.slice(0, index)];
      const right = [rows.slice(index + 1), ...work.slice(slot + 1)];
      const before = JSON.stringify(left).slice(0, -2) + (index ? "," : "");
      const after = (index + 1 < rows.length ? "," : "") + JSON.stringify(right).slice(2);
      const ok = phone.stageDraft(before, current, after);
      editing = ok ? { slot, key } : null;
      return ok;
    },
    flushDraft() {
      return typeof phone.flushDraft !== "function" || phone.flushDraft();
    },
    get(_area, key) {
      if (key === "token") return "native";
      if (key === "cancelled") return phone.readCancelled?.() ?? null;
      return key === "work" ? phone.readWork() : null;
    },
    put(_area, key, value) {
      if (key === "cancelled") return phone.writeCancelled?.(value || "") === true;
      if (key === "work") {
        editing = null;
        return phone.writeWork(value || "");
      }
      if (key === "token" && value == null) phone.disconnected();
      return true;
    }
  };
  window.miniRequest = async (path, options = {}) => {
    // An intercepted Fetch can still be waiting for the old network's
    // blocking read after WebView has suspended or switched networks.
    const lookup = path === "/prompts" || path === "/prompt";
    const signal = options.method === "POST" && !lookup ? null : options.signal;
    if (signal?.aborted) throw Error("读取已取消。");
    const id = Array.from(crypto.getRandomValues(new Uint8Array(16)),
      b => b.toString(16).padStart(2, "0")).join("");
    if (!phone.prepare(id, options.method || "GET", path, options.body || "{}")) {
      throw Error("无法发送这条请求。");
    }
    let abort;
    try {
      // Android WebView cannot read a fetch POST body in shouldInterceptRequest.
      // Exchange the body once by random ID, never via a URL or executable JS.
      const reply = fetch("/native/" + id, { signal, cache: "no-store",
        credentials: "omit", redirect: "error" });
      if (!signal) return await reply;
      const cancelled = new Promise((_, reject) => {
        abort = () => reject(Error("读取已取消。"));
        signal.addEventListener("abort", abort, { once: true });
        if (signal.aborted) abort();
      });
      return await Promise.race([reply, cancelled]);
    } finally {
      if (abort) signal.removeEventListener("abort", abort);
      phone.discard(id);
    }
  };

  window.connectionSettingsButton = () => {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "secondary";
    button.style.marginInlineEnd = "8px";
    button.textContent = "连接地址与配对";
    button.addEventListener("click", () => {
      // PairActivity retires the current bridge before its onPause.
      // Capture a just-committed IME value while the vault is still writable.
      window.androidFlushDraft?.();
      phone.settings();
    });
    return button;
  };
  document.getElementById("pairRetry").after(window.connectionSettingsButton());

  window.androidBack = () => {
    const el = id => document.getElementById(id);
    if (el("sheet").open) {
      el(el("panelBack").hidden ? "shade" : "panelBack").click();
    } else if (el("turnSearch")?.hidden && el("expandPrompt")?.getAttribute("aria-expanded") === "true") {
      el("expandPrompt").click();
    } else if (!el("navigation").hidden) {
      el("back").click();
    } else if (!el("queryField").hidden) {
      el("clear").click();
    } else return false;
    return true;
  };
})();
