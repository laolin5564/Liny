package org.liny.phone;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import org.json.JSONObject;
import org.json.JSONArray;
import java.util.Map;
import java.util.TreeSet;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.util.Arrays;
import java.util.UUID;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/** Encrypted private storage. Address migration keeps pending work tied to the same device token. */
final class Vault {
    private static final String KEY = "org.liny.phone.v1";
    final PairingState pairing;
    final String host;
    // Existing installations retain their exact keys, including the draft,
    // cancelled IDs and image references. New profiles add disjoint keys.
    private static final String ORIGINAL = "first";
    private static String field(String name, String id) {
        return ORIGINAL.equals(id) ? name : name + "." + id;
    }
    final File imageFolder;
    private final SharedPreferences prefs, cancelled;

    Vault(Context context) {
        imageFolder = new File(context.getNoBackupFilesDir(), "draft-images");
        prefs = context.getSharedPreferences("liny", Context.MODE_PRIVATE);
        pairing = PairingState.current();
        synchronized (pairing) {
            host = prefs.getString("selected", ORIGINAL);
        }
        // A small cancellation can still fit when rewriting all work cannot.
        cancelled = context.getSharedPreferences("liny-cancelled", Context.MODE_PRIVATE);
    }

    private static synchronized SecretKey key() throws Exception {
        KeyStore store = KeyStore.getInstance("AndroidKeyStore");
        store.load(null);
        if (store.containsAlias(KEY)) return (SecretKey) store.getKey(KEY, null);
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
        generator.init(new KeyGenParameterSpec.Builder(KEY, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256).build());
        return generator.generateKey();
    }

    private static String seal(String label, String value) throws Exception {
        return Base64.encodeToString(sealBytes(label, value.getBytes(StandardCharsets.UTF_8)), Base64.NO_WRAP);
    }

    static byte[] sealBytes(String label, byte[] value) throws Exception {
        Cipher box = Cipher.getInstance("AES/GCM/NoPadding");
        box.init(Cipher.ENCRYPT_MODE, key());
        box.updateAAD(label.getBytes(StandardCharsets.UTF_8));
        byte[] iv = box.getIV();
        byte[] cipher = box.doFinal(value);
        byte[] all = Arrays.copyOf(iv, iv.length + cipher.length);
        System.arraycopy(cipher, 0, all, iv.length, cipher.length);
        return all;
    }

    private static String open(SharedPreferences store, String field, String label) throws Exception {
        String value = store.getString(field, null);
        if (value == null) return null;
        return new String(openBytes(label, Base64.decode(value, Base64.NO_WRAP)), StandardCharsets.UTF_8);
    }

    static byte[] openBytes(String label, byte[] bytes) throws Exception {
        Cipher box = Cipher.getInstance("AES/GCM/NoPadding");
        box.init(Cipher.DECRYPT_MODE, key(), new GCMParameterSpec(128, bytes, 0, 12));
        box.updateAAD(label.getBytes(StandardCharsets.UTF_8));
        return box.doFinal(bytes, 12, bytes.length - 12);
    }

    PhoneLink link() throws Exception { return link(host); }

    PhoneLink link(String id) throws Exception {
        if (!pairing.isCurrent() || !valid(id)) return null;
        String raw = open(prefs, field("link", id), field("link", id));
        if (raw == null) return null;
        JSONObject json = new JSONObject(raw);
        return new PhoneLink(json.getString("origin"), json.getString("token"));
    }

    static boolean valid(String id) {
        return id != null && (ORIGINAL.equals(id) || id.matches("[a-f0-9-]{36}"));
    }

    private TreeSet<String> hostIDs() {
        TreeSet<String> ids = new TreeSet<>();
        for (String key : prefs.getAll().keySet()) {
            if ("link".equals(key)) ids.add(ORIGINAL);
            else if (key.startsWith("link.") && valid(key.substring(5))) ids.add(key.substring(5));
        }
        return ids;
    }

    String list() throws Exception {
        JSONArray rows = new JSONArray();
        for (String id : hostIDs()) {
            try {
                PhoneLink device = link(id);
                if (device == null) continue;
                String alias = open(prefs, field("alias", id), field("alias", id));
                rows.put(new JSONObject().put("id", id).put("active", id.equals(host))
                    .put("address", device.origin).put("alias", alias == null ? "" : alias)
                    .put("number", prefs.getString(field("number", id), "1")));
            } catch (Exception ignored) { /* A damaged key must not hide the other computers. */ }
        }
        return rows.toString();
    }

    boolean rename(String id, String name) throws Exception {
        if (!valid(id) || link(id) == null) return false;
        String key = field("alias", id);
        return write(prefs, key, key, name.trim());
    }

