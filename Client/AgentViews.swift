import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The composer, sidebar and quota bar share the original artwork.
struct AgentLogo: View {
    let id: String
    let size: CGFloat
    var gemini = false

    var name: String {
        if id == "codex" { return "Codex" }
        if id == "agy" && gemini { return "Gemini" }
        return AgentInfo.short(id)
    }

    private var artwork: NSImage? {
        // Native menu buttons size their label from NSImage, ignoring the SwiftUI frame.
        // Resize a copy so the other views can still use the shared image at their own sizes.
        guard let image = NSImage(named: "Quota\(name)")?.copy() as? NSImage,
              image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = size / max(image.size.width, image.size.height)
        image.size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        image.isTemplate = id == "grok"
        return image
    }

    var body: some View {
        if let image = artwork {
            Image(nsImage: image)
                .renderingMode(id == "grok" ? .template : .original)
                .resizable().interpolation(.high).scaledToFit()
                .frame(width: size, height: size)
                .foregroundStyle(Ink.text).accessibilityHidden(true)
        } else {
            AgentGlyph(id: id, size: size - 3)
        }
    }
}

struct AgentGlyph: View {
    let id: String
    var size: CGFloat = 17
    var symbol: String {
        switch id {
        case "claude": return "sun.max.fill"
        case "codex": return "chevron.left.forwardslash.chevron.right"
        case "agy": return "sparkles"
        case "grok": return "circle.lefthalf.filled"
        case "deepseek": return "water.waves"
        default: return AgentCapabilities.lookup(id).userAPI ? "server.rack" : "person.crop.square"
        }
    }
    var tint: Color {
        switch id {
        case "claude": return Ink.accent
        case "codex": return Ink.paint(0x13765C, 0x6CD5AC)
        case "agy": return Ink.paint(0x3D61BA, 0x8EAEFF)
        case "deepseek": return Ink.paint(0x376DE9, 0x83A7FF)
        default: return Ink.text
        }
    }
    var body: some View {
        Image(systemName: symbol).font(.system(size: size * 0.86, weight: .semibold))
            .foregroundStyle(tint).frame(width: size + 3, height: size + 3)
            .accessibilityHidden(true)
    }
}

struct AgentChooser: View {
    @EnvironmentObject var ws: Workspace

    var body: some View {
        let sid = ws.library.selected
        let options = ws.options
        let agents = ws.agents
        let bots = ws.enabledBots
        let current = agents.first { $0.id == options.agent }
        let selection = current.map { agent in
            let name = ws.bot(options).map { $0.name + " · " + agent.title } ?? agent.title
            return name + " · " + status(agent)
        }
        Menu {
            ForEach(agents) { agent in
                let picked = options.agent == agent.id && options.botID == nil
                Button {
                    guard ws.library.selected == sid else { return }
                    ws.chooseAgent(agent.id)
                } label: {
                    Label(
                        agent.title + " · " + status(agent),
                        systemImage: picked ? "checkmark" : agent.capabilities.transport == "api" ? "server.rack" : agent.host == "远程 Mac" ? "network" : "desktopcomputer")
                }
                .accessibilityAddTraits(picked ? .isSelected : [])
            }
            if !bots.isEmpty {
                Divider()
                ForEach(bots) { b in
                    let picked = options.botID == b.id
                    Button {
                        guard ws.library.selected == sid else { return }
                        ws.chooseBotInCurrentConversation(b.id)
                    } label: {
                        Label(
                            b.name + " · " + AgentInfo.short(b.options.agent) + " · " + b.options.mode.title,
                            systemImage: picked ? "checkmark" : "person.crop.square")
                    }
                    .accessibilityAddTraits(picked ? .isSelected : [])
                }
            }
            if !agents.isEmpty {
                Divider()
                Button("多人协作…") { if ws.library.selected == sid { ws.prepareTeam() } }
            }
            Button(agents.isEmpty ? "启用智能体或添加模型 API…" : "管理智能体…") { ws.settingsPage = .agents }
            Button("管理 Bot…") { ws.settingsPage = .bots }
        } label: {
            ViewThatFits(in: .horizontal) {
                chooserLabel(maxWidth: 95, showTitle: true)
                chooserLabel(maxWidth: 56, showTitle: true)
                chooserLabel(maxWidth: 0, showTitle: false)
            }
            .font(.system(size: 12.5, weight: .medium)).frame(height: 28).padding(.horizontal, 4)
        }.menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize(horizontal: false, vertical: true)
            .tint(nil).accessibilityLabel(current == nil ? "选择智能体" : "切换智能体或 Bot")
            .accessibilityValue(selection ?? ws.disabledMessage(options.agent))
            .accessibilityIdentifier("agentChooser")
            .help(selection.map { $0 + "\n切换智能体或 Bot，在当前对话中继续聊天" } ?? ws.disabledMessage(options.agent))
    }

