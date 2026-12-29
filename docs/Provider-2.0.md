# Liny 智能体与工具接入

在「设置 → 模型与智能体」点某一行的「能力」，可以看到执行位置、工作模式、图片输入、思考强度、项目工具、MCP、续聊、任务中引导、用量统计和额度查询。无需先登录就能查看。选择模型时，菜单只显示该模型与适配器共同支持的思考强度。模型没有公开档位时沿用自动设置。

| 智能体 | 执行位置 | 输入与续聊 | 账户 |
| --- | --- | --- | --- |
| Claude Code | 本机或远程 Mac | 原生会话和流式引导 | 所选主机桌面用户的官方订阅 |
| ChatGPT · Codex | 本机 | 本机 app-server 的原生线程、图片和引导 | Codex CLI 的 ChatGPT 登录 |
| Google Antigravity | 本机 | Gemini 会话，图片由 CLI 逐张读取，引导沿用同一会话 | Antigravity CLI 的 Google 登录 |
| Grok Build | 本机 | 当前 CLI 使用文本提示文件，续聊和引导沿用原会话 | Grok CLI 的 OAuth 登录 |
| DeepSeek | 本机 直连官方 API | 消息、图片、工具结果和本机保存的历史 | 本机私有文件 `Credentials/deepseek.key`，权限 `0600` |
| 自定义 API | 本机访问所选接口 | OpenAI、Anthropic 或 Gemini 兼容协议 | 每项服务独立的钥匙串条目，也可不填 |

初次启动检查四个官方客户端，内置 DeepSeek 在配置密钥后启用。沿用已有用户的启用设置、MiniCode 资料库和远程工作路径。详见[官方账号与登录检查](Official-Clients.md)和[自定义 API](Custom-API.md)。

## 声明和执行

[provider_registry.py](../Backend/provider_registry.py) 定义只读的 `Provider`、`CLIAdapter` 和注册入口。[provider_plugins.py](../Backend/provider_plugins.py) 的 `install()` 在导入注册表时装入内置实现。主引擎和独立工作进程各自加载一次。新增实现随应用代码一起分发，启动时生效，运行时不扫描项目目录。

- `ids()` 给出智能体目录顺序，`local_ids()` 提供本机工作进程可承接的标识。`names()` 和 `aliases()` 给编排及点名解析共用。别名列表中的第一项用于显示协作成员名称。
- `catalog()` 只投影可公开的能力字段。引擎在 `ready.capabilities` 发送整个数组，桌面端由 [AgentCapabilities.swift](../Client/AgentCapabilities.swift) 读取。模型列表和账号在线状态沿用独立的 `provider` 与 `device` 事件。旧引擎未发送目录时，桌面端沿用内置目录。
- `context_chars(provider, model)` 决定历史引用的字符预算。默认与未知智能体均使用 65,536 字符。Claude 显式选择带 `[1m]` 后缀的模型时使用 131,072 字符。这是 Liny 的历史摘取策略，与模型供应商的 token 配额分开计算。适配器可按模型全名或以 `*` 开头的后缀指定预算，按声明顺序命中第一项。
- `reply_chars(provider, model)` 是一轮资料能够完整送达的上限，为历史预算的 1.5 倍。命令行工具会截断过长的工具结果，各平台的处理方式见[组件约定](Contracts.md)。新的命令行适配器可用 `CLIAdapter.reply_env` 指定放宽上限的环境变量，数值以字节计，按本轮资料的大小设置。
- `probe()` 调用各自的无对话探测。Claude 使用选定执行位置的 `doctor()`，本机 CLI 使用已有登录检查，DeepSeek 查询模型。额度来源由 `quota_sources()` 给出，`read_quota()` 只调用对应适配器。
- `run_local()` 派发本机任务，沿用工作副本、取消、原生会话、事件和临时文件生命周期。Claude 由选定位置的传输层发起。DeepSeek 和自定义 API 的密钥沿匿名管道送入该工作进程，只交给对应适配器。能力声明、协作预设和任务选项不携带密钥。
- 项目工具和 MCP 分开声明。开发模式还需满足 `supports_mcp(provider, mode)` 和用户的服务配置。[mcp_inject.py](../Backend/mcp_inject.py) 的 `MCPProfile` 提供参数或临时项目配置、适用模式和附加参数。Codex 使用 app-server 参数，Antigravity 与 Grok 在本轮副本临时创建配置，已有配置不会被覆盖。`asks_always` 表示调用 MCP 工具在任何模式下都要先授权，后台运行时必须随参数放行。Claude 支持本机与 SSH 套接字桥接，DeepSeek 和启用工具的自定义 API 复用本机工具会话。

