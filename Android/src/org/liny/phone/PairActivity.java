package org.liny.phone;

import android.Manifest;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Bundle;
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
    private boolean changing, busy;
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
        findViewById(R.id.scan).setOnClickListener(v -> {
            if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) scan();
            else requestPermissions(new String[]{Manifest.permission.CAMERA}, CAMERA);
        });
        findViewById(R.id.paste).setOnClickListener(v -> {
            ClipboardManager clipboard = getSystemService(ClipboardManager.class);
            ClipData clip = clipboard.getPrimaryClip();
            CharSequence text = clip != null && clip.getItemCount() > 0 ? clip.getItemAt(0).getText() : null;
            if (text == null) { message("剪贴板内没有文本，请粘贴电脑上的链接。", true); return; }
            input.setText(text.toString().trim());
            input.setSelection(input.length());
        });
        findViewById(R.id.connect).setOnClickListener(v -> connect(input.getText().toString()));
        input.setOnEditorActionListener((v, action, e) -> {
            boolean enter = e != null && e.getAction() == KeyEvent.ACTION_DOWN && e.getKeyCode() == KeyEvent.KEYCODE_ENTER;
            if (action != EditorInfo.IME_ACTION_GO && !enter) return false;
            connect(input.getText().toString());
            return true;
        });
        if (original != null) {
            findViewById(R.id.mode).setVisibility(View.VISIBLE);
            findViewById(R.id.mode).setOnClickListener(v -> mode(!changing));
            findViewById(R.id.forget).setVisibility(View.VISIBLE);
            findViewById(R.id.forget).setOnClickListener(v -> {
                vault.clear();
                setResult(RESULT_OK);
                finish();
            });
            mode(state == null || state.getBoolean("changing", true));
        }
    }

    private void mode(boolean change) {
        changing = change;
        ((TextView) findViewById(R.id.title)).setText(change ? "更改连接地址" : "与新电脑配对");
        ((TextView) findViewById(R.id.guide)).setText(change
            ? "当前地址：" + original.origin + "\n扫描原电脑的新二维码或粘贴地址。验证成功后保留配对和待发消息。"
            : "扫描新电脑的二维码，或粘贴配对链接。新配对成功后将替换本机原有记录和待发消息。");
        ((TextView) findViewById(R.id.label)).setText(change ? "或输入新地址" : "或输入配对链接");
        ((Button) findViewById(R.id.mode)).setText(change ? "重新配对" : "保留配对，只改地址");
        ((Button) findViewById(R.id.connect)).setText(change ? "验证并保存" : "连接");
        input.setText("");
        message("支持局域网直连和自托管 HTTPS 中继。", false);
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        state.putBoolean("changing", changing);
        super.onSaveInstanceState(state);
    }

    private void scan() { startActivityForResult(new Intent(this, ScanActivity.class), CAMERA); }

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
        status.setTextColor(getColor(error ? R.color.accent : R.color.muted));
        status.setText(text);
    }

    private void busy(boolean value) {
        busy = value;
        for (int id : new int[]{R.id.mode, R.id.forget, R.id.paste, R.id.connect, R.id.link, R.id.scan}) {
            findViewById(id).setEnabled(!value);
        }
    }

    private void connect(String value) {
        if (busy) return;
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
            } catch (PhoneLink.Failure e) { issue = e.getMessage(); }
            catch (javax.net.ssl.SSLException e) { issue = "HTTPS 证书验证失败，请检查中继域名与证书。"; }
            catch (Exception e) {
                issue = "无法连接。请检查手机和电脑能否互访、配对码是否有效。若 .local 地址不可用，请在电脑改用局域网 IP。";
            }
            final String error = issue;
            final PhoneLink result = next;
            runOnUiThread(() -> {
                if (isFinishing() || isDestroyed()) return;
                busy(false);
                if (result == null) { message(error, true); return; }
                try {
                    vault.save(result, previous != null);
                    input.setText("");
                    setResult(RESULT_OK);
                    finish();
                } catch (Exception e) { message("手机未能保存配对，请检查系统密钥和可用空间。", true); }
            });
        });
    }

    @Override protected void onDestroy() {
        worker.shutdownNow();
        super.onDestroy();
    }
}
