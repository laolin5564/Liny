package org.liny.phone;

import android.annotation.SuppressLint;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.webkit.JavascriptInterface;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;
import android.widget.Toast;
import org.json.JSONObject;
import java.io.ByteArrayInputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

public final class MainActivity extends PhoneActivity {
    private static final String LOCAL = "https://appassets.androidplatform.net/";
    private static final int PAIR = 10;
    private Vault vault;
    private WebView page;
    private Client client;
    private boolean editing;

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        vault = new Vault(this);
        if (saved != null && saved.getBoolean("editing")) editing = true;
        else open();
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        state.putBoolean("editing", editing);
        super.onSaveInstanceState(state);
    }

    private void pair() {
        if (editing || isFinishing()) return;
        editing = true;
        if (client != null) client.active = false;
        startActivityForResult(new Intent(this, PairActivity.class), PAIR);
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request != PAIR) return;
        editing = false;
        if (result == RESULT_OK) open();
        else if (client != null) {
            client.active = true;
            page.evaluateJavascript("window.dispatchEvent(new Event('online'))", null);
        } else finish();
    }

    @SuppressLint("SetJavaScriptEnabled")
    private void open() {
        dispose();
        PhoneLink link = null;
        try { link = vault.link(); }
        catch (Exception e) { Toast.makeText(this, "无法读取本机配对，请重新连接。", Toast.LENGTH_LONG).show(); }
        if (link == null) { pair(); return; }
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
        client = new Client(link);
        page.setWebViewClient(client);
        page.addJavascriptInterface(client, "LinyPhone");
        page.loadUrl(LOCAL);
    }

    @Override protected void onPause() {
        if (page != null) page.onPause();
        super.onPause();
    }

    @Override protected void onResume() {
        super.onResume();
        if (page != null) page.onResume();
    }

    @Override public void onBackPressed() {
        if (page == null) { finish(); return; }
        page.evaluateJavascript("typeof androidBack==='function' && androidBack()", handled -> {
            if (!"true".equals(handled)) moveTaskToBack(true);
        });
    }

    private void dispose() {
        if (client != null) client.active = false;
        if (page != null) {
            page.removeJavascriptInterface("LinyPhone");
            if (page.getParent() instanceof FrameLayout) ((FrameLayout) page.getParent()).removeView(page);
            page.destroy();
        }
        client = null;
        page = null;
    }

    @Override protected void onDestroy() {
        dispose();
        super.onDestroy();
    }

    private static final class Request {
        final String method, path, json;
        Request(String method, String path, String json) {
            this.method = method;
            this.path = path;
            this.json = json;
        }
    }

    /** Only bundled, allow-listed assets run in this WebView. No network navigation or external frames. */
    private final class Client extends WebViewClient {
        private final PhoneLink link;
        private final ConcurrentHashMap<String, Request> staged = new ConcurrentHashMap<>();
        private volatile boolean active = true, revoked = false;
        Client(PhoneLink link) { this.link = link; }

        @JavascriptInterface public boolean prepare(String id, String method, String path, String body) {
            if (!active || !id.matches("[a-f0-9]{32}")) return false;
            String route = path.split("\\?", 2)[0];
            boolean read = "GET".equals(method) && route.matches("/(state|session|diff|sources)");
            boolean write = "POST".equals(method) && path.matches("/(send|work|compose|answer|action|revoke)");
            if (!read && !write) return false;
            return staged.putIfAbsent(id, new Request(method, path, body)) == null;
        }
        @JavascriptInterface public void discard(String id) { staged.remove(id); }
        @JavascriptInterface public String readWork() { return active ? vault.readWork(link) : null; }
        @JavascriptInterface public boolean writeWork(String value) { return active && vault.writeWork(link, value); }
        @JavascriptInterface public void settings() {
            runOnUiThread(() -> { if (active && client == this) pair(); });
        }
        @JavascriptInterface public void disconnected() {
            runOnUiThread(() -> {
                if (active && revoked && client == this) { vault.clear(); open(); }
            });
        }

        @Override public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) { return true; }

        @Override public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
            Uri uri = request.getUrl();
            if (!uri.toString().startsWith(LOCAL) || !"GET".equals(request.getMethod())) return error(403, "不支持的地址。");
            String path = uri.getPath();
            if (path == null) return error(404, "地址不存在。");
            if (path.startsWith("/native/") && !request.isForMainFrame()) return exchange(path.substring(8));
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
            Request req = staged.remove(id);
            if (!active || req == null) return error(503, "连接已更新。");
            try {
                JSONObject response = link.request(req.method, req.path, new JSONObject(req.json));
                if ("/revoke".equals(req.path)) revoked = true;
                return json(200, response.toString());
            } catch (PhoneLink.Failure e) {
                // A relay can temporarily lose its channel list. Keep the local pairing for recovery.
                int status = e.status == 401 || e.status < 400 || e.status > 599 ? 503 : e.status;
                return error(status, e.getMessage());
            } catch (Exception e) {
                return error(503, "暂时无法连接。请检查电脑是否在线、地址是否正确或配对是否已撤销。");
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
        return new WebResourceResponse(type, type.equals("image/png") ? null : "utf-8", status,
            status == 200 ? "OK" : "Error", headers, body);
    }
}
