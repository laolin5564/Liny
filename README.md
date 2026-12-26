# Liny

在电脑上用已经登录的官方客户端或自己的模型 API 写代码。可以随时换模型，查看文件差异，合并或撤回修改。离开电脑后，用手机扫码接着聊。

**2.1.0** · 中文界面 · [MIT](LICENSE) · [升级和架构说明](docs/Portable-2.1.md)

| 选择平台 | 运行条件 | 使用说明 |
| --- | --- | --- |
| macOS | Apple Silicon，macOS 14+ | [原生桌面版](docs/Guide.md) · [从源码构建](#macos) |
| Windows | 64 位 x64 或 ARM64，安装版或免安装版 | [桌面版安装与使用](Desktop/README.md) |
| Linux | Ubuntu、Debian 的 amd64 或 arm64，另提供 glibc 桌面环境的压缩包 | [桌面版安装与使用](Desktop/README.md) |
| Android | Android 8.0+，需保持电脑端在线 | [APK 与配对](Android/README.md) · [界面示例](docs/portable/android.png) |
| iPhone | iOS 17+，需保持电脑端在线 | [构建、签名与配对](iOS/README.md) |
| 手机浏览器 | 自己部署 HTTPS 中继 | [Node.js 与 Docker](Relay/README.md) |

## 第一次使用

1. **连接模型。** 在 Mac 按 **⌥⌘A**，Windows 和 Linux 按 **Ctrl + ,**。打开「模型与智能体」，选择已登录的官方客户端，或添加模型 API。
2. **开始对话。** 直接输入消息，或按 **⌘O** / **Ctrl + O** 选择项目。点输入框下方的模型名称可以切换模型。选择问答、编辑或开发模式，按回车发送。
3. **查看改动。** 项目任务在副本中进行，可以先看差异再合并，也可以启用自动合并。开发模式允许运行本机命令，命令可访问当前用户有权访问的文件和网络。
4. **接上手机。** 在电脑按 **⇧⌘M** / **Ctrl + Shift + M**，选「局域网直连」并开启。在 Android 或 iPhone 的 Liny 中扫描配对码。两端能直接互访就可以连接，无需 NAS、域名或公共服务器。

![Mac 版的模型与智能体设置，使用示例账号](docs/portable/agents.png)

## 模型来源

| 已有条件 | 如何设置 |
| --- | --- |
| Claude Code、Codex · ChatGPT、Google Antigravity、Grok Build | 点「刷新连接」，确认账号状态后选择「使用」。Claude 默认在本机运行，Mac 版还可以选择 SSH 连接的另一台 Mac。 |
| DeepSeek API Key | 在「模型 API」里选择 DeepSeek。Mac 另有内置 DeepSeek 入口，保留余额、思考强度等专有功能。 |
| OpenAI、Anthropic、Google Gemini 或兼容服务 | 点「添加模型 API」，选择预设或「自定义模型 API」。填写接口根地址、协议和密钥，获取目录、搜索并勾选模型，或手填模型 ID。 |
| Ollama、LM Studio 等本机服务 | 选择对应预设，核对地址和端口。服务无需认证时密钥可留空。对话模型可关闭项目工具。 |

官方登录由对应命令行工具或桌面应用提供的命令入口确认。只安装图形应用或能列出模型，不足以确认付费订阅。只有客户端明确返回具体套餐时才显示。Liny 不读取浏览器 Cookie，不导出官方令牌。API 使用单独的密钥和计费方式。详见 [Mac 官方账号](docs/Official-Clients.md)、[Windows 与 Linux 官方账号](Desktop/docs/Official.md)。

支持 **OpenAI Chat Completions、Anthropic Messages、Gemini generateContent**。每个服务可以单独配置模型目录、默认模型、流式回复和项目工具。参见 [Mac 模型 API](docs/Custom-API.md) 与 [Windows、Linux 模型 API](Desktop/docs/API.md)。

![Windows 和 Linux 共用的模型设置，截图来自 Ubuntu](docs/portable/desktop-api.png)

## 各端能做什么

- 三种电脑系统都可独立运行本机任务，支持多模型、切换模型续聊、并行对话、项目副本、文件差异、合并与撤回、手机配对。不同电脑的资料库各自独立。
- Mac 原生版另有远程 Claude、MCP、Bot、协作编排、持续目标、定时任务和系统工具。这些功能的操作见 [Mac 指南](docs/Guide.md)。
- 手机端使用电脑已配置的模型和项目。保持电脑唤醒并运行 Liny。手机可发消息、续聊、停止任务、看差异和处理合并。团队与审批等功能随电脑端能力显示。跨网络使用或浏览器访问时，可以部署[自己的 HTTPS 中继](Relay/README.md)。
- 发给模型的内容可包括消息、可见会话历史、所选附件和工具结果。远程 Claude 会将项目副本同步到用户指定的 Mac。Mac 版 API 密钥存入钥匙串。Windows 与 Linux 版使用系统密钥库，系统密钥库不可用时界面会提示本地文件存储方式。详见[凭据与资料库](Desktop/README.md)。

## 从源码构建

### macOS

安装 Xcode 命令行工具、Python 3 和 [uv](https://docs.astral.sh/uv/)。首次打包需要 Python 3.14 和 [PyInstaller](tools/build-requirements.txt)。默认查找 Homebrew 的 Python 3.14，也可用 `LINY_PYTHON` 指定解释器，或由 uv 查找和安装。项目操作使用 Git，Claude 工作副本使用 Perl 和 rsync，远程执行需要 SSH。

```sh
./tools/build.sh "$PWD/.dist/community" community
open "$PWD/.dist/community/Liny.app"
```

社区构建使用临时签名，保留原应用标识，未经过 Apple 公证。旧版本升级、原 SSH 地址与固定签名身份见[迁移说明](docs/Portable-2.1.md)。资料库仍位于 `~/Library/Application Support/MiniCode`。检查 Mac 版可运行 `./tools/check.sh`，需要 Node.js 22+、Perl、Git 和已解锁的桌面会话。

### Windows 与 Linux

安装 Node.js 22.14+ 和 npm。下列命令在 `Desktop` 目录执行。

```sh
npm ci
npx --no-install install-electron
npm start
```

运行 `npm test` 和 `npm run test:gui` 验证桌面端。运行 `npm run build` 制作安装包，工具链和分平台命令见[打包指南](Desktop/README.md)。

### 手机与中继

- [Android](Android/README.md) 使用 JDK 17 和 Android SDK。`./Android/check.sh` 运行离线检查，`./Android/build.sh` 构建测试签名 APK。
- [iPhone](iOS/README.md) 需要完整 Xcode。`./iOS/check.sh` 运行模拟器检查，`./iOS/package.sh` 生成待签名设备包，安装到真机需要 Apple 签名。
- [中继与网页](Relay/README.md) 可独立部署，使用 Node.js 22+ 或 Docker。

## 开发与分发

[组件约定](docs/Contracts.md) · [模型扩展](docs/Provider-2.0.md) · [手机协议](docs/PhoneProtocol.md) · [平台差异与回归检查](docs/Portable-2.1.md)

运行 `python3 tools/export_source.py` 生成独立源码包。归档仅包含[清单](tools/source-files.txt)列出的源码、许可证、测试、文档与构建资源。Liny 源码使用 [MIT 许可证](LICENSE)。第三方客户端、模型服务、依赖及商标遵循各自的条款。
