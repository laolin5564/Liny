# Liny 桌面版 · Windows 与 Linux

[项目首页](../README.md) · [连接官方客户端](docs/Official.md) · [模型 API](docs/API.md) · [手机控制](../Relay/README.md) · [iPhone 互通检查](docs/iOS-interop.md)

这些版本可以独立在本机工作，无需 Mac、NAS 或中继。桌面端使用 Electron、Node.js 和系统上的官方命令行工具。安装包已带运行时。连接自定义模型时可以直接调用接口，无需安装官方 CLI。

## 选择安装包

| 电脑 | 2.1.1 安装包 | 如何打开 |
| --- | --- | --- |
| Windows x64 或 ARM64 | `Liny-2.1.1-Windows-架构-setup.exe` | 按系统架构选择，运行安装器后从开始菜单打开。装在当前用户目录，卸载保留资料库。 |
| Windows 免安装 | `Liny-2.1.1-Windows-架构-portable.zip` | 解压整个文件夹，再双击 `Liny.exe`。免安装版和安装版共用当前用户的资料库。 |
| Ubuntu 或 Debian | `liny_2.1.1_amd64.deb` 或 `liny_2.1.1_arm64.deb` | 在下载目录运行下方命令。可在应用程序菜单或终端中启动。 |
| 其他 glibc Linux 桌面 | `Liny-2.1.1-Linux-架构.tar.gz` | 解压后运行 `./Liny/liny`。系统要有 GTK、NSS 等图形运行库，且允许 Chromium 使用用户命名空间。 |

```sh
dpkg --print-architecture
sudo apt install "./liny_2.1.1_$(dpkg --print-architecture).deb"
liny
```

常见 Intel、AMD 64 位电脑对应 x64 或 amd64。ARM 电脑对应 arm64。Ubuntu 优先用 deb 包，它会声明依赖并安装 Chromium 沙箱辅助程序。Windows 包没有 Authenticode 签名。可用 PowerShell 的 `Get-FileHash` 或 Linux 的 `sha256sum` 核对分发目录中的 `SHA256SUMS`。

## 从第一个模型开始

1. 点左下角「模型与设置」或按 **Ctrl + ,**。可以查看 Claude Code、Codex · ChatGPT、Google Antigravity 和 Grok Build 的登录状态。只安装了图形应用时，可能还要安装对应的官方命令行工具并登录。遇到「未安装」请看[命令发现规则](docs/Official.md)。
2. 也可以点「添加模型 API」，选择 DeepSeek、OpenAI、Anthropic、Google Gemini、Ollama、LM Studio，或切到「自定义模型 API」。核对地址、协议和密钥，点「获取可用模型」，勾选要用的模型。接口没有目录时可直接手填 ID，第一项为默认模型。详见[完整协议对照](docs/API.md)。
3. 点击「使用」开始自由对话。要处理文件，按 **Ctrl + O** 选择项目。通过输入框左下角切换模型和工作模式，按 **Enter** 发送，**Shift + Enter** 换行。
4. 用 **Ctrl + N** 新建自由对话，或点项目名右侧加号开启项目对话。要让多个模型各自给出答案，在新对话点双人图标选择成员。每位成员拥有独立的项目副本和后续对话。

![添加自定义模型](../docs/portable/desktop-api.png)

## 找到原话，接着工作


| 想做什么 | 操作 |
| --- | --- |
| 只记得一段报错或文件名 | 按 **Ctrl + K** 或 **Ctrl + F** 搜索对话。侧栏会显示命中片段，回车打开第一项。 |
| 在当前对话里定位一次工具调用 | 按 **Ctrl + Shift + F**，输入步骤中的文字。按 **↑ ↓** 选轮次，回车定位并展开步骤。留空可以直接按轮次跳转。 |
| 翻旧消息时模型还在输出 | 用「查看较早的消息」展开历史。读完点「回到最新」，中途不用等整段对话重新排版。 |
| 开机时已经开始输入，随后又读出旧草稿 | 点输入区的「另一份草稿」切换。两份可以分开发送。 |
| 在窄窗口里腾出阅读空间 | 按 **Ctrl + B** 开关侧栏。用搜索快捷键可以重新展开侧栏并直接输入。 |

## 文件和会话

