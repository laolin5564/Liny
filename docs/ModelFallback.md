# M2 自动备用模型（引擎层）

本批只实现引擎层：`Backend/model_fallback.py` 负责策略、能力判断、切换、记录和恢复语义，
`Backend/engine.py` 只增加必要挂接点。客户端界面由后续桌面 / 手机任务接入，见文末「客户端后续接入」。

## 配置

备用顺序和触发条件可以按**项目**或**Bot**配置，按以下顺序合并（后者覆盖前者的同名字段）：

1. 项目文件 `<项目>/.liny/model-fallback.json` 的项目级字段（或 `default` / `project` 子对象）。
2. 项目文件里的 `bots.<botID>`。
3. 消息字段 `modelFallback`（项目级覆盖，可带内嵌 `bots.<botID>`）。
4. 消息字段 `botFallback`（Bot 级覆盖）。

`<botID>` 取自任务的 `botID`（M1 身份字段，32 位十六进制）。

```json
{
  "enabled": true,
  "triggers": ["quota", "outage", "output"],
  "order": [
    {"provider": "deepseek", "model": "deepseek-chat", "effort": "high",
     "account": "", "costSource": "DeepSeek 官方 API"},
    {"provider": "codex", "model": "gpt-5.1-codex-mini", "account": "<32位十六进制账号>",
     "costSource": "Codex 工作订阅"}
  ],
  "bots": {
    "<botID>": {
      "triggers": {"限额": true, "服务中断": true, "输出中断": true},
      "order": [{"provider": "agy", "model": "gemini-3-pro"}]
    }
  }
}
```

- `enabled: false` 时该层禁用备用模型，任务保持原行为。
- `triggers` 可以是数组，也可以是 `{名称: 布尔}`；接受同义词：
  `quota/limit/usage/限额/用量/额度`、`outage/service/服务/服务中断`、
  `output/interrupted/输出/输出中断/输出一半`。未配置时三项全开；显式空数组或全部为 `false`
  表示不自动切换。
- `order` 只保存非敏感的模型选择字段（`provider`、`model`、`effort`、`account`、`costSource`、
  `profile`、`codexAccess`、`codexFast`），不会把密钥写进任务。
- 解析后的策略保存在任务的 `modelFallback` 字段；没有配置的任务不会新增该字段。
- 首选模型仍是任务创建时的 `provider` / `model` / `effort` 以及 Bot 的 M1 身份字段。
  切换只改本次任务的执行字段，不回写项目文件、Bot 配置或 `modelFallback.order`。

## 触发条件

失败发生且尚未进入普通错误流程时判断：

| 触发 | 典型错误 | 归类依据 |
| --- | --- | --- |
| `quota` 用量限额 | `usage limit`、`rate limit`、429、额度/用量/限额 | 错误文本优先匹配 |
| `outage` 服务中断 | `network error`、超时、502/503/504、服务/模型不可用、离线 | 错误文本匹配；无细节的 `failed` 也按服务中断处理 |
| `output` 输出中断 | `interrupted`、`invalid_response`、流中断、无结果帧、无描述的中断 | 状态/错误文本，或已有部分输出、已写入文件 |

`invalid_response`（进程正常退出但没有最终结果）、`interrupted` 以及 DeepSeek 的工具写入后中断都归入 `output`。
触发不在 `triggers` 中时直接返回 `false`，沿用原有错误处理（含 `interrupted_preview`）。

## 兼容性判断

候选模型按能力而不是仅按名称判断（`compatible()`）：

1. 提供商已注册、已启用（`engine.enabled`），自定义服务还需已配置；DeepSeek 需要服务密钥。
2. 支持任务模式（`ask` / `edit` / `agent`）；需要工具（非 `ask` 模式、已有文件批次或验收命令）时
   要求 `tools`；附件含图片要求 `images`；任务启用了工具服务时要求 `mcp`。
3. 模型名合法（`provider_cli.MODEL`）；缺少模型时只有同一提供商可沿用当前模型。
4. 思考强度按提供商支持列表就近调整（记录在切换条目的 `to.effort`），不会拒绝整个候选。
5. **沿用 M1 账号身份字段**：目标是 `codex` 时，条目未写 `account` 就保留任务的 `codexAccount`
   （旧任务没有该字段则沿用默认账号）；写了 `account` 则校验 32 位小写十六进制并检查
   `<数据目录>/CodexAccounts/<account>` 存在。`botID`、`botName`、`codexAccess`、`codexFast` 不丢失。
6. 上下文容量（`provider_registry.context_chars`）必须容纳：本轮提示词 + 已带入的部分输出和工具摘要 +
   4096 预留字符；不足时跳过该候选并记录原因。

不兼容的候选不会中断切换，记录在切换条目的 `skipped` 中（提供商、模型、原因）后继续找下一个。

## 任务字段

新增字段（旧任务没有以下任何字段时行为不变）：

