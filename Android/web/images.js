// Only bundled into the Android bridge. Pixels remain in app-private encrypted
// files until a /send-images request is built by the native transport.
window.androidImages = function ({
  $, el, button, route, directory, config, queue, options, extras, provider,
  saveWork, retiredImages = new Set(), renderComposer, requestID, tell, openPanel, active
}) {
  const phone = window.LinyPhone;
  if (!phone || typeof phone.images !== "function") return null;
  const tray = $("imageTray"), pick = $("pickImage"), issueText = $("imageIssue");
  const refs = prefs => Array.isArray(prefs?.imageRefs) ? prefs.imageRefs : [];
  const valid = id => typeof id === "string" && /^[0-9a-f]{32}$/.test(id);
  const failed = "图片读取失败，请重新选择。";
  let sizes = new Map(), last = "", picking = null, editing = null;
  function refresh() {
    let files;
    try { files = JSON.parse(phone.images()); } catch { files = []; }
    sizes = new Map();
    if (Array.isArray(files)) for (const file of files) {
      if (valid(file?.id) && Number.isSafeInteger(file.bytes) && file.bytes > 0) sizes.set(file.id, file.bytes);
    }
  }
  function used() {
    const set = new Set();
    if (editing) set.add(editing.id);
    for (const rows of [options, queue]) for (const row of rows.values()) {
      for (const id of refs(row)) set.add(id);
    }
    return set;
  }
  function issue(prefs, extra) {
    const ids = refs(prefs);
    if (!ids.length) return "";
    if (picking && ids.includes(picking.id)) return "正在读取图片…";
    if (ids.some(id => !sizes.has(id))) return failed;
    const state = directory();
    if (state.imageSend !== true) return "电脑暂不支持手机发图。请更新电脑端，或移除图片后发文字。";
    const target = prefs.targets?.[0];
    if (prefs.teamPreset || prefs.targets?.length !== 1 || extra?.refs || extra?.members || extra?.goal)
      return "请选一位智能体，移除目标、引用和协作后发送图片。";
    if (provider(target?.provider)?.images !== true) return "请选择支持图片的智能体，或移除图片。";
    if (target.botID && typeof target.auto !== "boolean") return "请重新选择这个 Bot 后再发图片。";
    const max = Math.min(4194304, Number.isSafeInteger(state.imageMaxBytes) ? state.imageMaxBytes : 4194304);
    if (ids.reduce((sum, id) => sum + sizes.get(id), 0) > max) return "图片合计超过电脑接收大小，请分开发送。";
    return "";
  }
  function assign(prefs, ids) {
    if (ids.length) prefs.imageRefs = ids;
    else delete prefs.imageRefs;
  }
  function discard(ids) {
    const remaining = used();
    for (const id of ids) if (!remaining.has(id) && valid(id)) {
      if (phone.removeImage(id)) { sizes.delete(id); retiredImages.delete(id); }
      else tell("图片未能从手机移除，请再试一次。");
    }
  }
  function attach(sid, id) {
    if (route() !== sid || queue.has(sid) || retiredImages.has(id) || used().has(id)) return;
    const prefs = config();
    if (!prefs) return;
    assign(prefs, [...refs(prefs), id]);
    if (!saveWork()) tell("图片与草稿未能保存，请先保持本页打开。");
    renderComposer();
  }
  function remove(sid, id) {
    if (route() !== sid || queue.has(sid)) return;
    const prefs = config();
    if (!prefs) return;
    assign(prefs, refs(prefs).filter(ref => ref !== id));
    if (saveWork()) discard([id]);
    else tell("草稿未能保存，图片仍在手机上。");
    renderComposer();
  }
  // Editing is local, including when this host cannot accept images. Keep the
  // original bytes and draft ID until the new file and its binding both exist.
  const destination = prefs => JSON.stringify([prefs.pid, prefs.targets, prefs.teamPreset, refs(prefs)]);
  function editPhoto(source, full) {
    const sid = route(), prefs = options.get(sid);
    if (!prefs || editing || queue.has(sid) || !refs(prefs).includes(source)) return;
    const id = requestID();
    editing = { sid, prefs, source, id, full, before: destination(prefs) };
    if (!phone.editImage(source, id)) {
      editing = null;
      tell("无法编辑图片，请重新打开预览。");
    }
  }
  window.addEventListener("liny-image-edit", event => {
    const result = event.detail;
    if (!editing || result?.id !== editing.id || result.source !== editing.source) return;
    const { sid, prefs, source, id, full, before } = editing;
    editing = null;
    if (result.saved !== true) return;
    refresh();
    if (!sizes.has(id)) return tell("图片保存失败，原图已保留。");
    if (!active() || route() !== sid || options.get(sid) !== prefs || queue.has(sid)
        || destination(prefs) !== before) {
      discard([id]);
      if (active()) tell("原草稿已变更，未替换图片。");
      return;
    }
    const original = refs(prefs);
    assign(prefs, original.map(item => item === source ? id : item));
    if (saveWork()) {
      discard([source]);
      if ($("panel").firstChild === full) $("close").click();
    } else {
      // Replace the writer's pending snapshot too, in case disk space returns.
      assign(prefs, original);
      saveWork();
      discard([id]);
      tell("草稿未能保存，仍使用原图。请检查手机空间。");
    }
    renderComposer();
  });
  function thumbnail(id, number) {
    if (!sizes.has(id)) return el("span", "", id === picking?.id ? "读取中…" : "图片不可用");
    const photo = el("img", "");
    photo.alt = "";
    photo.loading = "lazy";
    photo.src = "/image/" + id;
    const preview = button("image-thumb", "预览图片 " + number, () => {
      openPanel("预览图片 " + number);
      const full = el("img", "image-full");
      full.alt = "图片 " + number;
      full.src = photo.src;
      $("panel").append(full);
      if (typeof phone.editImage === "function" && !queue.has(route()) && refs(options.get(route())).includes(id)) {
        $("panel").append(button("primary image-mark", "", () => editPhoto(id, full), "圈选与裁剪"));
      }
    }, photo);
    photo.addEventListener("error", () => {
      if (!sizes.has(id) || !photo.isConnected) return;
      sizes.delete(id);
      tell(failed);
      renderComposer();
    });
    return preview;
  }
  function render(prefs, locked) {
    pick.disabled = locked || !!picking;
    const sid = route(), attached = refs(prefs), reserved = used();
    const incoming = [...sizes.keys()].filter(id => !reserved.has(id) && !retiredImages.has(id));
    const warning = locked ? "" : issue(prefs, extras.get(sid));
    issueText.hidden = !warning;
    if (issueText.textContent !== warning) issueText.textContent = warning;
    const key = JSON.stringify([sid, locked, attached, incoming, warning, picking?.id, attached.map(id => sizes.get(id))]);
    if (last === key) return;
    last = key;
    const cards = [];
    for (const id of [...attached, ...incoming]) {
      const added = attached.includes(id);
      const card = el("div", "image-card", thumbnail(id, cards.length + 1));
      if (!added) {
        card.append(el("span", "meta", "未添加"));
        const add = button("text-action", "", () => attach(sid, id), "添加到这里");
        add.disabled = locked;
        card.append(add);
      }
      if (!locked) card.append(button("text-action", "", () => remove(sid, id), "移除图片"));
      cards.push(card);
    }
    tray.hidden = !cards.length;
    tray.replaceChildren(...cards);
  }
  pick.hidden = false;
  pick.addEventListener("click", () => {
    if (picking || queue.has(route()) || !config()) return;
    // Reserve the slot before Android can suspend the renderer. Even a
    // reclaimed process cannot turn the selected image into a text-only send.
    picking = { id: requestID(), sid: route() };
    attach(picking.sid, picking.id);
    if (!phone.pickImage(picking.id)) {
      const { sid, id } = picking;
      picking = null;
      remove(sid, id);
      tell("无法打开系统图片选择器。");
    }
  });
  window.addEventListener("liny-images", event => {
    const result = event.detail || {};
    refresh();
    if (picking && (picking.id === result.id || sizes.has(picking.id))) picking = null;
    if (result.cancelled && valid(result.id)) {
      for (const [sid, prefs] of options) if (!queue.has(sid) && refs(prefs).includes(result.id)) {
        assign(prefs, refs(prefs).filter(id => id !== result.id));
        saveWork();
      }
    }
    if (result.error) tell(failed);
    if (active()) renderComposer();
  });
  refresh();
  return { issue, render,
    saved() { if (retiredImages.size) discard(retiredImages); },
    accepted(body, persist = saveWork) {
      const prefs = options.get(body.sid);
      if (prefs) assign(prefs, refs(prefs).filter(id => !body.imageRefs.includes(id)));
      // Only discard bytes after the acknowledged envelope has been persisted
      // as removed. A failed save can still require an exact replay on restart.
      // Retain IDs through a failed commit or a crash before file cleanup.
      // An acknowledged photo must never reappear as an unassigned share.
      for (const id of body.imageRefs) retiredImages.add(id);
      persist();
    }
  };
};
