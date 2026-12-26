# Liny 手机控制端

在 macOS、Windows 或 Linux 桌面端打开「手机控制」，选择局域网直连或自托管中继。在 [iPhone](../iOS/README.md) 或 [Android](../Android/README.md) 版中扫码或粘贴完整配对链接。HTTPS 链接也可用系统相机打开中继提供的网页。电脑需保持唤醒、联网且运行 Liny。详见[部署说明](../Relay/README.md)。

2.1 共享的基础接口包括配对、撤销、目录、会话、任务派发、停止、文件差异、合并和撤回。Mac 版还提供以下章节中的团队模板、审批、持续目标与协作事件。Windows 和 Linux 端返回 `orchestration: false`、`liny2: false` 和空模板列表。手机按能力显示入口，服务支持的模式由 `providers[].modes` 给出，纯对话服务仅含 `ask`。

## 传输与配对

- Mac 和 iPhone 使用同一份 `Client/PhoneWire.swift` 解析连接地址。二维码格式为 `liny://主机:端口/#pair=一次性码` 或 `https://主机[:端口]/#pair=一次性码`。地址仅包含协议、主机和可选的中继端口，直连必须提供端口。二维码片段不会出现在 HTTP 请求地址中。
- 直连由电脑监听用户指定的 TCP 端口。每次连接传输一对请求和回复，先发送 4 字节大端的信封长度，然后是 UTF-8 JSON 信封。外层只有 `id`、`channel`、`packet`，请求和回复分别使用与中继一致的 8 MiB 和 64 MiB 接收预算。认证上下文、消息格式、配对和撤销语义均与中继共用。直连不使用中继的主机密钥或路由表。
- iPhone 在钥匙串中保存连接地址与设备令牌。旧设备没有地址时，可粘贴原地址或扫描配对二维码，客户端先用已有令牌读取 `/state` 验证电脑，再只更新地址。验证失败时保留原记录。更换中继或切换直连同样可更新地址。

- 配对码放在 URL 片段里。app.js 读取片段后立即清除，设备凭证只在配对成功后写入该站点的 localStorage。用手机上的断开按钮，或从电脑的配对设备列表中移除设备，可以撤销配对。
- 以下接口是手机与电脑之间的逻辑消息。使用中继时，网页使用 `Mobile/bridge.js`，iPhone 端使用 `iOS/Liny/LinkClient.swift`，Android 端使用 `PhoneLink.java` 封装。手机通过 HTTPS 请求 `/link/request`，电脑通过 `/link/poll` 接收请求并通过 `/link/reply` 回应。调用逻辑接口时用配对码或设备凭证生成加密消息。中继根据通道和请求编号匹配消息。
- 网页使用 WebCrypto，原生 iPhone App 和 Mac 均使用 CryptoKit。中继上的主机验证配置只存主机凭证摘要，Mac 端以 `PhoneLink.json` 管理主机和已配对设备。这份文件独立于应用包和源码。
- `POST /pair` 使用当前二维码中的一次性配对码和设备名称。返回设备凭证后临时码作废。原生 iPhone App 直接从二维码片段取码，设备凭据和待回执请求存入本机钥匙串。手机更换配对时会清除旧设备的待重试请求。

- Windows 和 Linux 使用 [Node 主机实现](../Desktop/lib/phone.cjs)，Android 使用 [原生传输](../Android/src/org/liny/phone/PhoneLink.java)。Android 的设备令牌和本机待发送内容通过 Android Keystore 保护。各端使用一致的报文格式和请求编号，跨端检查见 [iOS 与 Node](../Desktop/docs/iOS-interop.md)、[Android 与 Node](../Android/README.md)。

## 消息接口

