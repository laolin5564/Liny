package org.liny.phone;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import org.json.JSONObject;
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
    final PairingState pairing = PairingState.current();
    final File imageFolder;
    private final SharedPreferences prefs, cancelled;

    Vault(Context context) {
        imageFolder = new File(context.getNoBackupFilesDir(), "draft-images");
        prefs = context.getSharedPreferences("liny", Context.MODE_PRIVATE);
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

    PhoneLink link() throws Exception {
        String raw = open(prefs, "link", "link");
        if (raw == null) return null;
        JSONObject json = new JSONObject(raw);
        return new PhoneLink(json.getString("origin"), json.getString("token"));
    }

    // Called under the pairing monitor. Android updates SharedPreferences in
    // memory even if the disk write fails. Keep the previous identity active
    // on failure, including its cancellation slot and persisted work.
    private boolean commitConnection(SharedPreferences.Editor edit) {
        String oldLink = prefs.getString("link", null);
        String oldWork = prefs.getString("work", null);
        String oldSlot = prefs.getString("cancelledSlot", null);
        if (edit.commit()) return true;
        prefs.edit().putString("link", oldLink).putString("work", oldWork).putString("cancelledSlot", oldSlot).commit();
        return false;
    }

    boolean save(long attempt, PhoneLink link, boolean keepWork) throws Exception {
        String json = new JSONObject().put("origin", link.origin).put("token", link.token).toString();
        String connection = seal("link", json);
        if (keepWork) {
            return pairing.migrate(attempt, pending -> {
                // Create a fresh editor on every preparation. A completed write
                // during encryption means we must leave the work field intact.
                SharedPreferences.Editor edit = prefs.edit().putString("link", connection);
                if (pending != null) edit.putString("work", pending.isEmpty() ? null : seal("work:" + link.token, pending));
                return () -> commitConnection(edit);
            });
        }
        // Rotate the cancellation slot atomically with the new pairing. Even
        // interruption before the second file is cleared cannot revive old IDs.
        String slot = UUID.randomUUID().toString();
        return pairing.save(attempt, () -> {
            SharedPreferences.Editor edit = prefs.edit().putString("link", connection).putString("cancelledSlot", slot).remove("work");
            if (!commitConnection(edit)) return false;
            cancelled.edit().clear().commit();
            ImageStore.clear(imageFolder);
            return true;
        });
    }

    String readWork(PhoneLink link) {
        try { return open(prefs, "work", "work:" + link.token); }
        catch (Exception inaccessible) { return null; }
    }

    DraftWriter drafts(PhoneLink link, Runnable warning) {
        return pairing.drafts(value -> writeWork(link, value), warning);
    }

    // Existing installations have neither the slot nor the separate file.
    // null means no cancellations, "" means the caller needs to retry the read.
    private String cancelledSlot() { return prefs.getString("cancelledSlot", "ids"); }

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
        return write(prefs, "work", "work:" + link.token, work);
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
            if (!commitConnection(prefs.edit().clear())) return false;
            cancelled.edit().clear().commit();
            ImageStore.clear(imageFolder);
            return true;
        });
    }
}
