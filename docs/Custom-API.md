# 添加模型 API

在「设置 → 模型与智能体」中，官方客户端沿用各自的登录状态。「模型 API」单独管理服务地址、模型和 API 密钥。可以只连接本机服务，也可以给同一提供商配置多个不同的地址或账号。

## 先接通一个模型

1. 点「添加模型 API」。从「第三方模型提供商」选择预设，或选「自定义模型 API」填写自己的地址和协议。
2. 给服务起一个能在模型菜单中辨认的显示名称。提供商 ID 用小写字母开头，可包含小写字母、数字、下划线和短横线。每个服务使用唯一 ID，保存后保留此 ID 以关联会话。
3. 在「API 地址」填根地址，保留端口和版本路径。例如服务的请求地址是 `http://localhost:1234/v1/chat/completions`，这里只填 `http://localhost:1234/v1`。认证信息填在「API 密钥」，无认证的本地服务可留空。
4. 点「获取可用模型」，搜索并勾选模型。也可以把服务给出的完整 ID 填入输入框，点「添加模型」。支持 `owner/model`、`model:tag` 等写法。列表首项是默认模型，可用「设为默认」调整。
5. 按服务能力选择「流式回复」和「项目工具与 MCP」。点「创建并启用」，回到输入框选择该服务及模型，发一条消息验证。

「已配置，发送时连接」表示本机已有可选模型。Liny 在你点「获取可用模型」时请求目录，保存和刷新已配置的自定义服务时直接读取你的模型列表。即使服务没有提供目录，也能使用手填 ID。目录查询成功只表明接口能列出模型，能否生成回复、读图和调用工具取决于具体模型和账号。

内置 DeepSeek 入口保留了余额、思考强度等专用功能。选择「添加模型 API → DeepSeek」可再连接一套独立的兼容接口，使用本页介绍的通用功能。

## 协议和地址

Liny 在根地址后追加下表中的请求路径。三个协议均使用 `GET /models` 查询目录。根地址可以是 HTTP 或 HTTPS，不能含用户名、密码、查询参数和 URL 片段。

| 协议 | 自动追加的消息路径 | 填写密钥时的认证头 |
| --- | --- | --- |
| [OpenAI Chat Completions](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create/) | `/chat/completions` | `Authorization: Bearer …` |
| [Anthropic Messages](https://platform.claude.com/docs/en/api/messages/create) | `/messages` | `x-api-key` |
| [Gemini generateContent](https://ai.google.dev/api/generate-content) | `/models/{模型}:generateContent`，流式为 `/models/{模型}:streamGenerateContent?alt=sse` | `x-goog-api-key` |

- OpenAI 流式请求启用 `stream_options.include_usage`。若兼容服务不接受该字段，可关闭流式回复。
- Anthropic 请求附带 `anthropic-version: 2023-06-01`。每次生成请求的 `max_tokens` 默认值为 8192，可按服务要求填写正整数。
- Gemini 目录会移除模型名开头的 `models/`，并跳过明确不支持生成内容的条目。工具调用使用 `functionDeclarations` 和 `parametersJsonSchema`。
- 自定义 API 支持普通 JSON 和流式 SSE。用量统计取自服务返回的数据。工具开关关闭后只提供问答模式。开启时，问答可读取项目，编辑可在副本改文件，开发还可运行命令。MCP 服务按「电脑与 MCP 工具」中给该提供商的授权加载。

## 凭据和会话

- API 密钥保存在本机钥匙串。保持地址和协议不变时，可留空保留旧密钥或点「移除原密钥」。切换地址或协议后，需要为新接口重新输入所需密钥。
- 本机引擎通过匿名管道把本次选中服务的配置交给工作进程。API 适配器不使用官方客户端的登录凭据，不自动读取 HTTP 代理环境变量，也不会把认证头转发给重定向目标。若服务返回重定向，请填写最终地址。
- 发送时，你选择的接口会收到当前消息、附件、必要的可见历史和工具结果。本机只将用户消息、可见回复和会话关联写入模型的续聊记录。协议中的独立推理字段和签名仅用于当前工具循环。任务中的新指示会中断当前请求，未接收完整的工具调用不会执行。
- HTTPS 使用 Python 的证书和主机名校验。若打包后的 OpenSSL 没有找到默认信任根，且没有设置 `SSL_CERT_FILE` 或 `SSL_CERT_DIR`，会尝试读取 macOS 的 `/etc/ssl/cert.pem`。HTTP 本身不加密。

## 排查连接问题

| 现象 | 检查方法 |
| --- | --- |
| 目录为空或返回 404 | 确认根地址含服务要求的版本前缀，无重复的消息路径。目录未开放时可手动添加模型。 |
| 返回 401 或 403 | 核对这项服务的密钥、协议和模型权限。 |
| 返回 400 或 422 | 检查模型 ID、图片支持、工具支持及输出参数。纯对话服务可关闭工具。 |
| 无法验证 TLS 证书 | 核对证书覆盖的主机名及本机信任证书配置。 |
| 回复中途断开 | 检查服务日志和连接。若服务只接受整段 JSON，关闭「流式回复」再发。 |

## 开发验证

在仓库根目录执行 `tools/check.sh test_custom_api test_deepseek test_provider_plugins`。[自定义 API 测试](../Tests/test_custom_api.py) 在回环地址启动临时 HTTP 和 HTTPS 服务，使用合成凭据和项目，覆盖模型目录、编辑与续聊、引导、取消、工具授权、证书校验及独立工作进程。测试无需真实账号，也不向外部模型发送消息。
