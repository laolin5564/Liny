# Liny for Android 2.1.0

用 Android 手机接着电脑上的项目和对话工作。桌面端可以是 macOS、Windows 或 Linux。手机从电脑取得项目、智能体、模型目录和支持的工作模式，模型账号与 API 密钥由电脑管理。

## 安装与配对

适用于 Android 8.0（API 26）及以上。界面由 APK 内置，建议使用较新的 Android System WebView。无需安装额外的扫码应用。

1. 在手机上安装 `Liny-Android-2.1.0-1-test.apk`。这是测试签名包，应用标识为 `org.liny.phone`。
2. 在电脑打开 Liny 的手机连接设置。两台设备可以互访时选「局域网直连」。跨网络使用时，按[自托管指南](../Relay/README.md)配置 HTTPS 中继。
3. 在 Android 的 Liny 点「扫描二维码」，或点「粘贴」并连接。首次配对要使用含 `#pair=` 的完整链接。只有扫码需要相机权限，粘贴链接可以直接使用。
4. 从最近对话进入原会话，或在输入区选项目、智能体和模型。输入消息发送后，可以查看回复、继续追问、停止正在进行的任务。其他操作按电脑提供的能力显示。系统返回键依次退出面板、对话和搜索。

使用时让电脑保持在线并运行 Liny。直连使用 `liny://主机:端口`，默认端口为 19028。手机无法解析电脑的 `.local` 名称时，在电脑上改填手机能访问的局域网 IP，再扫码。HTTPS 中继使用站点根地址和系统信任的证书。

[查看扫码后选择模型和续聊的界面示例](../docs/portable/android.png)

## 换网络与解除配对

- 点首页右上角的连接状态，再选「连接地址与配对」。连接失败时也能直接打开这个入口。
- 同一台电脑换地址或切换直连与中继时，选「更改连接地址」。输入新地址或扫描原电脑的新二维码，App 会用原凭据核对电脑身份。成功后保留原配对与待发消息。
- 「重新配对」用于连接新电脑或重新获取凭据。成功后替换当前配对、草稿及待发消息。旧电脑上不再使用的设备可在电脑端撤销。
- 「断开本机配对」会请求电脑撤销该设备。电脑不可访问时，可在连接设置里「移除此手机的本地配对记录」，随后在原电脑另行撤销。

配对完成后，手机只保存连接地址与设备凭据，配对码不会写入连接地址。设备凭据、草稿和待重试请求经 Android Keystore 管理的密钥加密后存入应用私有目录。App 不在手机另建聊天记录库。自托管站点的网页脚本不会在 App 内运行。

## 从源码构建

在包含 `Android/` 和 `Mobile/` 的仓库根目录执行。构建脚本支持 macOS 和 Linux 的 Bash 环境，Windows 可在 WSL 中使用 Linux 版本的工具链。

- 需要 JDK 17、Node.js 22 或更新版本、curl、OpenSSL、zip、Android SDK Platform 30 或更新版本、Android SDK Build Tools 34 或更新版本。可设置 `JAVA_HOME` 和 `ANDROID_HOME` 指定路径。
- 脚本直接调用 Android SDK、javac 和 D8，无需配置 Gradle。默认使用已安装的最高版本平台和构建工具，也可以用 `ANDROID_PLATFORM` 与 `ANDROID_BUILD_TOOLS` 指定对应的绝对目录。
- 首次构建从 Maven Central 获取固定版本的依赖并校验 SHA‑256，缓存在 `.build/android/lib/`。脚本不会上传源码或配置。

```sh
Android/build.sh
```

产物在 `.dist/Liny-Android-2.1.0-1-test.apk`，同目录有 SHA‑256 文件。脚本同时执行压缩包对齐检查与 APK 验签。每个工作区首次构建会在 `.build/android-signing/` 生成独立测试签名，用于后续原地更新。发布版本需要自行管理正式签名。测试签名文件、密码和 SDK 均不随源码或 APK 分发。

## 测试

```sh
Android/check.sh
```

无需 Android SDK 或真机。使用 JDK 17、Node.js、curl 和 OpenSSL 3 运行。测试即时创建仅绑定回环地址的 TCP 和 HTTPS 对端，证书只在本次测试 JVM 中受信。覆盖二维码四个方向、地址解析、配对、目录、待确认请求去重、长消息、取消、地址迁移、撤销和异常响应。测试使用独立的 JSON 实现，不打入 APK。

若已按 [Desktop](../Desktop/) 的开发说明安装依赖，还可运行以下命令。它同时启动实际桌面端的手机服务和模拟模型，核验项目、非默认模型、新建对话、续聊、撤销与敏感字段过滤。

```sh
Android/check.sh --desktop
```

### 在模拟器验证界面

启动一个独立 Android 模拟器。在第一个终端运行 `node Desktop/test/fixture.cjs 19029`，保持进程运行，复制其输出的临时配对链接。在第二个终端用模拟器序列号替换下方示例。

```sh
adb -s emulator-5554 reverse tcp:19029 tcp:19029
adb -s emulator-5554 install -r .dist/Liny-Android-2.1.0-1-test.apk
adb -s emulator-5554 shell am start -n org.liny.phone/.MainActivity
```

在 App 粘贴配对链接并连接。选「示例项目 → 本地示例」，在任务设置中选择 `demo-code`，发送两条消息。电脑将依次回复收到的消息编号。重启 App 可检查配对和会话是否保留。结束后在第一个终端按 Ctrl+C，再执行 `adb -s emulator-5554 reverse --remove tcp:19029`。

## 实现与许可

- [PhoneLink.java](src/org/liny/phone/PhoneLink.java) 遵循[手机协议](../docs/PhoneProtocol.md)，原生实现 AES‑GCM 信封、TCP 帧和 HTTPS 传输。请求绑定随机 ID、设备通道和方向。中继连接不跟随重定向。
- [MainActivity.java](src/org/liny/phone/MainActivity.java) 只提供 APK 中列出的视图资源。JavaScript 通过一次性请求 ID 取得原生回复，无法读取设备凭据。构建时仅对共享界面的存储与连接入口做适配。
- 扫码采用 [ZXing Core 3.5.3](https://repo.maven.apache.org/maven2/com/google/zxing/core/3.5.3/)，使用 [Apache License 2.0](LICENSE-APACHE-2.0.txt)，许可文本随 APK 打包。测试使用 [org.json 20250517](https://repo.maven.apache.org/maven2/org/json/json/20250517/)。其余代码沿用仓库的 [MIT 许可](../LICENSE)。
