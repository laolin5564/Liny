package org.liny.phone;

import org.json.JSONArray;
import org.json.JSONObject;
import java.io.ByteArrayOutputStream;
import java.io.Closeable;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.HashSet;
import java.util.concurrent.ForkJoinPool;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import javax.net.ssl.HttpsURLConnection;

/** The same encrypted request is carried over direct TCP or an HTTPS relay. */
final class PhoneLink {
    private static final int MAX_REQUEST = 8 * 1024 * 1024, MAX_REPLY = 64 * 1024 * 1024;
    private static final int TIMEOUT = 38_000;
    private static final SecureRandom RANDOM = new SecureRandom();
    private static final Base64.Encoder ENCODER = Base64.getUrlEncoder().withoutPadding();
    private static final Base64.Decoder DECODER = Base64.getUrlDecoder();

    static final class Failure extends IOException {
        final int status;
        Failure(int status, String message) {
            super(message);
            this.status = status;
        }
    }

    // Only reads are cancellable. Never infer a write's outcome from a
    // network switch or from the renderer discarding its local request.
    static final class Read {
        private Closeable transport;
        private boolean cancelled;

        synchronized void attach(Closeable connection) throws IOException {
            if (cancelled) throw new IOException("读取已取消。");
            transport = connection;
        }

        synchronized void cancel() {
            if (cancelled) return;
            cancelled = true;
            Closeable connection = transport;
            transport = null;
            if (connection == null) return;
            // Closing TLS can wait for a stream lock. Keep it off the main
            // thread and the synchronous JavascriptInterface thread.
            ForkJoinPool.commonPool().execute(() -> {
                try { connection.close(); } catch (IOException | RuntimeException ignored) {}
            });
        }
    }

    static final class Address {
        final URI origin;
        final String code;
        final boolean direct;

        Address(String text) throws Failure {
            try {
                String input = text.trim();
                URI uri = new URI(input);
                direct = "liny".equalsIgnoreCase(uri.getScheme());
                int port = uri.getPort();
                if ((!direct && !"https".equalsIgnoreCase(uri.getScheme())) || uri.getHost() == null
                    || uri.getUserInfo() != null || uri.getRawQuery() != null || input.contains("%")
                    || uri.getRawAuthority().endsWith(":") || port == 0 || port > 65535 || (direct && port < 0)
                    || !("".equals(uri.getPath()) || "/".equals(uri.getPath()))) {
                    throw new IllegalArgumentException();
                }
                origin = new URI(direct ? "liny" : "https", null, uri.getHost(), port, null, null, null);
                String fragment = uri.getRawFragment();
                if (fragment == null) {
                    code = null;
                } else {
                    if (!fragment.startsWith("pair=")) throw new IllegalArgumentException();
                    code = checkKey(fragment.substring(5));
                }
            } catch (Exception e) {
                throw new Failure(400, "链接格式不正确。请复制完整的局域网或 HTTPS 配对链接。");
            }
        }
    }

    final String origin;
    final String token;

    PhoneLink(String address, String token) throws Failure {
        origin = new Address(address).origin.toASCIIString();
        this.token = checkKey(token);
    }

    static PhoneLink connect(String text, PhoneLink previous) throws Exception {
        Address addr = new Address(text);
        if (previous != null) {
            // Changing networks verifies the original credential, including when scanning a fresh QR.
            PhoneLink next = new PhoneLink(addr.origin.toASCIIString(), previous.token);
            JSONObject state = next.request("GET", "/state", new JSONObject());
            // The new WebView has no cached directory to resolve an abbreviated reply.
            if (state.optJSONArray("projects") == null || state.optJSONArray("sessions") == null
                || state.optJSONArray("providers") == null || state.optJSONArray("bots") == null
                || (state.has("providersUnchanged") && !Boolean.FALSE.equals(state.opt("providersUnchanged")))) {
                throw new Failure(502, "新地址没有返回完整的电脑状态，已保留原连接。");
            }
            return next;
        }
        if (addr.code == null) throw new Failure(400, "请使用带配对码的完整链接，或直接扫码。");
        JSONObject body = new JSONObject().put("code", addr.code).put("name", "Android");
        JSONObject reply = call(addr, addr.code, "POST", "/pair", body, null);
        return new PhoneLink(addr.origin.toASCIIString(), reply.getString("token"));
    }

