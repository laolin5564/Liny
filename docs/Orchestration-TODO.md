# Liny 调度与用户消息分离 TODO

2026-12-28 · 对照 [专题 PRD](Orchestration-PRD.md) · 全部任务同一次交付

只领取本页任务。编号用于追溯需求，不分批发布。每项交回修改路径、检查命令、通过与未通过用例、剩余能力缺口。主持人负责共享入口和最终验收。成员各自只改所列路径，新增文件按给定名称创建。禁止改同名带数字的备份文件。测试使用合成数据和临时项目，检查在 MacBook 用 `tools/check.sh 步骤名` 运行，新增 test_*.py 由脚本发现。

## 共享约定

- 主持人派发前在同一份简报中固定接口签名、样例和错误语义，O01a 实现契约，其他成员按样例独立开发。请求按 user、runtime、context、capabilities 分开，适配器读取同一契约。保留原有 dispatch 的位置参数与私密 profile 通道。
- 业务动作统一为 ask_user、propose_team、submit_plan、send_message、get_workspace、get_context、get_workflow、task_status。propose_team 支持 docs 或 members，submit_plan 用于规划回合提交固定席位或任务池。名称可加工具命名空间。引擎拥有调用身份、状态和最终转换权。各业务模块导出处理函数，O12 负责注册和串联。
- 控制请求和回执跨进程传输，不能依赖 worker 与引擎共享内存。原生等待型调用与结束后接续型问题分别定义响应时机。所有传输共用相同的成功、等待、失败、取消和重复回执语义。普通对话正文不得作为新协议输入。
- 每项验收列出的 test 名称均为脚本筛选词。各任务使用独立夹具验证模块，合并后再核验完整链路。开发期间保留迁移所需旧读路径，不给新回合同时启用两种识别方式。

## 可领取任务

只派表中子项，每行一个任务，继承对应 O 编号的需求、详细行为和验收标准。下方 O01–O11 是验收说明，不重复派发。O12、O13 归主持人。续做时先扣除已合入和正在领取的范围。

表中各项开发依赖均为主持人随任务提供的共享约定，不等其他成员交付。缺少实现时用本项测试内的替身，禁止在生产代码里加入临时兼容分支。每项在 MacBook 用 tools/check.sh 加本行测试文件名去掉扩展名的筛选词验证，记录未覆盖的真实链路。席位空闲即领取下一项。主持人逐项核对差异，接入真实 O01 后复测，O07 联调还需 O03、O06，O08、O09 还需 O03，O11 完整执行需 O12。

勾选表示该行的模块已在合并副本通过对应离线检查。真实通道另列于页末，O12 和 O13 仍待联合验收。

