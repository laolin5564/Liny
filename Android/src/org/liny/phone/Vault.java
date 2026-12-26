package org.liny.phone;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import org.json.JSONObject;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.util.Arrays;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/** Encrypted private storage. Address migration keeps pending work tied to the same device token. */
final class Vault {
    private static final String KEY = "org.liny.phone.v1";
    private final SharedPreferences prefs;

    Vault(Context context) {
        prefs = context.getSharedPreferences("liny", Context.MODE_PRIVATE);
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
        Cipher box = Cipher.getInstance("AES/GCM/NoPadding");
        box.init(Cipher.ENCRYPT_MODE, key());
        box.updateAAD(label.getBytes(StandardCharsets.UTF_8));
        byte[] iv = box.getIV();
        byte[] cipher = box.doFinal(value.getBytes(StandardCharsets.UTF_8));
        byte[] all = Arrays.copyOf(iv, iv.length + cipher.length);
        System.arraycopy(cipher, 0, all, iv.length, cipher.length);
        return Base64.encodeToString(all, Base64.NO_WRAP);
    }

    private String open(String field, String label) throws Exception {
        String value = prefs.getString(field, null);
        if (value == null) return null;
        byte[] bytes = Base64.decode(value, Base64.NO_WRAP);
        Cipher box = Cipher.getInstance("AES/GCM/NoPadding");
        box.init(Cipher.DECRYPT_MODE, key(), new GCMParameterSpec(128, bytes, 0, 12));
        box.updateAAD(label.getBytes(StandardCharsets.UTF_8));
        return new String(box.doFinal(bytes, 12, bytes.length - 12), StandardCharsets.UTF_8);
    }

    PhoneLink link() throws Exception {
        String raw = open("link", "link");
        if (raw == null) return null;
        JSONObject json = new JSONObject(raw);
        return new PhoneLink(json.getString("origin"), json.getString("token"));
    }

    void save(PhoneLink link, boolean keepWork) throws Exception {
        String json = new JSONObject().put("origin", link.origin).put("token", link.token).toString();
        SharedPreferences.Editor edit = prefs.edit().putString("link", seal("link", json));
        if (!keepWork) edit.remove("work");
        if (!edit.commit()) throw new java.io.IOException("配对信息写入失败。");
    }

    String readWork(PhoneLink link) {
        try { return open("work", "work:" + link.token); }
        catch (Exception inaccessible) { return null; }
    }

    boolean writeWork(PhoneLink link, String work) {
        try {
            String data = work == null || work.isEmpty() ? null : seal("work:" + link.token, work);
            prefs.edit().putString("work", data).apply();
            return true;
        } catch (Exception e) { return false; }
    }

    // Finish removal before opening the pairing screen, even if the device shuts down immediately.
    void clear() { prefs.edit().clear().commit(); }
}
