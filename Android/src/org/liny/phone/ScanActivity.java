package org.liny.phone;

import android.content.Intent;
import android.graphics.Color;
import android.graphics.ImageFormat;
import android.hardware.Camera;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.Gravity;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

/** The legacy preview API delivers an NV21 frame directly to ZXing, without Play Services. */
@SuppressWarnings("deprecation")
public final class ScanActivity extends PhoneActivity implements SurfaceHolder.Callback {
    static final String CHANGE_ADDRESS = "changeAddress";
    private static final String GUIDE = "对准电脑上的 Liny 配对二维码";
    private final ExecutorService decoder = Executors.newSingleThreadExecutor();
    private final AtomicBoolean reading = new AtomicBoolean();
    private long lastFrame;
    private TextView hint;
    private SurfaceView preview;
    private FrameLayout region;
    private float previewRatio;
    private Camera camera;
    private boolean resumed;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout screen = new LinearLayout(this);
        screen.setOrientation(LinearLayout.VERTICAL);
        screen.setBackgroundColor(getColor(R.color.paper));
        hint = new TextView(this);
        hint.setText(GUIDE);
        hint.setTextColor(getColor(R.color.ink));
        hint.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        hint.setGravity(Gravity.CENTER);
        hint.setTextSize(18);
        int space = Math.round(getResources().getDisplayMetrics().density * 16);
        hint.setPadding(space, space, space, space);
        screen.addView(hint);
        region = new FrameLayout(this);
        region.setBackgroundColor(Color.BLACK);
        preview = new SurfaceView(this);
        region.addView(preview);
        region.addOnLayoutChangeListener((v, l, t, r, b, oldL, oldT, oldR, oldB) -> fitPreview());
        screen.addView(region, new LinearLayout.LayoutParams(-1, 0, 1));
        Button back = new Button(this, null, 0, R.style.Action);
        back.setText("返回，改用粘贴链接");
        back.setOnClickListener(v -> finish());
        LinearLayout.LayoutParams action = new LinearLayout.LayoutParams(-1, -2);
        action.setMargins(space, space, space, space);
        screen.addView(back, action);
        show(screen);
        preview.getHolder().addCallback(this);
    }

    @Override protected void onResume() { super.onResume(); resumed = true; open(); }
    @Override protected void onPause() { resumed = false; stop(); super.onPause(); }
    @Override protected void onDestroy() {
        preview.getHolder().removeCallback(this);
        stop();
        decoder.shutdownNow();
        super.onDestroy();
    }
    @Override public void surfaceCreated(SurfaceHolder surface) { open(); }
    @Override public void surfaceDestroyed(SurfaceHolder surface) { stop(); }
    @Override public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {}

    private void stop() {
        Camera old = camera;
        camera = null;
        previewRatio = 0;
        if (old == null) return;
        // A disconnected camera can reject individual teardown calls. Always attempt release.
        try { old.setPreviewCallback(null); } catch (RuntimeException ignored) {}
        try { old.stopPreview(); } catch (RuntimeException ignored) {}
        try { old.release(); } catch (RuntimeException ignored) {}
    }

    private void unavailable() {
        stop();
        if (!resumed || isFinishing()) return;
        setResult(RESULT_CANCELED, new Intent().putExtra("failure", true));
        finish();
    }

    private void fitPreview() {
        if (previewRatio <= 0 || region.getWidth() <= 0 || region.getHeight() <= 0) return;
        int w = Math.min(region.getWidth(), Math.round(region.getHeight() * previewRatio));
        int h = Math.min(region.getHeight(), Math.round(w / previewRatio));
        FrameLayout.LayoutParams current = (FrameLayout.LayoutParams) preview.getLayoutParams();
        if (w != current.width || h != current.height)
            preview.setLayoutParams(new FrameLayout.LayoutParams(w, h, Gravity.CENTER));
    }

    private void detected(Camera source, String value) {
        if (!resumed || camera != source || isFinishing()) return;
        try {
            // A bare HTTPS origin is an address, not a new pairing. Keep scanning
            // so an unrelated QR doesn't close the camera and replace the draft.
            PhoneLink.Address address = new PhoneLink.Address(value);
            if (address.code == null && !getIntent().getBooleanExtra(CHANGE_ADDRESS, false)) {
                String message = "二维码缺少配对码，请扫描电脑上的 Liny 配对二维码";
                if (!message.contentEquals(hint.getText())) hint.setText(message);
                return;
            }
        } catch (PhoneLink.Failure ignored) {
            String message = "未识别链接，请对准 Liny 配对码";
            if (!message.contentEquals(hint.getText())) hint.setText(message);
            return;
        }
        stop();
        setResult(RESULT_OK, new Intent().putExtra("link", value));
        finish();
    }

    private void open() {
        if (!resumed || isFinishing() || camera != null || !preview.getHolder().getSurface().isValid()) return;
        try {
            hint.setText(GUIDE);
            Camera.CameraInfo info = new Camera.CameraInfo();
            int id = 0;
            for (int i = 0; i < Camera.getNumberOfCameras(); i++) {
                Camera.getCameraInfo(i, info);
                if (info.facing == Camera.CameraInfo.CAMERA_FACING_BACK) { id = i; break; }
            }
            Camera.getCameraInfo(id, info);
            camera = Camera.open(id);
            camera.setErrorCallback((error, source) -> {
                if (source == camera) unavailable();
            });
            Camera.Parameters params = camera.getParameters();
            Camera.Size best = params.getPreviewSize();
            for (Camera.Size size : params.getSupportedPreviewSizes()) {
                if (Math.abs(size.width - 1280) < Math.abs(best.width - 1280)) best = size;
            }
            params.setPreviewFormat(ImageFormat.NV21);
            params.setPreviewSize(best.width, best.height);
            List<String> modes = params.getSupportedFocusModes();
            if (modes != null && modes.contains(Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE))
                params.setFocusMode(Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE);
            camera.setParameters(params);
            int rotation = getWindowManager().getDefaultDisplay().getRotation();
            int device = rotation == Surface.ROTATION_90 ? 90 : rotation == Surface.ROTATION_180 ? 180
                : rotation == Surface.ROTATION_270 ? 270 : 0;
            int angle = info.facing == Camera.CameraInfo.CAMERA_FACING_FRONT
                ? (360 - (info.orientation + device) % 360) % 360 : (info.orientation - device + 360) % 360;
            camera.setDisplayOrientation(angle);
            int width = best.width, height = best.height;
            previewRatio = angle % 180 == 0 ? (float) width / height : (float) height / width;
            fitPreview();
            camera.setPreviewDisplay(preview.getHolder());
            camera.setPreviewCallback((frame, source) -> {
                if (frame == null || frame.length < width * height || source != camera || isFinishing()
                    || SystemClock.uptimeMillis() - lastFrame < 160
                    || !reading.compareAndSet(false, true)) return;
                lastFrame = SystemClock.uptimeMillis();
                decoder.execute(() -> {
                    String link = null;
                    try { link = QrDecoder.read(frame, width, height); }
                    finally { reading.set(false); }
                    if (link == null) return;
                    final String value = link;
                    runOnUiThread(() -> detected(source, value));
                });
            });
            camera.startPreview();
        } catch (Exception failure) {
            unavailable();
        }
    }
}
