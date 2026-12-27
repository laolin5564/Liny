package org.liny.phone;

import android.app.Activity;
import android.content.ComponentName;
import android.content.Intent;
import android.os.Bundle;
import java.util.concurrent.atomic.AtomicReference;

/** Static shortcuts can clear the task of their first activity. Keep this
 * entry point in a separate task and resume Liny just like its launcher icon. */
public final class ShortcutActivity extends Activity {
    // Both entries are navigation only. Never forward sender-provided extras,
    // session IDs, data URIs or text into the editor or the WebView.
    private static final AtomicReference<String> pending = new AtomicReference<>();

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        String action = getIntent().getAction();
        if ("org.liny.phone.OPEN_INBOX".equals(action)) pending.set("inbox");
        else if ("org.liny.phone.COMPOSE".equals(action)) pending.set("compose");
        else { finish(); return; }
        startActivity(Intent.makeMainActivity(new ComponentName(this, MainActivity.class))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP));
        finish();
    }

    static boolean waiting() { return pending.get() != null; }
    static String take() { return pending.getAndSet(null); }
}
