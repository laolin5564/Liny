import AVFoundation
import SwiftUI
import UIKit

/// 二维码扫码页，由父视图以 `.sheet` 展示。
/// 识别成功时在主线程回调一次原始文本；关闭 sheet、验证和配对由父视图负责。
struct QRScanner: View {
    private let onCode: (String) -> Void

    @StateObject private var camera = QRCameraController()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    init(onCode: @escaping (String) -> Void) {
        self.onCode = onCode
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                // 预览层在会话配置前就已挂接，避免启动过程中在主线程改动会话。
                CameraPreview(session: camera.session, isRunning: camera.phase == .scanning)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)

                content
            }
            .navigationTitle("扫描二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: close)
                }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, newPhase in
            if newPhase == .active {
                camera.start(onCode: onCode)
            } else {
                camera.stop()
            }
        }
        .onDisappear { camera.stop() }
    }

    @ViewBuilder
    private var content: some View {
        switch camera.phase {
        case .authorizing:
            progress("请允许 Liny 使用相机扫码")
        case .preparing:
            progress("正在启动相机…")
        case .scanning:
            ScanGuide()
        case .finished:
            Label("已识别二维码", systemImage: "checkmark.circle.fill")
                .font(.headline)
                .padding()
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        case .interrupted:
            message(
                "相机已暂停",
                systemImage: "pause.circle",
                detail: "相机恢复后会自动继续。也可以返回上一页粘贴连接地址或配对链接。",
                actionTitle: "重新启动相机"
            ) {
                camera.stop()
                camera.start(onCode: onCode)
            }
        case .denied:
            message(
                "没有相机权限",
                systemImage: "lock.slash",
                detail: "在「设置」中打开 Liny 的「相机」权限，返回后会自动扫码。也可以返回上一页手动粘贴。",
                actionTitle: "打开设置"
            ) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            }
        case .restricted:
            message(
                "相机使用受限",
                systemImage: "lock.slash",
                detail: "此设备不允许使用相机，请返回上一页手动粘贴。"
            )
        case .unavailable:
            message(
                "相机不可用",
                systemImage: "camera.badge.ellipsis",
                detail: "未找到可用于扫码的相机，请返回上一页手动粘贴。"
            )
        case .failed:
            message(
                "相机启动失败",
                systemImage: "exclamationmark.triangle",
                detail: "请重试，或返回上一页手动粘贴。",
                actionTitle: "重试"
            ) {
                camera.start(onCode: onCode)
            }
        }
    }

    private func progress(_ title: String) -> some View {
        ProgressView(title)
            .padding()
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func message(
        _ title: String,
        systemImage: String,
        detail: String,
        actionTitle: String? = nil,
        action: @escaping () -> Void = {}
    ) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            Text(detail)
        } actions: {
            if let actionTitle {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
            }
            Button("返回上一页", action: close)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }

    private func close() {
        camera.stop()
        dismiss()
    }
}

// MARK: - 取景提示