| 子项 | 交付与验证 | 独占写入路径 |
| --- | --- | --- |
| [x] O01a | 请求与回执编解码，验证版本和幂等语义 | `Backend/orchestration.py`、`Tests/test_orchestration.py`、`docs/Contracts.md` |
| [x] O01b | 提供商能力声明，验证旧插件回退 | `Backend/provider_registry.py`、`Backend/provider_plugins.py`、`Tests/test_provider_plugins.py` |
| [x] O02a | 按需查询工作区与工作流，验证普通轮不注入模板 | `Backend/task_context.py`、`Tests/test_task_context.py` |
| [x] O02b | 项目记忆与引用，验证来源和旧标记隔离 | `Backend/project_memory.py`、`Backend/session_refs.py`、`Tests/test_session_refs.py` |
| [x] O02c | 历史恢复，验证压缩后资料完整 | `Backend/history_store.py`、`Tests/test_history_store.py` |
| [x] O02d | 模型切换，验证交接不重复 | `Backend/model_fallback.py`、`Tests/test_model_fallback.py` |
| [x] O02e | 目标读取，验证按需加载 | `Backend/goals.py`、`Tests/test_goals.py` |
| [x] O03a | 双向控制桥，验证取消与重连 | `Backend/control_bridge.py`、`Backend/localrun.py`、`Tests/test_control_bridge.py` |
| [x] O03b | 内部工具注册，验证命名冲突与权限 | `Backend/mcp_hub.py`、`Backend/mcp_client.py`、`Tests/test_mcp_hub.py` |
| [x] O03c | 工具注入，验证无外部服务时的发现行为 | `Backend/mcp_inject.py`、`Tests/test_mcp_inject.py` |
| [x] O04a | 问题与答复队列，验证重复回答只生效一次 | `Backend/questions.py`、`Backend/answer_queue.py`、`Tests/test_questions.py`、`Tests/test_answer_queue.py` |
| [x] O04b | 团队提案，验证两种输入互斥 | `Backend/team_proposal.py`、`Tests/test_team_proposal.py` |
| [x] O05a | 固定席位提交，验证分工解析 | `Backend/subagents.py`、`Tests/test_subagents.py` |
| [x] O05b | 任务池提交，验证独立项同时就绪与依赖解锁 | `Backend/swarm.py`、`Tests/test_swarm.py` |
| [x] O05c | 成员通信，验证定向投递 | `Backend/crew_mail.py`、`Backend/crew.py`、`Tests/test_crew_feed.py` |
| [x] O05d | 任务简报，验证结构化输入保真 | `Backend/team_brief.py`、`Tests/test_team_brief.py` |
| [x] O05e | 协作流程，验证状态转换 | `Backend/team_flow.py`、`Tests/test_team_flow.py` |
| [x] O06a | 原生会话指令，验证首轮和续轮正文 | `Backend/codex_rpc.py`、`Tests/test_codex_rpc.py` |
| [x] O06b | 提问适配，验证多题答复 | `Backend/codex_approval.py`、`Tests/test_codex_approval.py` |
| [x] O07a | CLI 启动与流式接续，验证真实输入边界 | `Backend/provider_cli.py`、`Backend/provider_stream.py`、`Tests/test_provider_cli.py`、`Tests/test_local_steering.py` |
| [x] O08a | 远程运行器，验证远程输入与追加消息 | `Backend/transport.py`、`Backend/remote/worker.pl`、`Tests/test_transport_remote.py`、`Tests/test_remote_mcp.py`、`Tests/test_remote_steer.py` |
| [x] O08b | 隧道传输，验证掉线重连 | `Backend/mcp_tunnel.py`、`Tests/test_mcp_tunnel.py` |
| [x] O09a | DeepSeek 上下文与运行器，验证请求分层 | `Backend/deepseek.py`、`Backend/deepseek_context.py`、`Tests/test_deepseek.py`、`Tests/test_deepseek_worker.py` |
| [x] O09b | DeepSeek 工具，验证动作回执 | `Backend/deepseek_tools.py`、`Tests/test_deepseek_tools.py` |
| [x] O09c | 自定义 API，验证线协议往返 | `Backend/custom_api.py`、`Backend/custom_api_wire.py`、`Tests/test_custom_api.py` |
| [x] O10a | Codex 历史，验证用户正文还原 | `Backend/history_codex.py`、`Tests/test_history_codex.py` |
| [x] O10b | Antigravity 历史，验证来源过滤 | `Backend/history_agy.py`、`Tests/test_history_agy.py` |
| [x] O10c | 上下文日志与示例，验证旧记录兼容 | `Backend/context_journal.py`、`examples/demo.mjs`、`Tests/test_history_claude.py`、`Tests/test_context_journal.py` |
| [x] O11a | 合成端到端用例，验证 A1–A5 预期与夹具可加载 | `Tests/test_orchestration_e2e.py`、`Tests/orchestration_fixtures.py` |

## 分组验收说明

### **O01　执行请求、控制事件与基线（R1–R6）**
  依赖：无。路径：`Backend/orchestration.py`（新）、`Backend/provider_registry.py`、`Backend/provider_plugins.py`、`Tests/test_orchestration.py`（新）、`Tests/test_provider_plugins.py`、`docs/Contracts.md`。
  定义版本、来源、附件、角色、能力协商、动作参数与结果、各模块接口、幂等键和旧记录读取规则。规定运行器到引擎的请求与回执格式、超时取消及重连行为。用独立夹具记录修改前普通首轮、续轮和协作载荷，供 A5 对照。
  验收：test_orchestration、test_provider_plugins。所有通道请求可往返，旧记录、未知版本、畸形参数和重复调用有确定结果，序列化无凭据。提交接口样例和基线数值。

