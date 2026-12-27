import AppKit
import SwiftUI

struct DiscoveryView: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var query: String
    @State private var source = ""
    @State private var folder: String?
    @State private var expanded: String?
    @FocusState private var searching: Bool

    init(initialQuery: String) { _query = State(initialValue: initialQuery) }

    private var visibleSources: [String] {
        DiscoveryIndex.sources.filter { (source.isEmpty || source == $0) && ws.isEnabled($0) }
    }

    private var loading: Bool { !ws.discovery.loading.isDisjoint(with: visibleSources) }

    private var errors: [String] {
        visibleSources.compactMap { ws.discovery.loading.contains($0) ? nil : ws.discovery.issues[$0] }
    }

    private func clearSearch() {
        query = ""
        searching = true
    }

    private func refresh() {
        ws.importReport = nil
        ws.scanHistory()
    }

    var body: some View {
        let result = ws.discovery.results(source: source, query: query, folder: folder)
        VStack(spacing: 0) {
            SheetTop(title: "导入项目与会话", subtitle: "\(result.folders.count) 个项目 · \(result.total) 条会话") { dismiss() }
            filters
            DividerLine()
            HStack(spacing: 0) {
                projects(result)
                DividerLine(vertical: true)
                sessions(result)
            }
            DividerLine()
            status
        }
        .frame(width: 870, height: 574)
        .background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onAppear { searching = true }
        .onChange(of: source) { _, _ in
            folder = nil
            expanded = nil
            ws.importReport = nil
        }
        .onChange(of: query) { _, _ in
            expanded = nil
            ws.importReport = nil
        }
        .onChange(of: folder) { _, _ in
            expanded = nil
            ws.importReport = nil
        }
    }

    private var filters: some View {
        HStack(spacing: 13) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                TextField("搜索标题、路径或会话编号", text: $query)
                    .textFieldStyle(.plain).focused($searching)
                if !query.isEmpty {
                    IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 18, action: clearSearch)
                }
            }
            .padding(.horizontal, 10).frame(height: 31)
            .background(Ink.input, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(searching ? Ink.accent : Ink.rim))
            Picker("来源", selection: $source) {
                Text("全部来源").tag("")
                if ws.isEnabled("codex") { Text("Codex").tag("codex") }
                if ws.isEnabled("agy") { Text("Antigravity").tag("agy") }
                if ws.isEnabled("claude") { Text("Claude Code").tag("claude") }
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            Button(action: refresh) {
                if ws.discovery.loading.isEmpty {
                    Image(systemName: "arrow.clockwise").frame(width: 27, height: 28)
                } else {
                    Waiting().frame(width: 27, height: 28)
                }
            }.buttonStyle(HoverStyle()).disabled(!ws.ready || !ws.discovery.loading.isEmpty)
                .help("刷新会话与项目  ⌘R").accessibilityLabel("刷新会话与项目").keyboardShortcut("r")
        }.padding(.horizontal, 19).frame(height: 55)
    }

    private func projects(_ result: DiscoveryResults) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                projectRow("全部会话", "bubble.left.and.text.bubble.right", nil, result.total)
                projectRow("未关联项目", "tray", DiscoveryIndex.unassigned, result.unassigned)
                ForEach([false, true], id: \.self) { remote in
                    let rows = result.folders.filter { $0.remote == remote }
                    if !rows.isEmpty {
                        Text(remote ? "远程 Mac" : "本机")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.muted)
                            .padding(.top, 11).padding(.leading, 9).padding(.bottom, 3)
                        ForEach(rows) { ref in
                            projectRow(
                                ref.name, ref.canOpen || ref.remote ? "folder" : "folder.badge.questionmark",
                                ref.id, result.counts[ref.id, default: 0]
                            ).help(ref.path)
                        }
                    }
                }
            }.padding(10)
        }.frame(width: 224).background(Ink.side)
    }

    private func projectRow(_ name: String, _ icon: String, _ key: String?, _ count: Int) -> some View {
        Button {
            folder = key
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 17).foregroundStyle(folder == key ? Ink.accent : Ink.muted)
                Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 3)
                Text(String(count)).font(.system(size: 11)).foregroundStyle(Ink.muted).monospacedDigit()
            }.padding(.horizontal, 9).frame(height: 33)
        }.buttonStyle(HoverStyle(chosen: folder == key))
            .accessibilityAddTraits(folder == key ? .isSelected : [])
    }

    private func sessions(_ result: DiscoveryResults) -> some View {
        VStack(spacing: 0) {
            if let key = folder {
                let ref = result.folders.first { $0.id == key }
                let unassigned = key == DiscoveryIndex.unassigned
                let path =
                    ref?.path
                    ?? (unassigned ? "可指定本机项目或导入自由对话" : String(key.drop(while: { $0 != ":" }).dropFirst()))
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: ref?.name ?? (unassigned ? "未关联项目" : "已筛选项目"))
                            .fontWeight(.medium).lineLimit(1)
                        Text(verbatim: path)
                            .font(.system(size: 11)).foregroundStyle(Ink.muted)
                            .lineLimit(1).truncationMode(.middle).help(path)
                    }
                    Spacer()
                    if let ref, ref.canOpen {
                        Button("打开目录") { ws.openFoundProject(ref) }.buttonStyle(SoftStyle())
                            .help("在 Liny 打开这个项目，不带入外部会话")
                    }
                    if !result.sessions.isEmpty {
                        importControls(result.sessions, folder: ref, batch: true)
                    }
                    IconAction("xmark", "清除项目筛选", size: 12) { folder = nil }
                }.padding(.horizontal, 20).frame(height: 57)
                DividerLine()
            }
            if result.sessions.isEmpty {
                emptySessions(result)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(result.sessions) { item in row(item) }
                    }.padding(9)
                }.id([source, query, folder ?? ""])
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptySessions(_ result: DiscoveryResults) -> some View {
        let unavailable = !visibleSources.isEmpty && errors.count == visibleSources.count
        return ContentUnavailableView {
            if visibleSources.isEmpty {
                Label("尚未启用会话来源", systemImage: "text.bubble")
            } else if !ws.ready || loading {
                Label(ws.ready ? "正在读取会话" : "正在连接本地服务", systemImage: "clock")
            } else if unavailable {
                Label("暂时无法读取会话", systemImage: "exclamationmark.triangle")
            } else {
                Label("没有匹配的会话", systemImage: "text.bubble")
            }
        } description: {
            if visibleSources.isEmpty {
                Text("启用 Codex、Antigravity 或 Claude Code 后即可导入历史会话。")
            } else if ws.ready && !loading {
                if unavailable {
                    Text("检查连接后刷新，或尝试其他来源。")
                } else if folder != nil && result.total > 0 {
                    Text("清除项目筛选可查看 \(result.total) 条匹配的会话。")
                } else {
                    Text("试试其他关键词或切换来源。")
                }
            }
        } actions: {
            if folder != nil && result.total > 0 { Button("查看全部匹配") { folder = nil } }
            if !query.isEmpty { Button("清空搜索", action: clearSearch) }
            if !source.isEmpty { Button("查看全部来源") { source = "" } }
            if ws.ready && ws.discovery.loading.isEmpty && !errors.isEmpty {
                Button("重新读取", action: refresh)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ item: DiscoveredSession) -> some View {
        let active = expanded == item.id
        let ref = target(for: item)
        let location = item.folders.first(where: { $0.id == folder }) ?? ref
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    expanded = active ? nil : item.id
                    ws.importReport = nil
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: active ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(active ? Ink.accent : Ink.hint)
                            .frame(width: 12)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: item.title).font(.system(size: 13, weight: .medium)).lineLimit(
                                active ? 3 : 1)
                            HStack(spacing: 7) {
                                Text(item.agent).foregroundStyle(Ink.accent)
                                Text(item.origin)
                                Text("·")
                                Text(verbatim: location?.name ?? item.location).lineLimit(1).truncationMode(.middle)
                                    .help(location?.path ?? item.location)
                            }.font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                        }
                        Spacer(minLength: 5)
                        if item.updated > 0 {
                            Text(item.updated.relativeLabel).font(.system(size: 11)).monospacedDigit().foregroundStyle(
                                Ink.hint)
                        }
                    }.padding(.horizontal, 11).padding(.vertical, 10).contentShape(Rectangle())
                }.buttonStyle(HoverStyle(chosen: active))
                    .accessibilityValue(active ? "已展开" : "已折叠")
                let copy = ws.historyCopy(item, in: ref?.path ?? Identity.chat.path)
                if let sid = copy {
                    Button("回到对话") {
                        ws.discoveryOpen = false
                        ws.select(sid)
                    }.buttonStyle(SoftStyle())
                } else {
                    Button("在 Liny 续聊") { ws.beginHistory([item], into: destination(ref)) }
                        .buttonStyle(SoftStyle()).disabled(ws.historyImport != nil)
                        .help(ref.map { "导入到 " + $0.path } ?? "导入为自由对话，展开可指定项目")
                }
            }.padding(.trailing, 8)
            if active { details(item) }
        }.background(active ? Ink.flat : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private func details(_ item: DiscoveredSession) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(item.paths, id: \.self) { path in
                Text(verbatim: path).font(.system(size: 11.5)).textSelection(.enabled)
                    .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Text(verbatim: item.native).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                IconAction("doc.on.doc", "复制会话编号", size: 12, length: 21) {
                    copy(item.native, "已复制会话编号")
                }
                Spacer()
                if item.updated > 0 {
                    Text(Date(timeIntervalSince1970: item.updated).formatted(date: .numeric, time: .shortened))
                        .font(.system(size: 11))
                }
            }.foregroundStyle(Ink.muted)
            HStack(spacing: 8) {
                if let sid = item.linked, ws.library.sessions.contains(where: { $0.id == sid }) {
                    Button("查看 Liny 原对话") { ws.openLinkedSession(item) }.buttonStyle(SoftStyle())
                }
                importControls([item], folder: target(for: item), batch: false)
                Text(target(for: item).map { "默认导入到 " + $0.name } ?? "默认导入到自由对话")
                    .font(.system(size: 11.5)).foregroundStyle(Ink.muted).lineLimit(1)
            }
        }.padding(.horizontal, 14).padding(.leading, 17).padding(.bottom, 14)
    }

    private func target(for item: DiscoveredSession) -> DiscoveredFolder? {
        // A multi-folder session must never silently switch to a different project.
        if let folder { return item.folders.first(where: { $0.id == folder && $0.canOpen }) }
        return item.folders.first(where: \.canOpen)
    }

    private func destination(_ folder: DiscoveredFolder?) -> URL? {
        guard let folder, folder.canOpen else { return nil }
        return URL(fileURLWithPath: folder.path, isDirectory: true)
    }

    @ViewBuilder private func importControls(_ rows: [DiscoveredSession], folder: DiscoveredFolder?, batch: Bool)
        -> some View
    {
        HStack(spacing: 5) {
            if batch {
                Button(folder?.canOpen == true ? "导入项目（\(rows.count)）" : "指定项目导入（\(rows.count)）") {
                    if let path = destination(folder) {
                        ws.beginHistory(rows, into: path)
                    } else {
                        ws.chooseHistoryFolder(rows)
                    }
                }.buttonStyle(SolidStyle()).fixedSize().help("导入当前筛选下的全部会话，跳过已导入的记录")
            }
            Menu {
                Button("选择本机文件夹…") { ws.chooseHistoryFolder(rows) }
                Button("自由对话") { ws.beginHistory(rows, into: nil) }
                let projects = ws.recentProjects.filter { $0.path != Identity.chat.path }
                if !projects.isEmpty {
                    Divider()
                    ForEach(projects) { project in
                        Button(
                            projects.contains(where: { $0.id != project.id && $0.name == project.name })
                                ? project.path : project.name
                        ) {
                            ws.beginHistory(rows, into: project.url)
                        }
                    }
                }
            } label: {
                if batch {
                    Image(systemName: "chevron.down").frame(width: 24, height: 26).contentShape(Rectangle())
                } else {
                    Label("指定项目导入", systemImage: "folder.badge.plus")
                }
            }.compactMenu().help("指定接收会话的项目").accessibilityLabel("指定项目导入")
        }.disabled(ws.historyImport != nil)
    }

    private var status: some View {
        let errors = self.errors
        return HStack(spacing: 8) {
            if let batch = ws.historyImport {
                Waiting()
                Text("导入中  \(batch.processed) / \(batch.queue.count)").monospacedDigit()
                Text(verbatim: batch.active.title).lineLimit(1)
                Spacer()
                Button(batch.stopping ? "正在停止" : "停止导入") { ws.historyImport?.stopping = true }
                    .buttonStyle(SoftStyle()).disabled(batch.stopping)
            } else if let notice = ws.importReport {
                Text(notice).lineLimit(1).help(notice)
                IconAction("xmark", "关闭提示", size: 10, length: 20) { ws.importReport = nil }
            } else if !ws.ready {
                Text("正在连接 Liny 本地服务…")
            } else if let problem = errors.first {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Ink.amber)
                Text(problem).lineLimit(1).help(errors.joined(separator: "\n"))
            } else if loading {
                Text("正在读取会话…")
            } else {
                Text("选左侧项目可批量导入。续聊保存在 Liny，原会话不变。")
            }
            if ws.historyImport == nil {
                Spacer()
                if ws.discovery.scanned != .distantPast { Text(ws.discovery.scanned, style: .time).monospacedDigit() }
            }
        }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 20).frame(height: 40)
    }

    private func copy(_ value: String, _ message: String) {
        ws.copy(value)
        ws.importReport = message
    }
}