    JSONObject request(String method, String path, JSONObject body) throws Exception {
        return request(method, path, body, null);
    }

    // Both lookups use POST to carry the project, session and optional raw arguments.
    static boolean promptRead(String method, String path) {
        return "POST".equals(method) && ("/prompts".equals(path) || "/prompt".equals(path));
    }

    JSONObject request(String method, String path, JSONObject body, Read read) throws Exception {
        boolean reading = "GET".equals(method) || promptRead(method, path);
        JSONObject reply = call(new Address(origin), token, method, path, body, reading ? read : null);
        if (!reading && "POST".equals(method)) checkReceipt(path, body, reply);
        return reply;
    }

    // A 200 envelope alone must not consume a pending request or clear the pairing.
    // 502 keeps the original requestID available for reconciliation after reconnect.
    private static void checkReceipt(String path, JSONObject body, JSONObject reply) throws Failure {
        switch (path) {
            case "/send": case "/work": case "/compose":
                JSONArray sessions = reply.optJSONArray("sids");
                JSONArray targets = body.optJSONArray("targets");
                String sid = body.optString("sid", "");
                // Templates expand on the desktop. Older peers may return only sids.
                if (!validIDs(sessions)
                    || (!body.has("teamPreset") && (targets == null || targets.length() != sessions.length()))
                    || (!sid.isEmpty() && (sessions.length() != 1 || !sid.equals(sessions.opt(0))))) {
                    throw new Failure(502, "电脑返回的对话编号与本次任务不符，正在核对。");
                }
                if (reply.has("jids")) {
                    JSONArray jobs = reply.optJSONArray("jids");
                    if (!validIDs(jobs) || jobs.length() != sessions.length()) {
                        throw new Failure(502, "电脑返回的任务编号不完整，正在核对。");
                    }
                }
                break;
            case "/answer": case "/action": case "/revoke":
                Object ok = reply.opt("ok");
                if (Boolean.FALSE.equals(ok)) throw new Failure(400, reply.optString("error", "电脑未接受请求。"));
                if (!Boolean.TRUE.equals(ok)) throw new Failure(502, "没有收到电脑的确认，请核对最新状态。");
                break;
        }
    }

    private static boolean validIDs(JSONArray values) {
        if (values == null || values.length() == 0) return false;
        HashSet<String> seen = new HashSet<>();
        for (int i = 0; i < values.length(); i++) {
            Object value = values.opt(i);
            if (!(value instanceof String) || ((String) value).trim().isEmpty() || !seen.add((String) value)) return false;
        }
        return true;
    }

    private static String checkKey(String value) throws Failure {
        if (value != null && value.matches("[A-Za-z0-9_-]{43}") && ENCODER.encodeToString(DECODER.decode(value)).equals(value)) {
            return value;
        }
        throw new Failure(400, "配对码不完整，请重新扫码。");
    }

    private static byte[] random(int count) {
        byte[] bytes = new byte[count];
        RANDOM.nextBytes(bytes);
        return bytes;
    }

    private static String hex(byte[] bytes) {
        final String digits = "0123456789abcdef";
        StringBuilder out = new StringBuilder(bytes.length * 2);
        for (byte value : bytes) out.append(digits.charAt((value >> 4) & 15)).append(digits.charAt(value & 15));
        return out.toString();
    }