    private func status(_ agent: AgentInfo) -> String {
        if ws.isChecking(agent.id) { return "检查中" }
        if agent.available { return agent.host }
        if agent.host == "待设置" { return "待设置" }
        if agent.capabilities.userAPI { return "配置有误" }
        if agent.authState == "missing" || agent.authState == "signedOut" {
            return agent.loginLabel ?? "待连接"
        }
        return "待连接"
    }

    private func chooserLabel(maxWidth: CGFloat, showTitle: Bool) -> some View {
        HStack(spacing: 5) {
            if ws.isEnabled(ws.options.agent) {
                AgentLogo(id: ws.options.agent, size: 16)
                if showTitle {
                    Text(ws.bot(ws.options)?.name ?? AgentInfo.short(ws.options.agent))
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: maxWidth, alignment: .leading)
                }
            } else if showTitle {
                Text("选择智能体").lineLimit(1)
            } else {
                Image(systemName: "cpu").frame(width: 16, height: 16)
            }
        }.fixedSize(horizontal: true, vertical: false)
    }
}

extension Workspace {
    func chooseBotInCurrentConversation(_ id: String) {
        guard let bot = enabledBots.first(where: { $0.id == id }) else { return }
        let previous = options
        if previous.botID == nil {
            var preferences = library.agentPreferences ?? [:]
            preferences[previous.agent] = previous
            library.agentPreferences = preferences
        }
        // Keep the session's access choice even when the Bot was saved in another conversation.
        var next = botOptions(bot)
        next.codexAccess = previous.codexAccess ?? library.defaults.codexAccess
        options = next
        focusID += 1
    }

    func isChecking(_ id: String) -> Bool {
        isEnabled(id) && source(id) == nil && (id == "claude" ? checking : agentChecks.contains(id) || localAgents[id] == nil)
    }
}

private struct CapabilityButton: View {
    let agent: AgentInfo
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Label("能力", systemImage: "info.circle")
                .labelStyle(.titleAndIcon).font(.system(size: 12))
        }
        .buttonStyle(.link)
        .accessibilityLabel("查看" + agent.title + "的能力")
        .accessibilityIdentifier("agentCapabilities." + agent.id)
        .popover(isPresented: $showing) { details }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(Ink.muted)
            Text(value).foregroundStyle(Ink.text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var details: some View {
        let cap = agent.capabilities
        let modes = cap.modes.compactMap { Mode(rawValue: $0)?.title }
        let offered = Set(agent.models.flatMap(\.efforts))
        let levels = cap.efforts.filter { agent.models.isEmpty || offered.contains($0) }
        let location = cap.host
        return VStack(alignment: .leading, spacing: 12) {
            Text(agent.title).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                row("执行位置", location)
                row("工作模式", modes.joined(separator: "、"))
                row("图片输入", cap.images ? "支持" : "不支持")
                row("思考强度", levels.isEmpty ? "自动" : levels.map(Options.strength).joined(separator: "、"))
                row("项目工具", cap.tools ? "支持" : "不支持")
                row("MCP 服务", cap.mcp ? "开发模式可用" : "不支持")
                row("续聊", cap.resume ? "支持" : "不支持")
                row("任务中引导", cap.steering ? "支持" : "不支持")
                row("用量统计", cap.usage ? "支持" : "不支持")
                row("额度查询", cap.quota ? "支持" : "不支持")
            }.font(.system(size: 12.5))
            Text("图片和思考强度的可用选项取决于所选模型和账号。")
                .font(.system(size: 11.5)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
        }.padding(16).frame(width: 337, alignment: .leading)
    }
}

