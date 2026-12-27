package org.liny.phone;

import com.google.zxing.BinaryBitmap;
import com.google.zxing.DecodeHintType;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.ReaderException;
import com.google.zxing.ResultPoint;
import com.google.zxing.ResultPointCallback;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;
import java.util.Collections;

final class QrDecoder {
    private static final class Candidates implements ResultPointCallback {
        int count;
        @Override public void foundPossibleResultPoint(ResultPoint point) { count++; }
    }

    static String read(byte[] frame, int width, int height) {
        PlanarYUVLuminanceSource pixels = new PlanarYUVLuminanceSource(frame, width, height, 0, 0, width, height, false);
        BinaryBitmap bitmap = new BinaryBitmap(new HybridBinarizer(pixels));
        QRCodeReader reader = new QRCodeReader();
        Candidates candidates = new Candidates();
        try {
            return reader.decode(bitmap, Collections.singletonMap(DecodeHintType.NEED_RESULT_POINT_CALLBACK, candidates)).getText();
        } catch (ReaderException missed) {
            // Some payloads produce a false finder pattern early in the scan.
            // Only retry a plausible QR, reversing the scan on the cached bits
            // without rotating the camera buffer or binarizing a second time.
            if (candidates.count < 3) return null;
            try {
                bitmap.getBlackMatrix().rotate180();
                return reader.decode(bitmap).getText();
            } catch (ReaderException unreadable) { return null; }
        }
    }
}
