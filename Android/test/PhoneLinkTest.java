package org.liny.phone;

import com.google.zxing.BarcodeFormat;
import com.google.zxing.common.BitMatrix;
import com.google.zxing.qrcode.QRCodeWriter;
import org.json.JSONArray;
import org.json.JSONObject;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.List;
import java.util.UUID;

public final class PhoneLinkTest {
    private static int checks;
    private static void check(boolean condition) {
        if (!condition) throw new AssertionError("Failed check " + (checks + 1));
        checks++;
    }

    private interface Block { void run() throws Exception; }
    private static void rejects(Block block) throws Exception {
        try { block.run(); }
        catch (Exception expected) { checks++; return; }
        throw new AssertionError("Unexpected acceptance at check " + (checks + 1));
    }

    private static void decoder(String link) throws Exception {
        BitMatrix qr = new QRCodeWriter().encode(link, BarcodeFormat.QR_CODE, 480, 480);
        for (int rotation = 0; rotation < 4; rotation++) {
            byte[] yuv = new byte[480 * 480];
            for (int y = 0; y < 480; y++)
                for (int x = 0; x < 480; x++) yuv[y * 480 + x] = qr.get(x, y) ? 0 : (byte) 255;
            check(link.equals(QrDecoder.read(yuv, 480, 480)));
            qr.rotate90();
        }
        check(QrDecoder.read(new byte[480 * 480], 480, 480) == null);
    }

    public static void main(String[] args) throws Exception {
        List<String> urls = Files.readAllLines(Paths.get(args[0]));
        String pairing = urls.get(0), relay = urls.get(1);
        decoder(pairing);
        for (String value : new String[] {
            "https://example.org/a", "https://relay:0", "https://relay:99999",
            "http://phone", "liny://host", "liny://user@device:1234",
            "liny://127.0.0.1:9999?pair=a", "https://x#pair=bad", "file:///private",
            "https://foo?key=x", "https://example.org#id=1", "liny://localhost:0", "liny://box:19028///",
            "https://user:secret@relay", "https://relay/#pair=abc#pair=z", "https://host:", "https://bad\\host"
        }) rejects(() -> new PhoneLink.Address(value));
        check(new PhoneLink.Address("liny://[::1]:19028/").direct);
        check(new PhoneLink.Address("https://relay.example/").origin.toASCIIString().equals("https://relay.example"));
        rejects(() -> PhoneLink.connect(relay, null));
        for (String url : new String[]{pairing, relay + pairing.substring(pairing.indexOf("/#pair="))}) {
            PhoneLink link = PhoneLink.connect(url, null);
            check(!link.origin.contains("pair=") && !link.origin.contains("#"));
            PhoneLink saved = new PhoneLink(link.origin, link.token);
            JSONObject state = saved.request("GET", "/state", new JSONObject());
            String pid = state.getJSONArray("projects").getJSONObject(0).getString("id");
            String sid = state.getJSONArray("sessions").getJSONObject(0).getString("id");
            JSONObject provider = state.getJSONArray("providers").getJSONObject(0);
            check(provider.getString("id").equals("test-lab"));
            check(provider.getJSONArray("models").getJSONObject(1).getString("id").equals("lab:8b"));
            JSONObject detail = saved.request("GET", "/session?id=" + sid, new JSONObject());
            JSONArray old = detail.getJSONArray("turns");
            check(old.length() >= 1);
            JSONObject target = new JSONObject().put("provider", "test-lab").put("model", "lab:8b").put("mode", "ask");
            JSONObject body = new JSONObject().put("sid", sid).put("pid", pid).put("prompt", "running")
                .put("targets", new JSONArray().put(target)).put("requestID", UUID.randomUUID().toString().replace("-", ""));
            for (int n = 0; n < 2; n++) {
                check(saved.request("POST", "/send", body).getJSONArray("sids").getString(0).equals(sid));
            }
            JSONObject after = saved.request("GET", "/session?id=" + sid, new JSONObject());
            check(after.getJSONArray("turns").length() == old.length() + 1);
            String turn = after.getJSONArray("turns").getJSONObject(old.length()).getString("id");
            check(saved.request("POST", "/action", new JSONObject().put("action", "cancel").put("id", turn)).getBoolean("ok"));
            check(saved.request("GET", "/diff", new JSONObject()).getString("text").length() == 144000);
            rejects(() -> saved.request("GET", "/mismatch", new JSONObject()));
            rejects(() -> saved.request("GET", "/corrupt", new JSONObject()));
            rejects(() -> saved.request("GET", "/not-supported", new JSONObject()));
            if (link.origin.startsWith("https:")) rejects(() -> saved.request("GET", "/redirect", new JSONObject()));
            PhoneLink migrated = PhoneLink.connect(link.origin.startsWith("https:") ? pairing : relay, saved);
            check(migrated.token.equals(saved.token) && !migrated.origin.equals(saved.origin));
            check(migrated.request("POST", "/revoke", new JSONObject()).getBoolean("ok"));
            rejects(() -> saved.request("GET", "/state", new JSONObject()));
        }
        System.out.println("Android interop passed: " + checks + " checks, QR, TCP, TLS, migration, send, retry and revoke");
    }
}
