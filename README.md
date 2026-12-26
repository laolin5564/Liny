<p align="center">
  <img src="docs/showcase/liny.svg" width="100%" alt="Liny · 多模型编程客户端">
</p>

<h1 align="center">换个模型，接着写。</h1>

<p align="center">
  在一条对话里用 Claude Code、Codex、Antigravity、Grok 和自己的模型 API。<br>
  代码在电脑上改，差异在手机上也能看。
</p>

<p align="center">
  <strong><a href="#下载安装">下载 Liny 2.1.0</a></strong>　·　<a href="#不填密钥试一遍">本地演示</a>　·　<a href="#接入模型">接入模型</a>　·　<a href="#用手机接着写">手机配对</a>　·　<a href="README.en.md">English</a>
</p>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="docs/showcase/preview-dark.png">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/showcase/preview.png">
  <source media="(prefers-color-scheme: dark)" srcset="docs/showcase/walkthrough-dark.webp">
  <img src="docs/showcase/walkthrough.webp" width="100%" alt="在 Ubuntu 的 Liny 中，先问项目里有什么，换模型编辑 hello.txt，查看差异，合并后撤回。">
</picture>

<p align="center"><sub>Ubuntu 桌面实录 · 本地模拟接口 · <a href="docs/showcase/preview.png">对话截图</a> · <a href="docs/showcase/diff.png">查看差异</a> · <a href="examples/README.md">自己跑一遍</a></sub></p>

假设你正在查一个偶发的重复提交问题。Claude Code 找到了重试逻辑，你想听听 Codex 的意见。点输入框下方的模型名，换成 Codex，直接追问「如果第二次请求先返回呢？」

Liny 会把前面可见的问答带给新模型。想看两种改法，也可以把同一个任务并行交给它们。每个对话有自己的项目副本。发送前关掉自动合并，就可以先对照差异，再决定采用哪一份。

## 下载安装

在一台电脑上安装桌面版就能开始。手机端连接运行中的电脑，局域网里不用配 NAS、域名或服务器。

