package org.liny.phone;

import android.app.Activity;
import android.content.ContentResolver;
import android.content.Intent;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.ImageDecoder;
import android.graphics.Matrix;
import android.media.ExifInterface;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.concurrent.Executor;
import java.util.concurrent.Executors;
import java.util.function.BiConsumer;
import java.util.function.Supplier;

/** Import through a one-time read grant. Never pass a content URI to the WebView. */
final class ImageInput {
    static final int PICK = 11;
    static final Executor worker = Executors.newSingleThreadExecutor();
    private final Activity activity;
    private final Supplier<ImageStore> current;
    private final BiConsumer<String, String> notify;
    private String pickID, pickScope;

    ImageInput(Activity activity, Supplier<ImageStore> current, BiConsumer<String, String> notify) {
        this.activity = activity;
        this.current = current;
        this.notify = notify;
    }

    void restore(Bundle state) {
        if (state != null) {
            pickID = state.getString("pickID");
            pickScope = state.getString("pickScope");
        }
    }

    void save(Bundle state) {
        state.putString("pickID", pickID);
        state.putString("pickScope", pickScope);
    }

    void pick(String id) {
        ImageStore store = current.get();
        if (pickID != null || store == null || !ImageStore.valid(id)) {
            notify.accept(id, "error");
            return;
        }
        pickID = id;
        pickScope = store.scope;
        if (Build.VERSION.SDK_INT >= 33) {
            try {
                activity.startActivityForResult(new Intent("android.provider.action.PICK_IMAGES").setType("image/*"), PICK);
                return;
            } catch (RuntimeException missing) { /* Keep the system document picker as a fallback. */ }
        }
        Intent pick = new Intent(Intent.ACTION_OPEN_DOCUMENT).setType("image/*")
            .addCategory(Intent.CATEGORY_OPENABLE).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        try { activity.startActivityForResult(pick, PICK); }
        catch (RuntimeException missing) {
            try { activity.startActivityForResult(pick.setAction(Intent.ACTION_GET_CONTENT), PICK); }
            catch (RuntimeException failed) { pickID = null; notify.accept(id, "error"); }
        }
    }

    void result(int code, Intent data) {
        String id = pickID;
        pickID = null;
        ImageStore store = current.get();
        if (id == null || store == null || !store.scope.equals(pickScope)) return;
        if (code != Activity.RESULT_OK) notify.accept(id, "cancelled");
        else load(store, id, data == null ? null : data.getData());
    }

    void share(Intent intent, String id) {
        if (!Intent.ACTION_SEND.equals(intent.getAction()) || intent.getType() == null
            || !intent.getType().startsWith("image/")) {
            notify.accept(id, "error");
            return;
        }
        ImageStore store = current.get();
        Uri uri = null;
        try {
            Object stream = intent.getParcelableExtra(Intent.EXTRA_STREAM);
            if (stream instanceof Uri) uri = (Uri) stream;
            if (uri == null && intent.getClipData() != null && intent.getClipData().getItemCount() == 1)
                uri = intent.getClipData().getItemAt(0).getUri();
        } catch (RuntimeException malformed) { /* Missing URI is reported below. */ }
        load(store, id, uri);
    }

    private void load(ImageStore store, String id, Uri uri) {
        worker.execute(() -> {
            try {
                if (uri == null || !ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) throw new IOException();
                byte[] bytes = encode(activity.getContentResolver(), uri);
                store.save(id, bytes);
                activity.runOnUiThread(() -> notify.accept(id, "added"));
            } catch (Exception | OutOfMemoryError failed) {
                activity.runOnUiThread(() -> notify.accept(id, "error"));
            }
        });
    }

    // Strip EXIF location. Keep screenshots lossless where the transport allows it.
    private static byte[] encode(ContentResolver resolver, Uri uri) throws IOException {
        boolean jpeg = "image/jpeg".equals(resolver.getType(uri));
        Bitmap bitmap = Build.VERSION.SDK_INT >= 28 ? modern(resolver, uri) : legacy(resolver, uri);
        return encodePixels(bitmap, jpeg);
    }

