import AppKit
import Combine
import CryptoKit
import Foundation
import Security

struct UpdateFailure: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The published `latest.json`. It only points at a build. Trust comes from the code signature.
struct UpdateRelease: Codable, Equatable {
    var app, version, build, minimumSystem, sha256: String
    var size: Int64
    var notes: String
    var published: String?
    /// GitHub keeps every version at its own address. Our own server leaves this out.
    var url: URL?

    var file: String { sha256 + ".zip" }

    func archive(from feed: URL) -> URL { url ?? feed.appendingPathComponent(file) }

    static func read(_ data: Data, app: String, feed: URL) throws -> UpdateRelease {
        guard let item = try? JSONDecoder().decode(UpdateRelease.self, from: data) else {
            throw UpdateFailure("更新服务器返回的版本信息无法识别。")
        }
        guard item.app == app else { throw UpdateFailure("更新服务器上的版本不属于这个应用。") }
        if let url = item.url {
            guard url.scheme == feed.scheme, url.host == feed.host, url.port == feed.port, url.user == nil
            else { throw UpdateFailure("更新服务器返回的下载地址无效。") }
        }
        let digits = Set("0123456789abcdef")
        guard item.sha256.count == 64, item.sha256.allSatisfy(digits.contains),
            (1...2_000_000_000).contains(item.size), numbers(item.build) != nil, numbers(item.version) != nil,
            numbers(item.minimumSystem) != nil
        else { throw UpdateFailure("更新服务器返回的版本信息不完整。") }
        return item
    }

    /// Build numbers have used both `22` and `22.1`.
    static func numbers(_ value: String) -> [Int]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        let result = parts.compactMap { part in
            !part.isEmpty && part.count < 10 && part.allSatisfy { $0.isASCII && $0.isNumber } ? Int(part) : nil
        }
        return result.count == parts.count ? result : nil
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard var new = numbers(candidate), var old = numbers(current) else { return false }
        while new.count < old.count { new.append(0) }
        while old.count < new.count { old.append(0) }
        return old.lexicographicallyPrecedes(new)
    }
}

/// Accept a bundle only when it satisfies the designated requirement of the running app.
enum UpdateSignature {
    /// Ad hoc builds are identified by their exact hash, so no later build could ever match.
    static func ownRequirement() -> String? {
        var code: SecCode?
        var fixed: SecStaticCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCopyStaticCode(code, [], &fixed) == errSecSuccess, let fixed
        else { return nil }
        return requirement(of: fixed)
    }

    static func requirement(of code: SecStaticCode) -> String? {
        var rule: SecRequirement?
        var text: CFString?
        guard SecCodeCopyDesignatedRequirement(code, [], &rule) == errSecSuccess, let rule,
            SecRequirementCopyString(rule, [], &text) == errSecSuccess, let value = text as String?,
            value.contains("certificate ")
        else { return nil }
        return value
    }

    static func verify(_ app: URL, requirement: String) throws {
        var code: SecStaticCode?
        var rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
            SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule
        else { throw UpdateFailure("无法读取新版本的签名，已停止更新。") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess else {
            throw UpdateFailure("新版本的签名与当前 Liny 不一致，已停止更新。")
        }
    }
}

/// Files used by one update. Everything stays below the private application data folder.
struct UpdateFiles {
    let root: URL
    var incoming: URL { root.appendingPathComponent("incoming", isDirectory: true) }
    var ready: URL { root.appendingPathComponent("ready", isDirectory: true) }
    /// No .app suffix, so Launch Services does not list a second Liny.
    var previous: URL { root.appendingPathComponent("previous", isDirectory: true) }
    var launched: URL { root.appendingPathComponent("launched") }
    var outcome: URL { root.appendingPathComponent("outcome") }
    var log: URL { root.appendingPathComponent("install.log") }

