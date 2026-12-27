import AppKit
import Darwin
import Foundation
import UserNotifications
import os

/// Scan each read once. Only a frame split across reads needs an accumulator.
struct EngineEventFramer {
    private var partial = Data()

    mutating func consume(_ bytes: Data, emit: (Data) -> Void) {
        var start = bytes.startIndex
        while let end = bytes[start...].firstIndex(of: 10) {
            let part = bytes[start..<end]
            if !partial.isEmpty {
                partial.append(part)
                emit(partial)
                partial = Data()
            } else if !part.isEmpty {
                emit(part)
            }
            start = bytes.index(after: end)
        }
        if start < bytes.endIndex {
            partial.append(bytes[start...])
        }
    }
}

/// The first frame schedules delivery immediately. Until the main queue takes it,
/// subsequent frames (even from another read) can share the same dispatch.
private struct EngineEventBatch: Sendable {
    private let pending: OSAllocatedUnfairLock<[Event]?>

    init(_ first: Event) {
        pending = OSAllocatedUnfairLock(initialState: [first])
    }

    func append(_ event: Event) -> Bool {
        pending.withLock { events in
            // Bound the work per main-queue callback. The reader opens a new batch on overflow.
            guard let count = events?.count, count < 32 else { return false }
            events?.append(event)
            return true
        }
    }

    func take() -> [Event] {
        pending.withLock { events in
            defer { events = nil }
            return events ?? []
        }
    }
}

/// Serial reads preserve stream frame order. JSON decoding and blocking I/O stay off SwiftUI's thread.
final class EngineConnection: @unchecked Sendable {
    private let inputQueue = DispatchQueue(label: "cn.laolin.minicode.input")
    private let reader = DispatchQueue(label: "cn.laolin.minicode.reader", qos: .userInitiated)
    private var process: Process?
    private var pipe: Pipe?
    private var session = UUID()
    var onEvent: ((Event) -> Void)?
    var onExit: ((String) -> Void)?

    func open() throws {
        guard process == nil else { return }
        let app = Bundle.main.bundleURL
        let binary = app.appendingPathComponent("Contents/Helpers/MiniEngine")
        let runner = Process()
        var args = [String]()
        #if DEBUG
            if let source = ProcessInfo.processInfo.environment["MINICODE_DEV_ENGINE"] {
                runner.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                args = [ProcessInfo.processInfo.environment["LINY_PYTHON"] ?? "python3.14", "-u", source]
            } else {
                runner.executableURL = binary
            }
        #else
            runner.executableURL = binary
        #endif
        runner.arguments = args + ["--store", Identity.root.path, "--managed"]
        runner.currentDirectoryURL = Identity.root
        var env = ProcessInfo.processInfo.environment
        env["LANG"] = "en_US.UTF-8"
        let paths = ["/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin", env["PATH"]]
        env["PATH"] = paths.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":")
        env["PYTHONUTF8"] = "1"
        runner.environment = env
        let input = Pipe()
        let output = Pipe()
        runner.standardInput = input
        runner.standardOutput = output
        runner.standardError = FileHandle.standardError
        let snapshot = UUID()
        session = snapshot
        try runner.run()
        pipe = input
        process = runner
        reader.async { [weak self] in
            var framer = EngineEventFramer()
            let decoder = JSONDecoder()
            var current: EngineEventBatch?
            func enqueue(_ line: Data) {
                let event: Event
                do {
                    event = try decoder.decode(Event.self, from: line)
                } catch {
                    event = Event(
                        kind: "problem", message: "无法读取一条事件，请重新连接。\(error.localizedDescription)")
                }
                if current?.append(event) == true { return }
                let batch = EngineEventBatch(event)
                current = batch
                DispatchQueue.main.async { [weak self] in
                    for item in batch.take() {
                        guard let self, self.session == snapshot else { return }
                        self.onEvent?(item)
                    }
                }
            }
            while true {
                let received = autoreleasepool {
                    let bytes = output.fileHandleForReading.availableData
                    guard !bytes.isEmpty else { return false }
                    framer.consume(bytes, emit: enqueue)
                    return true
                }
                if !received { break }
            }
            runner.waitUntilExit()
            let status = runner.terminationStatus
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session == snapshot else { return }
                self.process = nil
                self.pipe = nil
                self.onExit?(status == 2 ? "已有一个客户端正在管理这些任务。" : "本地服务已退出，正在重新连接。")
            }
        }
    }

    func post<T: Encodable>(_ command: T) {
        guard let writer = pipe?.fileHandleForWriting, var data = try? JSONEncoder().encode(command) else { return }
        data.append(10)
        let packet = data
        let snapshot = session
        inputQueue.async { [weak self] in
            do { try writer.write(contentsOf: packet) } catch {
                // The engine exits on EOF. Startup replays the durable outbox with the original IDs.
                try? writer.close()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.session == snapshot else { return }
                    self.onEvent?(Event(kind: "problem", message: "服务连接中断，正在恢复未确认的任务。"))
                }
            }
        }
    }

    func close() {
        session = UUID()
        let destination = pipe?.fileHandleForWriting
        inputQueue.async {
            try? destination?.write(contentsOf: Data("{\"op\":\"quit\"}\n".utf8))
            try? destination?.close()
        }
        pipe = nil
        process = nil
    }
}

final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Alerts()
    private var enabled = false
    var openConversation: ((String) -> Void)?

    func prepare() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] config in
            DispatchQueue.main.async {
                self?.enabled = [.authorized, .provisional].contains(config.authorizationStatus)
            }
        }
    }

    func request(_ completion: @escaping (Bool) -> Void = { _ in }) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        #if DEBUG
            if ProcessInfo.processInfo.environment["MINICODE_HOME"] != nil { return }
        #endif
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) {
            [weak self] allowed, _ in
            DispatchQueue.main.async {
                self?.enabled = allowed
                completion(allowed)
            }
        }
    }

    func show(_ turn: Turn, title: String, project: String) {
        guard enabled else { return }
        let message = UNMutableNotificationContent()
        message.title = "\(project) · \(turn.failure ? "需要处理" : "任务完成")"
        message.subtitle = title
        if let goal = turn.goal {
            message.title = "\(project) · \(goal.title)"
            message.body = "第 \(goal.round) 轮 · \(goal.detail)"
        } else {
            message.body = turn.summary
        }
        message.userInfo = ["sid": turn.sid]
        message.sound = .default
        message.threadIdentifier = turn.sid
        let task = UNNotificationRequest(identifier: turn.jid, content: message, trigger: nil)
        UNUserNotificationCenter.current().add(task) { _ in }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let id = response.notification.request.content.userInfo["sid"] as? String {
            DispatchQueue.main.async { self.openConversation?(id) }
        }
        completionHandler()
    }
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

/// A second Launch Services instance must not replace the running app's drafts on exit.
final class LibraryLease {
    private let fd: Int32
    init(directory: URL) throws {
        let file = directory.appendingPathComponent(".library-lock")
        let handle = Darwin.open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard handle >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if flock(handle, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            Darwin.close(handle)
            if code == EWOULDBLOCK {
                if let data = try? String(contentsOf: file, encoding: .utf8), let pid = Int32(data),
                    let existing = NSRunningApplication(processIdentifier: pid),
                    existing.bundleIdentifier == Bundle.main.bundleIdentifier
                {
                    existing.activate(options: [.activateAllWindows])
                }
                Darwin.exit(0)
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        fd = handle
        let pid = String(getpid())
        ftruncate(handle, 0)
        _ = pid.withCString { Darwin.write(handle, $0, strlen($0)) }
    }
    deinit { Darwin.close(fd) }
}
