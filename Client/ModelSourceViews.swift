import SwiftUI

extension ModelChoice {
    func menuTitle(for agent: AgentInfo) -> String {
        agent.capabilities.userAPI && title != id ? title + " · " + id : title
    }
}

/// A long native menu would eagerly construct a command for every model.
/// Keep the common choices in that menu and share one keyboard picker everywhere else.
struct ModelSearchSheet: View {
    @Environment(\.dismiss) private var dismiss
    let agent: AgentInfo
    let selected: String
    let choose: (String) -> Void
    @State private var query = ""
    @State private var cursor: String?
    @State private var filtered: (source: [ModelChoice], rows: [ModelChoice])?

    private var input: Binding<String> {
        Binding(get: { query }, set: { next in
            query = next
            cursor = nil
            filtered = next.isEmpty ? nil : (agent.models, agent.matchingModels(next))
        })
    }
    private var results: [ModelChoice] {
        if let filtered, filtered.source == agent.models { return filtered.rows }
        return agent.matchingModels(query)
    }
    private func current(_ rows: [ModelChoice]) -> Int {
        let preferred = cursor ?? (query.trimmed.isEmpty ? selected : "")
        guard !preferred.isEmpty else { return 0 }
        return rows.firstIndex { $0.id == preferred } ?? 0
    }
    private func move(_ offset: Int) {
        let rows = results
        guard !rows.isEmpty else { return }
        cursor = rows[(current(rows) + offset + rows.count) % rows.count].id
    }
    private func enter() {
        // The field can commit text and deliver Return before the next layout.
        let rows = results
        if !rows.isEmpty { select(rows[current(rows)].id) }
    }
    private func select(_ id: String) {
        choose(id)
        dismiss()
    }

    var body: some View {
        let rows = results
        let active = rows.isEmpty ? "" : rows[current(rows)].id
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                FileSearchField(text: input, move: move, enter: enter, cancel: { dismiss() },
                                placeholder: "输入名称或模型 ID", label: "搜索模型")
                    .frame(maxWidth: .infinity).frame(height: 23)
                Button("取消") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 17).frame(height: 54)
            DividerLine()
            if rows.isEmpty {
                ContentUnavailableView("没有匹配的模型", systemImage: "magnifyingglass",
                                       description: Text("试试缩短关键词，或检查模型 ID。"))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(rows) { item in
                                Button { select(item.id) } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "checkmark").foregroundStyle(Ink.accent)
                                            .opacity(item.id == selected ? 1 : 0).frame(width: 16)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(verbatim: item.title).fontWeight(.medium)
                                            if item.title != item.id {
                                                Text(verbatim: item.id).font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(Ink.muted)
                                            }
                                        }.lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 0)
                                    }.padding(.horizontal, 10).frame(height: 45)
                                }.buttonStyle(HoverStyle(chosen: active == item.id)).id(item.id).help(item.id)
                            }
                        }.padding(8)
                    }.onChange(of: active, initial: true) { _, id in reader.scrollTo(id) }
                }
            }
            DividerLine()
            HStack {
                Text(agent.title).lineLimit(1).truncationMode(.middle)
                Text("\(rows.count) / \(agent.models.count)").monospacedDigit()
                Spacer()
                Text("↑↓ 选择   ↩ 切换")
            }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 18).frame(height: 37)
        }.frame(width: 500, height: 390).background(Ink.canvas).foregroundStyle(Ink.text)
    }
}