| 平台 | 下载 2.1.0 | 安装说明 |
| --- | --- | --- |
| **macOS** | [Apple Silicon][mac] | 14+，社区版临时签名，未公证。[旧版升级](docs/Portable-2.1.md#从旧版升级) |
| **Windows** | [x64 安装版][win-x] · [ARM64 安装版][win-a] | 也可整包解压 [x64 免安装版][zip-x] 或 [ARM64 免安装版][zip-a] |
| **Ubuntu / Debian** | [amd64.deb][deb-x] · [arm64.deb][deb-a] | 在下载目录用 `apt` 安装。[桌面指南](Desktop/README.md) |
| **其他 Linux** | [x64.tar.gz][linux-x] · [ARM64.tar.gz][linux-a] | 需要 glibc 及图形运行库，解压后运行 `./Liny/liny` |
| **Android** | [APK][apk] | 8.0+，测试签名。[安装与配对](Android/README.md) |
| **iPhone** | [未签名 IPA][ipa] | iOS 17+，需要自行签名。也可用 [Xcode 部署](iOS/README.md) |

Windows 包未签名。两种架构的安装和卸载已在 Wine 验证，原生 Windows 界面仍待真机验证。手机端使用模拟器和实际连接代码测试。详见[各平台验证记录](docs/Verification-2.1.md)。

[全部下载与版本说明][release]　·　[SHA-256 校验值][sums]　·　[源码包][src]　·　[MIT 许可证](LICENSE)

## 不填密钥试一遍

准备好桌面版和 Node.js 22.14+，下载[演示包][demo]并解压。在包含 `examples` 的目录运行下面这条命令，不用安装依赖。

```sh
node examples/demo.mjs
```

1. 在「模型与智能体」里点「添加模型 API → 自定义模型 API」。提供商 ID 填 `demo`，名称填 `本地演示`。协议选 **OpenAI Chat Completions**，地址填 `http://127.0.0.1:19981/v1`，密钥留空。开启项目工具，获取并选中两个模型，点「创建并启用」。
2. 打开 **`examples/hello` 文件夹**。选 `demo-chat` 和「问答」，发送 `这个项目里有什么文件？`
3. 在原对话切到 `demo-code` 和「编辑」，关闭自动合并，发送 `把问候语改成中文。`
4. 点开文件变更，检查下面这一行。点「合并」后打开 `hello.txt` 看看，再点「撤回」。

```diff
-Hello
+你好，世界！
```

示例服务只在本机按固定剧本回复。读取文件、生成差异、合并和撤回都由 Liny 实际执行。用完按 `Ctrl+C` 停止服务。[查看带截图的演示说明](examples/README.md)

## 接入模型

在 Mac 按 <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>A</kbd>，在 Windows 或 Linux 按 <kbd>Ctrl</kbd> <kbd>,</kbd>，打开「模型与智能体」。

| 你已经有 | 在 Liny 里怎么用 |
| --- | --- |
| Claude Code、ChatGPT 账号登录的 Codex、Google Antigravity、Grok Build | 在官方命令行工具中登录，回到 Liny 点「刷新连接」。选中已登录的客户端。 |
| DeepSeek、OpenAI、Anthropic 或 Google Gemini 的 API 密钥 | 点「添加模型 API」，选择预设，填入密钥后获取模型。Mac 另有带余额和思考强度的 DeepSeek 入口。 |
| Ollama、LM Studio 或其他本地服务 | 选择预设，核对端口。服务不要求认证时密钥留空。 |
| 自己的模型网关 | 填写地址和协议。支持 OpenAI Chat Completions、Anthropic Messages、Gemini generateContent。没有模型目录时可手填模型 ID。 |

**订阅和 API 分开管理。** Liny 通过官方命令行入口确认登录。只装图形应用时，命令行可能还没登录。套餐信息以客户端明确返回的内容为准。Liny 不读取浏览器 Cookie，不导出官方登录令牌。使用 API 时，费用由相应服务单独计算。

<details>
<summary><strong>查看模型设置、客户端发现规则和 API 配置示例</strong></summary>

| 平台 | 官方账号 | 自定义服务 |
| --- | --- | --- |
| macOS | [识别登录、选择 Claude 所在的 Mac](docs/Official-Clients.md) | [协议、流式回复与工具](docs/Custom-API.md) |
| Windows / Linux | [登录与命令发现](Desktop/docs/Official.md) | [地址、目录与密钥](Desktop/docs/API.md) |

![Ubuntu 上的自定义模型设置](docs/portable/desktop-api.png)

</details>

## 用手机接着写

<p align="center">
  <a href="docs/portable/agents.png"><img src="docs/portable/agents.png" width="69%" alt="Mac 版的官方客户端与 API 列表，使用示例账号"></a>
  <a href="docs/portable/android.png"><img src="docs/portable/android.png" width="28%" alt="Android 模拟器连接桌面端后接续同一条对话"></a>
</p>

<p align="center"><sub>Mac 上管理模型，Android 上接着聊。图中为示例账号与回环消息。</sub></p>

1. 电脑上按 **⇧⌘M** 或 **Ctrl + Shift + M**，选择「局域网直连」，点「开启连接 → 配对新手机」。
2. 保持配对页打开。用 [Android](Android/README.md) 或 [iPhone](iOS/README.md) 的 Liny 扫码，也可以粘贴完整配对链接。
3. 从最近对话进入项目，发追问、看进度、停止任务或处理变更。电脑需要保持唤醒并运行 Liny，手机无需再填模型密钥。

两台设备能直接互访就能直连。要跨网络使用或从浏览器打开，下载[中继包][relay]，按[部署说明](Relay/README.md)用 Node.js 或 Docker 运行自己的 HTTPS 中继。

## 让两个模型各改一份

> 返回列表时保留搜索条件。请分别实现两个方案，并补上回归测试。

**Windows 和 Linux** 在新对话里点双人图标「并行对话」，选择不同服务。每一份实现都可以继续追问。想先审后合，发送前取消「自动合并」。

**Mac** 按 **⇧⌘T** 打开「多人协作」，选「方案竞赛」。让几个模型从同一份代码出发，填入验收命令，逐份看测试结果和差异，最后采纳其中一份。[团队流程](docs/TeamWorkflow.md)里还可以安排先做后评、顺序接力和汇总。远程 Mac 上的 Claude、MCP 配置、团队编排和定时任务目前由 Mac 原生版提供。

<details>
<summary><strong>哪些内容会发送给模型？合并和撤回会动到哪里？</strong></summary>

- 新任务从已保存的项目文件建立副本。默认自动合并无冲突的修改。Mac 可切换到「查看差异后手动合并」。手动模式下，想让下一轮读到这些修改，请先合并。
- 撤回针对 Liny 合入的文件。开发模式可用当前用户权限运行命令，项目副本不隔离命令对其他文件或网络的访问。合并不会自动提交 Git。详见[合并规则](docs/Merge.md)。
- 所选服务可能收到消息、可见历史、附件和工具结果。远程 Claude 会收到发往指定 Mac 的工作副本。各台电脑的资料库相互独立。
- Mac 的 API 密钥存在钥匙串。Windows 和 Linux 优先使用系统加密存储。Linux 缺少可用的系统密钥库时，界面会提示并将密钥明文保存在仅当前用户可读写的文件中。[凭据说明](Desktop/README.md#连接手机和保存资料)

</details>

## 从源码运行

```sh
git clone https://github.com/laolin5564/Liny.git
cd Liny
```

<details>
<summary><strong>macOS 原生版</strong> · SwiftUI / AppKit / Python</summary>

安装 Xcode 命令行工具、Git、Python 3 和 [uv](https://docs.astral.sh/uv/)。构建脚本查找 Python 3.14 和 PyInstaller。Claude 项目副本还使用 Perl、rsync，远程执行使用 SSH。

```sh
./tools/build.sh "$PWD/.dist/community" community
open "$PWD/.dist/community/Liny.app"
```

运行 `./tools/check.sh` 检查客户端和引擎。完整测试需要 Node.js 22+、Git、Perl 和解锁的桌面会话。[Mac 操作指南](docs/Guide.md) · [升级和构建说明](docs/Portable-2.1.md)

</details>

<details>
<summary><strong>Windows 和 Linux</strong> · Electron / Node.js</summary>

使用 Node.js 22.14+ 和 npm，在仓库根目录运行以下命令。

```sh
cd Desktop
npm ci
npx --no-install install-electron
npm start
```

使用 `npm test` 检查引擎，`npm run test:gui` 检查图形流程。构建安装包见[打包说明](Desktop/README.md)。

</details>

<details>
<summary><strong>手机端和中继</strong> · Android / iOS / HTTPS</summary>

- [Android](Android/README.md) 需要 JDK 17 和 Android SDK。用 `./Android/check.sh` 测试，`./Android/build.sh` 构建。
- [iPhone](iOS/README.md) 需要完整 Xcode。用 `./iOS/check.sh` 运行模拟器测试，`./iOS/package.sh` 导出待签名设备包。
- [中继与网页](Relay/README.md) 使用 Node.js 22+ 或 Docker。[手机协议](docs/PhoneProtocol.md)介绍配对、消息和重试。

</details>

## 参与开发

从[组件约定](docs/Contracts.md)了解代码结构，给模型接入增加能力可先看[提供商接口](docs/Provider-2.0.md)。[报告问题](https://github.com/laolin5564/Liny/issues/new)时请附系统、架构、版本和最小复现步骤，隐去密钥、配对码和私人项目内容。

Liny 使用 [MIT 许可证](LICENSE)。第三方运行时、客户端、模型服务与商标遵循各自的条款。

[release]: https://github.com/laolin5564/Liny/releases/tag/v2.1.0
[mac]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-macOS-arm64.zip
[win-x]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Windows-x64-setup.exe
[win-a]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Windows-arm64-setup.exe
[zip-x]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Windows-x64-portable.zip
[zip-a]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Windows-arm64-portable.zip
[deb-x]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/liny_2.1.0_amd64.deb
[deb-a]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/liny_2.1.0_arm64.deb
[linux-x]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Linux-x64.tar.gz
[linux-a]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Linux-arm64.tar.gz
[apk]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-Android-2.1.0-1-test.apk
[ipa]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-iPhone-2.1.0-8-unsigned.ipa
[relay]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Relay.zip
[demo]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Demo.zip
[sums]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/SHA256SUMS
[src]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-source.zip
