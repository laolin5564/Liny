import SwiftUI

extension CodexAccess {
    fileprivate var title: String {
        switch self {
        case .ask: return "请求批准"
        case .auto: return "帮我批准"
        case .full: return "完全访问权限"
        }
    }

    fileprivate var summary: String {
        switch self {
        case .ask: return "编辑项目外的文件或联网时向你请求批准"
        case .auto: return "由 Codex 评估操作风险并代你审批"
        case .full: return "允许使用互联网和读写这台 Mac 上的文件"
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .ask: return "hand.raised"
        case .auto: return "checkmark.shield"
        case .full: return "lock.open"
        }
    }
}

struct CodexPermissionMenu: View {
    @EnvironmentObject private var ws: Workspace
    @State private var showing = false

    var body: some View {
        let current = ws.codexAccess
        Button {
            showing.toggle()
        } label: {
            ViewThatFits(in: .horizontal) {
                Text(current == .full ? "完全访问" : current.title).fixedSize()
                Image(systemName: current.symbol).frame(width: 15)
            }
            .font(.system(size: 12.5, weight: .medium))
            .padding(.horizontal, 9).frame(height: 26)
            .foregroundStyle(current == .full ? Ink.accent : Ink.text)
            .background(Ink.flat, in: Capsule())
            .overlay(Capsule().strokeBorder(current == .full ? Ink.accent.opacity(0.35) : Ink.line))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("codexAccess")
        .accessibilityLabel("Codex 权限，" + current.title)
        .help(current.summary)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("应如何批准 ChatGPT 操作？")
                    Spacer()
                    Text("下一轮任务生效").font(.system(size: 11))
                }
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                .padding(.horizontal, 9).padding(.vertical, 6)
                ForEach(CodexAccess.allCases, id: \.self) { option in
                    Button {
                        ws.codexAccess = option
                        showing = false
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(option.title).font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(option == .full ? Ink.accent : Ink.text)
                                Text(option.summary).font(.system(size: 12)).foregroundStyle(Ink.muted)
                            }
                            Spacer()
                            if option == current {
                                Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Ink.accent)
                            }
                        }.padding(.horizontal, 9).padding(.vertical, 7)
                    }
                    .buttonStyle(HoverStyle())
                    .accessibilityIdentifier("codexAccess." + option.rawValue)
                    .accessibilityAddTraits(option == current ? .isSelected : [])
                }
            }.padding(7).frame(width: 318)
        }
    }
}

struct CodexApprovalCard: View {
    @EnvironmentObject private var ws: Workspace
    let jid: String
    let request: CodexApproval

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(request.title).font(.system(size: 14, weight: .semibold)).textSelection(.enabled)
                Spacer(minLength: 4)
                IconAction("doc.on.doc", "复制审批内容", size: 12, length: 22) {
                    ws.copy([request.title, request.detail].joined(separator: "\n"))
                }
            }
            if !request.detail.isEmpty {
                ViewThatFits(in: .vertical) {
                    detail.fixedSize(horizontal: false, vertical: true)
                    ScrollView { detail }
                }.frame(maxHeight: 94)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) { choices }.fixedSize()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), alignment: .leading)], spacing: 6) { choices }
            }
        }
        .padding(12)
        .background(Ink.input, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Ink.rim))
        .accessibilityIdentifier("codexApproval")
    }

    private var detail: some View {
        Text(request.detail).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
            .lineSpacing(2).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var choices: some View {
        ForEach(request.choices) { choice in
            Button {
                ws.respondToCodex(jid: jid, requestID: request.id, choice: choice.id)
            } label: {
                Text(choice.label).foregroundStyle(choice.id == "accept" ? Ink.accent : Ink.text)
            }
            .buttonStyle(SoftStyle())
            .accessibilityIdentifier("codexApproval." + choice.id)
        }
    }
}