struct AgentSettings: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) var dismiss
    let showBots: Bool
    @State private var editing: BotProfile?
    @State private var showHost = false
    @State private var addingAPI = false
    @State private var editAPI: ModelSource?

    var body: some View {
        Group {
            if showBots { botList } else { accounts }
        }
        .sheet(item: $editing) { b in BotEditor(editor: b).environmentObject(ws) }
        .sheet(isPresented: $showHost) { ClaudeHostEditor(target: ws.library.claudeTarget).environmentObject(ws) }
        .sheet(isPresented: $addingAPI) { ModelSourceEditor().environmentObject(ws) }
        .sheet(item: $editAPI) { source in ModelSourceEditor(original: source).environmentObject(ws) }
    }

    @State private var key = ""
    @State private var replacing = false

    private var accounts: some View {
        let hasAgents = !ws.enabledIDs.isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("官方客户端")
                    .font(.system(size: 19, weight: .semibold)).monospacedDigit()
                Spacer()
                Button { ws.connect() } label: {
                    Label("刷新连接", systemImage: "arrow.clockwise")
                }.buttonStyle(SoftStyle()).disabled(!hasAgents).opacity(hasAgents ? 1 : 0.5)
                Button { addingAPI = true } label: {
                    Label("添加模型 API", systemImage: "plus")
                }.buttonStyle(SolidStyle()).accessibilityIdentifier("addModelSource")
            }
            Text(
                !hasAgents
                    ? "尚未启用智能体。打开右侧开关或添加模型 API，即可开始对话。"
                    : "通过官方命令行检查登录状态。停用后不再查询该账号，原有对话和设置会保留。"
            )
                .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.top, 6).padding(.bottom, 12)
            ForEach(AgentInfo.ids.filter { AgentCapabilities.lookup($0).transport != "api" }, id: \.self) { id in
                DividerLine()
                accountRow(ws.info(id))
                if id == "codex", ws.isEnabled(id) { CodexAccountCenter() }
            }
            HStack {
                Text("模型 API").font(.system(size: 17, weight: .semibold))
                Spacer()
                Text("密钥仅保存在本机").font(.system(size: 12)).foregroundStyle(Ink.muted)
            }.padding(.top, 16).padding(.bottom, 9)
            ForEach(AgentInfo.ids.filter { AgentCapabilities.lookup($0).transport == "api" }, id: \.self) { id in
                DividerLine()
                accountRow(ws.info(id))
                if id == "deepseek" { Group { keyEditor }.padding(.bottom, 10) }
            }
        }.onAppear {
            if !ws.isEnabled("deepseek") && ws.booted {
                ws.loadDeepSeekKey()
            }
        }
    }

    private func accountRow(_ agent: AgentInfo) -> some View {
        let enabled = ws.isEnabled(agent.id)
        let selected = ws.options.agent == agent.id && ws.options.botID == nil
        let checking = ws.isChecking(agent.id)
        return HStack(spacing: 12) {
            AgentGlyph(id: agent.id, size: 23).opacity(enabled ? 1 : 0.55)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(agent.title).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        .help(agent.title).layoutPriority(1)
                    if checking {
                        Waiting(size: 10)
                    } else if enabled {
                        StatusDot(color: agent.capabilities.userAPI && agent.available ? Ink.hint : agent.available && agent.authState != "unknown" ? Ink.green : Ink.amber)
                        if let label = agent.loginLabel {
                            Text(label).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                                .foregroundStyle(agent.authState == "official" ? Ink.green : Ink.muted)
                        }
                    }
                    Text(agent.host).foregroundStyle(Ink.muted).font(.system(size: 12)).fixedSize()
                    CapabilityButton(agent: agent)
                    if !agent.version.isEmpty {
                        Text(agent.version).font(.system(size: 11.5)).foregroundStyle(Ink.hint)
                            .lineLimit(1).truncationMode(.middle).help(agent.version)
                    }
                }
                Text(checking ? "正在检查连接和模型…"
                     : agent.available ? agent.message + "  ·  \(agent.models.count) 个模型" : agent.message)
                    .font(.system(size: 12)).foregroundStyle(!enabled || checking || agent.available ? Ink.muted : Ink.amber)
                .lineLimit(2).textSelection(.enabled).help(agent.message)
            }
            Spacer(minLength: 6)
            if agent.id == "claude" {
                Button("执行位置") { showHost = true }.buttonStyle(SoftStyle()).accessibilityIdentifier("claudeLocation")
            }
            if let source = ws.source(agent.id) {
                Button("编辑") { editAPI = source }.buttonStyle(SoftStyle()).accessibilityIdentifier("editModelSource." + source.id)
            }
            if enabled {
                if !agent.available && !checking && agent.id == "grok" {
                    Button("复制登录命令") { ws.copy("grok login --oauth") }.buttonStyle(SoftStyle())
                }
                if agent.id != "deepseek" || ws.hasDeepSeekKey {
                    Button(selected ? "已选择" : "使用") {
                        ws.chooseAgent(agent.id)
                        dismiss()
                    }.buttonStyle(SoftStyle())
                        .accessibilityLabel((selected ? "已选择 " : "使用 ") + agent.title)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("chooseAgent." + agent.id)
                }
            }
            Toggle(agent.title, isOn: Binding(get: { ws.isEnabled(agent.id) }, set: { ws.setEnabled(agent.id, $0) }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .accessibilityLabel("启用 " + agent.title).accessibilityIdentifier("agentSwitch." + agent.id)
        }.frame(minHeight: 57)
    }

    @ViewBuilder private var keyEditor: some View {
        let saved = ws.hasDeepSeekKey
        HStack(spacing: 10) {
            if saved && !replacing {
                Label("API Key 已保存到本机文件", systemImage: "key.fill")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .help("密钥以明文保存在当前用户的 MiniCode/Credentials/deepseek.key 中。")
                Spacer()
                Button("更换") { replacing = true }.buttonStyle(SoftStyle())
                Button("删除密钥") { ws.updateDeepSeekKey("") }.buttonStyle(SoftStyle())
            } else {
                SecureField("粘贴 DeepSeek API Key", text: $key)
                    .textFieldStyle(.roundedBorder).controlSize(.large).onSubmit(saveKey)
                    .accessibilityIdentifier("deepseekKey")
                if saved {
                    Button("取消") { replacing = false; key = "" }.buttonStyle(SoftStyle())
                }
                Button(ws.isEnabled("deepseek") ? "保存" : "保存并启用", action: saveKey)
                    .buttonStyle(SolidStyle()).disabled(key.trimmed.isEmpty).opacity(key.trimmed.isEmpty ? 0.5 : 1)
            }
        }.padding(.leading, 38).padding(.trailing, 2).disabled(ws.migratingDeepSeekKey)
        if !saved && key.isEmpty {
            HStack(spacing: 8) {
                Button(ws.migratingDeepSeekKey ? "正在迁移…" : "从钥匙串迁移") {
                    Task { await ws.migrateDeepSeekKey() }
                }
                .buttonStyle(.plain).foregroundStyle(Ink.accent).disabled(ws.migratingDeepSeekKey)
                .accessibilityIdentifier("migrateDeepSeekKey")
                Text("密钥以明文保存在本机，仅当前用户可读写。")
                    .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }.font(.system(size: 12)).padding(.leading, 38)
        }
        if let issue = ws.deepSeekKeyError {
            Text(issue).font(.system(size: 12)).foregroundStyle(Ink.amber).padding(.leading, 38)
        }
    }

    private func saveKey() {
        guard !key.trimmed.isEmpty else { return }
        ws.updateDeepSeekKey(key)
        if ws.deepSeekKeyError == nil {
            key = ""
            replacing = false
        }
    }

    private var botList: some View {
        let enabled = ws.enabledIDs
        let current = ws.options.agent
        let initialAgent = [current, ws.library.defaults.agent].first(where: enabled.contains) ?? enabled.first
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("我的 Bot").font(.system(size: 19, weight: .semibold))
                Spacer()
                Button {
                    if let id = initialAgent { editing = BotProfile(options: ws.preset(id)) }
                } label: {
                    Label("新建 Bot", systemImage: "plus")
                }.buttonStyle(SolidStyle()).disabled(initialAgent == nil).opacity(initialAgent == nil ? 0.5 : 1)
            }
            Text("保存常用分工和长期备注。打开 Bot 继续当前项目的上次对话，也可以新开一条。")
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
            if enabled.isEmpty {
                Label("请先在「模型与智能体」中启用一个智能体，再创建或使用 Bot。", systemImage: "cpu")
                    .font(.system(size: 13)).foregroundStyle(Ink.muted).padding(.top, 12)
            } else if ws.bots.isEmpty {
                Label("点「新建 Bot」，保存常用的模型、职责和长期备注。", systemImage: "person.crop.square")
                    .font(.system(size: 13)).foregroundStyle(Ink.muted).padding(.top, 12)
            }
            ForEach(ws.bots) { bot in
                DividerLine().padding(.top, 5)
                HStack(spacing: 13) {
                    AgentGlyph(id: bot.options.agent, size: 21)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(bot.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                                .truncationMode(.middle).help(bot.name)
                            Text(AgentInfo.short(bot.options.agent) + " · " + bot.options.mode.title)
                                .foregroundStyle(Ink.muted).lineLimit(1)
                        }
                        Text(bot.instruction.isEmpty ? ws.modelName(bot.options) : bot.instruction).font(
                            .system(size: 12)
                        ).lineLimit(2).foregroundStyle(Ink.muted)
                    }
                    Spacer(minLength: 6)
                    if ws.isEnabled(bot.options.agent) {
                        Button("对话") { ws.startBot(bot) }.buttonStyle(SoftStyle())
                            .accessibilityLabel("与" + bot.name + "对话")
                    } else {
                        Text("智能体已停用").font(.system(size: 12)).foregroundStyle(Ink.muted)
                    }
                    IconAction("square.and.pencil", "编辑 " + bot.name) { editing = bot }
                    Menu {
                        Button("新对话") { ws.startBot(bot, new: true) }.disabled(!ws.isEnabled(bot.options.agent))
                        Button("创建副本") {
                            var copy = bot
                            copy.id = Identity.new()
                            copy.name += " 副本"
                            editing = copy
                        }
                        Divider()
                        Button("移除 Bot，保留对话", role: .destructive) { ws.removeBot(bot.id) }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 23, height: 23)
                    }.compactMenu().accessibilityLabel(bot.name + "的更多操作")
                }.frame(minHeight: 57)
            }
        }
    }
}

