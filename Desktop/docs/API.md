# 在 Windows 和 Linux 上连接模型 API

打开「连接模型」，选择自定义 API。填写提供商 ID、显示名称、协议和根地址。需要认证时填写该服务的 API 密钥。本地服务允许留空。Liny 不会从[官方客户端](Official.md)借用登录信息。

## 地址与模型

根地址包含服务要求的版本前缀。Liny 会添加请求路径。以下地址仅作配置示例，模型名称以你的服务为准。

| 协议 | 根地址示例 | 自动追加的对话路径 | 密钥请求头 |
| --- | --- | --- | --- |
| [OpenAI Chat Completions](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create/) | `https://api.openai.com/v1` 或 `http://127.0.0.1:8000/v1` | `/chat/completions` | `Authorization: Bearer …` |
| [DeepSeek](https://api-docs.deepseek.com/) 使用 OpenAI 协议 | `https://api.deepseek.com` | `/chat/completions` | `Authorization: Bearer …` |
| [Anthropic Messages](https://platform.claude.com/docs/en/api/messages/create) | `https://api.anthropic.com/v1` | `/messages` | `x-api-key` |
| [Gemini](https://ai.google.dev/api/generate-content) | `https://generativelanguage.googleapis.com/v1beta` | `/models/{模型}:generateContent` 或 `/models/{模型}:streamGenerateContent?alt=sse` | `x-goog-api-key` |

提供商 ID 以小写英文字母开头，后面可使用小写英文字母、数字、短横线和下划线。显示名称支持中文。根地址支持 HTTP 和 HTTPS，不能包含账号密码、查询参数或片段。HTTPS 会校验证书。若服务返回重定向，请填写最终根地址。

获取目录会请求 `GET /models`，不会发送对话。若网关不提供目录，请手动添加模型 ID，如 `org/model:version`。第一项为默认模型。发送消息会直接请求选中的模型，不再检查目录。Gemini 支持填写带或不带 `models/` 前缀的 ID。

## 回复与工具

- 默认开启流式回复，也支持普通 JSON。遇到不接受 `stream_options` 的兼容服务，可关闭流式回复。Anthropic 的单次最大输出默认值为 8192，可改为服务支持的正整数。
- 续聊会发送已完成轮次的用户消息和可见回答。本轮工具所需的推理字段和签名只在本轮请求间传递。界面不会展示这些字段。用量按服务实际返回的字段累计。
- 未选择项目或关闭工具时，模型只能对话。连接项目后，问答可列目录、搜索和读取 UTF-8 文件。编辑还可以新建、覆盖文件和替换唯一匹配的文本。长输出可以在本轮中分段回读。
- 智能体还可运行非交互命令。Windows 使用 Windows PowerShell，Linux 使用 `/bin/sh`。命令从工作副本内启动，拥有当前系统用户的权限，可能影响副本以外的文件或网络。模型可收到工具返回的文件内容和命令输出。
- 停止会中断正在等待的网络请求，并尝试终止本轮命令进程树。已执行的外部操作和已产生的模型用量仍会保留。

## 本地验证

在 `Desktop` 目录用 Node.js 22 或更高版本运行 `node --test test/api.test.cjs test/api-tools.test.cjs`。测试使用随机临时目录、本机 HTTP 回环和合成密钥，不调用真实模型服务。
