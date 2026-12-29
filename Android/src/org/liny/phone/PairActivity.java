package org.liny.phone;

import android.Manifest;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Rect;
import android.os.Bundle;
import android.text.Editable;
import android.text.TextWatcher;
import android.view.KeyEvent;
import android.view.View;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.TextView;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public final class PairActivity extends PhoneActivity {
    private static final int CAMERA = 20;
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private Vault vault;
    private PhoneLink original;
    private boolean changing, busy, showingError;
    private String otherDraft = "";
    private EditText input;
    private TextView status;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        vault = new Vault(this);
        try { original = vault.link(); }
        catch (Exception ignored) { /* A new pairing can replace an unreadable entry. */ }
        show(getLayoutInflater().inflate(R.layout.pair, null));
        input = findViewById(R.id.link);
        status = findViewById(R.id.status);
        findViewById(R.id.label).setLabelFor(R.id.link);
        input.setImeOptions(input.getImeOptions() | EditorInfo.IME_FLAG_NO_EXTRACT_UI);
        input.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {}
            @Override public void afterTextChanged(Editable s) {
                if (showingError && !busy) hint();
            }
        });
        findViewById(R.id.scan).setOnClickListener(v -> {
            if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) scan();
            else requestPermissions(new String[]{Manifest.permission.CAMERA}, CAMERA);
        });
        findViewById(R.id.paste).setOnClickListener(v -> {
            ClipboardManager clipboard = getSystemService(ClipboardManager.class);
            ClipData clip = clipboard.getPrimaryClip();
            ClipData.Item item = clip != null && clip.getItemCount() > 0 ? clip.getItemAt(0) : null;
            CharSequence text = item == null ? null : item.getText();
            if (text == null && item != null && item.getUri() != null) text = item.getUri().toString();
            if (text == null || text.toString().trim().isEmpty()) {
                message(changing ? "请先复制电脑上的新地址。" : "请先复制电脑上的完整配对链接。", true);
                return;
            }
            input.setText(text.toString().trim());
            input.setSelection(input.length());
            reveal(findViewById(R.id.connect));
        });
        findViewById(R.id.connect).setOnClickListener(v -> connect(input.getText().toString()));
        input.setOnEditorActionListener((v, action, e) -> {
            if (e != null) {
                if (e.getKeyCode() != KeyEvent.KEYCODE_ENTER && e.getKeyCode() != KeyEvent.KEYCODE_NUMPAD_ENTER)
                    return false;
                if (e.getAction() != KeyEvent.ACTION_DOWN || e.getRepeatCount() != 0 || e.isCanceled()) return true;
            } else if (action != EditorInfo.IME_ACTION_GO && action != EditorInfo.IME_ACTION_DONE) return false;
            connect(input.getText().toString());
            return true;
        });
        if (original != null) {
            findViewById(R.id.mode).setVisibility(View.VISIBLE);
            findViewById(R.id.mode).setOnClickListener(v -> {
                String current = input.getText().toString();
                mode(!changing);
                otherDraft = current;
                reveal(findViewById(R.id.title));
            });
            findViewById(R.id.forget).setVisibility(View.VISIBLE);
            findViewById(R.id.forget).setOnClickListener(v -> {
                if (vault.clear() || !vault.pairing.isCurrent()) updated();
                else message("未能移除本地配对记录，请检查手机可用空间后重试。", true);
            });
            mode(state != null ? state.getBoolean("changing", true) : !getIntent().getBooleanExtra("addHost", false));
        } else hint();
    }

    private void updated() {
        setResult(RESULT_OK);
        finish();
    }

    @Override protected void onResume() {
        super.onResume();
        if (!vault.pairing.isCurrent()) updated();
    }

    private void mode(boolean change) {
        changing = change;
        ((TextView) findViewById(R.id.title)).setText(change ? "更改连接地址" : "添加电脑");
        ((TextView) findViewById(R.id.guide)).setText(change
            ? "当前地址 " + original.origin + "\n扫描原电脑的新二维码或粘贴地址。验证成功后保留配对、草稿和待发消息。"
            : "扫描电脑上的二维码，或粘贴完整配对链接。添加电脑后，原电脑的配对、草稿和待发消息仍会保留。");
        ((TextView) findViewById(R.id.label)).setText(change ? "或输入新地址" : "或输入配对链接");
        ((Button) findViewById(R.id.mode)).setText(change ? "添加电脑" : "保留配对，只改地址");
        ((Button) findViewById(R.id.connect)).setText(change ? "验证并保存" : "连接");
        input.setText(otherDraft);
        input.setSelection(input.length());
        hint();
    }

    private void hint() {
        message(changing ? "直连地址包含端口号，HTTPS 中继使用站点根地址。"
            : "直连和 HTTPS 中继均可用。首次连接需要含 #pair= 的完整链接。", false);
    }

    private void reveal(View target) {
        target.post(() -> {
            if (target.isShown()) {
                target.requestRectangleOnScreen(new Rect(0, 0, target.getWidth(), target.getHeight()), true);
            }
        });
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        state.putBoolean("changing", changing);
        super.onSaveInstanceState(state);
    }

    private void scan() {
        startActivityForResult(new Intent(this, ScanActivity.class)
            .putExtra(ScanActivity.CHANGE_ADDRESS, changing), CAMERA);
    }

    @Override public void onRequestPermissionsResult(int code, String[] permissions, int[] grants) {
        super.onRequestPermissionsResult(code, permissions, grants);
        if (code != CAMERA) return;
        if (grants.length > 0 && grants[0] == PackageManager.PERMISSION_GRANTED) scan();
        else message("未开启相机权限，仍可粘贴链接连接。", true);
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request != CAMERA || data == null) return;
        if (result == RESULT_OK) {
            String value = data.getStringExtra("link");
            input.setText(value);
            connect(value);
        } else if (data.hasExtra("failure")) message("相机暂时不可用，请粘贴链接连接。", true);
    }

    private void message(String text, boolean error) {
        showingError = error;
        status.setTextColor(getColor(error ? R.color.accent : R.color.muted));
        status.setText(text);
        if (error || busy) reveal(status);
    }

    private void busy(boolean value) {
        busy = value;
        for (int id : new int[]{R.id.mode, R.id.forget, R.id.paste, R.id.connect, R.id.link, R.id.scan}) {
            findViewById(id).setEnabled(!value);
        }
    }

    private void connect(String value) {
        if (busy) return;
        // An invalid paste must not supersede a valid connection in another window.
        if (value == null || value.trim().isEmpty()) {
            input.requestFocus();
            message(changing ? "请输入原电脑的新地址，或扫描二维码。" : "请粘贴配对链接，或扫描二维码。", true);
            return;
        }
        try {
            PhoneLink.Address address = new PhoneLink.Address(value);
            if (!changing && address.code == null) {
                message("链接缺少配对码。请复制含 #pair= 的完整链接，或扫描二维码。", true);
                return;
            }
        } catch (PhoneLink.Failure e) {
            message(changing ? "请使用 liny://主机:端口 或 https://中继域名，也可以扫描原电脑的新二维码。" : e.getMessage(), true);
            return;
        }
        long attempt = vault.pairing.begin();
        if (attempt == 0) { updated(); return; }
        getSystemService(InputMethodManager.class).hideSoftInputFromWindow(input.getWindowToken(), 0);
        busy(true);
        message(changing ? "正在验证原配对…" : "正在连接电脑…", false);
        PhoneLink previous = changing ? original : null;
        worker.execute(() -> {
            PhoneLink next = null;
            String issue;
            try {
                next = PhoneLink.connect(value, previous);
                issue = "";
            } catch (PhoneLink.Failure e) {
                if (e.status == 401 && previous != null) issue = "新地址未识别原配对。请核对地址，或选择「添加电脑」。";
                else if (e.status == 503 && previous != null) issue = e.getMessage() + " 原地址仍保留。";
                else issue = e.getMessage();
            } catch (javax.net.ssl.SSLException e) { issue = "HTTPS 证书验证失败，请检查中继域名与证书。"; }
            catch (Exception e) {
                issue = previous == null
                    ? "无法连接。请检查手机和电脑能否互访、配对码是否有效。若 .local 地址不可用，请在电脑改用局域网 IP。"
                    : "无法验证原配对。请确认新地址能访问原电脑。若电脑已移除此手机，请选择「添加电脑」。";
            }
            final String error = issue;
            final PhoneLink result = next;
            runOnUiThread(() -> {
                if (isFinishing() || isDestroyed()) return;
                if (!vault.pairing.isCurrent()) { updated(); return; }
                busy(false);
                if (result == null) { message(error, true); return; }
                try {
                    if (!vault.save(attempt, result, previous != null)) {
                        message("其他窗口已发起新的连接。", true);
                        return;
                    }
                    input.setText("");
                    updated();
                } catch (Exception e) { message("手机未能保存配对，请检查系统密钥和可用空间。", true); }
            });
        });
    }

    @Override protected void onDestroy() {
        worker.shutdownNow();
        super.onDestroy();
    }
}