    static func digest(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try handle.read(upToCount: 1 << 20), !part.isEmpty { hash.update(data: part) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func reset(_ folder: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: folder.path) { try manager.removeItem(at: folder) }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func stagedApp() throws -> URL {
        let items = try FileManager.default.contentsOfDirectory(
            at: ready, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard items.count == 1, let app = items.first, app.pathExtension == "app",
            let kind = try? app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
            kind.isDirectory == true, kind.isSymbolicLink != true
        else { throw UpdateFailure("安装包内容不正确，已停止更新。") }
        return app
    }

    /// Unpack a downloaded archive and check the bundle it contains.
    func stage(_ archive: URL, release: UpdateRelease, requirement: String) throws -> URL {
        guard try Self.digest(archive) == release.sha256 else {
            throw UpdateFailure("安装包校验不一致，可能没有下载完整。请重新下载。")
        }
        try reset(ready)
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        tool.arguments = ["-x", "-k", archive.path, ready.path]
        tool.standardOutput = FileHandle.nullDevice
        tool.standardError = FileHandle.nullDevice
        try tool.run()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else { throw UpdateFailure("安装包无法解压，请检查磁盘空间。") }
        return try verified(release, requirement: requirement)
    }

    /// The staged bundle can be a day old when the user restarts. Check it again before use.
    func verified(_ release: UpdateRelease, requirement: String) throws -> URL {
        let app = try stagedApp()
        try UpdateSignature.verify(app, requirement: requirement)
        let list = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: list, format: nil) as? [String: Any]
        guard info?["CFBundleIdentifier"] as? String == release.app,
            info?["CFBundleVersion"] as? String == release.build,
            info?["CFBundleShortVersionString"] as? String == release.version
        else { throw UpdateFailure("安装包与版本信息不一致，已停止更新。") }
        return app
    }
}

enum UpdateInstaller {
    /// Runs after the app has quit. If the new version never reports a launch and
    /// is not running either, the previous bundle goes back to its original place.
    static let script = """
        pid=$1 app=$2 fresh=$3 old=$4 launched=$5 outcome=$6 exe=$7 patience=$8
        [ -n "$app" ] && [ -n "$fresh" ] && [ -n "$old" ] || exit 2
        date
        n=0
        while kill -0 "$pid" 2>/dev/null; do
          n=$((n + 1))
          if [ "$n" -gt 600 ]; then echo 'app did not quit'; exit 1; fi
          sleep 0.2
        done
        rm -f "$launched" "$outcome"
        rm -rf "$old"
        if ! mv "$app" "$old"; then
          echo replace > "$outcome"
          if [ ! -d "$app/Contents" ] && [ -d "$old/Contents" ]; then rm -rf "$app"; mv "$old" "$app"; fi
          open "$app"
          exit 1
        fi
        if ! mv "$fresh" "$app"; then
          echo replace > "$outcome"
          rm -rf "$app"
          mv "$old" "$app"
          open "$app"
          exit 1
        fi
        open "$app"
        n=0
        while [ "$n" -lt "$patience" ]; do
          if [ -e "$launched" ]; then echo updated; exit 0; fi
          n=$((n + 1))
          sleep 0.5
        done
        if ps -axo comm= | grep -Fxq "$app/Contents/MacOS/$exe"; then echo 'running without a report'; exit 0; fi
        echo launch > "$outcome"
        rm -rf "$fresh"
        mv "$app" "$fresh" && mv "$old" "$app"
        open "$app"
        exit 1
        """

    static func obstacle(_ app: URL) -> String? {
        if app.path.contains("/AppTranslocation/") { return "请先把 Liny 拖到「应用程序」文件夹，再重新打开。" }
        let manager = FileManager.default
        guard manager.isWritableFile(atPath: app.deletingLastPathComponent().path), manager.isWritableFile(atPath: app.path)
        else { return "当前用户不能替换 \(app.path)，请手动安装新版本。" }
        return nil
    }

    static func start(app: URL, fresh: URL, files: UpdateFiles, executable: String, pid: Int32, patience: Int = 90) throws {
        let manager = FileManager.default
        manager.createFile(atPath: files.log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let log = try FileHandle(forWritingTo: files.log)
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = [
            "-c", script, "liny-update", String(pid), app.path, fresh.path, files.previous.path, files.launched.path,
            files.outcome.path, executable, String(patience),
        ]
        helper.currentDirectoryURL = URL(fileURLWithPath: "/")
        helper.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "HOME": NSHomeDirectory()]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = log
        helper.standardError = log
        try helper.run()
    }
}

/// One archive at a time, with byte progress and an upper bound taken from the release.
private final class UpdateDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let expected: Int64
    private let progress: @Sendable (Double) -> Void
    private var waiting: CheckedContinuation<Void, Error>?
    private var problem: Error?
    private var shown = -1

    init(to destination: URL, expected: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.expected = expected
        self.progress = progress
    }

    func run(_ url: URL, configuration: URLSessionConfiguration) async throws {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                waiting = $0
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > expected {
            problem = UpdateFailure("安装包大小与版本信息不一致，已停止下载。")
            downloadTask.cancel()
            return
        }
        let percent = Int(totalBytesWritten * 100 / expected)
        if percent != shown {
            shown = percent
            progress(Double(percent) / 100)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else {
            problem = UpdateFailure("更新服务器没有提供这个安装包，请稍后再试。")
            return
        }
        do { try FileManager.default.moveItem(at: location, to: destination) } catch { problem = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let failure = problem ?? error { waiting?.resume(throwing: failure) } else { waiting?.resume() }
        waiting = nil
    }
}

@MainActor
final class AppUpdater: ObservableObject {
    enum Phase: Equatable {
        case idle, checking, current, available, downloading(Double), preparing, ready, restarting
        case failed(String)
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var release: UpdateRelease?
    @Published private(set) var lastCheck: Date?
    @Published var automatic: Bool { didSet { defaults.set(automatic, forKey: Self.automaticKey) } }

    private static let automaticKey = "automaticUpdateChecks"
    private static let interval: TimeInterval = 6 * 3600
    private let bundle: Bundle
    private let files: UpdateFiles
    private let defaults: UserDefaults
    private let requirement: String?
    private let feed: URL?
    private var work: Task<Void, Never>?
    private var schedule: Task<Void, Never>?

    init(bundle: Bundle, root: URL, defaults: UserDefaults) {
        self.bundle = bundle
        self.defaults = defaults
        files = UpdateFiles(root: root)
        automatic = defaults.object(forKey: Self.automaticKey) as? Bool ?? true
        let address = Self.feed(bundle.object(forInfoDictionaryKey: "LinyUpdateURL") as? String)
        feed = address
        requirement = address == nil ? nil : UpdateSignature.ownRequirement()
    }

    /// Only builds with a lasting signature carry a server address. Source and community builds have no updater.
    var enabled: Bool { feed != nil && requirement != nil }
    var version: String { bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    var build: String { bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }
    var busy: Bool {
        switch phase {
        case .checking, .downloading, .preparing, .restarting: return true
        default: return false
        }
    }

    nonisolated static func feed(_ value: String?) -> URL? {
        guard let value, value.hasSuffix("/"), let url = URL(string: value), let host = url.host, !host.isEmpty,
            url.user == nil, url.query == nil, url.fragment == nil,
            url.scheme == "https" || (url.scheme == "http" && host == "localhost")
        else { return nil }
        return url
    }

    /// Report the launch to a waiting installer. Returns a message when the last update was undone.
    func launched() -> String? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: files.root.path) else { return nil }
        try? Data(build.utf8).write(to: files.launched, options: .atomic)
        let result = (try? String(contentsOf: files.outcome, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try? manager.removeItem(at: files.outcome)
        switch result {
        case "replace": return "更新没有完成，无法替换应用文件。当前仍是 Liny \(version)。"
        case "launch": return "新版本未能启动，已换回 Liny \(version)。"
        default: return nil
        }
    }

    func start() {
        guard enabled, schedule == nil else { return }
        schedule = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            while !Task.isCancelled {
                self?.checkIfDue()
                try? await Task.sleep(for: .seconds(1800))
            }
        }
    }

    private func checkIfDue() {
        guard automatic, !busy, phase != .ready else { return }
        if let lastCheck, Date().timeIntervalSince(lastCheck) < Self.interval { return }
        check(quiet: true)
    }

    private static func configuration() -> URLSessionConfiguration {
        let value = URLSessionConfiguration.ephemeral
        value.requestCachePolicy = .reloadIgnoringLocalCacheData
        value.httpShouldSetCookies = false
        value.timeoutIntervalForRequest = 30
        value.timeoutIntervalForResource = 3600
        return value
    }

    /// A background check keeps quiet about network problems. It never hides a known new version.
    func check(quiet: Bool = false) {
        guard let feed, let requirement, !busy, phase != .ready else { return }
        let before = phase
        if !quiet { phase = .checking }
        let app = bundle.bundleIdentifier ?? ""
        let current = build
        let files = files
        work = Task {
            do {
                let session = URLSession(configuration: Self.configuration())
                defer { session.finishTasksAndInvalidate() }
                let (data, response) = try await session.data(from: feed.appendingPathComponent("latest.json"))
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status != 404 else { throw UpdateFailure("更新服务器上还没有发布版本。") }
                guard status == 200, data.count < 1_000_000 else { throw UpdateFailure("更新服务器暂时不可用（\(status)）。") }
                let found = try UpdateRelease.read(data, app: app, feed: feed)
                lastCheck = Date()
                // A download can start while a quiet check is still waiting for the server.
                guard phase == (quiet ? before : .checking) else { return }
                guard UpdateRelease.isNewer(found.build, than: current) else {
                    release = nil
                    phase = .current
                    return
                }
                let system = ProcessInfo.processInfo.operatingSystemVersion
                guard !UpdateRelease.isNewer(found.minimumSystem, than: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")
                else {
                    throw UpdateFailure("Liny \(found.version) 需要 macOS \(found.minimumSystem) 或更新版本。")
                }
                // Already downloaded before the last quit.
                let staged = await Task.detached { try? files.verified(found, requirement: requirement) }.value
                guard phase == (quiet ? before : .checking) else { return }
                release = found
                phase = staged == nil ? .available : .ready
            } catch {
                if quiet { return }
                phase = .failed(Self.explain(error, "无法连接更新服务器，请检查网络后重试。"))
            }
        }
    }

    func download() {
        guard let feed, let requirement, let release, !busy, phase != .ready else { return }
        if let problem = UpdateInstaller.obstacle(bundle.bundleURL) {
            phase = .failed(problem)
            return
        }
        phase = .downloading(0)
        let files = files
        work = Task {
            do {
                try files.reset(files.incoming)
                let archive = files.incoming.appendingPathComponent(release.file)
                let job = UpdateDownload(to: archive, expected: release.size) { value in
                    Task { @MainActor in
                        if case .downloading = self.phase { self.phase = .downloading(value) }
                    }
                }
                try await job.run(release.archive(from: feed), configuration: Self.configuration())
                phase = .preparing
                try await Task.detached {
                    defer { try? FileManager.default.removeItem(at: files.incoming) }
                    _ = try files.stage(archive, release: release, requirement: requirement)
                }.value
                phase = .ready
            } catch {
                try? FileManager.default.removeItem(at: files.incoming)
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    phase = .available
                } else {
                    phase = .failed(Self.explain(error, "下载没有完成，请检查网络后重试。"))
                }
            }
        }
    }

    func cancelDownload() {
        guard case .downloading = phase else { return }
        work?.cancel()
    }

    /// The caller has already confirmed that nothing is being written to the project.
    func restart() {
        guard phase == .ready, let release, let requirement else { return }
        phase = .restarting
        let files = files
        let app = bundle.bundleURL
        let executable = bundle.executableURL?.lastPathComponent ?? ""
        work = Task {
            do {
                if let problem = UpdateInstaller.obstacle(app) { throw UpdateFailure(problem) }
                let fresh = try await Task.detached { try files.verified(release, requirement: requirement) }.value
                try UpdateInstaller.start(
                    app: app, fresh: fresh, files: files, executable: executable, pid: ProcessInfo.processInfo.processIdentifier)
                // Open sheets, including the one with this button, would otherwise veto quitting.
                for window in NSApp.windows { window.preventsApplicationTerminationWhenModal = false }
                NSApp.terminate(nil)
                try await Task.sleep(for: .seconds(10))
                phase = .ready
            } catch {
                phase = .failed(Self.explain(error, "无法开始安装，请重试。"))
            }
        }
    }

    private static func explain(_ error: Error, _ fallback: String) -> String {
        (error as? UpdateFailure)?.message ?? fallback
    }
}