struct ClaudeHostEditor: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var remote: Bool
    @State private var host: String
    @State private var issue = ""

    init(target: String?) {
        _remote = State(initialValue: target != "")
        _host = State(initialValue: target ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Claude Code 执行位置", systemImage: "desktopcomputer")
                .font(.system(size: 17, weight: .semibold))
            Picker("执行位置", selection: $remote) {
                Text("这台 Mac").tag(false)
                Text("远程 Mac · SSH").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            if remote {
                TextField("SSH 别名或 用户名@主机名", text: $host)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .accessibilityIdentifier("claudeSSHHost")
                Text("使用远程 Mac 桌面已登录的 Claude Code。可在 SSH 配置中指定端口和密钥，请先在终端验证 ssh 可以免交互连接。")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("使用这台 Mac 桌面已登录的 Claude Code。登录、模型和订阅由官方客户端管理。")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if ws.library.claudeTarget == nil {
                Text("旧版没有保存执行地址。要继续原来的远程会话，请填写之前的主机。")
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(Ink.amber)
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(Ink.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button("保存") {
                    do {
                        if remote && host.trimmed.isEmpty { throw DispatchFailure("请填写远程主机。") }
                        try ws.setClaudeTarget(remote ? host : "")
                        dismiss()
                    } catch { issue = error.localizedDescription }
                }.buttonStyle(SolidStyle()).keyboardShortcut(.defaultAction)
            }
        }.font(.system(size: 13)).lineSpacing(3).padding(24).frame(width: 430).background(Ink.canvas)
            .onChange(of: remote) { _, _ in issue = "" }
            .onChange(of: host) { _, _ in issue = "" }
    }
}

private enum SourceTemplate: String, Identifiable, CaseIterable {
    case deepseek = "DeepSeek"
    case openai = "OpenAI"
    case anthropic = "Anthropic"
    case gemini = "Google Gemini"
    case ollama = "Ollama"
    case lmstudio = "LM Studio"
    var id: String { rawValue }
    var source: ModelSource {
        switch self {
        case .deepseek: .init(id: "deepseek-api", title: "DeepSeek API", baseURL: "https://api.deepseek.com")
        case .openai: .init(id: "openai-api", title: "OpenAI API", baseURL: "https://api.openai.com/v1")
        case .anthropic: .init(id: "anthropic-api", title: "Anthropic API", baseURL: "https://api.anthropic.com/v1", format: .anthropic)
        case .gemini: .init(id: "google-api", title: "Gemini API", baseURL: "https://generativelanguage.googleapis.com/v1beta", format: .gemini)
        case .ollama: .init(id: "ollama", title: "Ollama", baseURL: "http://localhost:11434/v1")
        case .lmstudio: .init(id: "lm-studio", title: "LM Studio", baseURL: "http://localhost:1234/v1")
        }
    }
}

struct ModelSourceEditor: View {
    private struct PresetDraft {
        let source: ModelSource
        let tokens, manual, query: String
        let catalog: [ModelChoice]
        let directoryIssue: String
    }

    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    let original: ModelSource?
    @State private var draft: ModelSource
    @State private var template = SourceTemplate.deepseek
    @State private var custom = false
    // nil is the custom form. Keep drafts local to this sheet, keyed independently of editable IDs.
    @State private var inactiveDrafts: [SourceTemplate?: PresetDraft] = [:]
    @State private var draftKeys = ModelDraftKeys()
    @State private var pendingCleanup: ModelKeyCleanup?
    @State private var tokens: String
    @State private var clearKey = false
    @State private var manual = ""
    @State private var query = ""
    @State private var catalog: [ModelChoice] = []
    @State private var ticket: String?
    // A directory refresh may complete while the user is correcting a save or paste error.
    @State private var directoryIssue = ""
    @State private var issue = ""
    @State private var notice = ""

    init(original: ModelSource? = nil) {
        self.original = original
        _tokens = State(initialValue: original?.maxTokens.map(String.init) ?? "")
        _draft = State(initialValue: original ?? SourceTemplate.deepseek.source)
    }

    private var keyScope: ModelDraftKeys.Scope { .init(template: custom ? nil : template.id, source: draft) }
    private var key: String { draftKeys[keyScope] }
    private var saved: Bool { draft.canReuseKey(from: original) && !clearKey }
    var body: some View {
        if let pendingCleanup {
            VStack(alignment: .leading, spacing: 14) {
                Text(pendingCleanup.result).font(.system(size: 17, weight: .semibold))
                Text("旧密钥未能从本机钥匙串移除。\(pendingCleanup.issue)")
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(Ink.amber)
                HStack {
                    Spacer()
                    Button("关闭") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                    Button("重试清理") { finish(pendingCleanup.attempt()) }.buttonStyle(SolidStyle())
                }
            }.font(.system(size: 13)).padding(24).frame(width: 430).background(Ink.canvas).foregroundStyle(Ink.text)
        } else {
            editor
        }
    }

    private var editor: some View {
        VStack(spacing: 0) {
            HStack {
                Text(original == nil ? "添加模型 API" : "编辑模型 API").font(.system(size: 18, weight: .semibold))
                Spacer()
                if original != nil {
                    Text(verbatim: draft.id).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted)
                        .lineLimit(1).truncationMode(.middle).help(draft.id)
                }
            }.padding(.horizontal, 24).padding(.vertical, 16)
            DividerLine()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if original == nil { presets }
                    fields
                    DividerLine()
                    models
                    DividerLine()
                    if draft.format == .anthropic {
                        field("单次最大输出 token 数", "8192", $tokens)
                    }
                    Toggle("流式回复", isOn: $draft.stream)
                    Toggle("项目工具与 MCP", isOn: $draft.tools)
                    hint("服务仅支持普通对话时可关闭工具调用，使用问答模式。MCP 服务按「电脑与 MCP 工具」中的授权加载。")
                }
                .toggleStyle(.switch).controlSize(.small).padding(.horizontal, 24).padding(.vertical, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            DividerLine()
            HStack(spacing: 12) {
                if let original {
                    Button("删除服务", role: .destructive) {
                        do { finish(try ws.removeSource(original)) }
                        catch { issue = error.localizedDescription }
                    }.buttonStyle(.plain).foregroundStyle(Ink.red)
                }
                if !issue.isEmpty {
                    Text(verbatim: issue).foregroundStyle(Ink.red).font(.system(size: 12))
                        .lineLimit(3).help(issue).textSelection(.enabled)
                }
                Spacer(minLength: 4)
                Button("取消") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button(original == nil ? "创建并启用" : "保存", action: save)
                    .buttonStyle(SolidStyle()).accessibilityIdentifier("saveModelSource")
                    .keyboardShortcut(.return, modifiers: .command).help("保存模型服务  ⌘↩")
            }.padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(width: 590, height: min(640, max(440, (NSScreen.main?.visibleFrame.height ?? 800) - 145))).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onChange(of: ws.ready) { _, ready in
            if !ready && ticket != nil {
                ticket = nil
                directoryIssue = "本机服务已断开，请重新获取。"
            }
        }
        .onDisappear {
            ticket = nil
            draftKeys = ModelDraftKeys()
            inactiveDrafts.removeAll()
        }
        .onReceive(ws.$modelDirectory) { event in
            guard let request = ticket, let event, event.ticket == request else { return }
            ticket = nil
            let info = event.providerInfo
            let rows = info?.models ?? []
            if rows.isEmpty {
                let message = [info?.message, event.message].compactMap { $0?.trimmed }.first { !$0.isEmpty }
                directoryIssue = message ?? "没有获取到模型，可以手动添加。"
            } else {
                catalog = rows
                draft.updateTitles(from: rows)
                directoryIssue = ""
            }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
    }

    private var presets: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("添加方式", selection: Binding(get: { custom }, set: { select($0 ? nil : template) })) {
                Text("第三方模型提供商").tag(false)
                Text("自定义模型 API").tag(true)
            }.pickerStyle(.segmented).labelsHidden().controlSize(.regular)
            if custom {
                hint("连接自部署模型、本地服务或兼容接口。填写包含版本路径的根地址。")
            } else {
                Picker("提供商", selection: Binding(get: { template }, set: { select($0) })) {
                    ForEach(SourceTemplate.allCases) { item in Text(item.rawValue).tag(item) }
                }.controlSize(.regular).frame(maxWidth: 275)
                hint("预设只填写地址和协议。API 计费与客户端订阅分开，密钥保存在本机钥匙串。")
            }
        }
    }

    private var fields: some View {
        // Capture the displayed scope so a late field update cannot write into a different draft.
        let scope = keyScope
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                if original == nil {
                    field("提供商 ID", "my-service", $draft.id).accessibilityIdentifier("modelSourceID")
                }
                field("显示名称", "本地推理", $draft.title).accessibilityIdentifier("modelSourceTitle")
            }
            field("API 地址", "https://api.example.com/v1", Binding(get: { draft.baseURL }, set: {
                draft.baseURL = $0
                if keyScope != scope { resetCatalog(); draft.modelTitles = nil }
            }))
                .accessibilityIdentifier("modelSourceURL")
            HStack(spacing: 8) {
                Picker("API 协议", selection: Binding<ModelProtocol>(get: { draft.format }, set: {
                    draft.format = $0
                    if keyScope != scope { resetCatalog(); draft.modelTitles = nil }
                })) {
                    ForEach(ModelProtocol.allCases) { item in Text(item.title).tag(item) }
                }.controlSize(.regular).frame(width: 285)
                Text(draft.format.path).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(Ink.hint).help("请求时自动追加此路径")
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    label("API 密钥")
                    Spacer()
                    if !key.isEmpty {
                        Button("清空输入") {
                            draftKeys[scope] = ""
                            resetCatalog()
                        }
                        .buttonStyle(.link)
                    } else if draft.canReuseKey(from: original) {
                        Button(clearKey ? "保留原密钥" : "移除原密钥") {
                            clearKey.toggle()
                            resetCatalog()
                        }
                        .buttonStyle(.link)
                    }
                }
                SecureField(
                    saved ? "已存入钥匙串，留空保留原密钥" : "本地服务无需认证时可留空",
                    text: Binding(
                        get: { draftKeys[scope] },
                        set: { value in
                            guard keyScope == scope, value != draftKeys[scope] else { return }
                            draftKeys[scope] = value
                            resetCatalog()
                        })
                )
                .id(scope)
                .textFieldStyle(.roundedBorder).controlSize(.large)
                .accessibilityLabel("API 密钥").accessibilityIdentifier("modelSourceKey")
                if original?.credential != nil && !key.trimmed.isEmpty {
                    hint("保存后将用新密钥替换原密钥。")
                } else if original?.credential != nil && !saved {
                    hint("保存后将移除原密钥。更换地址或协议需要重新填写密钥。")
                }
            }
        }
    }

    private func label(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
    }
    private func field(_ title: String, _ hint: String, _ value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            label(title)
            TextField(hint, text: value).textFieldStyle(.roundedBorder).controlSize(.large).accessibilityLabel(title)
                .onChange(of: value.wrappedValue) { _, _ in issue = "" }
        }
    }

    @ViewBuilder private var models: some View {
        let term = query.trimmed
        let selected = Set(draft.models)
        let matches = term.isEmpty ? catalog : catalog.filter {
            $0.id.localizedCaseInsensitiveContains(term) || $0.title.localizedCaseInsensitiveContains(term)
        }
        HStack {
            Text("模型目录").font(.system(size: 14, weight: .semibold))
            if !selected.isEmpty { label("已选 \(selected.count) 个") }
            Spacer()
            if ticket != nil { Waiting(size: 11) }
            Button(ticket == nil ? "获取可用模型" : "获取中…", action: fetch)
                .buttonStyle(SoftStyle()).disabled(ticket != nil).accessibilityIdentifier("fetchModelDirectory")
        }
        if !directoryIssue.isEmpty {
            Text(verbatim: directoryIssue + (catalog.isEmpty ? "" : " 下方仍显示上次获取的目录。"))
                .font(.system(size: 12)).foregroundStyle(Ink.amber)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        HStack {
            TextField(
                "粘贴模型 ID，用空格、逗号或换行分隔",
                text: Binding(
                    get: { manual },
                    set: {
                        manual = $0
                        notice = ""
                        issue = ""
                    }), axis: .vertical
            )
                .lineLimit(1...3).textFieldStyle(.roundedBorder).controlSize(.large)
            .onSubmit { if !manual.trimmed.isEmpty { add() } }
            .accessibilityLabel("手动添加模型 ID").accessibilityIdentifier("manualModelID")
            Button("添加模型", action: add).buttonStyle(SoftStyle())
        }
        if !notice.isEmpty { hint(notice) }
        if !catalog.isEmpty || selected.count > 8 || !query.isEmpty {
            HStack {
                TextField("搜索模型名称或 ID", text: $query)
                    .textFieldStyle(.roundedBorder).controlSize(.regular).accessibilityIdentifier("searchModelDirectory")
                if !query.isEmpty {
                    Button("清除搜索") { query = "" }.buttonStyle(.link)
                }
                if !catalog.isEmpty {
                    label("\(matches.count) / \(catalog.count)")
                    Button("添加匹配项") {
                        let previous = draft.models.count
                        draft.include(matches.map(\.id))
                        draft.updateTitles(from: matches)
                        notice = additionNotice(since: previous)
                        issue = ""
                    }.buttonStyle(.link).disabled(matches.isEmpty)
                }
            }
        }
        if !catalog.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    if matches.isEmpty { hint("没有匹配的模型。") }
                    ForEach(matches) { model in
                        Toggle(isOn: Binding(get: { selected.contains(model.id) }, set: { yes in
                            if yes {
                                draft.include([model.id])
                                draft.updateTitles(from: [model])
                            } else { draft.models.removeAll { $0 == model.id } }
                                    notice = ""
                            issue = ""
                        })) {
                            modelLabel(model.id, title: model.title)
                        }.toggleStyle(.checkbox).controlSize(.regular)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.frame(height: min(155, CGFloat(max(1, matches.count)) * 24 + 16))
                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
        }
        if draft.models.isEmpty {
            hint("可勾选或手填，如 org/model 和 model:tag。第一项作为默认模型。")
        } else {
            let visible = term.isEmpty ? draft.models : draft.models.filter {
                $0.localizedCaseInsensitiveContains(term) ||
                    draft.modelTitles?[$0]?.localizedCaseInsensitiveContains(term) == true
            }
            if visible.isEmpty {
                hint("已选模型中没有匹配项。清除搜索可查看全部。")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(visible, id: \.self) { id in selectedModel(id) }
                    }
                }.frame(height: min(158, CGFloat(visible.count) * 27))
            }
        }
    }

    private func modelLabel(_ id: String, title: String?) -> some View {
        HStack(spacing: 8) {
            if let title, title != id {
                Text(title).lineLimit(1).truncationMode(.middle).help(title)
            }
            Text(id).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle).help(id)
        }.accessibilityElement(children: .combine)
    }
    private func selectedModel(_ id: String) -> some View {
        HStack {
            modelLabel(id, title: draft.modelTitles?[id])
            Spacer(minLength: 6)
            if id == draft.models.first {
                Text("默认").foregroundStyle(Ink.green).font(.system(size: 12))
            } else {
                Button("设为默认") { draft.models.removeAll { $0 == id }; draft.models.insert(id, at: 0) }
                    .buttonStyle(.link).accessibilityLabel("设为默认 " + id)
            }
            IconAction("xmark", "移除 " + id, size: 11, length: 22) {
                draft.models.removeAll { $0 == id }
                notice = ""
            }
        }
    }

    private func select(_ next: SourceTemplate?) {
        let current = custom ? nil : template
        guard current != next else { return }
        inactiveDrafts[current] = PresetDraft(
            source: draft, tokens: tokens, manual: manual, query: query, catalog: catalog,
            directoryIssue: directoryIssue)
        resetCatalog()
        let restored = inactiveDrafts.removeValue(forKey: next)
        custom = next == nil
        if let next { template = next }
        draft = restored?.source ?? next?.source ?? ModelSource()
        tokens = restored?.tokens ?? ""
        manual = restored?.manual ?? ""
        query = restored?.query ?? ""
        catalog = restored?.catalog ?? []
        directoryIssue = restored?.directoryIssue ?? ""
    }
    private func resetCatalog() {
        catalog = []
        query = ""
        notice = ""
        issue = ""
        directoryIssue = ""
        ticket = nil
    }
    private func additionNotice(since previous: Int) -> String {
        let added = draft.models.count - previous
        return added == 0 ? "这些模型已在列表中。" : "已添加 \(added) 个模型。"
    }
    private func add() {
        notice = ""
        do {
            let previous = draft.models.count
            try draft.addModels(manual)
            draft.updateTitles(from: catalog)
            notice = additionNotice(since: previous)
            manual = ""
            query = ""
            issue = ""
        } catch { issue = error.localizedDescription }
    }
    private func fetch() {
        notice = ""
        directoryIssue = ""
        do {
            guard ws.ready else { throw DispatchFailure("本机服务尚未连接，请稍后重试。") }
            var row = draft
            if row.id.trimmed.isEmpty { row.id = "preview" }
            if row.title.trimmed.isEmpty { row.title = "模型目录" }
            let secret = try key.trimmed.isEmpty && saved ? ws.storedKey(row) : key
            let request = ModelDirectoryRequest(profile: try ModelConnection(row, apiKey: secret, directory: true))
            ticket = request.ticket
            ws.bridge.post(request)
        } catch { directoryIssue = error.localizedDescription }
    }
    private func save() {
        if !manual.trimmed.isEmpty {
            add()
            if !manual.trimmed.isEmpty { return }
        }
        do {
            draft.maxTokens = nil
            if draft.format == .anthropic && !tokens.trimmed.isEmpty {
                guard let count = Int(tokens.trimmed), count > 0 else { throw DispatchFailure("最大输出 token 数应为正整数。") }
                draft.maxTokens = count
            }
            finish(try ws.updateSource(draft, replacing: original, key: key, clearKey: clearKey))
        } catch { issue = error.localizedDescription }
    }
    private func finish(_ remaining: ModelKeyCleanup?) {
        if let remaining { pendingCleanup = remaining } else { dismiss() }
    }
}