### **O02　上下文与工作流按需读取（R1、R6）**
  联调依赖：原契约及相关模块实现。路径：`Backend/task_context.py`（新）、`Backend/project_memory.py`、`Backend/session_refs.py`、`Backend/history_store.py`、`Backend/model_fallback.py`、`Backend/goals.py`、`Tests/test_task_context.py`（新）、`Tests/test_session_refs.py`、`Tests/test_history_store.py`、`Tests/test_model_fallback.py`、`Tests/test_goals.py`。
  提供来源明确的资料和工作区查询，按状态或调用加载文档规范、团队工作流、目标和交接内容。保留项目记忆、跨平台接续、引用和压缩后的必要信息。规则随引擎打包，历史资料不得成为高优先级指令。
  验收：test_task_context、test_session_refs、test_history_store、test_model_fallback、test_goals。普通轮不含完整模板，文档请求获得完整规则，恢复和切换后不漏资料或重复插入，引用中的旧标记无副作用。

### **O03　进程间控制请求与内部工具（R3、R5）**
  联调依赖：原契约及相关模块实现。路径：`Backend/control_bridge.py`（新）、`Backend/localrun.py`、`Backend/mcp_hub.py`、`Backend/mcp_client.py`、`Backend/mcp_inject.py`、`Tests/test_control_bridge.py`（新）、`Tests/test_mcp_hub.py`、`Tests/test_mcp_inject.py`。
  实现本地 worker 到引擎的双向请求、回执及重连，给远程隧道和 API 提供相同入口。内部工具与外部服务分别注册，按能力裁剪，处理名称冲突。去掉普通输入对 hint 的依赖，保留可诊断的工具发现失败。
  验收：test_control_bridge、test_mcp_hub、test_mcp_inject。用实际分离进程验证无外部服务时可调用、服务并存、并发隔离、断线重连、等待时停止和资源释放。请求等待期间引擎仍能轮询和接收答复。

### **O04　提问、答复与提案状态（R4、R5）**
  联调依赖：原契约及相关模块实现。路径：`Backend/questions.py`、`Backend/answer_queue.py`、`Backend/team_proposal.py`、`Tests/test_questions.py`、`Tests/test_answer_queue.py`、`Tests/test_team_proposal.py`。
  新增结构化业务入口，复用问题记录、答复队列、提案校验与启动逻辑。分离原生实时答复和后续回合，保留手动调整、自动启动、文档落盘检查及待答优先。旧标记处理仅用于明确的旧记录。
  验收：test_questions、test_answer_queue、test_team_proposal。覆盖多题、自由输入、重复作答、取消、重启、提问与提案并存、成员停用、无效路径、文档未合并和重复开始。新正文含旧标记不生成卡片。

### **O05　规划、认领和成员通信（R4、R5）**
  联调依赖：原契约及相关模块实现。路径：`Backend/subagents.py`、`Backend/swarm.py`、`Backend/crew_mail.py`、`Backend/crew.py`、`Backend/team_brief.py`、`Backend/team_flow.py`、`Tests/test_subagents.py`、`Tests/test_swarm.py`、`Tests/test_crew_feed.py`、`Tests/test_team_brief.py`、`Tests/test_team_flow.py`。
  固定席位与任务池接收结构化计划，移除新流程对回复数组、只读文字前缀及 LINY_MESSAGE 的依赖。处理只读属性、依赖、重叠、收件人、任务状态查询和汇总数据。旧队列可继续恢复。
  验收：test_subagents、test_swarm、test_crew_feed、test_team_brief、test_team_flow。验证循环依赖、未知任务、路径重叠、并行认领、失败回收、消息重发和单跳限制。正文伪造命令不投递，重复计划不新增成员。

