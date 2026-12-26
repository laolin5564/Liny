package org.liny.phone;

import android.app.Activity;
import android.graphics.Insets;
import android.os.Build;
import android.view.View;
import android.view.WindowInsets;

/** Fit both the system bars and the on-screen keyboard, including edge-to-edge Android windows. */
abstract class PhoneActivity extends Activity {
    final void show(View root) {
        if (Build.VERSION.SDK_INT >= 30) {
            getWindow().setDecorFitsSystemWindows(false);
            int left = root.getPaddingLeft(), right = root.getPaddingRight();
            int top = root.getPaddingTop(), bottom = root.getPaddingBottom();
            root.setOnApplyWindowInsetsListener((view, insets) -> {
                Insets bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout()
                    | WindowInsets.Type.ime());
                view.setPadding(left + bars.left, top + bars.top, right + bars.right, bottom + bars.bottom);
                return WindowInsets.CONSUMED;
            });
        }
        setContentView(root);
    }
}
