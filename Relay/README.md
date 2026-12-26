# 手机连接与自托管中继

手机能直接访问电脑时，选「局域网直连」。使用网页或跨网络访问时，选「自托管中继」。在电脑的「手机控制」中开启连接。Mac 快捷键为 **⇧⌘M**，Windows 和 Linux 使用 **Ctrl + Shift + M**。首次使用没有预设服务器。

| 连接方式 | 手机端 | 电脑端 |
| --- | --- | --- |
| 局域网直连 | [iPhone](../iOS/README.md) 或 [Android](../Android/README.md) 的 Liny 2.1+ | macOS、Windows、Linux 的 Liny 内置服务 |
| 自托管中继 | iPhone、Android 或浏览器 | Liny 和两端均能访问的 HTTPS 站点、Node.js 或 Docker |

## 局域网直连

1. 在电脑上选「局域网直连」。默认建议本机名称或 IP 和端口 19028，也可以指定手机能解析的地址，例如 `192.168.1.12:19028`。
2. 点「开启连接」。在手机的 Liny 内扫码或粘贴完整配对链接，保持电脑配对页打开直到完成。这个二维码使用 `liny://`，浏览器不会打开网页。
3. 使用期间保持电脑唤醒并运行 Liny。若连接不上，检查两台设备是否能互访、系统本地网络权限、电脑防火墙及端口是否被占用。名称解析不通时改用局域网 IP。

填写主机名用于生成手机连接地址。电脑监听所选 TCP 端口，手机和电脑通过加密信封交换请求和回复。直连不需要额外的 Node 服务、域名或证书。关闭「手机控制」即停止监听。

## 自托管中继

以下命令以仓库根目录为工作目录。部署到另一台机器时，只需保留 `Relay/` 与 `Mobile/` 的相邻目录结构。一份中继服务对应一台电脑，可配对多部手机。

在电脑上选「自托管中继」，填入完整 HTTPS 地址，例如 `https://link.example.com` 或 `https://link.example.com:8443`。中继使用站点根路径，地址不带子目录、查询参数、用户名或密码。

首次设置会生成主机密钥。Windows 和 Linux 版可先点「生成主机密钥与摘要」。点「复制摘要」，把以下示例里的值替换为复制得到的 **64 位十六进制摘要**，然后在电脑上保存连接。中继只需保存该摘要。43 位主机密钥由电脑在 HTTPS 请求中用作身份凭据，不要把主机密钥、配对码或已配对设备令牌写进部署脚本。

### 用 Node.js 直接提供 HTTPS

准备站点对应的证书链和私钥，在安装 Node.js 22 或更新版本的电脑或服务器执行以下命令。无需安装 npm 包。

```sh
DIGEST='将这里替换为密钥摘要'
BIND=0.0.0.0 PORT=8443 \
LINY_TLS_CERT=/path/to/fullchain.pem LINY_TLS_KEY=/path/to/privkey.pem \
node Relay/setup.mjs "$DIGEST" --serve
```

上面的端口对应 `https://link.example.com:8443`。客户端按系统信任的 HTTPS 证书连接。脚本将摘要写入 `Relay/private/host.sha256`，然后在前台提供服务。此后可以保留同样的环境变量并使用 `node Relay/server.mjs` 重启。有环境变量 `MINICODE_DIGEST` 时，从该变量指定的文件读写摘要。旧部署仍支持 `/run/host.sha256`。

### 使用现有 HTTPS 反向代理

Node.js 可只服务本机 HTTP，交给同机的 HTTPS 反向代理对外提供访问。

```sh
DIGEST='将这里替换为密钥摘要'
PORT=19027 node Relay/setup.mjs "$DIGEST" --serve
```

也可以用 Docker Compose 在相同端口启动服务。只需要 Docker Compose，不需要主机另装 Node.js。

```sh
DIGEST='将这里替换为密钥摘要'
mkdir -p Relay/private
printf '%s\n' "$DIGEST" > Relay/private/host.sha256
docker compose -f Relay/compose.yaml up -d
```

[nginx.conf](nginx.conf) 提供反向代理模板。替换示例域名、证书路径和上游端口，保留站点根路径、Authorization 头与长轮询超时。Docker 默认映射到 `127.0.0.1:19027`，可通过 `LINY_RELAY_PORT` 修改。容器以 `node` 用户运行，需要能读取摘要和网页静态文件。

### 验证和更换连接

- 请求 `https://你的域名/health`，预期返回 `{"ok":true}`。这只表示中继在线。电脑显示连接成功或已配对设备后，才能处理手机请求。
- 在手机上用 Liny 内置扫码器连接，或用手机相机扫码打开网页。网页按站点保存配对记录，换域名后需在新站点重新扫码。
- 更换中继地址时，电脑默认生成新主机密钥，也可以手工填写已有密钥。更新服务器端摘要并重启服务。手机 App 中点「更改连接地址」，扫描新二维码或粘贴电脑的「复制地址」，即可用原设备令牌验证新地址。验证后保留待确认请求。切换直连与中继也适用。
- Mac 原有配置保存在 `~/Library/Application Support/LinyLink/PhoneLink.json`。原地升级继续使用原地址、密钥、开关和设备列表。旧版 iPhone 的钥匙串条目没有地址，首次升级时粘贴原地址或扫原 Mac 的新二维码即可补全，无需删除原配对。
- 自托管中继负责下发网页代码并转送加密请求。请使用自己信任的站点。部署时无需上传电脑的资料库、代码、模型配置或 API 密钥。

协议详见 [手机控制端](../docs/PhoneProtocol.md)。客户端的构建与验证见 [iPhone 使用说明](../iOS/README.md)、[Android 使用说明](../Android/README.md) 和 [Windows 与 Linux 桌面版](../Desktop/README.md)。
