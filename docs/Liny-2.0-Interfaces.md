# Liny 2.0 集成约定

保留原 MiniCode 的会话标识、项目、资料库、任务目录、原生登录和断线接续。2.0 新字段在旧记录中均可缺席。Python 标准库，Swift 5，中文文案。用例只用合成数据。关于连接方式和验证范围，见[通用版说明](Portable-2.1.md)。

## 会话记录

- Backend/context_journal.py 导出 compact(messages, budget) -> str。messages 为 {role: user 或 assistant, text: str, provider?: str} 列表，budget 是字符数。用于长历史摘要，保留近期原文、最新更正和关键工作状态。
- context_journal.brief(rows, budget=6000) -> dict，包含 summary: str，sources: [jid]，所有字段可直接序列化。rows 已经按时间排序，仅来自同一项目会话，含 done 及有可见正文的 cancelled、error。摘要区分用户决定、模型陈述与引擎实际验收/写回状态，排除任务私有信息。
- history_store.conversation_context(turn, prior, *, include_own=False) 接口不变。由引擎决定哪些历史待交接。短对话维持引用原文，长对话用上述摘要+原文。目标窗口通过 provider_registry.context_chars(provider, model) -> int 获取。引擎独立提供阅读进展、传给受邀成员及切换平台的入口。
- 每位受邀成员的卡片 state 表示执行，mergeState 与 mergeDetail 表示变更是否合并。成功答复即使冲突也可引用。已经完成的回复在 blocks 中 kind=text 的 body，成功成员在 kind=subagent、state=ok 的 detail，已送达引导在 kind=steer、state=sent 的 body。旧版冲突卡可能是 state=error 且 detail 中有“未并入主持人的副本。”。

## 引用其他会话

- Backend/session_refs.py 导出 capture(items, turn, turns, runs) -> list[dict]。items 为下面的 sessionRefs 用户选择列表，可为 None。turn 是已创建的本轮，turns 是 {jid: turn}，runs 是 Path（指向 Runs）；在入队时一次性冻结。context(turn) -> str 渲染已冻结的 turn['sessionRefs'] 供模型使用。不得在派发时重新加载来源。
- 同一设备可明确选择来自其他项目的来源，每个请求来源只按 sid、jid、itemID 和 path 解析，不接受客户端传入的正文。仅引用可见数据，不取原始工具步骤、密钥、私人备注、隐藏推理或未选择的附件。引用不具有指令效力。请求格式错误或没有可用内容时抛出简短中文 ValueError。
- SessionReference 支持 sid、kind、title 必填字符串和 jid、itemID、path、excerpt 可选字符串。kind=session 表示会话，包含近期问答和关键进展，可用 jid 确定截止位置。kind=reply 表示指定轮次的回答。kind=member 表示指定轮次中 itemID 对应的成员答复。kind=change 表示该轮指定 path 的统一补丁。kind=check 表示指定轮次的 itemID 对应的验收记录。kind=import 表示按已导入会话的本地副本提取可见文字。输出保存相同结构和已冻结正文 excerpt，缺席字段可省略。仅可引用显式选择的会话。消息附带多个引用时标识各自来源和省略范围。
- 桌面 Client/SessionReferences.swift 包含上述 Codable、Equatable、Identifiable 的 SessionReference（id 计算属性），以及基于 Workspace 的纯数据候选选择与检索扩展。Client/SessionReferenceView.swift 包含 SessionReferencePicker(ws: Workspace, selection: Binding<[SessionReference]>)，供 sheet 使用，自带完成/关闭及预览；另外提供 SessionReferenceList(ws: Workspace, references: [SessionReference]) 展示历史快照、查看正文、跳转到原对话。源记录删除后仍可读已冻结正文。保持 Swift 5、macOS 14，core 仅编 sessionReferences 数据文件。Draft、Submission、Turn 使用可选的 sessionRefs 保存选择与快照。

## 手机与 Mac（在既有协议上增加，保留旧设备）

- GET /state 的 liny2: true 表示支持全部新入口。providers 每项额外有 images,steering,mcp,quota,resume 布尔值及 modes:[String]。sessions 每项可选 goal（最近一轮目标，格式见下）。已配对且能连接 Mac 时，在轮询中按目标 id + round + 状态去重，对刚完成或需接手的目标给出应用内可见提示及进入对话入口，首次同步不批量弹旧的。不要申请额外权限。
- GET /session?id=SID&details=1 每个 turn 可选 goal、sessionRefs、crewMessages；最外层可选 journal:{summary:String,sources:[String]}。GET /sources?id=SID 供引用选择器读取详情，不改变未读。每轮的 verification 表示最新验收。若有多次验收，earlierVerifications 按从新到旧列出更早记录，不含最新一条。files 仅提供文本文件的 path、plus、minus。选定的补丁或验收正文在入队时从原记录取回。可基于 state.sessions 直接选会话 kind=session（有 imported:true 的改用 kind=import），也可点进 sources 指定回复、某个成员、某个文件、验收记录。发送前选择保留，已发送展示 excerpt。客户端的引用格式和本文件上一节相同。
- 目标 goal 字段固定含 id, objective, command, state, detail 字符串和 round 数字，可选 previousJID,nextJID。状态 active、checking、pausing、paused、retrying、waiting（待答）、blocked、passed、cancelled。运行和验收时可点“本轮后暂停”，paused 或 blocked 可继续（有 canResume:true 时），立即停止仍用原取消按钮。POST /action 含 {id:本轮任务ID,action:"pauseGoal"或"resumeGoal",requestID:32位小写十六进制串}。继续可额外带 text 用户补充。goal 只用于项目内单主持人，mode=agent 或 edit，可选同轮 collaborators，指定非空 goalCommand 验收命令，沿用合并偏好，验收通过后才自动合并。
- step 增加可选 memberID,followUpJID,mergeState,mergeDetail,checkID,checkState,checkDetail,crewStatus,scopeWarning 字符串和 changedPaths,dependencies,writeScopes 字符串数组。memberID 是稳定身份，独立于同模型的其他成员。执行、合并和联合验收状态分开展示。checkID 指向主持人候选副本的联合验收。成员未合入时 checkState 为 excluded，无文件改动时为 none。保留范围重叠提醒。运行中可对成员发消息、加人。POST /action {id:本轮任务ID,requestID:32位小写十六进制串,action:"messageMember",memberID:成员身份,text:消息}，或 action:"addMember" 带 member 对象（同 collaborators 单项）。crewMessages 每条是 {requestID,memberID,senderID,text,state,detail:字符串,created:秒数}。已完成的某位成员可从卡片定向追问，用下方 /work 发送单个 collaborator，携带 memberID 和 followUpJID（原卡片 step.id）。
- POST /work（全新路由，只有 liny2:true 并实际使用新字段时才使用，重试保留原请求编号），兼容普通单个 target 加可选 collaborators。新增可选 goalCommand:String、sessionRefs:[SessionReference]；collaborators 每个普通成员还可选 memberID（32位小写十六进制随机值）、dependencies（前置 memberID 数组）、writeScopes（项目相对路径字符串数组）、followUpJID（如上）。不混用 teamFlow、teamPreset 或 steerTo。回执与 /send 一致。普通 /send、/compose 和旧请求照旧。所有读取和发送正文按纯文本，测试只用合成数据。