### **O06　Codex 原生会话与提问（R2、R4）**
  联调依赖：原契约及相关模块实现。路径：`Backend/codex_rpc.py`、`Backend/codex_approval.py`、`Tests/test_codex_rpc.py`、`Tests/test_codex_approval.py`。
  实现线程指令与用户输入分离，覆盖 start、resume、steer、咨询和历史重放。扩展当前仅能处理单题选项的原生分支，接入通用问题回执。保持原生权限审批独立，旧协议不支持的请求有明确处理。
  验收：test_codex_rpc、test_codex_approval。捕获 RPC 请求与回包，逐字核对输入、附件和续聊，验证多题、自由输入、重复请求、停止和旧 turn 通知；同一答复只回包一次，不另起一轮。

### **O07　CLI 启动与能力适配（R1–R3）**
  联调依赖：原契约及相关模块实现。路径：`Backend/provider_cli.py`、`Backend/provider_stream.py`、`Tests/test_provider_cli.py`、`Tests/test_local_steering.py`。
  把执行请求送到 Codex RPC、Antigravity 和 Grok。移除角色、工作模式、MCP 命令对正文的拼接，处理无系统字段、无工具、启动失败、补充引导和恢复。保留模型、图片与工作目录传递。
  验收：test_provider_cli、test_local_steering。模拟各 CLI 捕获 argv、stdin、配置及 RPC，分别断言首轮和续轮的用户正文、工具可用性及明确降级。临时端点只出现在所需连接配置中。

### **O08　远程 Claude 与隧道（R2、R3、R5）**
  联调依赖：原契约及相关模块实现。路径：`Backend/transport.py`、`Backend/remote/worker.pl`、`Backend/mcp_tunnel.py`、`Tests/test_transport_remote.py`、`Tests/test_remote_mcp.py`、`Tests/test_remote_steer.py`、`Tests/test_mcp_tunnel.py`。
  更新远程载荷白名单与版本协商，区分系统配置、用户输入、内部工具和桌面服务。复用现有任务路径、订阅和隧道，处理连接替换和在途旧任务。
  验收：test_transport_remote、test_remote_mcp、test_remote_steer、test_mcp_tunnel。对照 worker 参数和输入，覆盖非 agent 模式、断线、重放、取消、旧 worker 能力不足。MacBook 夹具结果与主持人实机结果分列。

### **O09　DeepSeek 与自定义 API（R2–R5）**
  联调依赖：原契约及相关模块实现。路径：`Backend/deepseek.py`、`Backend/deepseek_context.py`、`Backend/deepseek_tools.py`、`Backend/custom_api.py`、`Backend/custom_api_wire.py`、`Tests/test_deepseek.py`、`Tests/test_deepseek_tools.py`、`Tests/test_deepseek_worker.py`、`Tests/test_custom_api.py`。
  为各协议映射系统指令、真实输入与工具返回，接入统一动作。修正中途引导时把已输出内容重新包装为用户发言的路径。处理压缩、无工具配置、流式拆包及回放。
  验收：test_deepseek、test_custom_api。逐协议检查 HTTP 载荷和模拟响应，覆盖多次调用、工具结果配对、参数分片、失败重试与无工具降级，检查身份、凭据及历史隔离。

### **O10　历史、导入与展示来源（R1、R5）**
  联调依赖：原契约及相关模块实现。路径：`Backend/history_codex.py`、`Backend/history_agy.py`、`Backend/context_journal.py`、`examples/demo.mjs`、`Tests/test_history_codex.py`、`Tests/test_history_agy.py`、`Tests/test_history_claude.py`、`Tests/test_context_journal.py`。
  按真实来源读取用户输入和历史。检查演示代码的旧前缀裁剪逻辑，旧记录保持可读，新记录不得按文字猜测和删除用户内容。
  验收：test_history_codex、test_history_agy、test_history_claude、test_context_journal。用新旧混合记录、相同开头的合法用户文本、附件和重放验证，原文件字节保持不变，索引无新增内部发言。