- GET /state 返回 {"projects":[{"id","name"}],"sessions":[{"id","pid","title","updated":Unix秒,"provider","model","effort","mode","auto":true,"botID","status","running":false,"unread":false}],"providers":[{"id","title","available":true,"message","version","models":[{"id","title","efforts":["low","high"]}]}],"bots":[{"id","name","provider","model","effort","mode","auto":true}],"selected":"sid或空串","revision":整数}。提供商按电脑返回的动态目录展示，包含内置客户端和自定义 API。可选的 host 只标识执行位置类别，defaultModel 指向默认模型。模型密钥、服务 URL 和 SSH 别名均不随目录发送。mode = agent 编辑与运行、edit 编辑、ask 问答。模型空串为跟随智能体。可用状态按后端显示。
- GET /session?id=SID 返回 {"session":上面同结构,"turns":[{"id","prompt","answer","provider","botName","model","status","running":false,"canCancel":false,"canApply":false,"canUndo":false,"error","files":[{"path","plus":1,"minus":2}],"activity":"可读步骤","groupID":"可能为空","assignment":"可选分工"}]}。包含执行中和历史，轮询刷新。GET /diff?id=JID&path=路径 返回 {"text":补丁}。
- POST /send 表单 JSON {"requestID":"32位小写十六进制随机值，重试复用","pid":"项目ID，特殊标识 scratch 用于无项目聊天","sid":"续聊会话ID或空串","prompt":"用户消息","auto":true,"targets":[{"provider":"codex","model":"","effort":"","mode":"agent","botID":""}]}。sid 非空时仅一个 target。新对话可选多智能体或 Bot 并行发同一需求，Bot 用保存的配置。原生端对 Bot 同时回传其自动合并设置和选项，Mac 校验是否与当前配置一致。返回 {"sids":["..."],"jids":["..."]}。模拟重试需保持 requestID 以免重复。不能随意更改电脑上的目录或提交路径。
- POST /action {"id":"JID","action":"cancel或apply或undo"}，返回 {"ok":true}。
- POST /revoke 空 JSON 对象退出并撤销本设备的令牌。
- 网页使用同源 fetch。没有 Cookie，无需在 JS 写 hostname。二维码入口由桌面显示。手机与电脑可在不同网络。所有用户、项目、聊天、代码内容都按文本显示，禁用 innerHTML 等动态 HTML。无占位对话、测试数据、第三方统计。light/dark 自适应，中文，支持 iPhone 安全区和软键盘。优先派任务、续聊、状态与结果、停止、查 diff、合并与撤回。

## 项目列表与已读状态

- iPhone 1.1 只用 `GET /state` 构建项目首页、项目内列表、搜索和筛选。按 `pid` 关联项目，`scratch` 单列为自由对话。项目名可能重复。项目列表可包含零个会话，旧会话引用的项目也可能已从可选项目中移除。
- 打开具体对话才请求 `GET /session?id=SID`。电脑将该对话标为已读，并在本次回包中返回最新的 `unread`。其余对话的未读状态保持不变。
- 两个接口的会话摘要可带 `attentionReason` 和 `attentionID`。前者说明要处理的事项，后者指向对应的任务。优先展示等待桌面批准、提交被拒或最近一轮失败，再查找仍需处理的文件变更。执行合并或撤回时更新 `running`、`activeID` 和 `status`。已与本机内容一致且无冲突的文件不再计为待合并。
- `attentionReason` 为空字符串表示没有待处理项。缺少该字段时，旧版 Mac 仍可通过 `status` 和 `running` 判断当前一轮。手机不会为补全历史状态在后台逐个点开对话。进行中、待处理和未读各自以对话为单位统计，允许重叠。

## 1.9 的团队模板

GET /state 增加可选数组 teamPresets。每项提供 id、name、revision、flow、summary 和按顺序排列的 members 字符串。flow 为 parallel、relay、synthesis 或 review。手机仅接收成员预览和版本标记。Mac 根据实际生效的模型、思考强度、授权选项、角色及成员顺序等计算版本，不发送私有 Bot 指令和长期备注原文。旧 Mac 缺少该字段时保留手动成员入口。

新任务选中模板时，POST /send 的 targets 为空，sid 为空字符串，auto 为 false，teamPreset 只含 id 和 revision，另带原有的 pid、prompt、requestID。该 auto 是模板消息的占位值，各成员采用模板内的模式和合并偏好。手选消息不发 teamPreset。混合格式、模板已变或缺少成员会在实际派发前返回错误，保留手机草稿。Mac 按设备和原请求编号先查询已受理回执，断线重试不重复派发。

回执 sids 和 jids 按成员顺序排列。直接并行打开首位，其余三种打开末位。手机对未收到回执的旧请求保留发出时的流程。合并、停止和撤回沿用现有接口。同一组里继续追问同一个 Bot 时沿用该会话当前配置，普通会话和主动更换 Bot 仍按常规逻辑处理。1.9.0 和 1.9.1 的手动重跑及重新汇总在 Mac 上操作。

## Mac 1.9.2 与 iPhone 1.3.0

