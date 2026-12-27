import AppKit
import SwiftUI

/// Computer control and MCP services. Switches apply at once; text edits stay in a draft until saved.
@MainActor
struct ToolSettings: View {
    // Keep unfinished entries when switching between settings tabs.
    struct Edits {
        var selected: String?
        var drafts: [String: ToolServer] = [:]
        var fresh: [String] = []
    }

    @ObservedObject var manager: ToolManager
    let enabledIDs: [String]
    @Binding var page: SettingsPage
    @Binding var selected: String?
    @Binding var drafts: [String: ToolServer]
    @Binding var fresh: [String]
    @FocusState private var focus: Field?

    private enum Field: Hashable { case list, name, command }

    private var availableProviders: [String] { enabledIDs.filter(AgentInfo.mcpIDs.contains) }

    private var rows: [ToolServer] {
        manager.profile.servers.map { drafts[$0.id] ?? $0 }
            + fresh.filter { stored($0) == nil }.compactMap { drafts[$0] }
    }
    private var current: ToolServer? { rows.first { $0.id == selected } ?? rows.first }

    var body: some View {
        VStack(spacing: 0) {
            SettingsTabs(page: $page, canLeave: saveEdits)
            overview
            DividerLine()
            if let problem = manager.problem, !problem.isEmpty {
                notice(problem)
                DividerLine()
            }
            HStack(spacing: 0) {
                sidebar.frame(width: 204)
                DividerLine(vertical: true)
                if let server = current {
                    detail(server).id(server.id)
                } else {
                    ContentUnavailableView(
                        "还没有服务", systemImage: "puzzlepiece.extension", description: Text("点左下角的“添加服务”开始配置。")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .onChange(of: manager.profile) { _, _ in prune() }
        .onAppear { manager.refreshPermissions(includingBrowser: true) }
        .onChange(of: manager.request != nil) { _, connected in
            if connected { manager.refreshPermissions() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            manager.refreshPermissions()
        }
    }

    // MARK: Overview

    private var overview: some View {
        VStack(spacing: 12) {
            option(
                "允许智能体使用工具",
                manager.profile.enabled ? "设置对新的「开发」任务生效。" : "工具已全部关闭，新任务不会加载下方的工具和服务。",
                isOn: Binding(get: { manager.profile.enabled }, set: { manager.setEnabled($0) })
            )
            if enabledIDs.contains("claude") {
                option(
                    "Claude 使用本机命令工具",
                    "默认在本机临时副本中验证本轮改动。可指定在原项目中运行，直接写入的内容无法通过 Liny 撤回。",
                    isOn: Binding(get: { manager.profile.canRunMacBookCommands }, set: { manager.setMacBookCommands($0) })
                )
                .disabled(!manager.profile.enabled)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 12)
    }

    private func option(_ title: String, _ description: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .semibold))
                caption(description)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch)
        }
    }

    private func notice(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Ink.red).accessibilityHidden(true)
            Text(message).lineLimit(3).textSelection(.enabled).help(message)
                .frame(maxWidth: .infinity, alignment: .leading)
            IconAction("xmark", "关闭提示", size: 10, length: 18) { manager.problem = nil }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 22).padding(.vertical, 9)
        .background(Ink.red.opacity(0.08))
    }

    // MARK: Service list