### **O11　端到端回归夹具（A1–A5）**
  联调依赖：原契约及相关模块实现。路径：`Tests/test_orchestration_e2e.py`（新）、`Tests/orchestration_fixtures.py`（新）。
  使用独立的假运行器和临时项目记录真实发送边界、事件和接续次数，覆盖 PRD 的 A1–A5。构造两条并行会话和中途重启，提供分项字节统计。不得用固定预期回包替代待测调度器。
  验收：test_orchestration_e2e。先证明旧版可复现前缀污染和正文误触发，集成后同样输入不再复现。保留可重复执行的反例和对照结果。

## 主持人整合与验收

- [ ] **O12　引擎接入与兼容（R1–R6）**
  依赖：O01 确定后开始，共享入口由主持人独占，最终合入 O02–O10。路径：`Backend/engine.py`、`Backend/frames.py`、`Backend/steering.py`、`Backend/workflow.py`、`Tests/test_engine.py`、`Tests/test_engine_agents.py`、`Tests/test_engine_steer.py`、`Tests/test_frames.py`、`Tests/test_team_recovery.py`。
  统一初始输入、续跑、引导与内部任务来源，接通控制事件、业务状态、持久化和客户端读回。核对轮询、结束、恢复及自动启动各处旧解析入口。核查其他生成提示的调用点，按实际需要补齐入口并记录路径。
  验收：test_engine、test_frames、test_team_recovery、test_workflow、test_orchestration_e2e。跨模块验证停止、恢复、重试、重复回执和无外部 MCP 的完整闭环。所有新回合禁用正文控制。

- [ ] **O13　整体验收与交付（A1–A6）**
  依赖：O01–O12。涉及路径：`Client/`、`iOS/`、`Desktop/`、`Android/`、`tools/check.sh`、`tools/build.sh`、`tools/source-files.txt`、`docs/Multi-Model-Orchestration.md`、`docs/TeamWorkflow.md`、`docs/Orchestration-TODO.md`。
  核对现有客户端协议和原生记录，按需补齐展示与打包，更新现行说明。逐项填入 A1–A6 结果，标明原生、模拟或未运行。使用合成项目，不对真实项目执行示例中的上线操作。
  验收：MacBook 运行完整 tools/check.sh，失败修复后按项目规则重验。锁屏退出 3 时列出未跑套件并在解锁后补验。核对打包后的工作流可读；用可用设备验证原生历史、远程 Claude、跨端答复与协作。记录不可用通道和限制，不将夹具结果记为实测，不替换正式版。

## 2026-12-28 主持人整合记录

### 首批领取与交回（后续两项的最终处理见文末）

Liny 回执显示，四个 Gemini、DeepSeek 席位共交回 24 项已合入副本的修改。O07a、O09a、O09c 显示停止，无差异可并入，主持人在本副本补做。首批汇总时 O08a、O10c 标为 later，当时未收到差异。O10c 发给 O02c 的历史格式提醒未送达。回执缺少逐项开工时间、排队时长和回收明细，无法还原真实并发曲线。

主持人用 test_swarm 读取上表 29 行独占路径，整份提交合成计划。初始 29 项均就绪，四席与十一席分别立即认领 4 和 11 项。另测续领、依赖解锁、重叠排队和失败回收。没有调整真实平台并发或运行中的轮次。

### 合并后的验证范围

- A1　运行器、模拟 RPC 和本地 HTTP 夹具覆盖多行、附件、纯附件、历史与引导。Mac 提交保留首尾空白，Codex 追加文件走 mention。合成历史与旧数据只读测试已跑。Codex 原生记录实测见下文，未查看 GUI 气泡或客户端最终标题。
- A2　八类动作已接到 Backend/execution.py。用结构化调用测提问、提案、固定席位、任务池和通信，测试新正文出现旧标记时零触发。固定席位重复提交复用结果并返回 duplicate。旧式文本用例单独走无版本检查点。尚未逐通道验证每个动作的所有故障组合。
- A3　合成引擎测试覆盖重启、重复回执、并行会话、切换平台、认领与重试。另用真实本地控制桥接入引擎，实时答复不生成后续轮。隧道断线和双端抢答为本机模拟，未连真实远端。
- A4　下表按当前证据区分通道。提供商默认能力仅供协商，最终按角色与回合收窄。旧记录缺版本时继续旧流程，未知版本拒绝重新派发，新轮保持 v1。没有修改原生历史文件。
- A5　见下表。工具和资料单独计量，用户输入列不含运行规则。
- A6　临时目录打包，不安装、不替换正式版。Mac 与 iPhone 协议互通使用 iOS/Testing/interop.sh，运行中多题在 /state 和 /session 均可读，限制选项与自由输入分开。iOS Node 夹具 17 项、Desktop 手机相关 26 项通过。Android/check.sh 初跑误编译数字备份，排除同名数字副本后，草稿、恢复及互通 150 项核对通过。上述均在 MacBook 执行，未做物理手机、原生订阅或真实模型请求。

