package org.liny.phone;

import com.google.zxing.BarcodeFormat;
import com.google.zxing.common.BitMatrix;
import com.google.zxing.qrcode.QRCodeWriter;
import org.json.JSONArray;
import org.json.JSONObject;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.Base64;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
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

    private static String decoder(String link, int width, int height) throws Exception {
        BitMatrix qr = new QRCodeWriter().encode(link, BarcodeFormat.QR_CODE, width, height);
        String scanned = null;
        for (int rotation = 0; rotation < 4; rotation++) {
            int w = qr.getWidth(), h = qr.getHeight();
            byte[] nv21 = new byte[w * h * 3 / 2];
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++) nv21[y * w + x] = qr.get(x, y) ? 0 : (byte) 255;
            scanned = QrDecoder.read(nv21, w, h);
            check(link.equals(scanned));
            qr.rotate90();
        }
        check(QrDecoder.read(new byte[width * height], width, height) == null);
        return scanned;
    }

    // Fixed synthetic payloads that can fool ZXing at 0 or 270 degrees.
    // Exercise the same four rotations and blank frames as the live link.
    static void difficultCodes() throws Exception {
        for (int seed : new int[]{55, 535, 1095, 79}) {
            Random random = new Random(seed);
            byte[] payload = new byte[32];
            random.nextBytes(payload);
            String link = (seed == 79 ? "https" : "liny") + "://127.0.0.1:" + (30000 + random.nextInt(30000))
                + "/#pair=" + Base64.getUrlEncoder().withoutPadding().encodeToString(payload);
            decoder(link, 480, 480);
            decoder(link, 640, 360);
        }
    }

    // The peer commits the first send, then closes the connection before returning its receipt.
    private static void lostReceipt(PhoneLink saved, String nextAddress, JSONObject body, int previous) throws Exception {
        JSONObject original = new JSONObject(body.toString()).put("prompt", "模拟首次回执丢失")
            .put("requestID", UUID.randomUUID().toString().replace("-", ""));
        String pending = original.toString(), sid = original.getString("sid");
        String path = "/session?id=" + sid;
        rejects(() -> saved.request("POST", "/send", original));
        JSONArray accepted = saved.request("GET", path, new JSONObject()).getJSONArray("turns");
        check(accepted.length() == previous + 1);
        JSONObject turn = accepted.getJSONObject(previous);
        check(turn.getString("prompt").equals(original.getString("prompt")));

        // Recreate the transport from persisted fields, then retry on the other network.
        PhoneLink restored = new PhoneLink(saved.origin, saved.token);
        PhoneLink migrated = PhoneLink.connect(nextAddress, restored);
        check(migrated.token.equals(saved.token) && !migrated.origin.equals(saved.origin));
        JSONObject receipt = migrated.request("POST", "/send", new JSONObject(pending));
        check(sid.equals(receipt.getJSONArray("sids").getString(0)));
        JSONArray after = migrated.request("GET", path, new JSONObject()).getJSONArray("turns");
        check(after.length() == accepted.length());
        check(after.getJSONObject(previous).getString("id").equals(turn.getString("id")));
        check(migrated.request("POST", "/revoke", new JSONObject()).getBoolean("ok"));
        rejects(() -> migrated.request("GET", "/state", new JSONObject()));
        rejects(() -> restored.request("GET", "/state", new JSONObject()));
        rejects(() -> PhoneLink.connect(nextAddress, restored));
    }

    private static void pairingRace() throws Exception {
        for (boolean oldFinishesFirst : new boolean[]{false, true}) {
            Map<String, String> prefs = new HashMap<>();
            PairingState a = PairingState.current(), b = PairingState.current();
            long old = a.begin(), next = b.begin();
            java.util.function.BooleanSupplier lateSave = () -> {
                prefs.clear();
                prefs.put("link", "A");
                return true;
            };
            if (oldFinishesFirst) check(!a.save(old, lateSave));
            check(b.save(next, () -> { prefs.put("link", "B"); return true; }));
            PairingState live = PairingState.current();
            check(live.writeWork(() -> prefs.put("work", "新草稿")));
            if (!oldFinishesFirst) check(!a.save(old, lateSave));
            check(!a.clear(() -> { prefs.clear(); return true; }));
            check(!a.writeWork(() -> prefs.put("work", "旧草稿")));
            check(!a.writeWork(() -> prefs.remove("work")));
            check(a.begin() == 0 && prefs.equals(Map.of("link", "B", "work", "新草稿")));

            // A failed save can be retried. Migration keeps work but retires the old WebView.
            long failed = live.begin();
            rejects(() -> live.save(failed, () -> false));
            check(live.save(live.begin(), () -> { prefs.put("link", "B2"); return true; }));
            check(!live.writeWork(() -> prefs.clear()) && "新草稿".equals(prefs.get("work")));
            PairingState migrated = PairingState.current();
            check(migrated.save(migrated.begin(), lateSave));
            check(prefs.equals(Map.of("link", "A")));
            PairingState paired = PairingState.current();
            long pending = paired.begin();
            check(paired.clear(() -> { prefs.clear(); return true; }));
            check(!paired.save(pending, lateSave) && prefs.isEmpty());
        }
    }

    public static void main(String[] args) throws Exception {
        pairingRace();
        List<String> urls = Files.readAllLines(Paths.get(args[0]));
        String pairing = urls.get(0), relay = urls.get(1);
        decoder(pairing, 480, 480);
        difficultCodes();
        for (String value : new String[] {
            "https://example.org/a", "https://relay:0", "https://relay:99999",
            "http://phone", "liny://host", "liny://user@device:1234",
            "liny://127.0.0.1:9999?pair=a", "https://x#pair=bad", "file:///private",
            "https://foo?key=x", "https://example.org#id=1", "liny://localhost:0", "liny://box:19028///",
            "https://user:secret@relay", "https://relay/#pair=abc#pair=z", "https://host:", "https://bad\\host"
        }) rejects(() -> new PhoneLink.Address(value));
        check(new PhoneLink.Address("liny://[::1]:19028/").direct);
        check(new PhoneLink.Address("https://relay.example/").origin.toASCIIString().equals("https://relay.example"));
        check(PhoneLink.promptRead("POST", "/prompts") && PhoneLink.promptRead("POST", "/prompt"));
        check(!PhoneLink.promptRead("GET", "/prompt") && !PhoneLink.promptRead("POST", "/prompt?path=x")
            && !PhoneLink.promptRead("POST", "/send"));
        rejects(() -> PhoneLink.connect(relay, null));
        for (String url : new String[]{pairing, relay + pairing.substring(pairing.indexOf("/#pair="))}) {
            PhoneLink link = PhoneLink.connect(decoder(url, 640, 360), null);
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
            check(state.getBoolean("promptTemplates"));
            for (String scope : new String[]{"", sid}) {
                JSONObject lookup = new JSONObject().put("pid", pid).put("sid", scope);
                JSONObject item = saved.request("POST", "/prompts", lookup, new PhoneLink.Read())
                    .getJSONArray("items").getJSONObject(0);
                check(item.getString("command").equals("/skill:trip") && !item.has("text"));
                String argsText = " 海边\n「博物馆」 ";
                lookup.put("args", argsText).put("id", item.getString("id")).put("version", item.getString("version"));
                PhoneLink.Read cancelled = new PhoneLink.Read();
                cancelled.cancel();
                rejects(() -> saved.request("POST", "/prompt", lookup, cancelled));
                check(saved.request("POST", "/prompt", lookup, new PhoneLink.Read()).getString("text")
                    .equals("旅行清单\n" + argsText));
            }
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
            lostReceipt(saved, link.origin.startsWith("https:") ? pairing : relay, body, old.length() + 1);
        }
        PairingRecoveryTest.run(pairing, relay);
        System.out.println("Android interop passed: " + checks + " checks, QR, TCP, TLS, migration, send, retry and revoke");
    }
}
