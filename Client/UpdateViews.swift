import AppKit
import SwiftUI

extension AppUpdater {
    static let shared = AppUpdater(
        bundle: .main, root: Identity.root.appendingPathComponent("Updates", isDirectory: true), defaults: .standard)
}

/// Shared by the settings page and the sheet behind 「检查更新…」.
struct UpdatePanel: View {
    @ObservedObject var updater: AppUpdater
    /// Turns that keep running outside the app, and whether a file write must finish first.
    let running: Int
    let writing: Bool
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Text(detail).font(.system(size: 12)).foregroundStyle(failed ? Ink.amber : Ink.muted)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                actions.fixedSize()
            }
            if case .downloading(let value) = updater.phase {
                ProgressView(value: value).tint(Ink.accent).accessibilityLabel("下载进度")
            }
            if let release = updater.release, !release.notes.isEmpty {
                ScrollView {
                    Text(verbatim: release.notes).font(.system(size: 12.5)).lineSpacing(4)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                .frame(maxHeight: 180).fixedSize(horizontal: false, vertical: true)
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Ink.line))
            }
            Toggle("自动检查更新", isOn: $updater.automatic).toggleStyle(.switch).controlSize(.small)
                .help("启动后和运行期间每 6 小时检查一次，下载和安装由你确认。")
        }
        .alert("重启并更新到 Liny \(updater.release?.version ?? "")？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("重启并更新") { updater.restart() }
        } message: {
            Text("\(running) 项任务正在进行。已在执行的任务会继续，重启后接着显示进度。打开的终端和正在运行的本机命令会结束。")
        }
    }

    private var failed: Bool {
        if case .failed = updater.phase { return true }
        return false
    }

    private var title: String {
        guard let release = updater.release else { return "Liny \(updater.version)" }
        return updater.phase == .ready ? "Liny \(release.version) 已下载" : "Liny \(release.version) 可以更新"
    }

    private var detail: String {
        switch updater.phase {
        case .idle: return "当前构建 \(updater.build)"
        case .checking: return "正在检查更新…"
        case .current: return "已是最新版本"
        case .available:
            let size = ByteCountFormatter.string(fromByteCount: updater.release?.size ?? 0, countStyle: .file)
            return "当前版本 \(updater.version)，下载大小 \(size)"
        case .downloading(let value): return "正在下载 \(Int(value * 100))%"
        case .preparing: return "正在核对签名…"
        case .ready: return writing ? "正在写入项目文件，完成后即可重启。" : "重启 Liny 后生效，会话和草稿会保留。"
        case .restarting: return "正在重启…"
        case .failed(let message): return message
        }
    }

    @ViewBuilder private var actions: some View {
        switch updater.phase {
        case .checking, .preparing, .restarting: Waiting().padding(.top, 4)
        case .downloading: Button("取消") { updater.cancelDownload() }.buttonStyle(SoftStyle())
        case .available: Button("下载更新") { updater.download() }.buttonStyle(SolidStyle())
        case .ready:
            Button("重启并更新") { if running > 0 { confirming = true } else { updater.restart() } }
                .buttonStyle(SolidStyle()).disabled(writing)
        case .failed where updater.release != nil:
            Button("重新下载") { updater.download() }.buttonStyle(SoftStyle())
        case .idle, .current, .failed: Button("检查更新") { updater.check() }.buttonStyle(SoftStyle())
        }
    }
}

struct UpdateSheet: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            SheetTop(title: "软件更新", dismiss: { dismiss() })
            UpdatePanel(updater: .shared, running: ws.runningCount, writing: ws.isWritingFiles)
                .padding(.horizontal, 22).padding(.vertical, 18)
        }
        .frame(width: 520).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
    }
}

/// Appears in the sidebar only while a newer version is waiting.
struct UpdateNotice: View {
    @ObservedObject var updater: AppUpdater
    let open: () -> Void

    var body: some View {
        if let release = updater.release {
            Button(action: open) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle").foregroundStyle(Ink.accent).frame(width: 17)
                    Text(updater.phase == .ready ? "重启以更新" : "有新版本")
                    Spacer()
                    Text(verbatim: release.version).font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.muted)
                }.padding(.horizontal, 10).frame(height: 31)
            }.buttonStyle(HoverStyle()).help("查看 Liny \(release.version) 的更新内容")
        }
    }
}

extension Workspace {
    /// Quitting here would leave a merge half finished. Agents themselves run in separate processes.
    var isWritingFiles: Bool {
        !localOps.isEmpty || active.contains { ["merge", "receive"].contains($0.phase) }
    }
}