同一对话按顺序处理消息。切换模型时发送已完成问答的可见历史。模型 API、官方订阅、手机配对使用独立凭据。停用服务会保留配置，删除服务后可以查看历史并改用其他服务。

- 问答模式支持查看项目。编辑模式还可修改副本。开发模式可以按当前系统用户的权限运行命令，Codex 使用完全权限。项目副本用于整理变更，无法隔离模型通过命令访问的所有文件和网络。只有聊天能力的接口可以在设置里关闭「项目工具」。
- 每轮开始前读取磁盘上已保存的文件。Git 仓库优先按受版本控制及未被忽略的文件创建副本，跳过仓库元数据、符号链接、部分缓存和常见凭据文件。普通目录也可使用。请把敏感资料放在项目之外。
- 点「文件变更」可查看差异。手动合并或勾选自动合并均可，合并后可以撤回。遇到并发修改时尝试用 Git 做三方合并，冲突会保留当前文件并提示路径。Git 暂存区不会被自动提交。
- 点对话行的菜单可改名、置顶或归档。归档后可从侧栏恢复。工作中途退出时，重开会显示已中断的记录，任务不会自动重复计费。

![本机示例项目中的文件变更](../docs/portable/desktop-changes.png)

## 连接手机和保存资料

按 **Ctrl + Shift + M** 选择局域网直连，填手机能访问的主机名或 IP 与端口，开启连接并点「配对新手机」。用 [Android](../Android/README.md) 或 [iPhone](../iOS/README.md) 版 Liny 扫码。首次使用可能需要允许本机防火墙的局域网访问。跨网络和浏览器接入请按[自托管说明](../Relay/README.md)配置。

「通用设置 → 打开资料库」显示当前数据位置。默认位于 Windows 的 `%APPDATA%\Liny` 或 Linux 的 `$XDG_CONFIG_HOME/Liny`（通常是 `~/.config/Liny`）。`Library.json` 保存会话、项目和服务配置，`Credentials.json` 单独保存凭据。系统密钥库可用时由 [Electron safeStorage](https://www.electronjs.org/docs/latest/api/safe-storage) 加密。Linux 没有可用密钥库时，设置中会提示，凭据以明文写入当前用户专用文件，权限为 0600。后续启用系统密钥库后，重启 Liny 会迁移这些记录。

2.1 的 Windows 与 Linux 版覆盖本机模型、API、项目编辑、并行对话、变更管理和手机接续。远程 Mac 执行 Claude、MCP 配置、复杂团队编排、计划任务和 Apple 原生工具仍在 [Mac 版](../docs/Guide.md) 提供。不同电脑的资料库各自独立。

## 从源码运行

需要 Node.js 22.14+ 和 npm。以下命令在 `Desktop` 目录执行。

```sh
npm ci
npx --no-install install-electron
npm start
```

- `npm test` 覆盖客户端状态、模型协议、工具、任务及凭据、合并与撤回、配对和中继。完整测试需要 Git、OpenSSL 及本机回环网络。
- `npm run test:gui` 在临时资料库中操作真实桌面窗口，用本机模拟接口完成添加服务、目录选择、换模型、编辑、差异、合并、撤回和移除服务。图形界面需要可用的桌面会话，Linux 无头环境可提供 Xvfb。可用 `LINY_TEST_SCREENSHOTS` 指定截图目录。
- 在 Mac 运行 `./test/ios-peer.sh` 会编译 iOS 网络与状态代码，在回环网络上测试配对和续聊。

## 制作安装包

需要 Python 3.10+，Windows 安装器还需要 NSIS 3 的 `makensis`。推荐在 macOS 或 Linux 上交叉打包。脚本校验 [Electron 运行时摘要](pack/runtime.sha256)，打包图标和应用资源，附带各项许可。缓存默认放在仓库的 `.build/desktop/runtime`，可以设置 `LINY_RUNTIME_CACHE` 指向已有缓存。

```sh
node pack/bundle.cjs
python3 pack/package.py --platform linux --arch x64
python3 pack/package.py --platform windows --arch arm64
```

只做 Windows 免安装版可加 `--portable-only`，只做 deb 可加 `--deb-only`。安装了完整打包工具链后，运行 `npm run build` 会把两种架构、两种系统的全部安装包写到仓库根目录下的 `.dist`。
