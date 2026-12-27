package org.liny.phone;

import android.app.Activity;
import android.app.Dialog;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Insets;
import android.graphics.Paint;
import android.graphics.Rect;
import android.graphics.RectF;
import android.os.Build;
import android.os.Bundle;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.io.IOException;
import java.util.ArrayList;
import java.util.List;

import static android.view.ViewGroup.LayoutParams.MATCH_PARENT;
import static android.view.ViewGroup.LayoutParams.WRAP_CONTENT;

/** A native editor for an unsubmitted draft. Edits stay in source pixel
 * coordinates, so resizing and undo never resample the underlying image. */
final class ImageMarkup extends Dialog {
    private final Activity owner;
    private final ImageStore store;
    private final String source, replacement;
    private final ArrayList<Step> steps = new ArrayList<>();
    private final Rect region = new Rect();
    private Surface surface;
    private Button circle, crop, undo, done;
    private TextView title, hint;
    private Bitmap original;
    private boolean cropping, saving;
    private volatile boolean closed;
    boolean saved;

    ImageMarkup(Activity owner, ImageStore store, String source, String replacement) {
        super(owner, R.style.AppTheme);
        this.owner = owner;
        this.store = store;
        this.source = source;
        this.replacement = replacement;
        setOwnerActivity(owner);
    }

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        Window window = getWindow();
        window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN);
        LinearLayout root = new LinearLayout(owner);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(owner.getColor(R.color.paper));
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false);
            root.setOnApplyWindowInsetsListener((view, insets) -> {
                Insets safe = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                view.setPadding(safe.left, safe.top, safe.right, safe.bottom);
                return WindowInsets.CONSUMED;
            });
        }
        LinearLayout header = row();
        header.addView(action("取消", this::cancel));
        title = label("正在读取图片…", R.color.ink, 15);
        header.addView(title, new LinearLayout.LayoutParams(0, WRAP_CONTENT, 1));
        done = action("完成", this::finishEdit);
        done.setBackgroundResource(R.drawable.primary);
        done.setTextColor(owner.getColor(R.color.contrast));
        header.addView(done);
        root.addView(header, MATCH_PARENT, WRAP_CONTENT);
        surface = new Surface();
        root.addView(surface, new LinearLayout.LayoutParams(MATCH_PARENT, 0, 1));
        hint = label("", R.color.muted, 13);
        hint.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        hint.setPadding(dp(8), dp(6), dp(8), 0);
        root.addView(hint, MATCH_PARENT, WRAP_CONTENT);
        LinearLayout tools = row();
        circle = action("圈选", () -> select(false));
        crop = action("裁剪", () -> select(true));
        undo = action("撤销", this::undo);
        for (Button b : new Button[]{circle, crop, undo}) {
            tools.addView(b, new LinearLayout.LayoutParams(0, WRAP_CONTENT, 1));
        }
        root.addView(tools, MATCH_PARENT, WRAP_CONTENT);
        setContentView(root);
        window.setLayout(MATCH_PARENT, MATCH_PARENT);
        update();
        ImageInput.worker.execute(this::load);
    }

    private int dp(int n) { return Math.round(n * owner.getResources().getDisplayMetrics().density); }

    private LinearLayout row() {
        LinearLayout row = new LinearLayout(owner);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(dp(10), dp(6), dp(10), dp(6));
        return row;
    }

    private TextView label(String text, int color, int sp) {
        TextView label = new TextView(owner);
        label.setText(text);
        label.setGravity(Gravity.CENTER);
        label.setTextColor(owner.getColor(color));
        label.setTextSize(sp);
        return label;
    }

    private Button action(String text, Runnable action) {
        Button b = new Button(owner, null, 0, R.style.Action);
        b.setText(text);
        b.setTextSize(16);
        b.setMinimumWidth(dp(66));
        b.setMinHeight(dp(46));
        b.setPadding(dp(12), 0, dp(12), 0);
        b.setOnClickListener(v -> action.run());
        return b;
    }

    private void load() {
        try {
            byte[] bytes = store.read(source);
            Bitmap image = BitmapFactory.decodeByteArray(bytes, 0, bytes.length);
            if (image == null) throw new IOException();
            owner.runOnUiThread(() -> {
                if (closed) { image.recycle(); return; }
                original = image;
                region.set(0, 0, image.getWidth(), image.getHeight());
                update();
            });
        } catch (Exception | OutOfMemoryError failed) {
            owner.runOnUiThread(() -> {
                if (!closed) title.setText("图片读取失败，请重新选择");
            });
        }
    }

    @Override public void dismiss() {
        closed = true;
        super.dismiss();
    }

    private void select(boolean cropMode) {
        surface.drag = null;
        surface.tracking = false;
        cropping = cropMode;
        update();
    }

    private void update() {
        boolean ready = original != null && !saving;
        surface.setEnabled(ready);
        circle.setSelected(!cropping);
        crop.setSelected(cropping);
        for (Button b : new Button[]{circle, crop, undo, done}) {
            boolean enabled = ready && (b != undo || !steps.isEmpty());
            b.setEnabled(enabled);
            b.setAlpha(enabled ? 1 : .45f);
            if (b != done) {
                b.setBackgroundResource(b.isSelected() ? R.drawable.secondary : 0);
                b.setTextColor(owner.getColor(b.isSelected() ? R.color.accent : R.color.ink));
            }
        }
        if (ready) {
            title.setText(region.width() + " × " + region.height());
            hint.setText(cropping ? "拖框保留选中区域，松手预览裁剪" : "在图片上拖动，圈出要标注的位置");
        } else if (saving) hint.setText("正在保存图片…");
        surface.invalidate();
    }

    private void undo() {
        if (steps.isEmpty()) return;
        steps.remove(steps.size() - 1);
        region.set(0, 0, original.getWidth(), original.getHeight());
        for (Step step : steps) if (step.crop) region.set(step.box);
        select(cropping);
    }

    private void finishEdit() {
        if (saving) return;
        if (steps.isEmpty()) { cancel(); return; }
        saving = true;
        surface.drag = null;
        update();
        final Bitmap image = original;
        final Rect area = new Rect(region);
        final List<Step> history = new ArrayList<>(steps);
        ImageInput.worker.execute(() -> {
            try {
                if (closed) return;
                Bitmap result = Bitmap.createBitmap(area.width(), area.height(), Bitmap.Config.ARGB_8888);
                Canvas canvas = new Canvas(result);
                canvas.translate(-area.left, -area.top);
                drawImage(canvas, image, area, history);
                byte[] bytes = ImageInput.encodePixels(result, false);
                if (closed) return;
                store.save(replacement, bytes);
                owner.runOnUiThread(() -> {
                    if (closed) {
                        ImageInput.worker.execute(() -> store.remove(replacement));
                        return;
                    }
                    saved = true;
                    dismiss();
                });
            } catch (Exception | OutOfMemoryError failed) {
                owner.runOnUiThread(() -> {
                    if (closed) return;
                    saving = false;
                    update();
                    hint.setText("图片保存失败，原图已保留。请检查可用空间后重试。");
                });
            }
        });
    }

    private static final class Step {
        final Rect box;
        final boolean crop;
        final float width;
        Step(Rect box, boolean crop, float width) {
            this.box = box;
            this.crop = crop;
            this.width = width;
        }
        void oval(Canvas canvas, Paint pen) {
            pen.setColor(Color.WHITE);
            pen.setStrokeWidth(width * 1.65f);
            canvas.drawOval(box.left, box.top, box.right, box.bottom, pen);
            pen.setColor(0xffe02c32);
            pen.setStrokeWidth(width);
            canvas.drawOval(box.left, box.top, box.right, box.bottom, pen);
        }
    }

    private static void drawImage(Canvas canvas, Bitmap image, Rect area, List<Step> history) {
        canvas.drawBitmap(image, area, area, new Paint(Paint.FILTER_BITMAP_FLAG));
        Paint pen = new Paint(Paint.ANTI_ALIAS_FLAG);
        pen.setStyle(Paint.Style.STROKE);
        for (Step step : history) if (!step.crop) step.oval(canvas, pen);
    }

    private final class Surface extends View {
        final RectF bounds = new RectF();
        final Paint pen = new Paint(Paint.ANTI_ALIAS_FLAG);
        final int slop = ViewConfiguration.get(owner).getScaledTouchSlop();
        float scale, startX, startY;
        Step drag;
        boolean tracking;

        Surface() {
            super(owner);
            setBackgroundColor(0xff191a1c);
            setContentDescription("图片编辑区");
            pen.setStyle(Paint.Style.STROKE);
        }

        @Override protected void onSizeChanged(int w, int h, int oldW, int oldH) {
            tracking = false;
            drag = null;
        }

        @Override protected void onDraw(Canvas canvas) {
            if (original == null || region.isEmpty()) return;
            // Very long screenshots can exceed this GPU's texture dimensions.
            if (canvas.isHardwareAccelerated() && (original.getWidth() > canvas.getMaximumBitmapWidth()
                || original.getHeight() > canvas.getMaximumBitmapHeight())) {
                setLayerType(LAYER_TYPE_SOFTWARE, null);
                return;
            }
            scale = Math.min((float) getWidth() / region.width(), (float) getHeight() / region.height());
            float x = (getWidth() - region.width() * scale) / 2;
            float y = (getHeight() - region.height() * scale) / 2;
            bounds.set(x, y, getWidth() - x, getHeight() - y);
            canvas.save();
            canvas.clipRect(bounds);
            canvas.translate(x, y);
            canvas.scale(scale, scale);
            canvas.translate(-region.left, -region.top);
            drawImage(canvas, original, region, steps);
            if (drag != null && !drag.crop) drag.oval(canvas, pen);
            if (drag != null && drag.crop) {
                canvas.save();
                canvas.clipOutRect(drag.box);
                canvas.drawColor(0x99000000);
                canvas.restore();
                pen.setColor(Color.WHITE);
                pen.setStrokeWidth(dp(2) / scale);
                canvas.drawRect(drag.box, pen);
            }
            canvas.restore();
        }

        @Override public boolean onTouchEvent(MotionEvent event) {
            if (!isEnabled() || original == null || scale <= 0) return false;
            int action = event.getActionMasked();
            if (event.getPointerCount() != 1 || action == MotionEvent.ACTION_CANCEL) {
                tracking = false;
                drag = null;
                invalidate();
                return true;
            }
            float x = Math.max(region.left, Math.min(region.right, (event.getX() - bounds.left) / scale + region.left));
            float y = Math.max(region.top, Math.min(region.bottom, (event.getY() - bounds.top) / scale + region.top));
            if (action == MotionEvent.ACTION_DOWN) {
                tracking = true;
                startX = x;
                startY = y;
                return true;
            }
            if (!tracking) return true;
            Rect box = new Rect((int) Math.min(x, startX), (int) Math.min(y, startY),
                (int) Math.ceil(Math.max(x, startX)), (int) Math.ceil(Math.max(y, startY)));
            // A tap with a little finger movement must not crop a photo to a dot.
            drag = x == startX || y == startY || Math.hypot(x - startX, y - startY) * scale <= slop
                ? null : new Step(box, cropping, Math.max(1f, dp(3) / scale));
            if (action == MotionEvent.ACTION_UP) {
                tracking = false;
                if (drag != null) {
                    steps.add(drag);
                    if (cropping) region.set(drag.box);
                    select(false);
                }
                drag = null;
                performClick();
            }
            invalidate();
            return true;
        }

        @Override public boolean performClick() { super.performClick(); return true; }
    }
}