| 通道 | 结论 | 依据与限制 |
| --- | --- | --- |
| Codex | 本机原生协议已测，在线模型未验证 | 本机 0.173.0 导出 schema，并用实际 app-server 对接本地合成响应，详见下文。旧版本降级只跑了夹具 |
| Antigravity / Gemini | 降级 | 本机 agy 1.6.4 帮助列出 stream-json、会话恢复和 settings，未声明独立系统指令，借助内部 MCP 提供规则。未验真实发现、图片读取与恢复 |
| Grok | 本机命令行已测，真实账号未验证 | 12 月 29 日用真实的 0.2.93 命令行对接本地合成模型，经 `provider_cli.run` 走通三种模式的答复、资料读取、改文件、续聊、切换模式和任务中引导。问答和编辑模式都无法运行终端命令。细节见 [Provider-2.0](Provider-2.0.md)。未登录真实账号，未测其他版本。图片能力不足 |
| Claude Code | 本机合成链路已测，远端未验证 | 真实引擎、worker.pl、MCP 中枢与仿真 CLI 已走通 get_context。真实 SSH 转发、Mac mini 桌面订阅和真实模型仍缺 |
| DeepSeek | 实网未验证 | 模拟请求、工具结果、重放与接续通过 |
| 自定义 API | 有工具实网未验证，无工具降级 | OpenAI 兼容、Anthropic、Gemini 本地 HTTP 往返通过。无工具时提示自然语言或手动协作 |
| 跨端 | 协议互通已测，真机未验证 | Mac 收件箱及手机协议复用现有卡片。Desktop、Android 测试仅证明各自覆盖的协议行为，未验证所有端都能实时作答 |

### Codex 原生协议与临时包

- 在临时 CODEX_HOME 和空项目启动 codex app-server --stdio。由 codex_rpc.Session 生成线程与回合参数，测试中将 modelProvider 指向本机合成 HTTP 应答并使用只读沙箱。没有使用账户、转发凭据、调用在线模型或执行示例中的上线操作。
- 真实 thread/start、turn/start、turn/steer、thread/resume 均成功。history_codex.read 读回的四条用户输入按顺序为「推送上线吧」「只核对历史。」、首尾各两空格且段间保留空行的两段文字、空文本加一张图片。标题来源为「推送上线吧」。在这组四次 HTTP 请求中，独立测试指令各出现一次，完整团队标记、临时命令和套接字名均为零。原生 API 还带有 Codex 自身的环境和历史记录，不能以请求总长度当作 Liny 新增开销。
- 桌面、浏览器及外部服务均未配置。真实 app-server 通过打包的 MiniEngine --mcp-client 发现五个内部工具，调用 get_context 成功。该次工具返回的是合成资料。另一次在规划模式下由合成响应发起 request_user_input，真实 app-server 发出的两道题经 QuestionAdapter 转换并回包，首次 ok、重放 duplicate。下一条 HTTP 请求携带一条相同调用 ID 的 function_call_output，两题分别为甲和乙。真实手机点击和在线推理未验证。
- tools/engine.sh 输出到临时目录。用 PyInstaller 归档读取器核验 control_bridge、execution、orchestration、task_context 和 localrun 均存在。Swarm.md、TeamWorkflow.md、Multi-Model-Orchestration.md 分别为 5305、11951、12246 字节，逐字节等于源码。

