package org.liny.phone;

import android.annotation.SuppressLint;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.accessibility.AccessibilityManager;
import android.view.inputmethod.InputMethodManager;
import android.webkit.JavascriptInterface;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.Toast;
import org.json.JSONObject;
import java.io.ByteArrayInputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicBoolean;

public final class MainActivity extends PhoneActivity {
    private static final String LOCAL = "https://appassets.androidplatform.net/";
    private static final int PAIR = 10;
    private WebView page;
    private Client client;
    private boolean editing, resumed, restorePage;
    private ConnectivityManager.NetworkCallback monitor;
    private Network network;
    private boolean networkObserved, networkPending;
    private volatile boolean offline;
    private long backRequest;
    private final ImageInput imageInput = new ImageInput(this,
        () -> client != null && client.connected() ? client.photos : null,
        (id, status) -> {
            if (page == null || !ImageStore.valid(id)) return;
            // Only a validated local ID and a fixed event type enter script, never content URIs or pixels.
            page.evaluateJavascript("window.dispatchEvent(new CustomEvent('liny-images',{detail:{id:'"
                + id + "'," + status + ":true}}))", null);
        });
    private final AccessibilityManager.TouchExplorationStateChangeListener exploration = enabled -> {
        if (page != null) page.evaluateJavascript("window.dispatchEvent(new Event('liny-exploration'))", null);
    };
    private int pendingBacks;
    private Client shortcutEditor;
    private byte[] sessionOwner;
    private String session = "";

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        getSystemService(AccessibilityManager.class).addTouchExplorationStateChangeListener(exploration);
        if (saved != null) {
            editing = saved.getBoolean("editing");
            sessionOwner = saved.getByteArray("sessionOwner");
            session = saved.getString("session", "");
        }
        if (!editing) open();
        imageInput.restore(saved);
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        imageInput.save(state);
        state.putBoolean("editing", editing);
        // Save only a route, never the WebView's form history, drafts or credentials.
        if (!session.isEmpty()) {
            state.putByteArray("sessionOwner", sessionOwner);
            state.putString("session", session);
        }
        super.onSaveInstanceState(state);
    }

    private void pair() { pair(false); }

    private void pair(boolean addHost) {
        if (editing || isFinishing() || isDestroyed()) return;
        editing = true;
        cancelBacks();
        if (client != null) client.deactivate();
        startActivityForResult(new Intent(this, PairActivity.class).putExtra("addHost", addHost), PAIR);
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request == ImageInput.PICK) {
            if (restorePage && !editing && !isFinishing()) open();
            imageInput.result(result, data);
            return;
        }
        if (request != PAIR) return;
        editing = false;
        if (result == RESULT_OK || (client != null && !client.vault.pairing.isCurrent())) open();
        else if (client == null) {
            // Android may have recreated this activity while settings were in
            // front. Restore the saved connection on Cancel, if one exists.
            open(false);
        }
    }

    private void open() {
        open(true);
    }

    @SuppressLint("SetJavaScriptEnabled")
    private void open(boolean pairIfMissing) {
        dispose();
        restorePage = false;
        Vault vault = new Vault(this);
        PhoneLink link = null;
        try { link = vault.link(); }
        catch (Exception e) { Toast.makeText(this, "无法读取本机配对，请重新连接。", Toast.LENGTH_LONG).show(); }
        if (link == null) {
            sessionOwner = null;
            session = "";
            if (pairIfMissing) pair();
            else {
                ShortcutActivity.take();
                finish();
            }
            return;
        }
        // Keep the route on address migration, discard it on a different pairing.
        byte[] owner = ownerFor(link);
        if (!Arrays.equals(owner, sessionOwner)) session = "";
        sessionOwner = owner;
        FrameLayout frame = new FrameLayout(this);
        page = new WebView(this);
        frame.addView(page);
        show(frame);
        WebSettings settings = page.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setAllowFileAccess(false);
        settings.setAllowContentAccess(false);
        settings.setCacheMode(WebSettings.LOAD_NO_CACHE);
        settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        settings.setGeolocationEnabled(false);
        client = new Client(vault, link);
        page.setWebViewClient(client);
        page.addJavascriptInterface(client, "LinyPhone");
        page.loadUrl(LOCAL);
    }

    private static byte[] ownerFor(PhoneLink link) {
        try {
            return MessageDigest.getInstance("SHA-256")
                .digest(("liny-route:" + link.token).getBytes(StandardCharsets.UTF_8));
        } catch (NoSuchAlgorithmException impossible) {
            throw new AssertionError(impossible);
        }
    }

    // A Wi-Fi -> cellular handoff can leave WebView continuously "online".
    // Observe only the default network, without requiring public Internet
    // validation for local TCP connections.
    @Override protected void onStart() {
        super.onStart();
        ConnectivityManager manager = getSystemService(ConnectivityManager.class);
        if (manager == null) return;
        ConnectivityManager.NetworkCallback listener = new ConnectivityManager.NetworkCallback() {
            @Override public void onAvailable(Network next) {
                if (monitor == this) networkChanged(next);
            }
            @Override public void onLost(Network lost) {
                if (monitor == this && lost.equals(network)) networkChanged(null);
            }
        };
        try {
            networkChanged(manager.getActiveNetwork());
            manager.registerDefaultNetworkCallback(listener, new Handler(Looper.getMainLooper()));
            monitor = listener;
        } catch (RuntimeException unavailable) {
            // WebView lifecycle events and normal polling are still usable.
            offline = false;
        }
    }

    private void networkChanged(Network next) {
        if (networkObserved && !Objects.equals(network, next)) networkPending = true;
        networkObserved = true;
        network = next;
        offline = next == null;
        notifyNetwork();
    }

    private void notifyNetwork() {
        if (!networkPending || !resumed || page == null || editing || !client.ready || !client.connected()) return;
        networkPending = false;
        page.evaluateJavascript("window.dispatchEvent(new CustomEvent('liny-network',{detail:" +
            (network != null) + "}))", null);
    }

    @Override protected void onPause() {
        shortcutEditor = null;
        resumed = false;
        cancelBacks();
        if (page != null) {
            // The native copy already includes the latest input, even if the
            // renderer is suspended before it can dispatch visibilitychange.
            client.background = true;
            client.drafts.flushSoon();
            if (client.active) page.evaluateJavascript("window.androidFlushDraft && window.androidFlushDraft()", null);
            client.rememberRoute(page);
            page.onPause();
        }
        super.onPause();
    }

    @Override protected void onStop() {
        ConnectivityManager.NetworkCallback old = monitor;
        monitor = null;
        if (old != null) {
            try { getSystemService(ConnectivityManager.class).unregisterNetworkCallback(old); }
            catch (RuntimeException ignored) { /* Already unregistered by the system. */ }
        }
        // Usually completed by onPause. Finish any last IME commit before
        // Android is free to reclaim the whole process.
        if (client != null) client.drafts.flush();
        super.onStop();
    }

    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        if (restorePage && !editing && !isFinishing()) open();
        refreshPairing();
        if (page == null || editing || isFinishing()) return;
        // A cancelled pairing returns its result while the WebView is still paused.
        // Reactivate the bridge before letting the page resume its requests.
        boolean reconnect = !client.active;
        client.active = true;
        client.background = false;
        client.drafts.flushSoon();
        receiveShortcut();
        page.onResume();
        page.evaluateJavascript("window.dispatchEvent(new Event('liny-images'))", null);
        if (networkPending) notifyNetwork();
        else if (reconnect) page.evaluateJavascript("window.dispatchEvent(new Event('online'))", null);
    }

    @Override public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        // Both activities can remain resumed in split screen. Rebind before
        // the user continues editing after another window changed the host.
        if (hasFocus) {
            refreshPairing();
            receiveShortcut();
            if (shortcutEditor != null) showEditorKeyboard();
        }
    }

    // A warm WebView can report document.hasFocus() before this window
    // regains input focus. Wait for the actual editor, not just the page.
    private void showEditorKeyboard() {
        Client source = shortcutEditor;
        if (source == null || source != client || !resumed || page == null || !page.hasWindowFocus()) return;
        WebView view = page;
        view.postOnAnimation(() -> {
            if (source != shortcutEditor || source != client || !resumed || view != page ||
                !view.hasWindowFocus() || !source.connected()) return;
            view.evaluateJavascript("!!document.activeElement?.matches('textarea:enabled:not([readonly])')", writable -> {
                if (source != shortcutEditor || source != client || !resumed || view != page ||
                    !view.hasWindowFocus()) return;
                shortcutEditor = null;
                if (!"true".equals(writable)) return;
                // Requesting focus again can move HTML focus back to the
                // first control in the dialog, losing the intended editor.
                if (!view.isFocused()) view.requestFocus();
                getSystemService(InputMethodManager.class).showSoftInput(view, InputMethodManager.SHOW_IMPLICIT);
            });
        });
    }

    private void receiveShortcut() {
        if (!resumed || editing || isFinishing() || page == null || !client.ready ||
            !client.connected() || !ShortcutActivity.waiting()) return;
        cancelBacks();
        page.evaluateJavascript("window.androidTakeShortcut && window.androidTakeShortcut()", null);
    }

    private void refreshPairing() {
        if (!editing && client != null && !isFinishing() && !isDestroyed()
            && !client.vault.pairing.isCurrent()) open();
    }

    @Override public void onBackPressed() {
        if (!resumed || editing || isFinishing()) return;
        if (page == null) { finish(); return; }
        if (++pendingBacks == 1) dispatchBack();
    }

    private void cancelBacks() {
        backRequest++;
        pendingBacks = 0;
    }

    private void dispatchBack() {
        long request = ++backRequest;
        page.evaluateJavascript("typeof androidBack==='function' && androidBack()", handled -> {
            // A late reply must not send a new page or a pairing activity to the background.
            if (request != backRequest || isFinishing()) return;
            if ("false".equals(handled)) {
                cancelBacks();
                moveTaskToBack(true);
            } else if (--pendingBacks > 0) {
                // Let a history.back() from the previous press deliver its popstate.
                page.postOnAnimation(() -> {
                    if (request == backRequest && !isFinishing()) dispatchBack();
                });
            }
        });
    }

    private void dispose() {
        cancelBacks();
        shortcutEditor = null;
        if (client != null) {
            client.deactivate();
            if (client.markup != null) client.markup.dismiss();
            client.drafts.detach(client.editor);
        }
        if (page != null) {
            if (page.getParent() instanceof FrameLayout) ((FrameLayout) page.getParent()).removeView(page);
            page.destroy();
        }
        client = null;
        page = null;
    }

    @Override protected void onDestroy() {
        getSystemService(AccessibilityManager.class).removeTouchExplorationStateChangeListener(exploration);
        dispose();
        super.onDestroy();
    }

    private static final class Request {
        final String method, path, json;
        final AtomicBoolean claimed = new AtomicBoolean();
        final PhoneLink.Read read;
        Request(String method, String path, String json, boolean reading) {
            this.method = method;
            this.path = path;
            this.json = json;
            read = reading ? new PhoneLink.Read() : null;
        }
    }

    /** Only bundled, allow-listed assets run in this WebView. No network navigation or external frames. */
    private final class Client extends WebViewClient {
        private final Vault vault;
        private final PhoneLink link;
        private final ImageStore photos;
        private ImageMarkup markup;
        private final ConcurrentHashMap<String, Request> staged = new ConcurrentHashMap<>();
        private final DraftWriter drafts;
        private final Object editor = new Object();
        private volatile boolean active = true, background;
        private final String initialSession = session;
        private boolean ready;
        Client(Vault vault, PhoneLink link) {
            this.vault = vault;
            this.link = link;
            photos = new ImageStore(vault, link);
            Context app = getApplicationContext();
            drafts = vault.drafts(link, () -> new Handler(Looper.getMainLooper()).post(() -> {
                if (vault.pairing.isCurrent()) Toast.makeText(app, "草稿未能写入手机，请检查可用空间。", Toast.LENGTH_LONG).show();
            }));
        }
        private boolean connected() { return active && vault.pairing.isCurrent(); }

        @JavascriptInterface public synchronized boolean prepare(String id, String method, String path, String body) {
            if (!connected()) { disconnected(); return false; }
            if (!id.matches("[a-f0-9]{32}")) return false;
            String route = path.split("\\?", 2)[0];
            boolean read = PhoneLink.promptRead(method, path) || "GET".equals(method) && (route.matches("/(state|session|diff|sources|receipt)")
                || path.startsWith("/computer/") && Vault.valid(path.substring(10)));
            boolean write = "POST".equals(method) && path.matches("/(send|send-images|work|compose|answer|action|revoke)");
            if (!read && !write) return false;
            return staged.putIfAbsent(id, new Request(method, path, body, read)) == null;
        }
        private synchronized void deactivate() {
            active = false;
            for (String id : staged.keySet()) discard(id);
        }
        @JavascriptInterface public void discard(String id) {
            Request req = staged.remove(id);
            if (req != null && req.read != null) req.read.cancel();
        }
        @JavascriptInterface public String readCancelled() {
            return connected() ? vault.readCancelled(link) : "";
        }
        @JavascriptInterface public boolean writeCancelled(String ids) {
            return connected() && vault.writeCancelled(link, ids);
        }
        @JavascriptInterface public String readWork() {
            if (!connected()) return null;
            String pending = drafts.pendingValue();
            return pending != null ? pending : vault.readWork(link);
        }
        @JavascriptInterface public boolean writeWork(String value) { return connected() && drafts.replace(value); }
        @JavascriptInterface public boolean stageDraft(String before, String row, String after) {
            if (!connected() || !drafts.stage(editor, before, row, after)) return false;
            if (background) drafts.flushSoon();
            return true;
        }
        @JavascriptInterface public boolean flushDraft() { return connected() && drafts.flush(); }
        @JavascriptInterface public String images() { return connected() ? photos.list() : "[]"; }
        @JavascriptInterface public boolean removeImage(String id) { return connected() && photos.remove(id); }
        @JavascriptInterface public boolean editImage(String source, String replacement) {
            if (!connected() || !ImageStore.valid(source) || !ImageStore.valid(replacement)
                || source.equals(replacement)) return false;
            runOnUiThread(() -> {
                if (client != this || !connected()) return;
                if (!resumed || markup != null || isFinishing() || isDestroyed()) {
                    editResult(source, replacement, false);
                    return;
                }
                cancelBacks();
                ImageMarkup dialog = new ImageMarkup(MainActivity.this, photos, source, replacement);
                markup = dialog;
                dialog.setOnDismissListener(ignored -> {
                    markup = null;
                    editResult(source, replacement, dialog.saved);
                });
                dialog.show();
            });
            return true;
        }
        private void editResult(String source, String replacement, boolean saved) {
            if (client != this || !connected()) return;
            page.evaluateJavascript("window.dispatchEvent(new CustomEvent('liny-image-edit',{detail:{source:'"
                + source + "',id:'" + replacement + "',saved:" + saved + "}}))", null);
        }
        @JavascriptInterface public boolean pickImage(String id) {
            if (!connected() || !ImageStore.valid(id)) return false;
            runOnUiThread(() -> { if (client == this && connected()) imageInput.pick(id); });
            return true;
        }
        @JavascriptInterface public String computers() {
            try { if (connected()) return vault.list(); }
            catch (Exception unavailable) {}
            return "[]";
        }
        @JavascriptInterface public boolean renameComputer(String id, String name) {
            try { return connected() && vault.rename(id, name); }
            catch (Exception unavailable) { return false; }
        }
        @JavascriptInterface public void addComputer() {
            runOnUiThread(() -> { if (resumed && client == this && connected()) pair(true); });
        }
        @JavascriptInterface public boolean selectComputer(String id, String sid) {
            try {
                if (!connected()) return false;
                PhoneLink selected = vault.link(id);
                if (selected == null || !vault.select(id)) return false;
                runOnUiThread(() -> {
                    if (client != this || isFinishing() || isDestroyed()) return;
                    sessionOwner = ownerFor(selected);
                    session = sid == null ? "" : sid;
                    open();
                });
                return true;
            } catch (Exception unavailable) { return false; }
        }
        @JavascriptInterface public void settings() {
            runOnUiThread(() -> { if (resumed && client == this && connected()) pair(); });
        }
        @JavascriptInterface public void disconnected() {
            runOnUiThread(() -> { if (resumed && client == this) refreshPairing(); });
        }

        // WebView may reject the browser clipboard operation even on the
        // bundled secure origin. Expose only writes from this active page.
        @JavascriptInterface public boolean copyText(String text) {
            if (text == null || background || !connected()) return false;
            try {
                getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText("Liny", text));
                return true;
            } catch (RuntimeException unavailable) {
                return false;
            }
        }

        @JavascriptInterface public boolean touchExploration() {
            return getSystemService(AccessibilityManager.class).isTouchExplorationEnabled();
        }
        @JavascriptInterface public String takeShortcut() {
            return connected() ? ShortcutActivity.take() : null;
        }
        @JavascriptInterface public void showShortcutKeyboard() {
            runOnUiThread(() -> {
                if (client != this || !resumed || !connected()) return;
                shortcutEditor = this;
                showEditorKeyboard();
            });
        }
        @JavascriptInterface public String resumeSession() { return connected() ? initialSession : ""; }

        @JavascriptInterface public void rememberSession(String sid) {
            runOnUiThread(() -> {
                if (client == this && connected() && sid != null) session = sid;
            });
        }

        @Override public void onPageFinished(WebView view, String url) {
            if (view != page || ready || !LOCAL.equals(url)) return;
            ready = true;
            notifyNetwork();
            // The bundled app already handles popstate, including a missing session.
            // Restore with replaceState so Back goes home even without an older entry.
            if (ShortcutActivity.waiting()) { receiveShortcut(); return; }
            if (!initialSession.isEmpty()) view.evaluateJavascript(
                "(() => { if (history.state) return; const sid = LinyPhone.resumeSession();"
                + "if (!sid) return; history.replaceState({sid}, '', '/');"
                + "dispatchEvent(new PopStateEvent('popstate', {state: history.state})); })()", null);
        }

        @Override public void doUpdateVisitedHistory(WebView view, String url, boolean reload) {
            if (LOCAL.equals(url)) rememberRoute(view);
        }

        private void rememberRoute(WebView view) {
            if (view == page && ready && connected()) {
                view.evaluateJavascript("LinyPhone.rememberSession((history.state || {}).sid || '')", null);
            }
        }

        @Override public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) { return true; }

        @Override public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
            if (view != page) return true;
            // Only detach and destroy the unusable WebView. The saved connection,
            // drafts and pending request IDs belong to the vault, not the renderer.
            dispose();
            if (editing || isFinishing() || isDestroyed()) return true;
            if (!detail.didCrash()) {
                // Android can reclaim a background renderer under memory pressure.
                if (resumed) open();
                else restorePage = true;
                return true;
            }
            // A crashing page should not put the application in a restart loop.
            FrameLayout frame = new FrameLayout(MainActivity.this);
            Button retry = new Button(MainActivity.this, null, 0, R.style.Action);
            retry.setText("页面意外关闭，点此重新加载");
            retry.setOnClickListener(v -> open());
            frame.addView(retry, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.CENTER));
            show(frame);
            return true;
        }

        @Override public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
            Uri uri = request.getUrl();
            if (!uri.toString().startsWith(LOCAL) || !"GET".equals(request.getMethod())) return error(403, "不支持的地址。");
            String path = uri.getPath();
            if (path == null) return error(404, "地址不存在。");
            if (path.startsWith("/native/") && !request.isForMainFrame()) return exchange(path.substring(8));
            if (path.startsWith("/image/") && !request.isForMainFrame() && connected()) {
                try {
                    byte[] bytes = photos.read(path.substring(7));
                    return respond(200, bytes[0] == (byte) 0x89 ? "image/png" : "image/jpeg",
                        new ByteArrayInputStream(bytes));
                } catch (Exception missing) { return error(404, "图片读取失败，请重新选择。"); }
            }
            String asset, mime;
            switch (path) {
                case "/": asset = "index.html"; mime = "text/html"; break;
                case "/app.css":
                    asset = getResources().getBoolean(R.bool.light) ? "app.css" : "app-night.css";
                    mime = "text/css";
                    break;
                case "/app.js": asset = "app.js"; mime = "application/javascript"; break;
                case "/bridge.js": asset = "bridge.js"; mime = "application/javascript"; break;
                case "/apple-touch-icon.png": case "/favicon.ico": asset = "touch.png"; mime = "image/png"; break;
                default: return error(404, "资源不存在。");
            }
            try { return respond(200, mime, getAssets().open(asset)); }
            catch (Exception e) { return error(404, "资源缺失。"); }
        }

        private WebResourceResponse exchange(String id) {
            // One claim per ID. Keep the read reachable until completion so
            // an abort can release a blocked interceptor on the old network.
            Request req = staged.get(id);
            if (req == null || !req.claimed.compareAndSet(false, true)) return error(503, "连接已更新。");
            try {
                if (!connected()) return error(503, "连接已更新。");
                // Other computers expose only their catalog. Fetching a
                // conversation could mark it read. Writes always go through
                // a freshly selected client and its own encrypted outbox.
                if (req.path.startsWith("/computer/") && "GET".equals(req.method)) {
                    PhoneLink device = vault.link(req.path.substring(10));
                    if (device == null) return error(404, "电脑已移除。");
                    JSONObject catalog = device.request("GET", "/state", new JSONObject(), req.read);
                    if (!connected() || staged.get(id) != req) return error(503, "连接已更新。");
                    return json(200, catalog.toString());
                }
                JSONObject body = new JSONObject(req.json);
                photos.prepare(req.path, body);
                if (!connected() || staged.get(id) != req) return error(503, "连接已更新。");
                JSONObject response = link.request(req.method, req.path, body, req.read);
                if ("/revoke".equals(req.path)) {
                    // A successful revocation outlives the requesting renderer. The
                    // vault rejects stale clears if another pairing took its place.
                    if (!vault.clear()) {
                        if (!vault.pairing.isCurrent()) return error(503, "连接已更新。");
                        // Do not let the shared page erase its draft or report a
                        // complete disconnect when only the desktop succeeded.
                        return error(507, "电脑已撤销配对，手机未能移除本地记录。请检查可用空间，再到「连接地址与配对」移除。");
                    }
                    runOnUiThread(() -> { if (resumed) refreshPairing(); });
                } else if (!connected()) return error(503, "连接已更新。");
                return json(200, response.toString());
            } catch (PhoneLink.Failure e) {
                // A relay can temporarily lose its channel list. Keep the local pairing for recovery.
                int status = e.status == 401 || e.status < 400 || e.status > 599 ? 503 : e.status;
                return error(status, e.getMessage());
            } catch (Exception e) {
                if (offline) return error(503, "手机暂时离线，恢复连接后继续同步。");
                return error(503, "暂时无法连接。请检查电脑是否在线、地址是否正确或配对是否已撤销。");
            } finally {
                staged.remove(id, req);
            }
        }
    }

    private static WebResourceResponse error(int status, String message) {
        return json(status, "{\"error\":" + JSONObject.quote(message) + "}");
    }

    private static WebResourceResponse json(int status, String data) {
        return respond(status, "application/json", new ByteArrayInputStream(data.getBytes(StandardCharsets.UTF_8)));
    }

    private static WebResourceResponse respond(int status, String type, InputStream body) {
        Map<String, String> headers = new HashMap<>();
        headers.put("Cache-Control", "no-store");
        headers.put("X-Content-Type-Options", "nosniff");
        headers.put("Content-Security-Policy", "default-src 'none'; script-src 'self'; connect-src 'self'; "
            + "img-src 'self' data: blob:; style-src 'self'; object-src 'none'; base-uri 'none'; "
            + "frame-ancestors 'none'; form-action 'none'");
        return new WebResourceResponse(type, type.startsWith("image/") ? null : "utf-8", status,
            status == 200 ? "OK" : "Error", headers, body);
    }
}
