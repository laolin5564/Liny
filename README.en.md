<p align="center">
  <img src="docs/showcase/liny.svg" width="100%" alt="Liny · A desktop coding client for multiple models">
</p>

<h1 align="center">Switch models. Keep&nbsp;the&nbsp;thread.</h1>

<p align="center">
  Use Claude Code, Codex, Antigravity, Grok and your own API in one conversation.<br>
  Work on your computer. Review a change from your phone.
</p>

<p align="center">
  <strong><a href="#downloads">Download</a></strong> · <a href="#try-it-without-an-api-key">Demo</a> · <a href="#connect-a-model">Models</a> · <a href="#pair-a-phone">Phone</a> · <a href="README.md">中文</a>
</p>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="docs/showcase/preview-dark.png">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/showcase/preview.png">
  <source media="(prefers-color-scheme: dark)" srcset="docs/showcase/walkthrough-dark.webp">
  <img src="docs/showcase/walkthrough.webp" width="100%" alt="Liny on Ubuntu reads hello.txt, switches models, previews the diff, applies the edit and undoes it.">
</picture>

<p align="center"><sub>Ubuntu · Scripted API · <a href="docs/showcase/preview.png">Chat</a> · <a href="docs/showcase/diff.png">Diff</a> · <a href="examples/README.md">Try it</a></sub></p>

You're tracking down an intermittent double submission. Claude Code just found the retry logic. Pick Codex under the message box and ask, “What if the second request finishes first?” Liny carries the visible conversation over to the next model.

To compare two approaches, run the same task in parallel. Each conversation gets its own working copy. Turn off automatic merging to compare the diffs before choosing what to apply.

**The app interface is in Simplified Chinese.** This guide includes the Chinese labels you'll need for the first run.

## Downloads

Start with one computer. The phone apps connect to that computer over your local network. No NAS, domain name or hosted service is required for a direct connection.

