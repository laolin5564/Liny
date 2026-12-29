package org.liny.phone;

import org.json.JSONArray;
import org.json.JSONObject;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.util.UUID;

public final class DesktopInterop {
    public static void main(String[] args) throws Exception {
        String uri = new BufferedReader(new InputStreamReader(System.in)).readLine();
        PhoneLink phone = PhoneLink.connect(uri, null);
        JSONObject state = phone.request("GET", "/state", new JSONObject());
        String pid = state.getJSONArray("projects").getJSONObject(0).getString("id");
        JSONObject provider = state.getJSONArray("providers").getJSONObject(0);
        String model = provider.getJSONArray("models").getJSONObject(1).getString("id");
        if (!state.getBoolean("promptTemplates") || !model.equals("demo-code") || !provider.getJSONArray("modes").toString().equals("[\"ask\"]")
            || state.toString().contains("synthetic-model-key") || state.toString().contains("127.0.0.1")) {
            throw new AssertionError("Desktop catalog or privacy mismatch");
        }
        JSONObject target = new JSONObject().put("provider", provider.getString("id")).put("model", model)
            .put("mode", "ask").put("auto", false).put("botID", "").put("effort", "");
        String sid = "";
        for (int round = 1; round <= 2; round++) {
            JSONObject lookup = new JSONObject().put("sid", sid).put("pid", pid);
            JSONArray catalog = phone.request("POST", "/prompts", lookup).getJSONArray("items");
            String command = round == 1 ? "/check" : "/skill:triage";
            JSONObject selected = null;
            for (int i = 0; i < catalog.length(); i++) {
                JSONObject item = catalog.getJSONObject(i);
                if (item.getString("command").equals(command)) selected = item;
            }
            if (selected == null || selected.has("text")) throw new AssertionError("Unexpected prompt directory");
            lookup.put("id", selected.getString("id")).put("version", selected.getString("version"))
                .put("args", round == 1 ? "\"示例 文件.txt\"" : "中文参数");
            String text = phone.request("POST", "/prompt", lookup).getString("text");
            JSONObject send = new JSONObject().put("sid", sid).put("pid", pid).put("prompt", text)
                .put("auto", false).put("requestID", UUID.randomUUID().toString().replace("-", ""))
                .put("targets", new JSONArray().put(target));
            String next = phone.request("POST", "/send", send).getJSONArray("sids").getString(0);
            if (!sid.isEmpty() && !next.equals(sid)) throw new AssertionError("Conversation changed");
            sid = next;
            boolean done = false;
            for (int i = 0; i < 100; i++) {
                JSONArray turns = phone.request("GET", "/session?id=" + sid + "&details=1", new JSONObject())
                    .getJSONArray("turns");
                if (turns.length() != round) throw new AssertionError("Unexpected turn count");
                JSONObject result = turns.getJSONObject(round - 1);
                if (!result.getBoolean("running")) {
                    if (!result.getString("answer").contains("收到第 " + round + " 条消息。")
                        || !model.equals(result.getString("model"))) throw new AssertionError("Unexpected reply");
                    done = true;
                    break;
                }
                Thread.sleep(50);
            }
            if (!done) throw new AssertionError("Timed out waiting for a reply");
        }
        phone.request("POST", "/revoke", new JSONObject());
    }
}