private struct BotEditor: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) var dismiss
    @State var editor: BotProfile
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(ws.bots.contains(where: { $0.id == editor.id }) ? "编辑 Bot" : "新建 Bot").font(
                    .system(size: 18, weight: .semibold))
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button("保存") {
                    ws.saveBot(editor)
                    dismiss()
                }.buttonStyle(SolidStyle()).keyboardShortcut("s", modifiers: .command)
                    .disabled(editor.name.trimmed.isEmpty).opacity(editor.name.trimmed.isEmpty ? 0.45 : 1)
            }
            TextField("Bot 名称", text: $editor.name).textFieldStyle(.roundedBorder).controlSize(.large)
            AgentOptionsForm(options: $editor.options)
            botText("职责与工作方式", binding: $editor.instruction, height: 90)
            botText("长期备注", binding: $editor.memory, height: 63)
            Text("长期备注会随这个 Bot 的每轮任务发送给所选智能体，可随时修改。").font(.system(size: 11.5)).foregroundStyle(Ink.muted)
        }.padding(24).frame(width: 550).background(Ink.canvas)
    }
    private func botText(_ title: String, binding: Binding<String>, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).fontWeight(.medium)
            TextEditor(text: binding).font(.system(size: 13)).scrollContentBackground(.hidden).padding(6).frame(
                height: height
            )
            .background(Ink.input, in: RoundedRectangle(cornerRadius: 8)).overlay(
                RoundedRectangle(cornerRadius: 8).stroke(Ink.rim)
            )
            .accessibilityLabel(title)
        }
    }
}