    private static JSONObject call(Address addr, String secret, String method, String path, JSONObject body, Read read) throws Exception {
        byte[] key = DECODER.decode(secret);
        String channel = hex(MessageDigest.getInstance("SHA-256").digest(key));
        String id = hex(random(16));
        JSONObject request = new JSONObject().put("method", method).put("path", path).put("body", body);
        byte[] iv = random(12);
        Cipher box = Cipher.getInstance("AES/GCM/NoPadding");
        SecretKeySpec aes = new SecretKeySpec(key, "AES");
        box.init(Cipher.ENCRYPT_MODE, aes, new GCMParameterSpec(128, iv));
        box.updateAAD(("minicode1|in|" + channel + "|" + id).getBytes(StandardCharsets.UTF_8));
        byte[] ciphertext = box.doFinal(request.toString().getBytes(StandardCharsets.UTF_8));
        byte[] packed = new byte[iv.length + ciphertext.length];
        System.arraycopy(iv, 0, packed, 0, iv.length);
        System.arraycopy(ciphertext, 0, packed, iv.length, ciphertext.length);
        byte[] bytes = new JSONObject().put("channel", channel).put("id", id)
            .put("packet", ENCODER.encodeToString(packed)).toString().getBytes(StandardCharsets.UTF_8);
        if (bytes.length > MAX_REQUEST) throw new Failure(413, "内容过大，请分开发送。");
        byte[] reply = addr.direct ? direct(addr.origin, bytes, read) : relay(addr.origin, bytes, read, "/pair".equals(path));
        JSONObject data = new JSONObject(new String(reply, StandardCharsets.UTF_8));
        if (!id.equals(data.getString("id")) || !channel.equals(data.getString("channel"))) {
            throw new Failure(502, "回复与请求不匹配，请重试。");
        }
        byte[] sealed = DECODER.decode(data.getString("packet"));
        if (sealed.length < 28) throw new Failure(502, "回复不完整。");
        box.init(Cipher.DECRYPT_MODE, aes, new GCMParameterSpec(128, sealed, 0, 12));
        box.updateAAD(("minicode1|out|" + channel + "|" + id).getBytes(StandardCharsets.UTF_8));
        byte[] plain = box.doFinal(sealed, 12, sealed.length - 12);
        JSONObject message = new JSONObject(new String(plain, StandardCharsets.UTF_8));
        JSONObject result = message.getJSONObject("body");
        int status = message.getInt("status");
        if (status == 503) throw new Failure(status, result.optString("message", result.optString("error", "电脑暂未确认，请重试。")));
        if (status != 200) throw new Failure(status, result.optString("error", "电脑未接受请求。"));
        return result;
    }

    private static byte[] direct(URI origin, byte[] bytes, Read read) throws IOException {
        String host = origin.getHost();
        if (host.startsWith("[")) host = host.substring(1, host.length() - 1);
        try (Socket connection = new Socket()) {
            if (read != null) read.attach(connection);
            connection.connect(new InetSocketAddress(host, origin.getPort()), 10_000);
            connection.setSoTimeout(TIMEOUT);
            DataOutputStream out = new DataOutputStream(connection.getOutputStream());
            out.writeInt(bytes.length);
            out.write(bytes);
            out.flush();
            DataInputStream in = new DataInputStream(connection.getInputStream());
            int length = in.readInt();
            if (length <= 0 || length > MAX_REPLY) throw new Failure(502, "电脑回复的长度异常。");
            byte[] result = new byte[length];
            in.readFully(result);
            return result;
        }
    }

    private static byte[] relay(URI origin, byte[] bytes, Read read, boolean pairing) throws IOException {
        HttpsURLConnection conn = (HttpsURLConnection) origin.resolve("/link/request").toURL().openConnection();
        try {
            if (read != null) read.attach(conn::disconnect);
            conn.setConnectTimeout(10_000);
            conn.setReadTimeout(TIMEOUT);
            conn.setUseCaches(false);
            conn.setInstanceFollowRedirects(false);
            conn.setDoOutput(true);
            conn.setRequestMethod("POST");
            conn.setRequestProperty("Content-Type", "application/json");
            conn.setFixedLengthStreamingMode(bytes.length);
            try (OutputStream out = conn.getOutputStream()) { out.write(bytes); }
            switch (conn.getResponseCode()) {
                case 200: break;
                case 401: throw new Failure(503, pairing
                    ? "中继暂未找到配对码，请核对电脑上的二维码或稍后重试。"
                    : "中继未识别原配对，请核对中继地址和电脑上的配对列表。");
                case 413: throw new Failure(413, "内容过大，请分开发送。");
                case 409: case 429: throw new Failure(503, "连接繁忙，正在重试。");
                default: throw new Failure(503, "请检查中继地址以及电脑上的连接状态。");
            }
            try (InputStream in = conn.getInputStream(); ByteArrayOutputStream result = new ByteArrayOutputStream()) {
                byte[] buf = new byte[16384];
                int count;
                while ((count = in.read(buf)) != -1) {
                    if (result.size() + count > MAX_REPLY) throw new Failure(502, "电脑回复过大。");
                    result.write(buf, 0, count);
                }
                return result.toByteArray();
            }
        } finally {
            conn.disconnect();
        }
    }
}
