package org.liny.phone;

import android.content.ComponentName;
import android.content.Intent;
import android.os.Bundle;
import android.view.Gravity;
import android.widget.TextView;
import android.widget.Toast;
import java.util.UUID;

/** Finish the copy while the sender's URI grant is alive, then resume Liny's
 * existing task without clearing a conversation or an open pairing screen. */
public final class ShareImageActivity extends PhoneActivity {
    private String scope, imageID;

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        TextView status = new TextView(this);
        status.setGravity(Gravity.CENTER);
        status.setText("正在导入图片…");
        show(status);
        try {
            Vault vault = new Vault(this);
            PhoneLink link = vault.link();
            if (link == null) {
                fail("请先连接电脑，再分享图片。");
                return;
            }
            ImageStore store = new ImageStore(vault, link);
            scope = store.scope;
            imageID = saved == null ? UUID.randomUUID().toString().replace("-", "") : saved.getString("imageID");
            if (saved != null && !scope.equals(saved.getString("scope"))) {
                fail("配对已更换，请重新分享图片。");
                return;
            }
            new ImageInput(this, () -> store, (id, result) -> {
                if (isFinishing() || isDestroyed()) return;
                if (!"added".equals(result) || !vault.pairing.isCurrent()) {
                    fail("图片导入失败，请重新分享。");
                    return;
                }
                startActivity(Intent.makeMainActivity(new ComponentName(this, MainActivity.class))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
                finish();
            }).share(getIntent(), imageID);
        } catch (Exception error) { fail("无法读取配对，请先打开 Liny。"); }
    }

    private void fail(String message) {
        Toast.makeText(this, message, Toast.LENGTH_LONG).show();
        finish();
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        state.putString("scope", scope);
        state.putString("imageID", imageID);
        super.onSaveInstanceState(state);
    }
}
