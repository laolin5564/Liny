import SwiftUI

struct WorkspaceMenuItems: View {
    @ObservedObject var ws: Workspace
    var keys = true

    private func item(
        _ title: String, _ icon: String, _ key: KeyEquivalent,
        _ modifiers: EventModifiers = [.command, .shift], action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Label(title, systemImage: icon) }
            .keyboardShortcut(keys ? KeyboardShortcut(key, modifiers: modifiers) : nil)
    }
    var body: some View {
        item("已有会话与项目…", "bubble.left.and.text.bubble.right", "o", [.command, .option]) { ws.showDiscovery() }
        item("快速打开文件…", "doc.text.magnifyingglass", "p", [.command]) { ws.showProjectTool(.files) }
        item("快捷操作…", "bolt", "p") { ws.quickActionsOpen = true }
        item("项目记忆…", "bookmark", "i") { ws.openProjectMemory() }
        item(ws.webOpen ? "关闭网页预览" : "网页预览与批注", "safari", "e") { ws.toggleWeb() }
        item("Git 工作树…", "arrow.triangle.branch", "g") { ws.showProjectTool(.trees) }
        Divider()
        item("任务看板…", "rectangle.split.3x1", "k") { ws.boardOpen = true }
        Button { ws.routinesOpen = true } label: { Label("定时任务…", systemImage: "clock.arrow.2.circlepath") }
        item("用量统计…", "chart.bar", "u") { ws.usageOpen = true }
        item("电脑与 MCP 工具…", "desktopcomputer", "m", [.command, .option]) { ws.settingsPage = .tools }
        Divider()
        item("恢复刚关闭的标签", "arrow.uturn.backward", "t", [.command, .option]) { ws.reopenTab() }
            .disabled(ws.lastClosedTab == nil)
        Button { ws.shortcutsOpen = true } label: { Label("快捷键速查…", systemImage: "keyboard") }
        Button("自定义侧栏…") { ws.settingsPage = .sidebar }
    }
}

struct WorkspaceMenu: View {
    @ObservedObject var ws: Workspace
    var body: some View {
        Menu {
            WorkspaceMenuItems(ws: ws, keys: false)
        } label: {
            Image(systemName: "square.grid.2x2").font(.system(size: 15)).frame(width: 24, height: 28)
        }.compactMenu().help("工作区工具").accessibilityLabel("工作区工具")
    }
}

extension Workspace {
    enum ProjectTool { case files, trees }
    func showProjectTool(_ tool: ProjectTool) {
        if currentProject == nil { chooseProject() }
        guard currentProject != nil else { return }
        switch tool {
        case .files: quickOpen = true
        case .trees: worktreesOpen = true
        }
    }
}
