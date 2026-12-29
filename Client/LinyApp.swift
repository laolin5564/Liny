import AppKit
import Darwin
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        NSApplication.shared.setActivationPolicy(.regular)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        Workspace.shared.boot()
        if let message = AppUpdater.shared.launched() { Workspace.shared.tell(message) }
        AppUpdater.shared.start()
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationDidBecomeActive(_ notification: Notification) { Workspace.shared.resume() }
    func applicationWillTerminate(_ notification: Notification) { Workspace.shared.close() }
    func application(_ application: NSApplication, open urls: [URL]) {
        for u in urls { Workspace.shared.openProject(u) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { sender.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil) }
        return true
    }
}

@main
struct LinyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var ws = Workspace.shared
    @State private var panel: WorkspacePanel?

    var body: some Scene {
        Window("Liny", id: "workspace") {
            RootView()
                .environmentObject(ws)
                .environment(\.workspacePanel, $panel)
                .sheet(item: $panel) { target in
                    switch target {
                    case .conversations: ConversationSwitcher(ws: ws)
                    case .draft(let id): DraftEditorSheet(ws: ws, session: id)
                    }
                }
                .preferredColorScheme(
                    ws.library.appearance == "light" ? .light : ws.library.appearance == "dark" ? .dark : nil
                )
                .frame(minWidth: 760, minHeight: 530)
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) {
                    _ in
                    ws.connect()
                    ws.runRoutines(at: .now)
                }
                .onOpenURL { url in if url.isFileURL { ws.openProject(url) } }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1210, height: 810)
        .commands {
            CommandGroup(after: .appInfo) {
                if AppUpdater.shared.enabled {
                    Button("检查更新…") {
                        ws.updateOpen = true
                        AppUpdater.shared.check()
                    }
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("新对话") { ws.newConversation() }.keyboardShortcut("n")
                Button("导入项目与会话…") { ws.showDiscovery() }
                Button("打开项目…") { ws.chooseProject() }.keyboardShortcut("o")
                Button("添加附件…") { ws.addFiles() }.keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { ws.settingsPage = .general }.keyboardShortcut(",")
            }
            CommandMenu("对话") {
                Button("自由对话") { ws.openScratch() }.keyboardShortcut("n", modifiers: [.command, .shift])
                Button("多人协作") { ws.prepareTeam() }.keyboardShortcut("t", modifiers: [.command, .shift])
                Button("智能体") { ws.settingsPage = .agents }.keyboardShortcut("a", modifiers: [.command, .option])
                Button("我的 Bot") { ws.settingsPage = .bots }.keyboardShortcut("b", modifiers: [.command, .option])
                Button("手机控制") { ws.settingsPage = .phone }.keyboardShortcut("m", modifiers: [.command, .shift])
                Divider()
                Button("查找当前对话…") { ws.findOpen = true }.keyboardShortcut("f")
                Button("搜索对话") { ws.search() }.keyboardShortcut("k")
                Button("回到输入框") { ws.focusID += 1 }.keyboardShortcut("l")
                Button("切回上次查看的标签") { ws.returnToPreviousTab() }
                    .keyboardShortcut("j", modifiers: [.option, .command])
                    .disabled(ws.previousOpenTab == nil)
                Button("上一个对话") { ws.moveSelection(-1) }.keyboardShortcut("[", modifiers: [.command, .shift])
                Button("下一个对话") { ws.moveSelection(1) }.keyboardShortcut("]", modifiers: [.command, .shift])
                Divider()
                Button("重新命名") { ws.renameID = ws.library.selected }.disabled(ws.current == nil)
                Button("归档对话") { if let id = ws.library.selected { ws.archive(id) } }.disabled(ws.current == nil)
                Button("删除对话", role: .destructive) {
                    if let id = ws.library.selected { ws.deleteConversation(id) }
                }.disabled(ws.current == nil)
                Button("已归档的对话") { ws.archivedOpen = true }
                Divider()
                Button("定时任务") { ws.routinesOpen = true }.keyboardShortcut("j", modifiers: [.command, .shift])
                Button("任务收件箱") { ws.tasksOpen = true }.keyboardShortcut("j")
                Button("停止当前任务") { if let t = ws.currentRunning { ws.command("cancel", t) } }
                    .keyboardShortcut(".", modifiers: .command).disabled(ws.currentRunning?.canCancel != true)
                Button(ws.isEnabled("claude") ? "刷新模型连接" : "刷新智能体连接") { ws.connect() }.keyboardShortcut("r", modifiers: [.command, .shift])
            }
            CommandMenu("工作区") {
                WorkspaceMenuItems(ws: ws).environment(\.workspacePanel, $panel)
            }
            CommandMenu("模型") {
                // Resolve the catalog once per menu update, keeping gaps in the numbered shortcuts.
                let shortcuts = ws.isEnabled("claude") ? ws.catalog.shortcuts : []
                ForEach(Options.versions.indices, id: \.self) { i in
                    let slot = Options.versions[i]
                    if let item = shortcuts.first(where: { $0.alias == slot.0 || $0.id == slot.1 }) {
                        Button {
                            ws.chooseClaudeModel(item.id)
                        } label: {
                            if ws.options.agent == "claude" && ws.options.model == item.id {
                                Label(item.title, systemImage: "checkmark")
                            } else {
                                Text(item.title)
                            }
                        }.keyboardShortcut(KeyEquivalent(Character(String(i + 1))), modifiers: .command)
                    }
                }
                ModelMenuContents(ws: ws, includePrimary: false)
            }

            CommandGroup(after: .sidebar) {
                Button(ws.sidebarVisible ? "隐藏侧栏" : "显示侧栏") { ws.sidebarVisible.toggle() }.keyboardShortcut("b")
                Button(ws.inspectorVisible ? "隐藏差异" : "查看差异") { ws.toggleInspector() }.keyboardShortcut(
                    "d", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .help) {
                Button("快捷键速查…") { ws.shortcutsOpen.toggle() }.keyboardShortcut("/", modifiers: .command)
            }
        }
    }
}