### A5 合成运行器对照

单位为 UTF-8 字节。改造前取成员 O11a 同一组夹具记录。O01a 使用另一组路径和样例，未混合计算。改造后为主持人在本副本调用 Tests/orchestration_fixtures.py 的 collect_a5_baseline 所得。工具列采用声明序列化长度，远程声明尚未采到。普通轮未携带完整协作模板或操作命令。

| 场景 | 用户 | 旧前缀 | 新前缀 | 独立指令 | 工具 | 资料 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Codex 问答首轮 | 15 | 1479 | 0 | 93 | 1013 | 0 |
| Codex 问答续轮 | 24 | 1479 | 0 | 93 | 1013 | 0 |
| Codex 编辑首轮 | 15 | 2201 | 0 | 96 | 1595 | 0 |
| Claude 编辑首轮 | 15 | 1873 | 0 | 96 | — | 0 |
| Claude 编辑续轮 | 27 | 1873 | 0 | 96 | — | 0 |
| 文档规划 Claude | 30 | 1534 | 0 | 261 | — | 1633 |
| 文档成员 Codex | 30 | 1046 | 0 | 227 | 1062 | 690 |
| 文档成员 agy | 30 | 1095 | 0 | 227 | 1062 | 694 |
| 文档汇总 Claude | 30 | 3510 | 0 | 238 | — | 1634 |

两组均派发 9 次、轮询 9 次、下载 6 次、清理 9 次。Codex 普通问答固定附加量 1479 → 1106，编辑首轮 2201 → 1691。协作成员的附加量增加。此处仅比较运行器边界，未测工具按需取回资料后的完整对话成本。夹具中的 token 和缓存计数为合成值，实际计数不可得，不估算费用。

### MacBook 全检与返工

首轮全检的 test_crew_goals、test_export_source、test_frames、test_model_sources、test_session_delete 未通过。修复后 11 个相关套件共 156 项通过。新增联调用例又发现固定计划重放状态与 Mac 空白保留断言不一致，修正后 AgentClientTests 和两个 Python 套件共 78 个 Python 用例通过。中途改向的文件与图片改为独立传递，8 组共 152 项通过。

第二次全检的 test_local_steering 捕获控制桥在锁外重复读取状态文件的竞态。改为在任务锁内共享一次读取，新增断言后 5 组共 55 项通过。iOS 互通初次编译期间测试文件有修改，已重新完整运行通过。

首批合并后在当时的副本执行 `TMPDIR=/tmp LINY_E2E_STRICT=1 tools/check.sh`，退出码 0，Swift 36 组、Node 365 项、Python 1225 项全部通过，含 TranscriptTests、SidebarTests，耗时 247 秒。全检包含旧记录兼容测试。O08a、O10c 的现有旧测试通过只说明旧实现未回归，当时两项新交付均未并入。

### O08a 卡住的原因

- O08a 于 2026-12-28 02:04 停止输出，worker 进程一直存活。O10c 已在 13:25 交回，两项在同一后续轮次，因此一起等待。
- 栈采样显示主线程在停止信号的处理函数中被第二个信号打断，等待自己持有的锁。处理函数原先调用 threading.Event.set()，现改为只赋值，见 Backend/localrun.py。信号来源未查明。
- 停止按钮只写入 cancel 文件，卡死的 worker 读不到，引擎会一直轮询。经用户同意，已强制结束该进程。Liny 随后自动重派了 O08a，备份合入时重派结果尚未采用。
- [ ] 为仍占用租约但长时间无响应的 worker 增加强制回收，并让已完成成员先行合入。

### O08a、O10c 并入后的联调

