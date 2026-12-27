# 连接官方客户端 · macOS

在 Windows 或 Linux 上使用时，请看[对应的 CLI 登录与发现规则](../Desktop/docs/Official.md)。

打开「设置 → 模型与智能体」，在「官方客户端」中启用要使用的客户端，再点「刷新连接」。Liny 使用对应官方命令行工具（CLI）的登录状态。桌面客户端和命令行工具可能分别登录。若显示未登录，请先在该工具中完成登录，再回到 Liny 刷新。

| 客户端 | 检查方式 | 可识别的信息 |
| --- | --- | --- |
| Claude Code | 在选定的 Mac 桌面用户环境中运行 [`claude auth status`](https://code.claude.com/docs/en/cli-reference) 和只读模型查询 | 官方账号、服务来源，以及 CLI 返回的 Pro、Max、Team、Enterprise 套餐。API 密钥登录与官方订阅分开展示。 |
| ChatGPT · Codex | `codex login status` 和 [Codex app-server 的 `account/read`](https://developers.openai.com/codex/app-server)，查询时指定 `refreshToken: false` | ChatGPT 登录和已知套餐名称。较旧版本未提供套餐时只显示官方账号。API 密钥模式单独标识。 |
| Google Antigravity | 在 CLI 声明支持时运行 [`agy login --status`](https://antigravity.google/docs/cli/reference/)，再用 `agy models` 读取 Gemini 目录 | Google 账号登录状态及可用模型。Google 登录本身不能证明具体付费套餐。 |
| Grok Build | 先读取 [Grok CLI](https://docs.grok.com/build/overview) 的命令帮助，按当前版本支持的命令检查 `auth status`、`usage --json` 和 `models` | 明确的 OAuth、订阅用量、已退出或登录过期提示。部分版本可以列出模型却不提供认证方式，此时显示「状态未确认」。 |

刷新不会发起对话、执行登录、导出令牌、读取浏览器 Cookie 或替换已有账号。模型目录可能包含客户端内置项。能看到某个名称并不代表当前账号有权调用该模型。Liny 只展示已识别的套餐和必要的模型字段，不把 CLI 输出的账号邮箱、工作区名或原始认证响应存入会话。

## ChatGPT 快速模式

选择「ChatGPT · Codex」，点击输入框里模型名旁的闪电。紫色实心闪电表示已开启，再点一次恢复标准速度。也可以在模型菜单中切换。新对话默认使用标准速度，对话会记住自己的选择。快速模式可以和 Ultra 等思考强度同时使用，会更快消耗额度。具体速度与可用性取决于模型和套餐，见 [OpenAI 速度说明](https://learn.chatgpt.com/docs/agent-configuration/speed)。

- 选择在下一轮发送时生效。排队的消息保留发送时的速度，给当前回答追加引导仍使用该轮的速度。任务详情可查看请求的速度。
- 使用手机连接新版电脑端时，在 ChatGPT 模型设置中切换。协作成员可以分别设置。模型目录明确标注不支持时隐藏开关。
- Liny 通过 [Codex App Server](https://learn.chatgpt.com/docs/app-server) 的单轮参数选择速度，不修改 Codex 的全局偏好或原生会话设置。旧版 CLI 可能忽略速度选择。请更新 CLI 并刷新连接。

## 找不到客户端时

Liny 查找用户目录下的常见命令位置、Homebrew、系统 PATH 和部分桌面应用内置入口。支持 `~/.local/bin`、`~/.grok/bin`、`~/.codex/packages/standalone/current/bin`，以及 ChatGPT 桌面应用内的 Codex CLI。在 Claude 主机上也会检查桌面应用管理的 `~/Library/Application Support/Claude/claude-code/` 下的版本目录，兼容带构建哈希与不带哈希的两种布局。

只有图形界面可执行文件时，Liny 无法确认该应用是否登录。请安装官方 CLI，或将已安装命令链接到 `~/.local/bin`。通过 API 密钥、自建服务或本地推理服务器接入模型，请使用「添加模型 API」，详见 [自定义模型 API](Custom-API.md)。

## 选择 Claude 所在的 Mac

点 Claude Code 右侧的「执行位置」。

- 选「这台 Mac」会直接使用当前桌面用户。任务副本在本机同步，MCP 使用本机 Unix 套接字，无需开启 SSH 服务。
- 选「远程 Mac · SSH」可填写主机名、`用户名@主机名` 或 SSH 别名。远程 Mac 需要该用户已登录 macOS 桌面，并能使用 Claude Code。Liny 会在远端桌面会话启动任务，原有登录仍由该机器的 Claude Code 管理。

如需指定端口、身份文件、跳板机或 IPv6 地址，可在客户端 Mac 的 `~/.ssh/config` 定义别名。请把下面的示例域名和用户名换成你的实际配置。

```sshconfig
Host coding-mac
    HostName workstation.example.org
    User developer
    Port 22
```

先在终端用 `ssh coding-mac` 核对主机身份，并确保 `ssh -o BatchMode=yes coding-mac true` 能完成。然后在 Liny 中填入 `coding-mac`。使用远程 MCP 时，SSH 服务还需允许 Unix 套接字转发。

既有资料库升级时，如果旧版本没有保存目标地址，Liny 会显示「待设置」。指定原来的主机可继续访问那台机器上的原生会话。也可在首次迁移前通过进程环境变量 `LINY_CLAUDE_HOST` 或 `~/.config/liny/claude-host` 的单行主机名提供地址。更换目标不会复制官方登录信息或迁移原生会话。

## 实现与验证

- [传输层](../Backend/transport.py) 的 `for_target` 为每个目标创建独立对象。空字符串表示本机，`None` 表示尚未配置，非空字符串表示 SSH 目标。任务控制、引导、取消、回收、历史读取和额度查询都使用相应目标。旧工作目录 `~/.local/share/minicode/v1` 与任务协议继续兼容。
- [本机客户端探测](../Backend/provider_cli.py) 与 [Claude 桌面 worker](../Backend/remote/worker.pl) 输出 `authState` 和 `plan`。状态值为 `official`、`key`、`signedOut`、`missing` 或 `unknown`。是否能发起任务看 `available`，Claude 还需 `online` 和 `auth`。已登录但网络暂不可用时，仍可显示登录状态。
- 离线检查可运行 `tools/check.sh test_official_clients test_provider_cli test_transport test_remote_mcp test_remote_steer test_mcp_tunnel test_live_snapshot`。它们使用模拟命令和临时目录，不需要登录或连接真实机器。
- `Tests/live_acceptance.py` 和 `Tests/live_goals.py` 是独立的真实订阅验收脚本。运行时指定 `--claude-local`、`--claude-host coding-mac` 或 `LINY_CLAUDE_HOST`。仅检查消息格式可用 `Tests/live_acceptance.py --dry-run`，该模式不调用模型。
