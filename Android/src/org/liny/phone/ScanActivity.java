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
    private final ExecutorService decoder = Executors.newSingleThreadExecutor();
    private final AtomicBoolean reading = new AtomicBoolean();
    private long lastFrame;
    private SurfaceView preview;
    private FrameLayout region;
    private Camera camera;
    private boolean resumed;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout screen = new LinearLayout(this);
        screen.setOrientation(LinearLayout.VERTICAL);
        screen.setBackgroundColor(Color.BLACK);
        TextView hint = new TextView(this);
        hint.setText("对准电脑上的 Liny 配对二维码");
        hint.setTextColor(Color.WHITE);
        hint.setGravity(Gravity.CENTER);
        hint.setTextSize(18);
        int space = (int) (getResources().getDisplayMetrics().density * 22);
        hint.setPadding(space, space, space, space);
        screen.addView(hint);
        region = new FrameLayout(this);
        preview = new SurfaceView(this);
        region.addView(preview);
        screen.addView(region, new LinearLayout.LayoutParams(-1, 0, 1));
        Button back = new Button(this);
        back.setText("返回，改用粘贴链接");
        back.setOnClickListener(v -> finish());
        screen.addView(back);
        show(screen);
        preview.getHolder().addCallback(this);
    }

    @Override protected void onResume() { super.onResume(); resumed = true; open(); }
    @Override protected void onPause() { resumed = false; stop(); super.onPause(); }
    @Override protected void onDestroy() { decoder.shutdownNow(); super.onDestroy(); }
    @Override public void surfaceCreated(SurfaceHolder surface) { open(); }
    @Override public void surfaceDestroyed(SurfaceHolder surface) { stop(); }
    @Override public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {}

    private void stop() {
        Camera old = camera;
        camera = null;
        if (old == null) return;
        old.setPreviewCallback(null);
        old.stopPreview();
        old.release();
    }

    private void open() {
        if (!resumed || camera != null || !preview.getHolder().getSurface().isValid()) return;
        try {
            Camera.CameraInfo info = new Camera.CameraInfo();
            int id = 0;
            for (int i = 0; i < Camera.getNumberOfCameras(); i++) {
                Camera.getCameraInfo(i, info);
                if (info.facing == Camera.CameraInfo.CAMERA_FACING_BACK) { id = i; break; }
            }
            Camera.getCameraInfo(id, info);
            camera = Camera.open(id);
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
            float ratio = angle % 180 == 0 ? (float) width / height : (float) height / width;
            int w = Math.min(region.getWidth(), Math.round(region.getHeight() * ratio));
            if (w > 0) preview.setLayoutParams(new FrameLayout.LayoutParams(w, Math.round(w / ratio), Gravity.CENTER));
            camera.setPreviewDisplay(preview.getHolder());
            camera.setPreviewCallback((frame, source) -> {
                if (frame == null || source != camera || SystemClock.uptimeMillis() - lastFrame < 160
                    || !reading.compareAndSet(false, true)) return;
                lastFrame = SystemClock.uptimeMillis();
                decoder.execute(() -> {
                    String link = null;
                    try { link = QrDecoder.read(frame, width, height); }
                    finally { reading.set(false); }
                    if (link == null) return;
                    final String value = link;
                    runOnUiThread(() -> {
                        if (camera != source || isFinishing()) return;
                        setResult(RESULT_OK, new Intent().putExtra("link", value));
                        finish();
                    });
                });
            });
            camera.startPreview();
        } catch (Exception failure) {
            stop();
            setResult(RESULT_CANCELED, new Intent().putExtra("failure", true));
            finish();
        }
    }
}