    // Takes ownership of the rendered bitmap, including on failure.
    static byte[] encodePixels(Bitmap bitmap, boolean jpeg) throws IOException {
        if (bitmap == null) throw new IOException();
        try {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            if (!jpeg && bitmap.compress(Bitmap.CompressFormat.PNG, 100, out) && out.size() <= ImageStore.MAX_BYTES)
                return out.toByteArray();
            while (true) {
                out.reset();
                if (!bitmap.compress(Bitmap.CompressFormat.JPEG, 94, out)) throw new IOException();
                if (out.size() <= ImageStore.MAX_BYTES) return out.toByteArray();
                Bitmap smaller = Bitmap.createScaledBitmap(bitmap, Math.max(1, bitmap.getWidth() * 3 / 4),
                    Math.max(1, bitmap.getHeight() * 3 / 4), true);
                bitmap.recycle();
                bitmap = smaller;
            }
        } finally { bitmap.recycle(); }
    }

    private static double scale(int width, int height) {
        // Reserve memory for reading, reorienting, and encoding the same frame.
        double pixels = Runtime.getRuntime().maxMemory() / 32.0;
        return Math.min(1, Math.sqrt(pixels / ((double) width * height)));
    }

    private static Bitmap modern(ContentResolver resolver, Uri uri) throws IOException {
        return ImageDecoder.decodeBitmap(ImageDecoder.createSource(resolver, uri), (decoder, info, source) -> {
            int w = info.getSize().getWidth(), h = info.getSize().getHeight();
            double ratio = scale(w, h);
            decoder.setAllocator(ImageDecoder.ALLOCATOR_SOFTWARE);
            if (ratio < 1) decoder.setTargetSize(Math.max(1, (int) (w * ratio)), Math.max(1, (int) (h * ratio)));
        });
    }

    private static Bitmap legacy(ContentResolver resolver, Uri uri) throws IOException {
        BitmapFactory.Options options = new BitmapFactory.Options();
        options.inJustDecodeBounds = true;
        try (InputStream stream = resolver.openInputStream(uri)) { BitmapFactory.decodeStream(stream, null, options); }
        if (options.outWidth <= 0 || options.outHeight <= 0) throw new IOException();
        options.inJustDecodeBounds = false;
        double ratio = scale(options.outWidth, options.outHeight);
        options.inSampleSize = 1;
        while (options.inSampleSize * ratio < 1) options.inSampleSize *= 2;
        Matrix matrix = new Matrix();
        try (InputStream stream = resolver.openInputStream(uri)) {
            ExifInterface exif = new ExifInterface(stream);
            switch (exif.getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)) {
                case ExifInterface.ORIENTATION_FLIP_HORIZONTAL: matrix.setScale(-1, 1); break;
                case ExifInterface.ORIENTATION_FLIP_VERTICAL: matrix.setScale(1, -1); break;
                case ExifInterface.ORIENTATION_ROTATE_180: matrix.setRotate(180); break;
                case ExifInterface.ORIENTATION_ROTATE_90: matrix.setRotate(90); break;
                case ExifInterface.ORIENTATION_ROTATE_270: matrix.setRotate(270); break;
                case ExifInterface.ORIENTATION_TRANSPOSE: matrix.setScale(1, -1); matrix.postRotate(90); break;
                case ExifInterface.ORIENTATION_TRANSVERSE: matrix.setScale(-1, 1); matrix.postRotate(90); break;
            }
        } catch (IOException missingExif) { /* Some encodings do not carry EXIF. */ }
        try (InputStream stream = resolver.openInputStream(uri)) {
            Bitmap image = BitmapFactory.decodeStream(stream, null, options);
            if (image == null || matrix.isIdentity()) return image;
            Bitmap upright = Bitmap.createBitmap(image, 0, 0, image.getWidth(), image.getHeight(), matrix, true);
            if (image != upright) image.recycle();
            return upright;
        }
    }
}