struct AgentOptionsForm: View {
    @EnvironmentObject var ws: Workspace
    @Binding var options: Options
    @State private var searchingModels = false
    private func selectModel(_ id: String) {
        var next = options
        next.model = id
        next.effort = ws.effort(for: next)
        options = next
    }

    var body: some View {
        let agent = ws.accountInfo(options)
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Picker(
                    "智能体",
                    selection: Binding(get: { options.agent }, set: { options = ws.preset($0, previous: options) })
                ) {
                    if !ws.isEnabled(options.agent) {
                        Text(AgentInfo.short(options.agent) + "（已停用）").tag(options.agent).disabled(true)
                    }
                    ForEach(ws.agents) { a in Text(a.title).tag(a.id) }
                }.frame(maxWidth: .infinity)
                Picker("模式", selection: $options.mode) {
                    ForEach(AgentInfo.modes(options.agent), id: \.self) { m in Text(m.title).tag(m) }
                }.frame(width: 155)
            }
            HStack {
                Picker("模型", selection: Binding(get: { options.model }, set: selectModel)) {
                    Text(options.agent == "claude" ? ws.catalog.defaultTitle : agent.autoTitle).tag(
                        "")
                    ForEach(agent.menuModels(selected: options.model)) { model in
                        Text(model.menuTitle(for: agent)).tag(model.id)
                    }
                    if !options.model.isEmpty
                        && !agent.models.contains(where: { $0.id == options.model })
                    {
                        Text(options.model).tag(options.model)
                    }
                    if options.agent == "claude", !ws.library.customModel.trimmed.isEmpty,
                        ws.library.customModel.trimmed != options.model,
                        ws.catalog.choice(ws.library.customModel.trimmed) == nil
                    {
                        Text(ws.library.customModel.trimmed).tag(ws.library.customModel.trimmed)
                    }
                }.frame(maxWidth: .infinity)
                if agent.hasLargeDirectory {
                    IconAction("magnifyingglass", "搜索全部 \(agent.models.count) 个模型") { searchingModels = true }
                        .sheet(isPresented: $searchingModels) {
                            ModelSearchSheet(agent: agent, selected: options.model) { selectModel($0) }
                        }
                }
                if options.agent == "codex" { CodexAccountPicker(choice: $options.codexAccount) }
                if ws.offersCodexFast(options) {
                    CodexSpeedButton(choice: $options.codexFast)
                }
                Picker("思考", selection: Binding(get: { ws.effort(for: options) }, set: { options.effort = $0 })) {
                    ForEach(ws.levels(options), id: \.self) { e in Text(Options.strength(e)).tag(e) }
                }.frame(width: 155)
            }
            if options.mode != .ask {
                Toggle("自动合并无冲突修改", isOn: $options.auto).toggleStyle(.checkbox)
            }
        }
    }
}