    private var sidebar: some View {
        VStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(rows) { row($0).id($0.id) }
                    }
                    .padding(10)
                }
                .focusable()
                .focusEffectDisabled()
                .focused($focus, equals: .list)
                .onMoveCommand { move($0) }
                .onAppear {
                    if let id = current?.id { reader.scrollTo(id) }
                }
                .onChange(of: selected) { _, id in
                    if let id { reader.scrollTo(id) }
                }
            }
            DividerLine()
            Button(action: add) {
                Label("添加服务", systemImage: "plus")
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(HoverStyle())
            .keyboardShortcut("n", modifiers: .command)
            .help("添加自定义 stdio 服务（⌘N）")
            .padding(10)
        }
        .background(Ink.side)
    }

    private func row(_ server: ToolServer) -> some View {
        let chosen = server.id == current?.id
        let state = status(server)
        return Button {
            selected = server.id
            focus = .list
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon(server)).font(.system(size: 14))
                    .foregroundStyle(chosen ? Ink.accent : Ink.muted).frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title(server)).font(.system(size: 13, weight: .medium)).lineLimit(1).help(title(server))
                    HStack(spacing: 5) {
                        StatusDot(color: state.color, size: 6)
                        Text(state.title).font(.system(size: 11.5)).foregroundStyle(Ink.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9).padding(.vertical, 8)
        }
        .buttonStyle(HoverStyle(chosen: chosen))
        .overlay {
            if chosen && focus == .list {
                RoundedRectangle(cornerRadius: 7).strokeBorder(Ink.accent.opacity(0.55))
            }
        }
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .contextMenu {
            Button(server.enabled ? "停用" : "启用") { update(server.id) { $0.enabled.toggle() } }
            if !server.builtin {
                Divider()
                Button("删除", role: .destructive) { remove(server.id) }
            }
        }
    }

    private func status(_ server: ToolServer) -> (title: String, color: Color) {
        if stored(server.id) == nil { return ("新服务，未保存", Ink.amber) }
        if dirty(server) { return ("有未保存的更改", Ink.amber) }
        if manager.testing.contains(server.id) { return ("正在测试", Ink.accent) }
        if !server.enabled { return ("已停用", Ink.hint) }
        if !manager.profile.enabled { return ("工具总开关已关闭", Ink.hint) }
        if !server.providers.contains(where: availableProviders.contains) { return ("无可用智能体", Ink.hint) }
        if let check = manager.checks[server.id] {
            return check.ok
                ? ("可用 · \(check.names.count) 个工具", Ink.green) : (check.names.isEmpty ? "连接失败" : "请检查权限", Ink.amber)
        }
        return ("已启用，未测试", Ink.hint)
    }

    private func icon(_ server: ToolServer) -> String {
        switch server.id {
        case "desktop": return "desktopcomputer"
        case "browser": return "globe"
        default: return "puzzlepiece.extension"
        }
    }

    private func title(_ server: ToolServer) -> String {
        server.name.trimmed.isEmpty ? "未命名服务" : server.name
    }

    // MARK: Configuration

    private func detail(_ server: ToolServer) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    heading(server)
                    if server.id == "desktop" { permissions }
                    providers(server)
                    DividerLine()
                    if server.builtin {
                        connection(server)
                        DividerLine()
                        launch(server)
                    } else {
                        launch(server)
                        DividerLine()
                        connection(server)
                    }
                }
                .padding(.horizontal, 22).padding(.vertical, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            DividerLine()
            footer(server)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func heading(_ server: ToolServer) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text(title(server)).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    if server.builtin {
                        Text("内置").font(.system(size: 11)).foregroundStyle(Ink.muted)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Ink.flat, in: RoundedRectangle(cornerRadius: 5))
                    }
                }
                caption(summary(server))
            }
            Spacer(minLength: 8)
            Toggle(
                "启用此服务",
                isOn: Binding(get: { server.enabled }, set: { flag in update(server.id) { $0.enabled = flag } })
            )
            .labelsHidden().toggleStyle(.switch).controlSize(.small)
            .help(server.enabled ? "停用此服务" : "启用此服务")
        }
    }

    private func summary(_ server: ToolServer) -> String {
        switch server.id {
        case "desktop": return "查看这台 Mac 的屏幕，并操作鼠标、键盘和应用。"
        case "browser": return "默认使用独立的 Chrome 会话，与你日常浏览器的登录状态和标签页分开。"
        default: return "在这台 Mac 上启动的 stdio MCP 服务。"
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("macOS 权限").font(.system(size: 12.5, weight: .semibold))
            if manager.testing.contains("desktop") {
                caption("正在检查屏幕录制和辅助功能权限…")
            } else if let check = manager.checks["desktop"], !check.names.isEmpty {
                ForEach(Array(check.permissionLines.enumerated()), id: \.offset) { line in
                    caption(line.element).textSelection(.enabled)
                }
                if !check.ok {
                    caption("请在“隐私与安全性”中允许 Liny。若更换签名后仍未识别，请重新添加当前的 Liny 并重启应用。")
                }
            } else {
                caption("识别屏幕需要屏幕录制权限，点击和输入需要辅助功能权限。请在系统设置中允许 Liny。")
            }
            HStack(spacing: 8) {
                Button("打开屏幕录制设置") { openPrivacy("Privacy_ScreenCapture") }
                Button("打开辅助功能设置") { openPrivacy("Privacy_Accessibility") }
            }
            .buttonStyle(SoftStyle())
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Ink.line))
    }

    private func providers(_ server: ToolServer) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("可使用的智能体").font(.system(size: 12.5, weight: .semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 106), alignment: .leading)], spacing: 8) {
                ForEach(availableProviders, id: \.self) { id in
                    Toggle(
                        AgentInfo.short(id),
                        isOn: Binding(
                            get: { server.providers.contains(id) },
                            set: { flag in
                                update(server.id) { item in
                                    let kept = item.providers.filter { $0 != id }
                                    let next = flag ? kept + [id] : kept
                                    item.providers = AgentInfo.mcpIDs.filter { next.contains($0) }
                                }
                            })
                    )
                    .toggleStyle(.checkbox)
                }
            }
            .font(.system(size: 12.5))
            if enabledIDs.isEmpty {
                caption("请先在「模型与智能体」中选择要启用的智能体。")
            } else if availableProviders.isEmpty {
                caption("当前启用的智能体不支持 MCP。可在「模型与智能体」中启用支持 MCP 的智能体。")
            } else if !server.providers.contains(where: availableProviders.contains) {
                Text("还没有选择智能体，新任务不会使用此服务。").font(.system(size: 12)).foregroundStyle(Ink.amber)
            }
        }
    }

    private func launch(_ server: ToolServer) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("启动方式").font(.system(size: 12.5, weight: .semibold))
            if !server.builtin {
                field("名称") {
                    TextField("例如 文件搜索", text: text(server, \.name))
                        .textFieldStyle(.roundedBorder).focused($focus, equals: .name)
                        .accessibilityLabel("名称")
                }
            }
            field("命令") {
                TextField("例如 npx，或可执行文件的完整路径", text: text(server, \.command))
                    .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                    .autocorrectionDisabled().focused($focus, equals: .command)
                    .accessibilityLabel("命令")
            }
            field("参数") {
                VStack(alignment: .leading, spacing: 6) {
                    ToolArgumentEditor(text: arguments(server))
                        .frame(height: 104)
                        .background(Ink.input, in: RoundedRectangle(cornerRadius: 6))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Ink.rim))
                    caption("每行一个参数，空行会忽略。参数原样传给命令，不经过 shell，无需加引号或转义。")
                }
            }
        }
    }

    private func connection(_ server: ToolServer) -> some View {
        let busy = manager.testing.contains(server.id)
        let blocked = busy || !valid(server)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("连接与工具").font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button {
                    test(server)
                } label: {
                    HStack(spacing: 6) {
                        if busy { Waiting(size: 10) }
                        Text(busy ? "正在测试" : dirty(server) ? "保存并测试" : "测试连接")
                    }
                }
                .buttonStyle(SoftStyle()).disabled(blocked).opacity(blocked ? 0.55 : 1)
            }
            if !valid(server) {
                caption(server.builtin ? "填写启动命令后即可保存并测试。" : "填写名称和启动命令后即可保存并测试。")
            } else if busy && dirty(server) {
                caption("正在测试上次保存的配置，当前更改尚未测试。")
            } else if busy {
                caption("正在启动服务并读取工具列表…")
            } else if dirty(server) {
                caption("配置有更改，保存后可重新测试。")
            } else if let check = manager.checks[server.id] {
                result(check)
            } else {
                caption("测试后会在这里显示连接状态和可用工具。")
            }
        }
    }

    private func result(_ check: ToolCheck) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: check.ok ? "checkmark.circle.fill" : "xmark.circle.fill").accessibilityHidden(true)
                Text(
                    check.ok
                        ? "连接正常，\(check.names.count) 个可用工具" : (check.names.isEmpty ? "连接失败" : "服务已连接，请检查 macOS 权限"))
            }
            .font(.system(size: 12.5, weight: .medium)).foregroundStyle(check.ok ? Ink.green : Ink.red)
            if !check.message.trimmed.isEmpty && check.message != "连接成功"
                && (check.id != "desktop" || check.names.isEmpty)
            {
                caption(check.message.trimmed).textSelection(.enabled)
            }
            if !check.names.isEmpty {
                DisclosureGroup("查看工具列表") {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 145), spacing: 6, alignment: .leading)],
                        alignment: .leading, spacing: 6
                    ) {
                        ForEach(Array(check.names.enumerated()), id: \.offset) { item in
                            Text(item.element).font(.system(size: 11.5, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(item.element)
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
            }
        }
    }

    private func footer(_ server: ToolServer) -> some View {
        let changed = dirty(server)
        let ready = valid(server)
        let isNew = stored(server.id) == nil
        return HStack(spacing: 8) {
            if server.builtin {
                let pristine = !changed && ToolServer.defaults.contains(server)
                Button("恢复默认") { restore(server.id) }
                    .buttonStyle(SoftStyle()).disabled(pristine).opacity(pristine ? 0.55 : 1)
                    .help("恢复默认命令、参数、启用状态和智能体")
            } else if !isNew {
                Button {
                    remove(server.id)
                } label: {
                    Text("删除服务").foregroundStyle(Ink.red)
                }
                .buttonStyle(SoftStyle())
            }
            Spacer(minLength: 8)
            if changed && !ready {
                Text(server.builtin ? "请填写命令" : "填写名称和命令后才能保存")
                    .font(.system(size: 12)).foregroundStyle(Ink.amber)
            }
            if changed {
                Button(isNew ? "取消添加" : "放弃更改") {
                    if isNew { remove(server.id) } else { drafts[server.id] = nil }
                }
                .buttonStyle(SoftStyle())
            }
            Button("保存") { commit(server.id) }
                .buttonStyle(SolidStyle()).keyboardShortcut("s", modifiers: .command)
                .disabled(!changed || !ready).opacity(changed && ready ? 1 : 0.45)
                .help("保存更改（⌘S）")
        }
        .padding(.horizontal, 22).padding(.vertical, 10)
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label).font(.system(size: 12.5)).foregroundStyle(Ink.muted)
                .frame(width: 34, alignment: .leading).padding(.top, 4)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func caption(_ value: String) -> some View {
        Text(value).font(.system(size: 12)).lineSpacing(2).foregroundStyle(Ink.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Editing

    private func stored(_ id: String) -> ToolServer? { manager.profile.servers.first { $0.id == id } }

    private func cleaned(_ server: ToolServer) -> ToolServer {
        var copy = server
        copy.name = copy.name.trimmed
        copy.command = copy.command.trimmed
        copy.args.removeAll { $0.isEmpty }
        return copy
    }

    private func valid(_ server: ToolServer) -> Bool {
        !server.name.trimmed.isEmpty && !server.command.trimmed.isEmpty
    }

    private func dirty(_ server: ToolServer) -> Bool {
        guard let saved = stored(server.id) else { return true }
        return cleaned(server) != cleaned(saved)
    }

    /// Late callbacks from a text field must not bring a deleted service back.
    private func edit(_ id: String, _ change: (inout ToolServer) -> Void) {
        guard let original = drafts[id] ?? stored(id) else { return }
        var copy = original
        change(&copy)
        if copy != original { drafts[id] = copy }
    }

    /// Switches are stored immediately without also storing unfinished text edits.
    private func update(_ id: String, _ change: (inout ToolServer) -> Void) {
        if var saved = stored(id) {
            change(&saved)
            manager.save(saved)
            guard manager.problem == nil else { return }
        }
        if drafts[id] != nil { edit(id, change) }
    }

    private func text(_ server: ToolServer, _ path: WritableKeyPath<ToolServer, String>) -> Binding<String> {
        Binding(
            get: { (drafts[server.id] ?? stored(server.id) ?? server)[keyPath: path] },
            set: { value in
                edit(server.id) { $0[keyPath: path] = value }
            })
    }

    private func arguments(_ server: ToolServer) -> Binding<String> {
        Binding(
            get: { server.args.joined(separator: "\n") },
            set: { value in
                let lines = value.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
                edit(server.id) { $0.args = lines }
            })
    }

    private func commit(_ id: String) {
        guard let draft = drafts[id], valid(draft) else { return }
        let copy = cleaned(draft)
        manager.save(copy)
        if manager.problem == nil { drafts[id] = nil }
    }

    private func test(_ server: ToolServer) {
        manager.problem = nil
        if dirty(server) { commit(server.id) }
        guard manager.problem == nil else { return }
        manager.test(server.id)
    }

    private func add() {
        if let blank = fresh.first(where: { id in
            guard stored(id) == nil, let item = drafts[id] else { return false }
            return item.name.trimmed.isEmpty && item.command.trimmed.isEmpty && item.args.allSatisfy(\.isEmpty)
        }) {
            selected = blank
        } else {
            let server = ToolServer()
            drafts[server.id] = server
            fresh.append(server.id)
            selected = server.id
        }
        // The name field exists only after the new selection has rendered.
        let added = selected
        DispatchQueue.main.async {
            if selected == added { focus = .name }
        }
    }

    private func remove(_ id: String) {
        let ids = rows.map(\.id)
        let wasCurrent = current?.id == id
        if stored(id) != nil {
            manager.delete(id)
            guard manager.problem == nil else { return }
        }
        if wasCurrent, let index = ids.firstIndex(of: id) {
            selected = index + 1 < ids.count ? ids[index + 1] : index > 0 ? ids[index - 1] : nil
        }
        drafts[id] = nil
        fresh.removeAll { $0 == id }
    }

    private func restore(_ id: String) {
        guard let original = ToolServer.defaults.first(where: { $0.id == id }) else { return }
        manager.save(original)
        guard manager.problem == nil else { return }
        drafts[id] = nil
        manager.checks[id] = nil
    }

    private func move(_ direction: MoveCommandDirection) {
        let ids = rows.map(\.id)
        guard let index = ids.firstIndex(where: { $0 == current?.id }) else { return }
        switch direction {
        case .up: selected = ids[max(0, index - 1)]
        case .down: selected = ids[min(ids.count - 1, index + 1)]
        default: break
        }
    }

    private func prune() {
        fresh.removeAll { stored($0) != nil }
        drafts = drafts.filter { id, draft in
            // A trailing newline starts the next argument. Keep it when a switch updates the profile.
            guard let saved = stored(id) else { return fresh.contains(id) }
            return draft != saved
        }
    }

    /// Save complete edits on tab changes and on Done. Keep the editor visible if a write fails.
    private func saveEdits() -> Bool {
        manager.problem = nil
        var failed: (server: ToolServer, message: String)?
        for server in rows where dirty(server) && valid(server) {
            commit(server.id)
            if failed == nil, let message = manager.problem { failed = (server, message) }
        }
        guard let failed else { return true }
        selected = failed.server.id
        manager.problem = "「\(title(failed.server))」\(failed.message)"
        return false
    }

    private func openPrivacy(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) else { return }
        if !NSWorkspace.shared.open(url) {
            manager.problem = "无法打开系统设置，请手动前往“隐私与安全性”。"
        }
    }
}

/// A plain text view, because TextEditor can turn "--" and quotes into typographic characters.
private struct ToolArgumentEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = NSTextView(frame: .zero)
        view.delegate = context.coordinator
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .labelColor
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.smartInsertDeleteEnabled = false
        view.textContainerInset = NSSize(width: 3, height: 6)
        // Lines never wrap, so one visible line is always one argument.
        let unlimited = CGFloat.greatestFiniteMagnitude
        view.minSize = .zero
        view.maxSize = NSSize(width: unlimited, height: unlimited)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: unlimited, height: unlimited)
        view.setAccessibilityLabel("参数，每行一个")
        view.string = text

        let scroll = ToolArgumentScroll()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView, !view.hasMarkedText(), view.string != text else { return }
        view.string = text
        view.undoManager?.removeAllActions(withTarget: view)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ToolArgumentEditor
        init(_ parent: ToolArgumentEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
        }

        /// Tab moves through the form instead of adding a tab character to an argument.
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertTab(_:)):
                textView.window?.selectNextKeyView(nil)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                textView.window?.selectPreviousKeyView(nil)
                return true
            default:
                return false
            }
        }
    }
}

/// Lets the settings page keep scrolling when all arguments already fit.
private final class ToolArgumentScroll: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let fits = (documentView?.frame.height ?? 0) <= contentView.bounds.height + 1
        if fits && abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}