沿用配对、加密信封和中继。原生端只在 `GET /state` 返回 `orchestration: true` 时开放新编排入口。普通发送和模板仍用 `POST /send`。新编排使用 `POST /compose`，以免旧版忽略新字段后误发一轮普通任务。序列化后用同一设备和 requestID 重送，已受理的请求直接返回原回执。

在原发送结构上每次只能附加以下一种参数，不能与 teamPreset 混用。

| 参数 | 行为 |
|---|---|
| `teamFlow` | 新任务选择 parallel、relay、synthesis 或 review，targets 每项可带 assignment，顺序决定角色。review 至少三人，其余至少两人。 |
| `collaborators` | targets 只放主持人，助手列表单独传递，助手可带 assignment。新任务和续聊都可使用，助手回复显示在同一轮内。 |
| `steerTo` | 指向当前会话中正在执行且可引导的任务。Mac 再核对智能体、Bot 和模型是否匹配，状态变化后返回错误。 |

`GET /session?id=SID&details=1` 请求详细对话。可选的 team 只包含同项目同组的可见成员，读取预览不改变其他会话的未读状态。成员 id 是当前尝试的任务编号，sid 是固定会话编号。成员带交付状态、分工、摘要、重试选项，以及可用时的用量、耗时和版本信息。turn 可带 stage、recoverable、steerTarget、promoteTo 和 approval。带 steps 时 answer 为空，客户端按顺序显示 text、steer、subagent 和 consult。普通请求继续返回原格式。

`POST /action` 仍使用 id 指定任务、action 指定操作。Mac 根据最新状态核对目标。

| action | 额外字段和作用 |
|---|---|
| cancelMember | member 指向该轮仍能停止的助手步骤。 |
| promote | steerTo 指向当前可接收排队消息的任务。 |
| codexApproval | requestId 和 choice 必须与当前批准卡和原选项一致。 |
| recover | 继续收取原任务，沿用原任务编号。 |
| retryTeam | 以当前有效步骤为准创建新尝试，保持原会话。支持失败重试、按新结果重跑和重新汇总。 |

## Mac 1.10、iPhone 1.4 和配套网页

- `GET /state` 返回可见会话中的 `questions`。每张卡片包含 `id`、`jid`、`sid`、`pid`、`groupID`、`kind`、成员、问题、选项和能否输入文本。对话详情中也可带问题。客户端按原任务与问题编号绑定草稿，不能只按标题或模型名匹配。
- `POST /answer` 传原 `jid`、问题 `id`、本次答复的 `requestID`，再从 `choice`、`answer` 和 `dismiss=true` 中选一个。批准卡只接受所给选项的编号。重送保留原请求编号。切换设备、问题已变、旧会话不可见时不可将答复移到别的任务。成功返回 `{"ok":true}`，再同步原会话和待答列表。
- 手机通过现有的 `teamPreset` 和版本号选择含 `verificationCommand` 的 `competition` 模板。Mac 按当前模板取出命令，手机端展示其内容。模板变化需重选。竞赛和直接并行打开首个成员。
- 最新验收随候选和成员返回 `verification`，团队详情可含 `passed`、`recommendedID` 和 `explanation`。推荐编号对应当次尝试的任务，点开时按该成员的会话定位。合并、撤回和差异仍走原接口。旧客户端可忽略这些附加字段。
- 记忆由 Mac 按项目和本次提问选择，随实际派发记录保存快照。手机不需要持有整份记忆库。

## 手机网页的分工回执

手机网页仅在原任务成功结束、分工仍开放且成员名单有效时显示分工。开始请求获受理后，按钮显示「已受理，正在同步进度…」，直到新快照确认原卡片已处理。回执丢失时，重连后手动点「重试开始协作」会复用同一个请求编号，刷新页面也保留。明确拒绝或成员停用后清除原请求。

## Mac、iPhone 及网页 2.0

仅在 /state 返回 liny2 为 true 时启用 /work 和 /sources。沿用原有加密信封、设备标识与重送机制。/sources 预览不修改已读状态。带目标、冻结引用或成员依赖的新请求保留 requestID，设备收到回执前重发仍返回原受理编号。/action 的 pauseGoal、resumeGoal、messageMember、addMember 同样按请求编号去重。主持人提出分工且尚未处理时，该轮带 teamProposal，内含 members 数组，每项只有 provider 和 enabled。/action 的 startTeam 带 requestID，按这份分工开始一轮，已开始后重复请求直接返回成功。