    // SharedPreferences changes in memory even on a failed disk commit. All
    // values in this file are strings. Restore the directory and work together.
    private boolean commitConnection(SharedPreferences.Editor edit) {
        Map<String, ?> previous = prefs.getAll();
        if (edit.commit()) return true;
        SharedPreferences.Editor undo = prefs.edit().clear();
        for (Map.Entry<String, ?> entry : previous.entrySet())
            undo.putString(entry.getKey(), (String) entry.getValue());
        undo.commit();
        return false;
    }

    // Retire all previous renderers and persist the last IME edit to its
    // original slot under DraftWriter's disk -> writer -> pairing barrier.
    private boolean activate(long attempt, String id, String connection) throws Exception {
        return pairing.migrate(attempt, pending -> {
            SharedPreferences.Editor edit = prefs.edit().putString("selected", id);
            if (pending != null) {
                PhoneLink original = link();
                if (original == null) throw new IllegalStateException("无法保存原电脑的草稿。");
                edit.putString(field("work", host), pending.isEmpty() ? null : seal("work:" + original.token, pending));
            }
            if (connection != null) {
                edit.putString(field("link", id), connection);
                if (!ORIGINAL.equals(id) && !prefs.contains(field("link", id))) {
                    int number = Integer.parseInt(prefs.getString("lastNumber", "1")) + 1;
                    edit.putString("lastNumber", Integer.toString(number));
                    edit.putString(field("number", id), Integer.toString(number));
                }
            }
            return () -> commitConnection(edit);
        });
    }

    boolean select(String id) throws Exception {
        return link(id) != null && activate(pairing.begin(), id, null);
    }

    boolean save(long attempt, PhoneLink link, boolean keepWork) throws Exception {
        String id = host;
        if (!keepWork) {
            if (prefs.contains(field("link", host))) id = UUID.randomUUID().toString();
            // Repeated scans of the same pairing must not fork its drafts.
            for (String saved : hostIDs()) {
                try {
                    PhoneLink previous = link(saved);
                    if (previous != null && previous.token.equals(link.token)) { id = saved; break; }
                } catch (Exception ignored) {}
            }
        }
        String json = new JSONObject().put("origin", link.origin).put("token", link.token).toString();
        return activate(attempt, id, seal(field("link", id), json));
    }

    String readWork(PhoneLink link) {
        try { return open(prefs, field("work", host), "work:" + link.token); }
        catch (Exception inaccessible) { return null; }
    }

    DraftWriter drafts(PhoneLink link, Runnable warning) {
        return pairing.drafts(value -> writeWork(link, value), warning);
    }

    // Existing installations have neither the slot nor the separate file.
    // null means no cancellations, "" means the caller needs to retry the read.
    private String cancelledSlot() { return ORIGINAL.equals(host) ? prefs.getString("cancelledSlot", "ids") : host; }

    String readCancelled(PhoneLink link) {
        if (!pairing.isCurrent()) return "";
        try {
            String value = open(cancelled, cancelledSlot(), "cancelled:" + link.token);
            return pairing.isCurrent() ? value : "";
        } catch (Exception inaccessible) { return ""; }
    }

    boolean writeCancelled(PhoneLink link, String json) {
        try { return write(cancelled, cancelledSlot(), "cancelled:" + link.token, "[]".equals(json) ? null : json); }
        catch (RuntimeException inaccessible) { return false; }
    }

    private boolean writeWork(PhoneLink link, String work) {
        return write(prefs, field("work", host), "work:" + link.token, work);
    }

    private boolean write(SharedPreferences store, String field, String label, String value) {
        if (!pairing.isCurrent()) return false;
        try {
            String data = value == null || value.isEmpty() ? null : seal(label, value);
            return pairing.writeWork(() -> {
                if (!store.edit().putString(field, data).commit()) throw new IllegalStateException("手机存储写入失败。");
            });
        } catch (Exception e) { return false; }
    }

    // A refused clear changes SharedPreferences in memory too. Restore the
    // original identity before another bridge can save its next draft.
    boolean clear() {
        return pairing.clear(() -> {
            String slot = cancelledSlot();
            ImageStore images = null;
            try { if (link() != null) images = new ImageStore(this, link()); }
            catch (Exception ignored) {}
            TreeSet<String> remaining = hostIDs();
            remaining.remove(host);
            SharedPreferences.Editor edit = prefs.edit().remove(field("link", host))
                .remove(field("work", host)).remove(field("alias", host)).remove(field("number", host))
                .putString("selected", remaining.isEmpty() ? ORIGINAL : remaining.first());
            if (ORIGINAL.equals(host)) edit.remove("cancelledSlot");
            if (!commitConnection(edit)) return false;
            cancelled.edit().remove(slot).commit();
            if (images != null) images.clearPairing();
            return true;
        });
    }
}