private struct ScanGuide: View {
    var body: some View {
        GeometryReader { proxy in
            let side = max(0, min(280, proxy.size.width * 0.7, proxy.size.height * 0.55))

            VStack(spacing: 20) {
                RoundedRectangle(cornerRadius: 20)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .frame(width: side, height: side)
                    .accessibilityHidden(true)

                Text("将 Liny 配对二维码放入框内")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

// MARK: - 相机预览

private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let isRunning: Bool

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        view.isRunning = isRunning
        view.setNeedsLayout()
    }

    static func dismantleUIView(_ view: PreviewView, coordinator: ()) {
        view.previewLayer.session = nil
    }

    final class PreviewView: UIView {
        var isRunning = false

        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // 启动期间不访问连接，避免与会话队列争用。
            guard isRunning,
                let orientation = window?.windowScene?.interfaceOrientation,
                let connection = previewLayer.connection
            else { return }

            let angle: CGFloat
            switch orientation {
            case .landscapeRight: angle = 0
            case .landscapeLeft: angle = 180
            case .portraitUpsideDown: angle = 270
            default: angle = 90
            }
            if connection.videoRotationAngle != angle,
                connection.isVideoRotationAngleSupported(angle)
            {
                connection.videoRotationAngle = angle
            }
        }
    }
}

// MARK: - 相机控制

/// 界面状态只在主线程读写；会话的配置、启动和停止只在 `sessionQueue` 上执行。
private final class QRCameraController: NSObject, ObservableObject,
    AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable
{

    enum Phase {
        case authorizing, preparing, scanning, finished, interrupted
        case denied, restricted, unavailable, failed
    }

    @Published private(set) var phase: Phase = .preparing

    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "liny.qr-scanner.session", qos: .userInitiated)
    private var observers: [NSObjectProtocol] = []
    private var activeOutput: AVCaptureMetadataOutput?
    private var onCode: ((String) -> Void)?
    private var isActive = false
    private var hasDelivered = false
    /// 每次启停递增，用于丢弃已过期的异步结果。
    private var generation = 0

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// 可重复调用；运行中或已成功识别后不做任何事。
    func start(onCode: @escaping (String) -> Void) {
        guard !isActive, !hasDelivered else { return }
        isActive = true
        generation += 1
        self.onCode = onCode
        phase = .preparing

        let current = generation
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startSession(generation: current)
        case .notDetermined:
            guard AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil else {
                finish(with: .unavailable)
                return
            }
            phase = .authorizing
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.isActive, self.generation == current else { return }
                    if granted {
                        self.phase = .preparing
                        self.startSession(generation: current)
                    } else {
                        self.finish(
                            with: AVCaptureDevice.authorizationStatus(for: .video) == .restricted
                                ? .restricted : .denied)
                    }
                }
            }
        case .restricted:
            finish(with: .restricted)
        case .denied:
            finish(with: .denied)
        @unknown default:
            finish(with: .unavailable)
        }
    }

    /// 停止扫码并释放相机，之后不会再触发回调。
    /// 保留当前界面状态，避免关闭动画中闪现其他提示；再次启动时会重置。
    func stop() {
        guard isActive else { return }
        finish(with: phase)
    }

    private func finish(with newPhase: Phase) {
        let wasActive = isActive
        isActive = false
        generation += 1
        onCode = nil
        activeOutput = nil
        if phase != newPhase { phase = newPhase }

        guard wasActive else { return }
        // 强引用 self，确保视图销毁后仍会完成释放。
        sessionQueue.async { self.releaseSession() }
    }

    private func startSession(generation current: Int) {
        sessionQueue.async {
            let output = AVCaptureMetadataOutput()
            self.observeSession(generation: current)
            let result = self.configureAndRun(output)
            DispatchQueue.main.async {
                guard self.isActive, self.generation == current, self.phase == .preparing else { return }
                switch result {
                case .scanning:
                    self.activeOutput = output
                    self.phase = .scanning
                case .interrupted:
                    self.phase = .interrupted
                default:
                    self.finish(with: result)
                }
            }
        }
    }

    // MARK: 仅在 sessionQueue 上调用

    private func configureAndRun(_ output: AVCaptureMetadataOutput) -> Phase {
        if let failure = configure(output) { return failure }
        session.startRunning()
        if session.isRunning { return .scanning }
        return session.isInterrupted ? .interrupted : .failed
    }

    /// 返回 nil 表示配置成功。
    private func configure(_ output: AVCaptureMetadataOutput) -> Phase? {
        guard
            let device = AVCaptureDevice.default(
                .builtInWideAngleCamera, for: .video, position: .back
            )
        else { return .unavailable }
        guard let input = try? AVCaptureDeviceInput(device: device) else { return .failed }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        guard session.canAddInput(input) else { return .failed }
        session.addInput(input)

        guard session.canAddOutput(output) else { return .failed }
        session.addOutput(output)

        guard output.availableMetadataObjectTypes.contains(.qr) else { return .unavailable }
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        return nil
    }

    private func releaseSession() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if session.isRunning || session.isInterrupted { session.stopRunning() }
        session.beginConfiguration()
        session.outputs.forEach(session.removeOutput)
        session.inputs.forEach(session.removeInput)
        session.commitConfiguration()
    }

    // MARK: 主线程回调

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        // 暂停前已排入主队列的旧帧，不能作为重启后的扫码结果。
        guard isActive, phase == .scanning, output === activeOutput, !hasDelivered, let onCode else { return }
        let raw = metadataObjects.lazy
            .compactMap { $0 as? AVMetadataMachineReadableCodeObject }
            .filter { $0.type == .qr }
            .compactMap(\.stringValue)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let raw else { return }

        hasDelivered = true
        finish(with: .finished)
        onCode(raw)
    }

    // 观察者随会话在 sessionQueue 注册和移除，回调仍在主线程处理。
    private func observeSession(generation current: Int) {
        observe(AVCaptureSession.wasInterruptedNotification, generation: current) { controller in
            controller.phase = .interrupted
        }
        observe(AVCaptureSession.interruptionEndedNotification, generation: current) { controller in
            // 重新走一遍启动流程，以实际运行状态为准。
            guard let onCode = controller.onCode else { return }
            controller.finish(with: .preparing)
            controller.start(onCode: onCode)
        }
        observe(AVCaptureSession.runtimeErrorNotification, generation: current) { controller in
            controller.finish(with: .failed)
        }
    }

    private func observe(
        _ name: Notification.Name,
        generation current: Int,
        handler: @escaping (QRCameraController) -> Void
    ) {
        // 始终异步派发，不让会话队列等待主线程。
        let token = NotificationCenter.default.addObserver(
            forName: name, object: session, queue: nil
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isActive, self.generation == current else { return }
                handler(self)
            }
        }
        observers.append(token)
    }
}
