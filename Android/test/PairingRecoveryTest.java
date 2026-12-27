package org.liny.phone;

import com.google.zxing.BarcodeFormat;
import com.google.zxing.common.BitMatrix;
import com.google.zxing.qrcode.QRCodeWriter;
import java.util.Arrays;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import org.json.JSONObject;

/** Extends the existing loopback peer tests without a second server or Android SDK. */
final class PairingRecoveryTest {
    private static void require(boolean result, String reason) {
        if (!result) throw new AssertionError(reason);
    }

    private static void preview(String link) throws Exception {
        BitMatrix qr = new QRCodeWriter().encode(link, BarcodeFormat.QR_CODE, 320, 320);
        // The physical camera returns a rectangular NV21 frame even when its preview is portrait.
        for (int turn = 0; turn < 4; turn++) {
            int w = turn % 2 == 0 ? 1280 : 720, h = turn % 2 == 0 ? 720 : 1280;
            byte[] frame = new byte[w * h * 3 / 2];
            Arrays.fill(frame, 0, w * h, (byte) 225);
            Arrays.fill(frame, w * h, frame.length, (byte) 128);
            require(QrDecoder.read(frame, w, h) == null, "Blank preview decoded a link");
            int left = (w - qr.getWidth()) / 3, top = (h - qr.getHeight()) / 2;
            for (int y = 0; y < qr.getHeight(); y++)
                for (int x = 0; x < qr.getWidth(); x++)
                    if (qr.get(x, y)) frame[(top + y) * w + left + x] = 20;
            require(link.equals(QrDecoder.read(frame, w, h)), "Lost QR at rotation " + 90 * turn);
            qr.rotate90();
        }
    }

    private static String session(PhoneLink link) throws Exception {
        return link.request("GET", "/state", new JSONObject()).getJSONArray("sessions")
            .getJSONObject(0).getString("id");
    }

    private static void unavailable(String address, PhoneLink previous) throws Exception {
        try {
            PhoneLink.connect(address, previous);
            throw new AssertionError("Failed migration must not fall through to a new pairing");
        } catch (PhoneLink.Failure failure) {
            require(failure.status == 503 && !failure.getMessage().contains("已失效"),
                "An outer relay response cannot confirm revocation");
        }
    }

    private static void cancelledRead(PhoneLink link) throws Exception {
        // Exercise cancellation on either side of transport registration.
        PhoneLink.Read early = new PhoneLink.Read();
        early.cancel();
        try {
            link.request("GET", "/state", new JSONObject(), early);
            throw new AssertionError("A discarded native GET reached the peer");
        } catch (java.io.IOException expected) {
            require("读取已取消。".equals(expected.getMessage()), "Unexpected cancellation error");
        }
        CountDownLatch closed = new CountDownLatch(1);
        PhoneLink.Read blocked = new PhoneLink.Read();
        blocked.attach(closed::countDown);
        blocked.cancel();
        blocked.cancel();
        require(closed.await(5, TimeUnit.SECONDS), "Discard did not close the pending transport");
    }

    static void run(String pairing, String relay) throws Exception {
        PhoneLink direct = PhoneLink.connect(pairing, null);
        cancelledRead(direct);
        String sid = session(direct);
        String code = direct.request("POST", "/test/fresh-code", new JSONObject()).getString("code");
        String fresh = relay + "/#pair=" + code;
        preview(fresh);
        for (int status : new int[] {401, 503}) {
            direct.request("POST", "/test/relay-interruption", new JSONObject().put("status", status));
            unavailable(fresh, direct);
            require(sid.equals(session(direct)), "Failed migration disturbed the working address");
        }
        // A scanned QR in change-address mode must validate, not redeem, its new pairing code.
        PhoneLink relayed = PhoneLink.connect(fresh, direct);
        cancelledRead(relayed);
        require(relayed.origin.equals(relay) && relayed.token.equals(direct.token), "Changed identity on relay");
        PhoneLink back = PhoneLink.connect(direct.origin, relayed);
        require(back.token.equals(direct.token) && sid.equals(session(back)), "Lost session on direct fallback");
        require(back.request("POST", "/revoke", new JSONObject()).getBoolean("ok"), "Revoke failed");
        unavailable(fresh, relayed);
        PhoneLink replacement = PhoneLink.connect(fresh, null);
        require(!replacement.token.equals(direct.token) && sid.equals(session(replacement)), "Re-pair failed");
        unavailable(relay, relayed);
        unavailable(fresh, null); // The one-use replacement code was already redeemed.
        require(sid.equals(session(replacement)), "A stale attempt invalidated the new pairing");
        require(replacement.request("POST", "/revoke", new JSONObject()).getBoolean("ok"), "Cleanup failed");
        System.out.println("Android recovery passed: rotated NV21, relay outage, migration, revoke and re-pair");
    }
}
