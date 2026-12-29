package org.liny.phone;

import android.util.Base64;
import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import org.json.JSONArray;
import org.json.JSONObject;

/** Store the pixels once. Editor snapshots and queued sends only contain random local IDs. */
final class ImageStore {
    static final int MAX_BYTES = 4 * 1024 * 1024;
    private static final int OVERHEAD = 12 + 16; // Vault GCM IV and tag
    private final Vault vault;
    final String scope;

    ImageStore(Vault vault, PhoneLink link) {
        this.vault = vault;
        try {
            byte[] hash = MessageDigest.getInstance("SHA-256").digest(("liny-images:" + link.token).getBytes(StandardCharsets.UTF_8));
            scope = Base64.encodeToString(hash, Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING) + ".";
        } catch (NoSuchAlgorithmException unavailable) { throw new IllegalStateException(unavailable); }
    }

    static boolean valid(String id) { return id != null && id.matches("[a-f0-9]{32}"); }

    private File file(String id) {
        if (!valid(id)) throw new IllegalArgumentException();
        return new File(vault.imageFolder, scope + id);
    }

    void save(String id, byte[] data) throws Exception {
        File target = file(id);
        byte[] sealed = Vault.sealBytes("image:" + target.getName(), data);
        File dir = vault.imageFolder;
        if (!dir.isDirectory() && !dir.mkdirs() && !dir.isDirectory()) throw new IOException();
        File temp = File.createTempFile("import-", ".tmp", dir);
        try {
            Files.write(temp.toPath(), sealed);
            // A pairing change must not publish an old pick to the new account.
            synchronized (vault.pairing) {
                if (!vault.pairing.isCurrent() || target.exists() || !temp.renameTo(target)) throw new IOException();
            }
        } finally { temp.delete(); }
    }

    byte[] read(String id) throws Exception {
        File item = file(id);
        if (!vault.pairing.isCurrent() || item.length() <= OVERHEAD || item.length() > MAX_BYTES + OVERHEAD)
            throw new IOException();
        return Vault.openBytes("image:" + item.getName(), Files.readAllBytes(item.toPath()));
    }

    String list() {
        JSONArray items = new JSONArray();
        File[] files = vault.imageFolder.listFiles();
        if (files != null) for (File f : files) {
            String name = f.getName();
            if (!name.startsWith(scope)) continue;
            String id = name.substring(scope.length());
            if (valid(id)) try {
                items.put(new JSONObject().put("id", id).put("bytes", f.length() - OVERHEAD));
            } catch (org.json.JSONException ignored) {}
        }
        return items.toString();
    }

    boolean remove(String id) {
        if (!valid(id)) return false;
        File item = file(id);
        return !item.exists() || item.delete();
    }

    void clearPairing() {
        File[] files = vault.imageFolder.listFiles();
        if (files != null) for (File f : files) if (f.getName().startsWith(scope)) f.delete();
    }

    /** Expand only inside the native transport, and only on the image-specific route. */
    void prepare(String path, JSONObject body) throws PhoneLink.Failure {
        if (!"/send-images".equals(path)) {
            if (body.has("imageRefs") || body.has("images"))
                throw new PhoneLink.Failure(422, "图片需要使用图文发送接口。");
            return;
        }
        try {
            JSONArray refs = body.getJSONArray("imageRefs");
            if (refs.length() == 0) throw new IOException();
            JSONArray images = new JSONArray();
            int size = 0;
            for (int i = 0; i < refs.length(); i++) {
                byte[] bytes = read(refs.getString(i));
                if ((size += bytes.length) > MAX_BYTES) throw new PhoneLink.Failure(413, "图片过大，请分开发送。");
                images.put(new JSONObject().put("data", Base64.encodeToString(bytes, Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING)));
            }
            body.remove("imageRefs");
            body.put("images", images);
        } catch (PhoneLink.Failure error) { throw error; }
        catch (Exception missing) { throw new PhoneLink.Failure(422, "图片读取失败，请重新选择。"); }
    }
}