struct PhonePane: View {
    @ObservedObject var phone: PhoneLink
    @EnvironmentObject var ws: Workspace
    @State private var editing = false
    private var qr: NSImage? {
        guard !phone.link.isEmpty else { return nil }
        let code = CIFilter.qrCodeGenerator()
        code.message = Data(phone.link.utf8)
        code.correctionLevel = "M"
        guard let output = code.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
            let image = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: 194, height: 194))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 9) {
                Text("手机控制").font(.system(size: 19, weight: .semibold))
                StatusDot(color: phone.online ? Ink.green : Ink.hint)
                Text(phone.label).font(.system(size: 12)).foregroundStyle(Ink.muted)
                Spacer()
                if phone.config != nil {
                    if !editing {
                        Button("更改连接") { editing = true }.buttonStyle(SoftStyle())
                    }
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { phone.enabled },
                            set: { value in
                                if phone.setEnabled(value), phone.enabled { phone.issueCode() }
                            })
                    )
                    .labelsHidden().toggleStyle(.switch).accessibilityLabel("允许手机连接")
                }
            }
            if !phone.issue.isEmpty {
                HStack {
                    Text(phone.issue).foregroundStyle(Ink.amber)
                    Spacer()
                    if phone.enabled { Button("重连") { phone.resume() }.buttonStyle(SoftStyle()) }
                }
            }
            if phone.config == nil || editing {
                PhoneConnectionEditor(phone: phone) { editing = false }
            } else {
                HStack(spacing: 8) {
                    Label(phone.direct ? "局域网直连" : "自托管中继", systemImage: phone.direct ? "wifi" : "network")
                        .font(.system(size: 13, weight: .medium))
                    Text(phone.address).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted)
                        .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("复制地址") { ws.copy(phone.address) }.buttonStyle(.link)
                }
            }
            if phone.enabled && !editing {
                HStack(alignment: .center, spacing: 24) {
                    if let qr {
                        Image(nsImage: qr).interpolation(.none).resizable().frame(width: 194, height: 194).padding(18)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Ink.rim))
                            .accessibilityLabel("手机配对二维码")
                    }
                    VStack(alignment: .leading, spacing: 13) {
                        Text(phone.link.isEmpty
                             ? (phone.devices.isEmpty ? "配对手机" : "已配对，可在手机继续")
                                : (phone.direct ? "用手机上的 Liny 扫码" : "用手机相机或 Liny 扫码")
                        )
                            .font(.system(size: 16, weight: .semibold))
                        Text(phone.direct
                                ? "让手机和这台 Mac 连接同一网络，保持 Mac 唤醒并运行 Liny。若找不到主机，可把地址改为 Mac 的局域网 IP。"
                             : "可在能访问中继的网络上使用 Liny 或网页版。请保持 Mac 唤醒、联网并运行 Liny。")
                            .font(.system(size: 13)).lineSpacing(4).foregroundStyle(Ink.muted).fixedSize(
                                horizontal: false, vertical: true)
                        HStack {
                            if !phone.link.isEmpty {
                                Button("复制配对链接") { ws.copy(phone.link) }.buttonStyle(SoftStyle())
                                Button("换一张码") { phone.issueCode() }.buttonStyle(SoftStyle())
                            } else {
                                Button("配对新手机") { phone.issueCode() }.buttonStyle(SoftStyle())
                            }
                        }
                        if !phone.link.isEmpty {
                            Text("二维码只用一次，关闭本页即作废。请勿转发。").font(.system(size: 11.5)).foregroundStyle(Ink.hint)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                if !phone.devices.isEmpty {
                    DividerLine()
                    ForEach(phone.devices) { device in
                        HStack(spacing: 10) {
                            Image(systemName: "iphone").font(.system(size: 18))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.name).fontWeight(.medium)
                                HStack(spacing: 12) {
                                    Text(
                                        Date(timeIntervalSince1970: device.added).formatted(
                                            date: .abbreviated, time: .shortened) + " 配对"
                                    )
                                    if let last = phone.lastSeen[device.id] {
                                        Text("最近请求 " + last.formatted(date: .abbreviated, time: .standard))
                                            .accessibilityIdentifier("phone.lastSeen")
                                    }
                                }.foregroundStyle(Ink.hint).font(.system(size: 11.5))
                            }
                            Spacer()
                            Button("断开配对") { phone.revoke(device.id) }.buttonStyle(SoftStyle())
                                .accessibilityLabel("断开与" + device.name + "的配对")
                        }
                    }
                }
            } else if !editing && phone.config != nil {
                Text(phone.direct ? "开启后，用手机上的 Liny 扫码。" : "开启后，Mac 会连接中继。")
                    .foregroundStyle(Ink.muted)
            }
        }
        .onAppear { if phone.enabled && phone.devices.isEmpty && phone.pairCode.isEmpty { phone.issueCode() } }
        .onDisappear { phone.cancelCode() }
    }
}

