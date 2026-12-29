# 在 Windows 和 Linux 上使用官方客户端

在桌面端点「连接模型」，找到要使用的官方客户端。Liny 会检查当前系统用户能否运行对应的命令行工具（CLI），并显示其登录状态和模型目录。图形应用和 CLI 可能分别登录。只有桌面应用、没有可用的 CLI 时，请安装对应的官方 CLI。

## 首次连接

| 客户端 | 在终端登录 | Liny 的状态来源 |
| --- | --- | --- |
| [Claude Code](https://code.claude.com/docs/en/setup) | `claude auth login` | [`claude auth status`](https://code.claude.com/docs/en/cli-reference) 的 Claude 账号、官方服务来源和已知套餐，另读取初始化回传的模型目录。 |
| [Codex · ChatGPT](https://developers.openai.com/codex/cli/) | `codex login`，选择 ChatGPT | `codex login status`，以及 [app-server](https://developers.openai.com/codex/app-server/) 的 `account/read` 和 `model/list`。账户查询使用 `refreshToken: false`。 |
| [Google Antigravity](https://antigravity.google/docs/cli/reference/) | `agy login` | 版本支持时检查 `agy login --status`，并用 `agy models` 列出 Gemini 模型。Google 账号登录不代表某个付费套餐。 |
| [Grok Build](https://docs.grok.com/build/overview) | `grok login` | 先检查帮助列出的子命令，再按版本使用 `auth status`、`usage --json` 和 `models`。即使列出了模型，明确的登录过期提示仍然有效。 |

登录完成后刷新连接。已知套餐来自客户端明确返回的字段，未提供套餐时保留空白。若只有模型目录而无法确认认证方式，状态为「未确认」。此时实际可用性由官方 CLI 决定。若检测到 API 密钥模式，请在对应 CLI 切换到账号登录，或者使用 Liny 的自定义模型 API。

检查连接不发送聊天消息。Liny 不读取浏览器 Cookie、官方应用的令牌存储或密码，也不会替你发起登录。检测和执行会移除进程环境中已知的模型密钥、服务地址和认证覆盖变量。代理网络设置、官方用户配置目录和 Windows 的 Git Bash 路径会保留。

## ChatGPT 快速模式

选中「Codex · ChatGPT」后，点输入框模型旁的闪电按钮开启[快速模式](https://developers.openai.com/codex/speed/)，再点一次切回标准速度。快速模式会消耗更多额度，支持情况和实际速度取决于模型、套餐和 CLI 版本。模型目录明确不支持时，Liny 会隐藏按钮。

新对话默认使用标准速度。Liny 按每条消息发送时的选择执行，已排队的消息保持原设置。重新打开对话时会恢复最后一次发送的选择。并行对话只对 Codex 生效。Liny 不会改写 CLI 的全局配置。

## 找不到命令时

先在运行 Liny 的同一系统、同一用户下检查命令。Windows PowerShell 可运行 `Get-Command claude,codex,agy,grok -ErrorAction SilentlyContinue`。Ubuntu 可以逐个运行 `command -v claude` 等命令。安装或更新 PATH 后重启 Liny。

- Windows 支持原生 `.exe` 和常见的 npm `.cmd`、`.bat` 启动器。会检查用户目录下的 `.local\bin`、`.grok\bin`、Codex 独立包、`%APPDATA%\npm`、WinGet、Scoop、Volta 及部分桌面应用中的 CLI 路径。仅安装于 WSL 的 Linux 可执行文件需配合 Linux 版 Liny 使用。
- Linux 会检查 PATH、`~/.local/bin`、`~/.grok/bin`、Codex 独立包、nvm、Volta、`/usr/local/bin` 和 `/snap/bin` 等位置。图形桌面启动的程序可能不会读取交互式终端的启动文件。

同一台机器装有多个版本时，可为 **Liny 进程** 设置绝对路径。显式指定的路径失效时会提示错误，避免切换到另一份安装。

| 环境变量 | 对应的命令 |
| --- | --- |
| `LINY_CLAUDE_CLI` | `claude` |
| `LINY_CODEX_CLI` | `codex` |
| `LINY_AGY_CLI` | `agy` |
| `LINY_GROK_CLI` | `grok` |

变量值只填写可执行文件的完整路径。不要附加参数或填入密钥。

## 对话、权限与取消

每轮使用 Liny 准备的项目工作目录。能复用原生会话时，Liny 通过会话编号续聊。切换客户端或没有可复用编号时，只把已有的用户问题和可见回答作为上下文发送。原生会话恢复失败会明确报错，避免重复发起请求。

| 工作模式 | Claude Code | Codex | Antigravity | Grok Build |
| --- | --- | --- | --- | --- |
| 问答 | 读取和搜索 | 只读沙箱 | 计划模式 | 限定为读取和搜索 |
| 编辑 | 增加文件写入和编辑 | 工作目录可写沙箱，允许沙箱内命令 | 接受编辑并禁止终端命令 | 增加文件编辑 |
| 开发 | 增加 Bash，在 Windows 上也可使用 PowerShell | 完全访问，可执行沙箱外命令 | 自动模式 | 客户端自动模式 |

具体能力仍受官方客户端版本、原生权限和组织策略影响。Liny 使用工作副本管理项目文件变更。完全访问模式中的命令可能影响工作目录外的文件。Liny 不会代答 CLI 的交互授权请求。若 CLI 要求额外授权，请按提示在官方客户端处理。

Grok Build 不在后台执行自己的权限模式，因此问答和编辑模式只开放上表列出的工具。CLI 没有 `--tools` 选项时，这两种模式会提示更新。它不报告工具步骤和用量，界面只显示答复文字。以上以 Grok 0.2.93 核对。

Claude、Codex 和 [Antigravity](https://antigravity.google/docs/cli/headless/) 通过标准输入传递消息。[Grok Build](https://docs.grok.com/build/cli/headless-scripting) 支持提示文件时优先使用临时文件，进程结束后清理。仅支持 `-p` 的原生版本会使用进程参数传递提示，在有权限查看命令行的本机工具中可能可见。Windows 批处理启动器不会接收原始提示内容，此类配置请使用原生 EXE。

取消会终止本轮 CLI 进程树。此前已执行的命令、已发生的用量以及官方客户端自行持久化的会话仍然保留。

## 离线验证

在 `Desktop` 目录使用 Node.js 22 或更高版本执行 `node --test test/official.test.cjs`。测试固定使用临时目录中的模拟程序，覆盖连接探测、权限、可见历史、原生续聊、取消和异常响应，无需登录真实账号。
