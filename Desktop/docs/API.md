# 在 Windows 和 Linux 上连接模型 API

按 **Ctrl + ,** 打开「模型与设置」，在「模型与智能体」里点「添加模型 API」。使用 DeepSeek 等预设时，在「第三方模型提供商」里选名称。连接自建服务时，选「自定义模型 API」，填写提供商 ID、显示名称、协议和根地址。需要认证时填写该服务的 API 密钥。无认证的本地服务可以留空。Liny 不会从[官方客户端](Official.md)借用登录信息。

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

### 一次添加一批模型（开发分支）

1. 点「获取可用模型」，输入共同前缀或显示名称，核对匹配数量，再点「添加匹配项」。加入的是本次搜索的全部结果，包括尚未滚动到的条目。
2. 也可以直接粘贴多个 ID，如 `org/Alpha, org/Alpha:latest`，用空格、逗号或换行分隔。Liny 按原顺序去重并保留大小写。格式有误时，提示会指出第几个 ID 需要修改，整批输入仍保留在框内。
3. 搜索框也会筛选已选项。找到要优先使用的模型，点「设为默认」。继续添加模型不会改变默认项。保存后在对话里按名称或完整 ID 查找，并行对话可以为每个成员单独选模型。

在同一个窗口中切换预设可以保留未完成的表单。API 密钥跟随对应的服务地址和协议。编辑已保存的服务时，如果把地址改为另一台主机或更换协议，请填入对应的密钥。切回原地址和协议才会重新出现保留原密钥的选项。

## 回复与工具

- 默认开启流式回复，也支持普通 JSON。遇到不接受 `stream_options` 的兼容服务，可关闭流式回复。Anthropic 的单次最大输出默认值为 8192，可改为服务支持的正整数。
- 续聊会发送已完成轮次的用户消息和可见回答。本轮工具所需的推理字段和签名只在本轮请求间传递。界面不会展示这些字段。用量按服务实际返回的字段累计。
- 未选择项目或关闭工具时，模型只能对话。连接项目后，问答可列目录、搜索和读取 UTF-8 文件。编辑还可以新建、覆盖文件和替换唯一匹配的文本。长输出可以在本轮中分段回读。
- 智能体还可运行非交互命令。Windows 使用 Windows PowerShell，Linux 使用 `/bin/sh`。命令从工作副本内启动，拥有当前系统用户的权限，可能影响副本以外的文件或网络。模型可收到工具返回的文件内容和命令输出。
- 停止会中断正在等待的网络请求，并尝试终止本轮命令进程树。已执行的外部操作和已产生的模型用量仍会保留。

## 本地验证

在 `Desktop` 目录用 Node.js 22.14 或更高版本运行 `node --test test/api.test.cjs test/api-tools.test.cjs test/service-drafts.test.cjs`。测试使用随机临时目录、本机 HTTP 回环和合成密钥，不调用真实模型服务。