private struct PhoneConnectionEditor: View {
    @ObservedObject var phone: PhoneLink
    let finish: () -> Void
    @EnvironmentObject private var ws: Workspace
    @State private var direct = true
    @State private var local = ""
    @State private var relay = ""
    @State private var secret = ""
    @State private var generated = PhoneBox.random()
    @State private var error = ""

    private var existingSecret: String? {
        PhoneEndpoint(relay)?.address == phone.savedRelay ? phone.config?.secret : nil
    }
    private var activeSecret: String {
        secret.trimmed.isEmpty ? existingSecret ?? generated : secret.trimmed
    }
    private var validKey: Bool {
        guard let bytes = PhoneBox.decode(activeSecret) else { return false }
        return bytes.count == 32 && PhoneBox.encode(bytes) == activeSecret
    }
    private func save() {
        let raw = direct && !local.contains("://") ? "liny://" + local.trimmed : direct ? local : relay
        guard let endpoint = PhoneEndpoint(raw), endpoint.direct == direct else {
            error = direct ? "请填写主机名或 IP 和端口，例如 Mac.local:19028。" : "请填写 HTTPS 中继地址，不含路径和参数。"
            return
        }
        if !direct && !validKey {
            error = "请生成新密钥，或粘贴 43 位 Base64URL 主机密钥。"
            return
        }
        error = ""
        if phone.configure(address: endpoint.address, secret: direct ? "" : activeSecret,
                           enabled: phone.config == nil || phone.enabled) {
            finish()
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Picker("连接方式", selection: $direct) {
                Text("局域网直连").tag(true)
                Text("自托管中继").tag(false)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 270)
                .onChange(of: direct) { _, _ in error = "" }
            if direct {
                Text("iPhone 和 Android 手机都可以用 Liny 直连这台 Mac，无需额外服务器。")
                    .foregroundStyle(Ink.muted)
                LabeledContent("主机与端口") {
                    TextField("Mac.local:19028", text: $local).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("phone.directAddress")
                }
                Text("填写手机能访问的本机地址，可使用局域网 IP 或本机名称。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            } else {
                Text("使用手机 App 或网页跨网络连接。在自己的 Mac、服务器或容器上部署 Relay，使用独立的 HTTPS 域名。")
                    .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                LabeledContent("中继地址") {
                    TextField("https://link.example.com", text: $relay).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("phone.relayAddress")
                }
                LabeledContent("主机密钥") {
                    SecureField(existingSecret == nil ? "已自动生成，也可粘贴已有密钥" : "留空沿用当前密钥", text: $secret)
                        .textFieldStyle(.roundedBorder).accessibilityIdentifier("phone.hostKey")
                    Button("生成新密钥") { secret = PhoneBox.random() }.buttonStyle(SoftStyle())
                }
                if validKey {
                    let digest = PhoneBox.hostDigest(activeSecret)
                    LabeledContent("密钥摘要") {
                        Text(digest).font(.system(size: 11.5, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Button("复制摘要") { ws.copy(digest) }.buttonStyle(.link)
                    }
                }
                Text("将摘要存入中继的 host.sha256。主机密钥只保存在 Mac 上，更新摘要后重启中继。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !phone.devices.isEmpty {
                Text(
                    "已配对设备会保留。地址变化后，在手机 App 中选「更改连接地址」，粘贴新地址或扫描新二维码。"
                        + (direct ? "网页版需要 HTTPS 中继。" : "更换中继网址后，网页版需重新扫码配对。")
                )
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !error.isEmpty { Text(error).foregroundStyle(Ink.amber) }
            HStack {
                Spacer()
                if phone.config != nil { Button("取消", action: finish).buttonStyle(SoftStyle()) }
                Button(phone.config == nil ? "开启连接" : "保存连接", action: save)
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("phone.save")
            }
        }
        .onAppear {
            direct = phone.direct
            local = String(phone.savedDirect.dropFirst("liny://".count))
            relay = phone.savedRelay
            secret = ""
        }
        .onChange(of: local) { _, _ in error = "" }
        .onChange(of: relay) { _, _ in error = "" }
        .onChange(of: secret) { _, _ in error = "" }
    }
}

struct CodexAccountPicker: View {
    @EnvironmentObject var ws: Workspace
    @Binding var choice: String?
    var body: some View {
        if ws.activeProfiles.count > 1 || choice != nil {
            Menu {
                ForEach(ws.activeProfiles) { row in
                    Button {
                        choice = row.id == "default" ? nil : row.id
                    } label: {
                        if row.id == (choice ?? "default") { Label(row.title, systemImage: "checkmark") }
                        else { Text(row.title) }
                    }
                }
            } label: {
                Label(ws.accountTitle(choice), systemImage: "person.crop.circle").lineLimit(1)
            }.menuStyle(.borderlessButton).fixedSize().help("选择本次对话使用的 Codex 账号")
        }
    }
}

private struct CodexAccountCenter: View {
    @EnvironmentObject var ws: Workspace
    @State private var name = ""
    @State private var failure = ""
    private func create(_ directory: URL? = nil) {
        do {
            try ws.addProfile(name, existing: directory)
            failure = ""
            name = ""
        }
        catch { failure = error.localizedDescription }
    }
    private func status(_ row: CodexProfile) -> String {
        if row.disabled == true { return "已停用" }
        let label = ws.profileStatus[row.id] ?? "未检查"
        let available = ws.profileQuota[row.id]?.windows.compactMap { window in
            window.expired(at: .now) ? nil : window.percent.map { window.label + " 剩余 " + $0 }
        } ?? []
        return ([label] + (available.isEmpty ? ["额度未上报"] : available)).joined(separator: " · ")
    }
    private func defaultButton(_ id: String) -> some View {
        let selected = (ws.library.defaultCodexAccount ?? "default") == id
        return Button(selected ? "新对话默认" : "设为默认") { ws.makeDefault(id) }.disabled(selected)
    }
    var body: some View {
        DisclosureGroup("本机 Codex 账号 · " + ws.accountTitle(ws.library.defaultCodexAccount)) {
            VStack(alignment: .leading, spacing: 10) {
                HStack { Text("系统账号"); Spacer(); defaultButton("default") }
                ForEach(ws.library.codexProfiles ?? []) { row in
                    Divider()
                    HStack {
                        VStack(alignment: .leading) {
                            Text(row.title).bold()
                            Text(status(row)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if row.disabled != true {
                            Button("复制登录命令") {
                                let path = row.directory.path.replacingOccurrences(of: "'", with: "'\\''")
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("CODEX_HOME='" + path + "' codex login", forType: .string)
                            }
                            Button("刷新") { ws.refreshProfile(row.id) }
                            defaultButton(row.id)
                        }
                        Button(row.disabled == true ? "启用" : "停用") { ws.toggleProfile(row.id) }
                    }
                    Text(row.directory.resolvingSymlinksInPath().path).font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                HStack {
                    TextField("账号别名", text: $name)
                    Button("新建账号") { create() }
                    Button("关联已有目录…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.showsHiddenFiles = true
                        if panel.runModal() == .OK, let directory = panel.url { create(directory) }
                    }
                }
                if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
                Text("新账号请复制登录命令，在终端完成官方登录后刷新。默认账号仅用于新对话。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(.vertical, 8).onAppear {
                for row in ws.activeProfiles where row.id != "default" { ws.refreshProfile(row.id) }
            }
        }.padding(.bottom, 12)
    }
}
