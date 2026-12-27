import SwiftUI

struct PairingView: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var scanner = false
    @State private var enteringLink = false
    @State private var scanAfterDismiss = false
    @State private var tryOriginalAddress = true

    private var originalAddress: String? {
        guard tryOriginalAddress, scenePhase == .active, !scanner, !enteringLink else { return nil }
        return store.legacyAddress
    }

    var body: some View {
        GeometryReader { box in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 24)
                    Image("Brand").resizable().frame(width: 108, height: 108)
                        .accessibilityHidden(true)
                    Text("Liny").font(.system(size: 40, weight: .bold, design: .rounded))
                        .padding(.top, 6)
                    Text("在 iPhone 上接着做")
                        .font(.title3).foregroundStyle(.secondary).padding(.top, 6)
                    Spacer(minLength: 32)
                    VStack(spacing: 12) {
                        Text("在电脑上打开 Liny 的「手机控制」").font(.body.weight(.medium))
                        Text("Mac 按 ⇧⌘M，Windows 或 Linux 按 Ctrl + Shift + M")
                            .font(.footnote).foregroundStyle(.secondary)
                        Text(store.needsAddress
                                ? "已找到原配对。粘贴电脑当前的连接地址或扫码，待确认的任务会保留。"
                                : "开启连接，保持配对页打开。\n没有二维码时，点「配对新手机」。"
                        )
                            .foregroundStyle(.secondary)
                            .lineSpacing(4)
                    }
                    .multilineTextAlignment(.center)
                    Spacer(minLength: 28)
                    if !store.issue.isEmpty {
                        Label(store.issue, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red).font(.subheadline).padding(.bottom, 16)
                    }
                    if let address = store.legacyAddress {
                        Text(address).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button(tryOriginalAddress ? "停止验证原地址" : "重试原地址") {
                            tryOriginalAddress.toggle()
                        }
                        .frame(minHeight: 44).accessibilityIdentifier("pair.retryOriginal")
                        .disabled(!tryOriginalAddress && store.pairing)
                    }
                    VStack(spacing: 10) {
                        Button {
                            scanner = true
                        } label: {
                            Group {
                                if store.pairing {
                                    ProgressView(store.needsAddress ? "正在验证地址…" : "正在配对…").tint(.white)
                                } else {
                                    Label(store.needsAddress ? "扫码恢复连接" : "扫码连接电脑", systemImage: "qrcode.viewfinder")
                                }
                            }
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .accessibilityIdentifier("pair.scan")
                        Button(store.needsAddress ? "粘贴连接地址" : "粘贴配对链接") { enteringLink = true }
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
        .task(id: originalAddress) {
            guard let originalAddress else { return }
            await store.updateAddress(originalAddress)
            if !Task.isCancelled { tryOriginalAddress = false }
        }
        .sheet(isPresented: $scanner) {
            QRScanner { raw in
                scanner = false
                Task { await store.pair(raw) }
            }
        }
        .sheet(
            isPresented: $enteringLink,
            onDismiss: {
                guard scanAfterDismiss else { return }
                scanAfterDismiss = false
                scanner = true
            }
        ) {
            ManualPairing(recovering: store.needsAddress) {
                scanAfterDismiss = true
                enteringLink = false
            }
        }
    }
}

private struct ManualPairing: View {
    let recovering: Bool
    let scan: () -> Void
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var attempted = false
    @FocusState private var focused: Bool

    private var value: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func connect() {
        let raw = value
        guard !store.pairing, !raw.isEmpty else { return }
        focused = false
        attempted = true
        Task { await store.pair(raw) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        SecureField(recovering ? "连接地址或配对链接" : "粘贴完整链接", text: $link)
                            .keyboardType(.URL).textInputAutocapitalization(.never)
                            .autocorrectionDisabled().focused($focused)
                            .accessibilityIdentifier("pair.link")
                            .submitLabel(.go).onSubmit(connect)
                            .onChange(of: link) { _, _ in attempted = false }
                        if !link.isEmpty {
                            Button {
                                link = ""
                                focused = true
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("清空输入")
                        }
                    }
                    if attempted && !store.pairing && !store.issue.isEmpty {
                        Label(store.issue, systemImage: "exclamationmark.circle")
                            .font(.subheadline).foregroundStyle(.red)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text(verbatim: store.issue))
                            .accessibilityIdentifier("pair.issue")
                    }
                } footer: {
                    Text(recovering
                        ? "在电脑的「手机控制」中点「复制地址」。原设备验证成功后会继续使用已有配对。"
                            : "在电脑的「手机控制」中点「复制配对链接」，保持窗口打开。没有二维码时，先点「配对新手机」。")
                }
                Section {
                    if store.pairing {
                        ProgressView(recovering ? "正在验证地址…" : "正在配对…")
                    } else {
                        Button(attempted ? "重试连接" : recovering ? "恢复连接" : "连接电脑", action: connect)
                            .disabled(value.isEmpty)
                            .accessibilityIdentifier("pair.connect")
                    }
                    Button(action: scan) {
                        Label("改用扫码", systemImage: "qrcode.viewfinder")
                    }
                    .accessibilityIdentifier("pair.scan")
                }
            }
            .disabled(store.pairing)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(recovering ? "恢复连接" : "粘贴配对链接").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.pairing ? "返回" : "取消") { dismiss() }
                }
            }
            .onAppear { focused = true }
        }
    }
}
