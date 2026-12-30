<h1 align="center">Liny</h1>

<p align="center">
  <strong>Give coding agents different jobs or ask each for a fix.</strong><br>
  Liny is an open-source coding client for Claude Code, Codex and local models. Review the changes at your desk or on your phone.
</p>

<p align="center">
  <a href="#downloads"><img src="docs/showcase/download-en.svg" width="139" alt="Download Liny"></a>&nbsp;
  <a href="#try-it-without-an-api-key"><img src="docs/showcase/try-en.svg" width="139" alt="Try the local demo without a key"></a>
</p>

<p align="center">
  <a href="README.md">简体中文</a> · <a href="#connect-a-model">Models</a> · <a href="#compare-implementations">Compare fixes</a> · <a href="#pair-a-phone">Phone setup</a> · <a href="#build-from-source">Build</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/showcase/workbench-dark.webp">
  <img src="docs/showcase/workbench.webp" width="100%" alt="The Mac workspace. Projects are on the left. ChatGPT has collected two patches from Claude and DeepSeek. The right panel shows the resulting three-file diff.">
</picture>

**[v2.2.2][release]** · [macOS][mac] · [Windows / Linux](#downloads) · [Android][apk] · [iPhone](#downloads) · [MIT](LICENSE)

Each desktop app runs independently. **On Mac**, agents can start from the same snapshot and run the same tests. You choose which patch to apply. The UI is in Simplified Chinese. Screenshots use sample data from Star Notes.

## Downloads

Start with one computer. The phone apps connect to that computer over your local network. No NAS, domain name or hosted service is required for a direct connection.

| Platform | Download 2.2.2 | Notes |
| --- | --- | --- |
| **macOS** | [Apple Silicon][mac] | macOS 14+. Self-signed, not notarized. [First launch and upgrading](docs/Portable-2.1.md#从旧版升级) |
| **Windows** | [x64][win-x] · [ARM64][win-a] | Unsigned. Also available as portable ZIPs for [x64][zip-x] and [ARM64][zip-a]. |
| **Ubuntu / Debian** | [amd64][deb-x] · [arm64][deb-a] | Debian packages. [Install with apt](Desktop/README.md#选择安装包). |
| **Other Linux** | [x64][linux-x] · [ARM64][linux-a] | Extract the tar.gz archive. Requires glibc, desktop libraries and sandbox support. |
| **Android** | [APK][apk] | Android 8.0+, test certificate. [Setup](Android/README.md) |
| **iPhone** | [IPA][ipa] | iOS 17+. Unsigned. Sign before installing or [build with Xcode](iOS/README.md). |

**Updates.** The Mac app updates itself from 2.2.2 onwards. Install it by hand once if you have an earlier version. Windows and Linux show a reminder that opens the download page. The desktop apps ask GitHub for a new version every six hours without sending project or account details. You can turn this off in settings.

[Release notes][release] · [SHA-256][sums] · [Source ZIP][src] · [Platforms](#platforms) · [User guide](docs/Guide.md)

## Try it without an API key

**Start with just a browser.** [Download the illustrated guide][guide] (4.8 MiB, [separate checksum](docs/Verification-2.1.md#离线图文导览)), extract it and open `Liny.html`. Select **星图练习**. Open the third note and go back. Switch between A and B to see how each handles a deleted note. The embedded exercise works offline without Liny or Node.js.

**Try a real edit.** In this Ubuntu recording, Liny switches models, changes `Hello` to `你好，世界！`, shows the diff, applies it and undoes it.

<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="docs/showcase/preview-dark.png">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/showcase/preview.png">
  <source media="(prefers-color-scheme: dark)" srcset="docs/showcase/walkthrough-dark.webp">
  <img src="docs/showcase/walkthrough.webp" width="100%" alt="Liny on Ubuntu reads hello.txt, switches models, previews the diff, applies the edit and undoes it.">
</picture>

<p align="center"><sub>Ubuntu recording · Scripted replies, real file operations · <a href="docs/showcase/preview.png">Conversation</a> · <a href="docs/showcase/diff.png">Diff</a></sub></p>

<details>
<summary><strong>Follow along with the desktop app and Node.js 22.14+</strong></summary>

Install the desktop app and Node.js 22.14+. Extract the [small demo ZIP][demo] and run this from the directory containing `examples`. No npm install is needed.

```sh
node examples/demo.mjs
```

1. Press **⌥⌘A** on Mac (**模型与智能体**) or **Ctrl + ,** on Windows and Linux (**模型与设置**). Click **添加模型 API → 自定义模型 API**.
2. Enter `demo` as the provider ID, `Local demo` as its name and `http://127.0.0.1:19981/v1` as the base URL. Choose **OpenAI Chat Completions**, leave the key blank, keep project tools (**项目工具**) enabled and click **获取可用模型**. Select both models, then click **创建并启用**.
3. Open the **`examples/hello` folder** using **⌘O** or **Ctrl + O**. Choose `demo-chat` and **问答** (ask). Send the exact text `这个项目里有什么文件？`
4. In the same conversation, switch to `demo-code` and **编辑** (edit). Choose **查看差异后手动合并** on Mac or clear **自动合并** on Windows and Linux. Send `把问候语改成中文。`
5. Review the diff, click **合并** (apply), inspect `hello.txt`, then click **撤回** (undo).

```diff
-Hello
+你好，世界！
```

The local server returns scripted responses to those two Chinese prompts. Liny performs the file operations. Stop the server with `Ctrl+C` when you're done. [Step-by-step screenshots](examples/README.md)

</details>

## Connect a model

Press **⌥⌘A** on Mac or **Ctrl + ,** on Windows and Linux. Pick an account you already use or connect your own model server.

| What you have | How to connect |
| --- | --- |
| **A signed-in account** | Sign in through Claude Code, Codex with ChatGPT, Google Antigravity or Grok Build using the official CLI. Click **刷新连接** in Liny. |
| **An API key** | Choose the DeepSeek, OpenAI, Anthropic or Google Gemini preset, enter your key and fetch the model catalog. |
| **A local model** | Choose Ollama or LM Studio and check the port. Leave the key blank if the service requires no authentication. |
| **Your own gateway** | Enter an ID, display name and URL. Choose OpenAI Chat Completions, Anthropic Messages or Gemini generateContent. Fetch models or type IDs manually. Enable streaming and project tools if supported. |

**Open a folder** with **⌘O** or **Ctrl + O**. Choose **问答** to ask about the code, **编辑** to edit a working copy or **开发** to run commands. You can also chat without a project. On Mac, drop a file, paste a screenshot or use **⇧⌘O** for attachments.

**Subscriptions and APIs are billed separately.** A desktop app and its CLI can have different sign-in states. Liny shows a plan only if the official tool reports it. It doesn't read browser cookies or export sign-in tokens.

[Mac sign-in](docs/Official-Clients.md) · [Mac APIs](docs/Custom-API.md) · [Windows / Linux sign-in](Desktop/docs/Official.md) · [API protocols](Desktop/docs/API.md) · [Ubuntu settings](docs/portable/desktop-api.png)

<details>
<summary><strong>DeepSeek, live quotas and Claude on a remote Mac</strong></summary>

- **DeepSeek** on Mac shows balances by currency and lets you tune reasoning effort. After a transient disconnection, it retries the current request without replaying completed commands and edits. [Recovery and long logs](docs/DeepSeek-2.0.md)
- **Quotas** appear in **⇧⌘U** with reset times and last refresh dates. View historical input, output and cache use by date, project and model. Unreported data is marked separately. [Local usage](docs/showcase/usage.webp)
- **Remote Claude** is optional. The Mac app runs Claude locally by default. Set an SSH alias under **执行位置** to use a second Mac's login and working copy. Enable local commands to use the client Mac's Xcode toolchain. [Setup](docs/Official-Clients.md)

</details>

## Start with one bug

> Search for “观星”, open the third note and go back. The search field clears and the list jumps to the top. Restore both and add a regression test.

**Get a second opinion.** Ask Claude where the state disappears. Switch to Codex below the composer and ask what happens if someone deleted the note. Codex sees the earlier exchange. For independent answers on Windows or Linux, choose **并行对话** in a new conversation.

## Compare implementations

On Mac, press **⇧⌘T** and choose **方案竞赛**. Run `node verify.mjs` on both candidates in the [Star Notes exercise](docs/Playbook.md#english). The exercise includes two fixed patches. On Windows and Linux, test them one at a time.

| Check | Patch A | Patch B |
| --- | --- | --- |
| Keep the search term | Pass | Pass |
| Find the same note after reordering | Pass | Pass |
| Fall back to the first result after deletion, or clear the selection if empty | Fail | Pass |

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/showcase/competition-dark.webp">
  <img src="docs/showcase/competition.webp" width="100%" alt="Three candidate patches tested with a single command. Candidates one and three pass. The detail area shows the command, exit status and test output.">
</picture>

In the separate three-way comparison above, two patches pass. Inspect the extra file in the third patch before choosing. **统一验收** reruns the checks without another model call. [See usage and timing](docs/showcase/timing.webp)

## Five team workflows

For a shared patch on Mac, choose **先做后评**. Ask Claude to fix the list, DeepSeek to add a test and Codex to run it against the old code to prove it catches the bug. Each member works in a separate copy.

<img src="docs/showcase/workflows-en.svg" width="100%" alt="Parallel returns independent answers. Synthesis sends both answers to a third agent. Relay hands work off in order. Build and review splits the review before a final summary. Competition tests each implementation separately.">

[In-thread collaboration](docs/Crew-2.0.md) · [Team workflow details](docs/TeamWorkflow.md) · [Walkthrough in Chinese](docs/Playbook.md#让成员接力)

<details>
<summary><strong>Keep working toward a passing test</strong></summary>

If you already know which direction to take, choose **编辑** (edit) or **开发** (develop) in a regular Mac project conversation. Enable **持续目标** and enter a command from your project, such as `npm test`.

<p align="center">
  <a href="docs/showcase/goal.webp"><img src="docs/showcase/goal.webp" width="66%" alt="The first verification fails. The next attempt uses note IDs to restore scroll position and passes. The merge is still pending."></a>
  <a href="docs/showcase/iphone-active.webp"><img src="docs/showcase/iphone-active.webp" width="30%" alt="Requesting a large-text check from iPhone during the second round."></a>
</p>

The first fix keeps the query but jumps back to the top. The check fails. Liny carries that work into the next round, which restores the position by note ID and runs the check again. A missing executable or permission error pauses the goal for your input.

Choose **本轮后暂停** to pause after this round, add context and resume. You can also stop at any time. Passing tests and applying files are tracked separately, so manual review still works.

Each model call uses that provider's quota. A goal has no fixed round limit. Pick a command with a clear success condition. [Reading verification results](docs/Playbook.md#把验收交给命令)

</details>

## Comment on the code or the page

<p align="center">
  <img src="docs/showcase/annotations.webp" width="84%" alt="Left, a comment attached to a line of code. Right, a button selected in the web preview with its selector, styles and feedback.">
</p>

**On a line of code.** Press **⇧⌘D** on Mac. Click a line number in the diff and ask, “Can we drop stale selections without clearing the whole set?” Collect comments across files, then click **追加到草稿** to include paths, line numbers and context in one draft.

**On the running page.** Press **⇧⌘E** and open a local development server, a URL or an HTML file. Select a button and write, “Make this full width on small screens.” Include its selector, text and optionally its styles or a screenshot.

**Before writing to disk.** Liny applies clean changes automatically by default. To review first, choose **查看差异后手动合并** before sending. Regular turns start from files saved on disk. Apply a pending patch first if the next turn needs to see it.

<details>
<summary><strong>What happens if I edit the same file?</strong></summary>

Liny attempts a three-way merge using the original snapshot, the agent's version and your current file. Independent edits can coexist. Conflicts preserve the local file and identify the path. Applying a patch never automatically stages, commits or pushes your work. Ordinary folders work too.

Undo covers the files Liny actually applied. Commands in development mode can use your account's permissions outside the working copy, including network access. File undo does not reverse their external effects. [Merge details](docs/Merge.md)

</details>

## Pair a phone

Leave three versions running on the computer. On your phone, see which two passed, open the proposed change to `NoteList.swift` and decide whether to merge or ask a follow-up.

<img src="docs/showcase/phone-review.webp" width="100%" alt="An iPhone compares the proposals. Android shows the first candidate's handoff. The iPhone on the right shows the line-by-line diff.">

<p align="center"><sub>Simulator views · <a href="docs/showcase/iphone-comparison.webp">iOS comparison</a> · <a href="docs/showcase/android-review.webp">Android handoff</a> · <a href="docs/showcase/iphone-changes.webp">iOS diff</a></sub></p>

1. Press **⇧⌘M** or **Ctrl + Shift + M** on the computer. Choose **局域网直连** (direct LAN), then **开启连接**. If no QR code appears, click **配对新手机**.
2. Keep that screen open. Scan the QR code in Liny on [Android](Android/README.md) or [iPhone](iOS/README.md), or paste the full pairing link.
3. Pick a project and a conversation. Keep Liny running and the computer awake. Provider keys stay on the computer.

If both devices can reach each other, they can connect directly. To work across networks or from a browser, [download the optional relay][relay] and [host it over HTTPS](Relay/README.md) with Node.js or Docker. The competition view above requires a Mac host. To start one on your phone, first save a team preset with a verification command on Mac. [Mobile workflow](docs/Playbook.md#从手机处理待办)

## Find the turn you remember

Only remember a filename from an error? Search across conversations first. Then search within the conversation and press Return to jump to the matching turn.

| Scope | Mac | Windows / Linux |
| --- | --- | --- |
| All conversations | ⌘K | Ctrl + K |
| Current conversation | ⌘F | Ctrl + Shift + F |

On Mac, filter by **成员** (members) or **文件** (files). On iPhone, tap the magnifier to step through matches. Closing search restores your reading position.

**Find the tasks waiting on you.** Open the inbox with **⌘J** on Mac for conflicts, failures and pending changes. Use **⇧⌘K** for the project board. Leave a one-line idea there as a draft.

**Bring yesterday's evidence along.** Type `@` to reference a conversation, a reply, a member's answer, a file patch, a verification record or an imported chat. Liny freezes the selected excerpt when you send it. The progress view (**进展**) keeps the original goal, corrections, outcomes and pending checks with their sources.

<details>
<summary><strong>Mac workspace shortcuts and tools</strong></summary>

| Task | How |
| --- | --- |
| Pick up a previous session | **⌥⌘O** imports readable Codex, Claude Code and Antigravity history. **⌘K** searches conversations. Use **⌘J** to find a task ID. |
| Change course | When **引导** is available, **Return** steers the running task. **⌘Return** queues a new round. Follow up with a particular member from its card. |
| Keep project conventions | **⇧⌘I** manages project notes and personal preferences across projects. Choose when to include each one. |
| Jump to a source file | **⌘P** finds a file and line. **⇧⌘G** manages Git worktrees. |
| Reuse a role | **⌥⌘B** sets a bot's model, assignment and persistent notes. Built-ins include development, code review and interaction design. |
| Repeat common tasks | **⇧⌘P** saves prompts and commands. **⇧⌘J** schedules daily, weekday or interval runs. |
| Give agents tools | **⌥⌘M** sets screen reading, mouse and keyboard actions, browser tools and custom stdio MCP services for new development tasks. Claude has a separate local command option. |
| Switch projects | Pin chats, archive old ones, restore drafts and switch tabs. **⌘/** opens a searchable list of shortcuts. |

</details>

[Practical walkthrough](docs/Playbook.md) · [Mac guide](docs/Guide.md) · [Windows and Linux guide](Desktop/README.md) (Chinese)

## Platforms

| Platform | What you can do |
| --- | --- |
| **All desktops** | Open projects locally. Use official clients or APIs, switch models, run parallel conversations, review diffs, apply and undo changes, and pair a phone. |
| **macOS** | Also supports lead agents, five team workflows, ongoing goals, history imports, code and web annotations, worktrees, bots, schedules, remote Claude, computer control and MCP. |
| **Windows / Linux** | Work locally and run parallel conversations across providers. The additional Mac features listed above are currently unavailable. |
| **Android / iPhone** | Choose projects and models, follow up, stop tasks, review diffs, apply and undo via your paired computer. A Mac host adds team controls, approval requests, competitions and ongoing goals. |

Each computer has its own library. The interface is in Simplified Chinese.

## Where your data goes

- Selected providers can receive messages, visible history, attachments and tool output. Remote Claude receives a working copy on the Mac you configure. Each computer keeps its own library.
- On Mac, the built-in DeepSeek provider stores its key in a user-only plaintext file. To move an existing key, choose “从钥匙串迁移” in “模型与智能体”. Custom API providers still use Keychain. Windows and Linux use system-backed encryption where available. On Linux without a usable keyring, Liny indicates that credentials are stored as plaintext in a user-only file. [Storage details](Desktop/README.md#连接手机和保存资料)
- Android encrypts the device credential, drafts and pending requests using a key protected by Android Keystore. [Mobile storage](Android/README.md)

## Repository layout

| Directory | What lives here |
| --- | --- |
| [Client](Client/) · [Backend](Backend/) | Native Mac UI, Python engine, providers and task scheduling |
| [Desktop](Desktop/) | Electron client and local engine for Windows and Linux |
| [iOS](iOS/) · [Android](Android/) · [Mobile](Mobile/) | iPhone client, Android app and mobile web UI |
| [Relay](Relay/) | Optional self-hosted HTTPS relay |
| [examples](examples/) · [docs](docs/) | Runnable examples, guides and protocols |
| [Tests](Tests/) · [tools](tools/) | Regression tests, builds and packaging |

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

- [Android](Android/README.md) requires Node.js 22+, JDK 17, Android SDK Platform 30+ and Build Tools 34+. Run `./Android/check.sh` and `./Android/build.sh`.
- [iOS](iOS/README.md) requires Xcode and Node.js 22+. Run `./iOS/check.sh` and `./iOS/package.sh`.
- The [relay and web interface](Relay/README.md) run on Node.js 22+ or Docker. [Phone protocol](docs/PhoneProtocol.md)

</details>

## Contributing

See [component contracts](docs/Contracts.md) and the [provider interface](docs/Provider-2.0.md). When [filing an issue](https://github.com/laolin5564/Liny/issues/new), include your OS, architecture, app version and the shortest steps to reproduce the problem. Remove keys, pairing links and private project content.

Liny is distributed under the [MIT license](LICENSE). Third-party software, services and trademarks retain their own terms.

[guide]: https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Guide.zip
[release]: https://github.com/laolin5564/Liny/releases/tag/v2.2.2
[mac]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-macOS-arm64.zip
[win-x]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-Windows-x64-setup.exe
[win-a]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-Windows-arm64-setup.exe
[zip-x]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-Windows-x64-portable.zip
[zip-a]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-Windows-arm64-portable.zip
[deb-x]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/liny_2.2.2_amd64.deb
[deb-a]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/liny_2.2.2_arm64.deb
[linux-x]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-Linux-x64.tar.gz
[linux-a]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-Linux-arm64.tar.gz
[apk]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-Android-2.2.1-3-test.apk
[ipa]: https://github.com/laolin5564/Liny/releases/download/ios-v2.2.3/Liny-iPhone-2.2.3-12-unsigned.ipa
[relay]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-Relay.zip
[demo]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-Demo.zip
[sums]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/SHA256SUMS
[src]: https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-source.zip
