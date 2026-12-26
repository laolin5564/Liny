import SwiftUI

struct PairingView: View {
    @EnvironmentObject private var store: PhoneStore
    @State private var scanner = false
    @State private var enteringLink = false

    var body: some View {
        GeometryReader { box in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 32)
                    Image("Brand").resizable().frame(width: 108, height: 108)
                        .accessibilityHidden(true)
                    Text("Liny").font(.system(size: 40, weight: .bold, design: .rounded))
                        .padding(.top, 6)
                    Text("在 iPhone 上接着做")
                        .font(.title3).foregroundStyle(.secondary).padding(.top, 6)
                    Spacer(minLength: 42)
                    VStack(spacing: 16) {
                        Text("在电脑上打开 Liny 的「手机控制」").font(.body.weight(.medium))
                        Text("Mac 按 ⇧⌘M，Windows 或 Linux 按 Ctrl + Shift + M")
                            .font(.footnote).foregroundStyle(.secondary)
                        Text(store.needsAddress
                            ? "已找到原配对。请粘贴电脑的连接地址，或扫码补全地址。待确认的任务会保留。"
                            : "开启连接并扫描二维码。\n已有配对时，点「配对新手机」。")
                            .foregroundStyle(.secondary)
                            .lineSpacing(4)
                    }
                    .multilineTextAlignment(.center)
                    Spacer(minLength: 40)
                    if !store.issue.isEmpty {
                        Label(store.issue, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red).font(.subheadline).padding(.bottom, 16)
                    }
                    VStack(spacing: 10) {
                        Button {
                            scanner = true
                        } label: {
                            Group {
                                if store.pairing {
                                    ProgressView("正在配对…").tint(.white)
                                } else {
                                    Label("扫码连接电脑", systemImage: "qrcode.viewfinder")
                                }
                            }
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .accessibilityIdentifier("pair.scan")
                        Button(store.needsAddress ? "粘贴原连接地址" : "粘贴配对链接") { enteringLink = true }
                            .frame(minHeight: 44).accessibilityIdentifier("pair.manual")
                        if store.needsAddress {
                            Button("移除旧配对与待确认记录", role: .destructive) { store.clearLegacyPairing() }
                        }
                    }
                    .disabled(store.pairing)
                    .padding(.bottom, 22)
                }
                .frame(maxWidth: 400).padding(.horizontal, 28)
                .frame(maxWidth: .infinity, minHeight: box.size.height)
            }
        }
        .sheet(isPresented: $scanner) {
            QRScanner { raw in
                scanner = false
                Task { await store.pair(raw) }
            }
        }
        .sheet(isPresented: $enteringLink) {
            ManualPairing(recovering: store.needsAddress) { raw in
                enteringLink = false
                Task { await store.pair(raw) }
            }
        }
    }
}

private struct ManualPairing: View {
    let recovering: Bool
    let pair: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(recovering ? "粘贴连接地址或完整配对链接" : "粘贴完整链接", text: $link)
                        .keyboardType(.URL).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().focused($focused)
                        .accessibilityIdentifier("pair.link")
                        .onSubmit { if !link.isEmpty { pair(link) } }
                } footer: {
                    Text(recovering
                        ? "在电脑的「手机控制」中点「复制地址」。原设备验证成功后会继续使用已有配对。"
                        : "在电脑的「手机控制」中点「复制配对链接」，保持窗口打开。已有配对时，先点「配对新手机」。")
                }
                Button("连接电脑") { pair(link) }
                    .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("pair.connect")
            }
            .navigationTitle(recovering ? "恢复连接" : "粘贴配对链接").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
            .onAppear { focused = true }
        }
    }
}