### Grok 命令行的特别之处

以下行为在本机 Grok 0.2.93 上用合成模型核对过，升级后需要重新确认。

- 它不执行自己的权限模式。问答和编辑模式用 `--tools` 限定能用的工具，与 Claude 的范围一致，不含终端命令和联网搜索。名称须是它的内部名称，写错一个就无法启动。
- 遇到需要确认的操作时，它以 `Cancelled` 结束整轮，退出码仍是 0。Liny 按失败处理，说明原因，不写回文件。
- 输出只有文字、思考和结束事件，不报告工具步骤和用量。思考内容不显示。会话编号要到结束事件才给出，与请求的编号不符时拒绝结果。
- `--no-subagents` 在开发模式下不起作用，它仍可能启动自己的子任务。

## 新增一个离线适配器

[离线回声样例](../Tests/test_provider_plugins.py) 由一段临时 Python 命令和一个适配器组成。测试只在临时目录中安装该命令，随用例结束撤销注册。它使用自定义 JSON 行协议、开发模式专用 MCP 配置、合成用量和额度数据，不需要账号或网络。

下面是样例的注册部分。接入实际 CLI 时，把协议函数放入独立的 `provider_plugins_*.py` 模块，在 `provider_plugins.install()` 中显式导入并注册。共享 CLI 路径按 `id` 寻找命令，所以该样例使用 `offline_echo` 作为可执行文件名。

```python
from provider_plugins import cli_probe, cli_run
from provider_registry import Provider, register

register(Provider(
    id="offline_echo",
    title="离线回声",
    short="回声",
    aliases=("回声", "Echo"),
    transport="cli",
    probe=cli_probe,
    run=cli_run,
    cli=fixture_protocol,
    parse=fixture_event,
    modes=("ask", "agent"),
    efforts=("low",),
    tools=True,
    mcp=True,
    usage=True,
    read_quota=lambda: {"status": "ok", "windows": [{"label": "示例", "remaining": 72}]},
    quota_source="离线样本",
    model_context=(("echo-model", 8192),),
))
```

`fixture_protocol()` 返回 `CLIAdapter`。其 `account(exe, cancelled)` 读取登录和模型信息，`command(exe, model, effort, mode, native, prompt, images, folder)` 返回参数列表、标准输入文件或 `None`、预期会话编号。必要时用 `prepare` 解析默认模型，用 `injection` 提供 MCP 配置方法。提示词放在本轮临时目录的输入文件中。

单向 JSON 行通过 `parse(stream, event)` 转换为公开事件。双向 RPC 使用 `CLIAdapter.rpc`，自带请求循环的本机 API 使用独立的 `probe(provider)` 和 `run(workspace, stage, message, options, emit, cancelled)`。这些实现都应输出与 [Stream](../Backend/provider_stream.py) 一致的会话初始化、可见回答、工具步骤与最终结果。只有可公开的错误文案可使用 `PublicError`。未经筛选的日志、推理字段和账户信息不进入会话。

## 验收范围

[Python 用例](../Tests/test_provider_plugins.py) 覆盖离线注册、模型探测、实际运行临时 CLI、流式归一、MCP 临时配置及回收、额度、输入能力与凭据隔离。[Swift 用例](../Tests/ProviderPluginTests.swift) 通过断开连接的 Workspace 接收合成目录，检查旧协议、动态选项、工具与额度筛选。以上用例不访问真实账号。
