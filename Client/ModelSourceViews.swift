import SwiftUI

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
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    let original: ModelSource?
    @State private var draft: ModelSource
    @State private var template = SourceTemplate.deepseek
    @State private var custom = false
    @State private var key = ""
    @State private var tokens: String
    @State private var clearKey = false
    @State private var manual = ""
    @State private var query = ""
    @State private var catalog: [ModelChoice] = []
    @State private var ticket: String?
    @State private var issue = ""
    @State private var notice = ""

    init(original: ModelSource? = nil) {
        self.original = original
        _tokens = State(initialValue: original?.maxTokens.map(String.init) ?? "")
        _draft = State(initialValue: original ?? SourceTemplate.deepseek.source)
    }

    private var saved: Bool { draft.canReuseKey(from: original) && !clearKey }
    private var results: [ModelChoice] {
        catalog.filter { query.trimmed.isEmpty || $0.id.localizedCaseInsensitiveContains(query.trimmed)
            || $0.title.localizedCaseInsensitiveContains(query.trimmed) }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(original == nil ? "添加模型 API" : "编辑模型 API").font(.system(size: 18, weight: .semibold))
                Spacer()
                if original != nil { Text(draft.id).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted) }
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
                        do { try ws.removeSource(original); dismiss() }
                        catch { issue = error.localizedDescription }
                    }.buttonStyle(.plain).foregroundStyle(Ink.red)
                }
                if !issue.isEmpty { Text(issue).foregroundStyle(Ink.red).font(.system(size: 12)).lineLimit(3) }
                Spacer(minLength: 4)
                Button("取消") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button(original == nil ? "创建并启用" : "保存", action: save)
                    .buttonStyle(SolidStyle()).accessibilityIdentifier("saveModelSource")
            }.padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(width: 590, height: min(640, max(440, (NSScreen.main?.visibleFrame.height ?? 800) - 145))).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onChange(of: draft.baseURL) { _, _ in resetCatalog() }
        .onChange(of: draft.format) { _, _ in resetCatalog() }
        .onChange(of: key) { _, _ in resetCatalog() }
        .onChange(of: ws.ready) { _, ready in
            if !ready && ticket != nil { ticket = nil; issue = "本机服务已断开，请重新获取。" }
        }
        .onReceive(ws.$modelDirectory) { event in
            guard let request = ticket, let event, event.ticket == request else { return }
            ticket = nil
            let info = event.providerInfo
            catalog = info?.models ?? []
            if catalog.isEmpty {
                issue = info?.message ?? event.message ?? "没有获取到模型，可以手动添加。"
            } else {
                notice = "发现 \(catalog.count) 个模型，请选择要显示的模型。"
            }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
    }

    private var presets: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("添加方式", selection: $custom) {
                Text("第三方模型提供商").tag(false)
                Text("自定义模型 API").tag(true)
            }.pickerStyle(.segmented).labelsHidden().controlSize(.regular)
                .onChange(of: custom) { _, value in select(value ? ModelSource() : template.source) }
            if custom {
                hint("连接自部署模型、本地服务或兼容接口。填写包含版本路径的根地址。")
            } else {
                Picker("提供商", selection: $template) {
                    ForEach(SourceTemplate.allCases) { item in Text(item.rawValue).tag(item) }
                }.controlSize(.regular).frame(maxWidth: 275).onChange(of: template) { _, next in select(next.source) }
                hint("预设只填写地址和协议。API 计费与客户端订阅分开，密钥保存在本机钥匙串。")
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                if original == nil {
                    field("提供商 ID", "my-service", $draft.id).accessibilityIdentifier("modelSourceID")
                }
                field("显示名称", "本地推理", $draft.title).accessibilityIdentifier("modelSourceTitle")
            }
            field("API 地址", "https://api.example.com/v1", $draft.baseURL)
                .accessibilityIdentifier("modelSourceURL")
            HStack(spacing: 8) {
                Picker("API 协议", selection: $draft.format) {
                    ForEach(ModelProtocol.allCases) { item in Text(item.title).tag(item) }
                }.controlSize(.regular).frame(width: 285)
                Text(draft.format.path).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(Ink.hint).help("请求时自动追加此路径")
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    label("API 密钥")
                    Spacer()
                    if draft.canReuseKey(from: original) {
                        Button(clearKey ? "保留原密钥" : "移除原密钥") { clearKey.toggle(); key = ""; resetCatalog() }
                            .buttonStyle(.link)
                    }
                }
                SecureField(saved ? "已存入钥匙串，留空保留原密钥" : "本地服务无需认证时可留空", text: $key)
                    .textFieldStyle(.roundedBorder).controlSize(.large).accessibilityIdentifier("modelSourceKey")
                if original?.credential != nil && !saved && key.isEmpty {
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
        }
    }

    @ViewBuilder private var models: some View {
        HStack {
            Text("模型目录").font(.system(size: 14, weight: .semibold))
            Spacer()
            if ticket != nil { Waiting(size: 11) }
            Button(ticket == nil ? "获取可用模型" : "获取中…", action: fetch)
                .buttonStyle(SoftStyle()).disabled(ticket != nil).accessibilityIdentifier("fetchModelDirectory")
        }
        HStack {
            TextField("模型 ID，例如 org/model 或 model:tag", text: $manual)
                .textFieldStyle(.roundedBorder).controlSize(.large).onSubmit(add).accessibilityIdentifier("manualModelID")
            Button("添加模型", action: add).buttonStyle(SoftStyle())
        }
        if !notice.isEmpty { hint(notice) }
        if !catalog.isEmpty {
            TextField("搜索目录", text: $query).textFieldStyle(.roundedBorder).controlSize(.regular)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    if results.isEmpty { hint("没有匹配的模型。") }
                    ForEach(results) { model in
                        Toggle(isOn: Binding(get: { draft.models.contains(model.id) }, set: { yes in
                            if yes { append(model.id) } else { draft.models.removeAll { $0 == model.id } }
                        })) {
                            Text(model.id).lineLimit(1).truncationMode(.middle).help(model.title)
                        }.toggleStyle(.checkbox).controlSize(.regular)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.frame(height: min(155, CGFloat(max(1, results.count)) * 24 + 16))
                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
        }
        if draft.models.isEmpty {
            hint("可从目录勾选或手动添加。第一项作为默认模型。")
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(draft.models, id: \.self) { id in
                    HStack {
                        Text(id).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle).help(id)
                        Spacer(minLength: 6)
                        if id == draft.models.first {
                            Text("默认").foregroundStyle(Ink.green).font(.system(size: 12))
                        } else {
                            Button("设为默认") { draft.models.removeAll { $0 == id }; draft.models.insert(id, at: 0) }
                                .buttonStyle(.link)
                        }
                        IconAction("xmark", "移除 " + id, size: 11, length: 22) { draft.models.removeAll { $0 == id } }
                    }
                }
            }
        }
    }

    private func select(_ source: ModelSource) {
        draft = source
        tokens = ""
        key = ""
        manual = ""
        resetCatalog()
    }
    private func resetCatalog() { catalog = []; query = ""; notice = ""; issue = ""; ticket = nil }
    private func append(_ id: String) {
        if !draft.models.contains(id) { draft.models.append(id) }
        issue = ""
    }
    private func add() {
        guard ModelSource.validModel(manual.trimmed) else { issue = "请输入完整的模型 ID。"; return }
        append(manual.trimmed)
        manual = ""
    }
    private func fetch() {
        do {
            guard ws.ready else { throw DispatchFailure("本机服务尚未连接，请稍后重试。") }
            var row = draft
            if row.id.trimmed.isEmpty { row.id = "preview" }
            if row.title.trimmed.isEmpty { row.title = "模型目录" }
            let secret = try key.trimmed.isEmpty && saved ? ws.storedKey(row) : key
            let request = ModelDirectoryRequest(profile: try ModelConnection(row, apiKey: secret, directory: true))
            resetCatalog()
            ticket = request.ticket
            ws.bridge.post(request)
        } catch { issue = error.localizedDescription }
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
            try ws.updateSource(draft, replacing: original, key: key, clearKey: clearKey)
            key = ""
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}