| 字段 | 位置 | 含义 |
| --- | --- | --- |
| `modelFallback` | 任务根 | 解析后的策略：`order`、`triggers`、`source`（`project`/`bot`）。 |
| `fallback` | 任务根 | 首次触发备用模型时建立的运行记录，见下。 |

`fallback` 结构：

```json
{
  "preferred": {"provider": "", "model": "", "account": "", "effort": "",
                "botID": "", "botName": "", "codexAccess": null, "codexFast": null},
  "tried": [{"provider": "", "model": "", "account": "", "effort": ""}],
  "history": [{
    "index": 1,
    "from": {"provider": "", "model": "", "account": "", "effort": ""},
    "to": {"provider": "", "model": "", "account": "", "effort": ""},
    "reason": "quota",
    "reasonLabel": "用量限额",
    "detail": "failed Claude 的订阅用量已达上限…",
    "context": {
      "chars": 42, "promptChars": 12, "partialChars": 20, "toolChars": 10,
      "partialText": true,
      "toolSteps": [{"name": "Bash", "state": "ok", "body": "echo note > notes.txt"}],
      "files": ["notes.txt"],
      "resumedFrom": "interrupted-result"
    },
    "resumed": true,
    "costSource": "模拟额度 · 团队备用",
    "completedBy": "codex/gpt-5.1-codex-mini@<账号>",
    "started": 0, "ended": 0, "outcome": "completed",
    "skipped": [{"provider": "", "model": "", "reason": "不支持工具与改动写入"}],
    "retries": 0
  }],
  "skipped": [],
  "paused": null,
  "exhausted": false,
  "actual": {
    "provider": "", "model": "", "account": "", "effort": "",
    "completedBy": "", "costSource": "", "reason": "", "reasonLabel": "",
    "context": {}, "botID": "", "botName": ""
  },
  "completedBy": ""
}
```

- **实际完成者**：`history[].completedBy` 与 `fallback.completedBy` / `fallback.actual`。
- **切换原因**：`reason` / `reasonLabel` / `detail`；连续切换时每个条目对应一次切换，
  前一次失败记为 `outcome: "failed"`，最终完成记为 `"completed"`。
- **已带入上下文**：`context`（提示词、部分输出、工具步骤、已保留文件、续接来源，以及 `chars` 合计）。
  同一会话的既有轮次仍由引擎原有的会话上下文机制自动带入。
- **费用来源**：`costSource`，优先取条目的 `costSource`，否则取提供商的 `quota_source`，
  再否则用提供商标题与账号。
- 通过既有 `recover`/继续入口重试时，`retries` 递增；失败但不切换时记录在 `paused`。

切换时变更的任务执行字段（只在本次任务内）：

- `provider`、`model`、`effort`，必要时 `codexAccount`（仅 `codex` 且条目提供账号时）、
  `codexAccess`、`codexFast`、`_customAPI`、`_fallbackProfile`；
- 置回 `_attempted = false`、`_offset = 0`、`_resume = false`、`_initialized = false`、
  `_result = false`、`_remoteError = ""`，把 `phase` / `_step` 置为 `upload` 以便同一任务重新派发；
- 临时提示字段 `_fallbackNote`：在下一次派发时插入用户消息开头，说明切换原因、已完成步骤
  （不要重复执行）、已写入文件（不要重复写入）以及中断前的部分输出；完成后移除。

`turn` 行新增可读字段：`modelFallback`、`fallback`；继续入口沿用 `recoverable`，
当备用模型暂停时 `recoverable` 为 `true`，客户端现有的「继续收取」按钮即可作为继续入口。

## 恢复语义

1. **部分结果来源**：优先 `Runs/<jid>/interrupted-result`（现有 DeepSeek 工具写入后中断通道，
   以及其他 runner 若保留同样目录时的约定），其次 `Runs/<jid>/result`。
2. **从已有结果续接**：切换前把 `base` 复制为 `original` 作为最终差异基线，再把部分结果目录复制为
   新的 `base`，然后才派发备用模型。备用模型看到的就是已写入文件后的工作区；
   完成后 `receive()` 里现有的 `restore_baseline()` 会把 `original` 还原为 `base`，
   最终差异仍覆盖首选模型和备用模型的两部分改动。
3. **不重复执行命令**：已完成步骤和已写入文件只作为上下文提示与工作区状态带入，不会重放命令；
   引擎也不会向原模型重发同一任务。测试里首选模型的命令计数为 1、备用模型为 0。
4. **本地任务重新派发**：`Backend/localrun.py` 新增 `LocalRunner.reopen(jid)`，只对已结束的本机任务
   清理工作目录并把 `.local.json` 置回可派发状态，不会删除 `base` / `original` / `result` /
   `interrupted-result`，也不会改动项目目录。其他传输没有该方法时直接以新提供商派发。
