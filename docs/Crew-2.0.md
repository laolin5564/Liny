# Liny 原对话协作 · macOS

[图文分工示例](Playbook.md#让成员接力) · [独立会话的团队流程](TeamWorkflow.md) · [返回首页](../README.md)

在同一条对话里指定成员、分工和计划改动的相对路径。需要接续上游成果时，选择前置成员。也可让主持人先制定分工。成员各自在独立副本工作，主持人接收各方回报，汇总并完成未覆盖的工作。只有主持人按本轮设置生成项目预览或写回项目。

## 分工和追问

- 每个成员有独立的 32 位小写十六进制 `memberID`，即使两人使用同一平台、同一模型，也保留各自的分工和身份。每次派发另建子任务 `jid` 和工作会话。重连时复用已持久化的任务。
- “再问问它们”会联系最近一次协作中成功作答的成员。“再问问它”用于仅有一位成功答复者的情况。合并冲突的成员也可以追问。在任意历史成员卡上追问可明确选中该次记录。
- 定向追问在原对话的下一轮发出，携带原成员的 `provider`、`memberID` 与 `followUpJID`（原卡片的子任务 ID）。引擎从本对话查回原模型、分工、答复和合并情况。新一轮使用当前项目副本。上轮未并入的文件不会凭追问自动写入项目。
- `dependencies` 为本轮其他成员的 ID 数组。主持人制定计划时也可填写名单中的数值下标，引擎保存时转为 ID。显式分工优先，非法计划不会部分覆盖原分工。手动提交的依赖不能循环、自指或引用名单外成员。
- `writeScopes` 为文件或目录相对路径数组。重叠时显示提示，仍按依赖派发。范围仅供协作沟通，实际改动由文件差异确定。

## 调度和合并

没有依赖的成员并行启动。各成员的全部前置任务成功后，引擎按依赖顺序组装起始副本，同时附上前置答复和改动路径。只读评审也能接收前置代码。无关成员仍在工作时，已就绪的分支可以继续。每位成员继承本轮冻结的会话引用，历史记录按接收方的平台与模型计算上下文预算。

前置任务失败、停止或无法合并时，未启动的依赖成员显示原因，其他分支继续。运行中或尚在等待的成员均可单独停止。重启后从父任务名单及各自的 `agent.json` 恢复，已经执行的任务沿用原任务号。

最终合并按依赖顺序进行，同等条件下按照名单顺序。普通成员相对项目基线计算差异，依赖成员相对派发前记录的合成基线计算增量。基线校验覆盖路径、内容、可执行位与符号链接。每位成员的变更作为整体合入。若某位成员的改动存在冲突，保留先前已经并入的内容，并跳过需要该成员改动的后续增量。

| 成员卡字段 | 含义 |
| --- | --- |
| `state`、`detail` | 执行状态 `busy / ok / error / stopped` 与原答复或执行错误 |
| `crewStatus` | 当前进度，如等待前置任务、执行中、等待重连 |
| `updates`、`updatedAt`、`earlierUpdates` | 该成员最近 12 条可见发言和工具步骤（旧到新）、最近一次变化的时间（秒）、未列出的更早步数。仅供显示，由子任务记录重建，约每 0.8 秒合并推送一次。成功答复后移除，失败或停止时保留。不进入主持人汇总、会话引用和手机接口 |
| `mergeState` | `none / pending / merged / unchanged / conflict / blocked / error` |
| `mergeDetail`、`changedPaths` | 合并说明与该成员的实际增量路径。冲突时仍保留原答复和全部路径 |
| `scopeWarning` | 与其他分工重叠的范围和对应成员短标识 |
| `checkID`、`checkState`、`checkDetail` | 对应本轮的联合验收记录、状态和退出码。未汇入的改动标记为未参与，无文件改动的成员单独注明 |

`merged` 表示已经进入主持人的副本。是否写回实际项目，查看主持人本轮的合并或验收结果。联合验收在主持人最终版本上执行一次，失败不直接归责于某一位成员。连续多轮修复会沿同一个目标回查文件和分工，能找回中途没有被派发的成员。

## 运行中沟通

主持人可在成员阶段指定接收者追加要求、调整分工或加入新成员。新增成员可以依赖本轮已有成员。以下为后端请求示例，标识均为虚构值。

```json
{"op":"crew","jid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","requestID":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","action":"add","member":{"provider":"codex","memberID":"cccccccccccccccccccccccccccccccc","assignment":"只读：检查新增的样例","dependencies":["dddddddddddddddddddddddddddddddd"],"writeScopes":[]}}
```

```json
{"op":"crew","jid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","requestID":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","action":"message","memberID":"cccccccccccccccccccccccccccccccc","text":"请优先检查空目录。"}
```

重试同一请求时沿用原 `requestID` 和内容。成员也可以向同轮已有的其他成员发送资料，在助手正文中独占一行输出以下格式并换行。发送者由引擎依据当前子任务确定，不接受通过消息新增任务或再委派。

```text
LINY_MESSAGE {"to":"cccccccccccccccccccccccccccccccc","text":"空目录的处理已集中到读取入口。"}
```

代码围栏内示例、引用行、工具输出均不触发发信。同一子任务向同一成员发送的相同正文会去重。收件人等待启动时随首次任务一起发送，运行中则走现有引导通道。断线后使用原消息标识重试。

父任务的 `crewMessages` 保存 `requestID`、接收者 `memberID`、发送者 `senderID`（主持人为 `host`）、`text`、`created`（秒）、`state` 和 `detail`。状态依次可能为 `queued`（等待派发）、`pending`（等待回执）、`sent`（已随任务送达或收到引导回执）、`error`（不支持引导、拒收、停止或未收到回执）。送达仅表示接收成功，具体执行情况查看成员答复和项目差异。
