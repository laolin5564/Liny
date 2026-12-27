package org.liny.phone;

import android.app.Activity;
import android.graphics.Insets;
import android.os.Build;
import android.view.View;
import android.view.WindowInsets;
import android.widget.FrameLayout;
import android.widget.ScrollView;

/** Fit both the system bars and the on-screen keyboard, including edge-to-edge Android windows. */
abstract class PhoneActivity extends Activity {
    final void show(View root) {
        if (Build.VERSION.SDK_INT >= 30) {
            getWindow().setDecorFitsSystemWindows(false);
            // ScrollView reveals the focused editor using its viewport height. Padding
            // inside that viewport can leave the field behind the landscape keyboard.
            if (root instanceof ScrollView) {
                FrameLayout viewport = new FrameLayout(this);
                viewport.addView(root, FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT);
                root = viewport;
            }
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