| Platform | Download 2.1.0 | Notes |
| --- | --- | --- |
| **macOS** | [Apple Silicon][mac] | macOS 14+. Ad hoc signature, no notarization. [Upgrading](docs/Portable-2.1.md#从旧版升级) |
| **Windows** | [x64][win-x] · [ARM64][win-a] | Unsigned. Also available as portable ZIPs for [x64][zip-x] and [ARM64][zip-a]. |
| **Ubuntu / Debian** | [amd64][deb-x] · [arm64][deb-a] | Debian packages. [Install with apt](Desktop/README.md#选择安装包). |
| **Other Linux** | [x64][linux-x] · [ARM64][linux-a] | Extract the tar.gz archive. Requires glibc, desktop libraries and sandbox support. |
| **Android** | [APK][apk] | Android 8.0+, test certificate. [Setup](Android/README.md) |
| **iPhone** | [IPA][ipa] | iOS 17+. Unsigned. Sign before installing or [build with Xcode](iOS/README.md). |

For Debian packages, run `sudo apt install "./liny_2.1.0_$(dpkg --print-architecture).deb"` from your download directory. With a Linux archive, extract it and run `./Liny/liny`.

Both Ubuntu architectures were tested in containers with a graphical desktop. Both Windows installers were checked under Wine. Native Windows UI testing is still pending. Phone testing used simulators, emulators and the actual transport code. [Test scope](docs/Verification-2.1.md)

[Release notes][release] · [SHA-256 checksums][sums] · [Source archive][src] · [MIT license](LICENSE)

## Try it without an API key

Install the desktop app and Node.js 22.14+. Extract the [small demo ZIP][demo] and run this from the directory containing `examples`. No npm install is needed.

```sh
node examples/demo.mjs
```

1. Open **模型与智能体** with **⌥⌘A** on Mac or **Ctrl + ,** on Windows and Linux. Click **添加模型 API → 自定义模型 API**.
2. Enter `demo` as the provider ID, `Local demo` as its name and `http://127.0.0.1:19981/v1` as the base URL. Choose **OpenAI Chat Completions**, leave the key blank, keep project tools (**项目工具**) enabled and click **获取可用模型**. Select both models, then click **创建并启用**.
3. Open the **`examples/hello` folder** using **⌘O** or **Ctrl + O**. Choose `demo-chat` and **问答** (ask). Send the exact text `这个项目里有什么文件？`
4. In the same conversation, switch to `demo-code` and **编辑** (edit). Disable **自动合并** (auto-merge). Send `把问候语改成中文。`
5. Review the diff, click **合并** (apply), inspect `hello.txt`, then click **撤回** (undo).

```diff
-Hello
+你好，世界！
```

The local server returns scripted responses to those two Chinese prompts. Liny performs the file operations. Stop the server with `Ctrl+C` when you're done. [Step-by-step screenshots](examples/README.md)

## Connect a model

- **Already signed in?** Use the official CLI for Claude Code, Codex with ChatGPT, Google Antigravity or Grok Build. Click **刷新连接** to refresh. A GUI app and its command-line tool can have separate sessions. Liny only shows a subscription tier when the tool reports one. It doesn't export account tokens or read browser cookies.
- **Have an API key?** Start from the DeepSeek, OpenAI, Anthropic or Google Gemini preset. The provider bills API usage separately from a personal subscription.
- **Running your own endpoint?** Choose Ollama, LM Studio or a custom URL. Liny supports OpenAI Chat Completions, Anthropic Messages and Gemini generateContent. Fetch the model catalog or enter IDs manually. Leave the key blank for a local endpoint that requires no authentication.

<details>
<summary><strong>Provider settings and platform guides</strong></summary>

| Platform | Official clients | API setup |
| --- | --- | --- |
| Mac | [Accounts and remote Claude](docs/Official-Clients.md) | [Protocols and tools](docs/Custom-API.md) |
| Windows / Linux | [CLI discovery](Desktop/docs/Official.md) | [Endpoints and storage](Desktop/docs/API.md) |

![Custom provider configuration on Ubuntu](docs/portable/desktop-api.png)

</details>

## Pair a phone

<p align="center">
  <a href="docs/portable/agents.png"><img src="docs/portable/agents.png" width="69%" alt="Official CLI accounts and API services on a Mac with sample accounts"></a>
  <a href="docs/portable/android.png"><img src="docs/portable/android.png" width="28%" alt="A two-turn conversation with a desktop test server on an Android emulator"></a>
</p>

On your computer, press **⇧⌘M** or **Ctrl + Shift + M**. Choose **局域网直连** (direct connection), then **开启连接 → 配对新手机**. Keep the pairing screen open. Scan the QR code in Liny on [Android](Android/README.md) or [iPhone](iOS/README.md), or paste the full pairing link.

Keep the computer awake with Liny running. Your phone can continue a conversation, stop a task or review changes without storing the provider keys. For a browser or a connection across networks, [download the optional relay][relay] and [run it with Node.js or Docker](Relay/README.md) behind HTTPS.

## Compare implementations

On **Windows or Linux**, start a new chat and click the two-person icon (**并行对话**) to open parallel conversations with different providers. Each can be followed up independently.

On **macOS**, press **⇧⌘T** and choose **方案竞赛** to start from a common project snapshot, run your acceptance command for each candidate and pick a result. [Team workflows](docs/TeamWorkflow.md), remote Claude on another Mac, MCP configuration and scheduled tasks are currently Mac features.

<details>
<summary><strong>What leaves my machine? What does undo cover?</strong></summary>

- A turn starts from saved files. Non-conflicting changes merge automatically by default. For manual review, disable auto-merge before sending. Apply a pending change if you want the next turn to read it.
- Undo covers files merged by Liny. Commands in development mode can use your account's file and network permissions. The working copy does not sandbox those commands. Applying a change does not create a Git commit.
- Selected providers can receive messages, visible history, attachments and tool output. Remote Claude receives a working copy on the Mac you configure. Each computer keeps its own library.
- The Mac app uses Keychain. Windows and Linux use system-backed encryption where available. On Linux without a usable keyring, Liny indicates that credentials are stored as plaintext in a user-only file. [Storage details](Desktop/README.md#连接手机和保存资料)

</details>

## Build from source

```sh
git clone https://github.com/laolin5564/Liny.git
cd Liny
```

<details>
<summary><strong>macOS</strong> · SwiftUI / AppKit / Python</summary>

Install Xcode Command Line Tools, Git, Python 3 and [uv](https://docs.astral.sh/uv/). Packaging uses Python 3.14 and PyInstaller. Claude workflows use Perl and rsync. A remote Mac requires SSH.

```sh
./tools/build.sh "$PWD/.dist/community" community
open "$PWD/.dist/community/Liny.app"
```

Run `./tools/check.sh` with Node.js 22+ and an unlocked desktop session. See [build and test notes](docs/Portable-2.1.md).

</details>

<details>
<summary><strong>Windows and Linux</strong> · Electron / Node.js</summary>

With Node.js 22.14+ and npm installed, run these commands from the repository root.

```sh
cd Desktop
npm ci
npx --no-install install-electron
npm start
```

Run `npm test` for the engine and `npm run test:gui` for the desktop workflow. [Packaging guide](Desktop/README.md)

</details>

<details>
<summary><strong>Phones and relay</strong> · Android / iOS / HTTPS</summary>

- [Android](Android/README.md) requires JDK 17 and the Android SDK. Run `./Android/check.sh` and `./Android/build.sh`.
- [iOS](iOS/README.md) requires Xcode. Run `./iOS/check.sh` and `./iOS/package.sh`.
- The [relay and web interface](Relay/README.md) run on Node.js 22+ or Docker. [Phone protocol](docs/PhoneProtocol.md)

</details>

## Contributing

See [component contracts](docs/Contracts.md) and the [provider interface](docs/Provider-2.0.md). When [filing an issue](https://github.com/laolin5564/Liny/issues/new), include your OS, architecture, app version and the shortest steps to reproduce the problem. Remove keys, pairing links and private project content.

Liny is distributed under the [MIT license](LICENSE). Third-party software, services and trademarks retain their own terms.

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