5. **没有兼容模型**：`fallback.paused` 记录触发原因、跳过原因与已带入上下文；`phase` 设为 `error`，
   不执行 `discard_transient`，保留 `Runs/<jid>` 下全部现场（`base`、`interrupted-result`、块与文件）。
   `recoverable` 为 `true`，任务行附带可读错误说明。
6. **继续入口**：沿用现有 `{"op": "recover", "jid": ...}`：
   - 未指定模型时，重新评估尚未尝试过的 `order`（修复额度或账号后即可继续）；仍没有时退回重试当前模型；
   - 可在 `recover` 消息里附 `provider`、`model`、`effort`、`account`、`codexAccount`、`costSource`
     显式选择兼容模型（供后续界面接入）；
   - 继续时同样会采纳保留的部分结果并计入 `retries`，失败再次触发时仍按顺序判断。

## 事件

新增发布事件 `{"kind": "fallback", "jid", "sid", "action", "fallback"}`：

- `action: "switch"`：切换模型或从暂停/失败继续；
- `action: "paused"`：触发条件命中但没有兼容模型，附 `message`；
- `action: "completed"`：任务完成，`fallback.actual` 给出实际完成者与费用来源。

旧客户端忽略未知事件即可，任务行里的 `fallback` 字段随既有 `turn` 事件持久保存。

## 挂接点（Backend/engine.py）

| 位置 | 改动 |
| --- | --- |
| 导入区 | `import model_fallback` |
| `new_turn()` 返回字典 | `**model_fallback.configure(msg, project)`，只在配置存在时加入 `modelFallback`。 |
| `push()` | `recoverable` 增加 `model_fallback.recoverable(t)`。 |
| `_run()` 失败分支 | 在 `interrupted_preview` 之前调用 `model_fallback.on_failure(...)`；切换后 `continue` 重新派发，暂停后直接返回。 |
| `_run()` 上传步骤的提示词集合 | 加入 `model_fallback.guidance(t)`。 |
| `complete()` 开头 | `model_fallback.completed(self, t)` 记录实际完成者。 |
| `command()` 的 `recover` 分支 | 条件增加 `model_fallback.recoverable(t)`，进入前调用 `model_fallback.recover(self, t, msg)`。 |

`Backend/localrun.py` 只新增 `reopen()` 方法。没有重排或重写既有代码。

## 测试

`Tests/test_model_fallback.py` 使用临时目录和注册的模拟提供商（`sim-*`）与模拟 runner，
不调用真实 CLI、网络或凭据。覆盖：

- 限额、服务中断、输出一半、工具已写入四种模拟；
- 连续切换（第一个备用也失败后再切第二个）；
- 无兼容模型时保留现场并通过 `recover` 继续；
- 项目文件 / Bot / 消息字段的优先级与同义词触发条件；
- 能力判断（工具、图片、上下文容量）、M1 `codexAccount` / `botID` / `botName` 身份；
- 首选模型不被覆盖（下一个任务仍用首选、项目配置不变）；
- 旧任务缺少字段时保持原行为。

运行：`tools/check.sh test_model_fallback`（完整回归由主持人统一运行）。

## 已知边界

- 真实 runner 中只有 DeepSeek 中断会把工作区保留到 `interrupted-result`；其他本地提供商运行失败时
  工作区会被清除，此时切换只带入文本上下文，不会凭空恢复文件。后续如需要，可让对应 runner 遵循
  同一目录约定。
- 引擎层不校验外部 CLI 的实际登录状态；需要凭据的提供商只按已启用、密钥和 M1 账号目录判断。
- 客户端界面尚未显示 `fallback` 记录与备用顺序设置，见下节。

## 客户端后续接入（桌面与手机）

- **桌面（Client / Desktop）**
  - 任务行 / 对话头部：读取 `turn.fallback`，显示「实际完成者」（`fallback.completedBy` 或
    `fallback.actual.completedBy`）、切换原因（`history[].reasonLabel`）、已带入上下文摘要
    （`context.partialText`、`context.files`）与费用来源（`costSource`）。
  - 暂停状态：`turn.recoverable == true` 且 `fallback.paused` 存在时沿用现有继续按钮；
    后续可在继续菜单中提供「选择兼容模型继续」，通过 `recover` 消息传
    `provider` / `model` / `effort` / `account`。
  - 设置页：在项目设置和 Bot 配置里编辑 `order` 与 `triggers`，保存为
    `<项目>/.liny/model-fallback.json` 或随消息发送 `modelFallback` / `botFallback`；
    展示每个候选的 `provider`、`model`、账号与费用来源，不显示密钥。
- **手机（iOS / Android / Mobile 网页）**
  - 团队进展 / 任务详情：显示「由备用模型完成」标记、切换原因、实际完成者、费用来源和带入的
    文件/部分输出数量；继续入口复用 `recover`。
  - 不提供完整配置编辑，至少能查看备用顺序和暂停原因。