- O08a 的远程白名单与引擎请求不一致，会拒绝 runtime.provider 和 summarizer 角色。现已按 orchestration.py 对齐，worker.pl 同步更新。
- 引擎此前要求 Claude 调用 get_context，却没有为它开通内部工具。现在新回合在三种模式下都经 mcp_hub 和现有隧道提供内部工具，按角色裁剪，与桌面、浏览器开关无关。升级前已派发的回合不会中途获得工具。
- 能调用 get_context 时，资料不再随消息重复发送，也不受 64 条上限影响。远端不支持时仍随请求发送。Liny 自动续跑没有用户正文，续跑原因以带来源的资料块发送。
- O10c 把分工移出用户发言后，旧格式交接会丢失分工。现以 role=internal、source=assignment 单独列出，并继续不带旧附件名。test_history_store 的格式断言已随之更新。
- 并入后在 MacBook 临时副本重跑 `TMPDIR=/tmp LINY_E2E_STRICT=1 tools/check.sh`，退出码 0，Swift 36 组、Node 365 项、Python 1248 项通过，耗时 297 秒。运行前剔除了另一会话尚未登记的 `Desktop/lib/prompt-templates.cjs`，保留它时 test_export_source 会失败。O12、O13 仍待真实通道核验，暂不勾选。

### 12 月 28 日后续交回与冲突处理

| 子项 | 成员自报 | 主持人核对与处理 |
| --- | --- | --- |
| O08a | 远程传输、MCP 和引导 56 项通过，使用本地仿真 CLI | 重派的 5 个文件全部冲突，自动合并为零。逐个核对原始交付和上次手工并入的版本，保留与引擎相容的 v1 和旧任务迁移。补入只读模式校验、首轮及追加帧白名单、内部工具缺少端点与非法调用用例。相同消息 ID 换内容由远端 control.pl 在收件箱锁内拒绝，换客户端重连仍有效。 |
| O10c | 日志与 Claude 历史 30 项通过，另报旧交接断言失败 | 初始副本的 4 个文件与成员交付逐字节一致，无需重复合入。通知 O02c 的留言投递失败。此前已修改旧断言，当前测试核实分工独立于用户正文。继续修复 Claude 历史与标题、会话引用、目标反馈、成员转发和 DeepSeek 咨询回放的来源识别。 |

- 未采用重派版将旧 worker 重新编号为 1、新 worker 编为 2 的协议，也未将引用资料放进系统指令。保留按需调用 get_context 与无工具时的独立资料块。未引入重派版另设的 macbook_exec 开关与 require_* 参数，继续由引擎按已有工具配置授权，由 strict 处理必要能力。旧记录缺少来源时保留原文，因此历史上已经拼进去的前缀仍可能显示。读取历史不改写原始文件。
- 主持人执行 `node --check examples/demo.mjs` 通过。用 `TMPDIR=/tmp LINY_E2E_STRICT=1 tools/check.sh` 选择远程链路、历史、上下文、协作与模拟 API 等 19 组共 351 项通过。再次复核 test_transport_remote、test_remote_mcp、test_remote_steer、test_history_claude、test_context_journal、test_history_store 和 test_discover_claude，7 组 122 项通过。两组检查有重叠，不累加。
- O08a、O10c 保留已有开发勾选。本轮使用合成项目和本地 worker，不含真实 SSH、Mac mini 桌面订阅、在线推理或手机端作答。O12、O13 与无响应任务回收仍保留未勾选状态。

#### 本轮完整副本全检

- 在当前 MacBook 副本执行 `TMPDIR=/tmp LINY_E2E_STRICT=1 tools/check.sh`，退出码 0，耗时 266 秒。Swift 37 组、Node 365 项、Python 1259 项全部通过。TranscriptTests 和 SidebarTests 分别实际运行 51 秒和 5 秒。保留 Desktop/lib/prompt-templates.cjs，源码清单检查和 PromptTemplateTests 均通过。
- 全检中 O08a 对应 60 项（远程传输 34、MCP 15、引导 11），O10c 对应 32 项（Claude 历史 13、上下文日志 19）。另有历史存储 25 项及 Claude 标题发现 5 项。上述用例已计入全检。
- 原项目在本轮副本建立后新增了 Claude 分支会话用例。另在临时副本用本次后端和更新后的 test_branch_context 跑通 3 项，包括按截止轮次只取一次快照、工具不可用时保留来源与用户原文。该补测不计入上面的全检数字，未覆盖原项目的并行编辑。
