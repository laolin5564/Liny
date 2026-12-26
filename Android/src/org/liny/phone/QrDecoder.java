package org.liny.phone;

import com.google.zxing.BinaryBitmap;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.ReaderException;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;

final class QrDecoder {
    static String read(byte[] frame, int width, int height) {
        PlanarYUVLuminanceSource pixels = new PlanarYUVLuminanceSource(frame, width, height, 0, 0, width, height, false);
        QRCodeReader reader = new QRCodeReader();
        try { return reader.decode(new BinaryBitmap(new HybridBinarizer(pixels))).getText(); }
        catch (ReaderException e) { return null; }
    }
}
