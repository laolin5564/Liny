import AppKit
import Darwin
import SwiftUI
import WebKit

struct TerminalSize: Equatable, Sendable {
    var columns = 80
    var rows = 24

    fileprivate var window: winsize {
        winsize(
            ws_row: UInt16(clamping: max(1, rows)), ws_col: UInt16(clamping: max(2, columns)),
            ws_xpixel: 0, ws_ypixel: 0)
    }
}

struct TerminalExit: Equatable, Sendable {
    /// Shell convention: a process ended by a signal reports 128 plus its number.
    let code: Int
    let signal: Int?

    init(status: Int32) {
        let number = Int(status & 0x7f)
        signal = number == 0 ? nil : number
        code = number == 0 ? Int((status >> 8) & 0xff) : 128 + number
    }

    var label: String {
        if let signal { return "进程被信号 \(signal) 终止，退出码 \(code)" }
        return "进程已退出，退出码 \(code)"
    }
}

struct TerminalFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// One login shell on its own pseudo terminal. Mutable state belongs to `queue`.
final class TerminalProcess: @unchecked Sendable {
    /// Output the owner has not consumed yet. Reading stops here, so a flood blocks its writer.
    static let backlog = 1 << 20

    let pid: pid_t
    private let queue = DispatchQueue(label: "org.liny.workspace-terminal")
    private let onOutput: @Sendable (Data) -> Void
    private let onExit: @Sendable (TerminalExit) -> Void
    private var master: Int32
    private var reader: DispatchSourceRead?
    private var watcher: DispatchSourceProcess?
    private var suspended = false
    private var ended = false
    private var finished = false
    private var outstanding = 0
    private var input = Data()
    private var retrying = false

    /// Both callbacks arrive on a private queue. `onExit` is not called after `terminate()`.
    init(
        directory: String, shell: String? = nil, remote: String? = nil, size: TerminalSize = TerminalSize(),
        onOutput: @escaping @Sendable (Data) -> Void, onExit: @escaping @Sendable (TerminalExit) -> Void
    ) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue
        else { throw TerminalFailure(message: "找不到项目文件夹：\(directory)") }
        let program = shell ?? (remote == nil ? TerminalProcess.loginShell() : "/usr/bin/ssh")
        var argv = ["-" + (program as NSString).lastPathComponent]
        if let remote {
            guard !remote.isEmpty, !remote.hasPrefix("-"), !remote.contains(where: { $0.isWhitespace || $0.isNewline }),
                  !remote.utf8.contains(0) else { throw TerminalFailure(message: "请填写 SSH 主机别名或 用户名@主机。") }
            // Never put the destination into a shell command. SSH manages the login and its own prompt.
            argv = ["ssh", "-t", "--", remote]
        }
        guard access(program, X_OK) == 0 else { throw TerminalFailure(message: "无法运行 Shell：\(program)") }

        // Everything the child touches is prepared here. After fork it may only make system calls.
        guard let path = strdup(directory) else { throw TerminalFailure(message: "内存不足，无法启动终端。") }
        defer { free(path) }
        guard let executable = strdup(program) else { throw TerminalFailure(message: "内存不足，无法启动终端。") }
        defer { free(executable) }
        let arguments = TerminalProcess.cStrings(argv)
        defer { TerminalProcess.release(arguments) }
        let environment = TerminalProcess.cStrings(
            TerminalProcess.environment(directory: directory, shell: program))
        defer { TerminalProcess.release(environment) }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw TerminalFailure(message: "无法准备终端进程。")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw TerminalFailure(message: "无法准备终端进程。") }
        defer { posix_spawnattr_destroy(&attributes) }
        for descriptor: Int32 in 0...2 { posix_spawn_file_actions_addinherit_np(&actions, descriptor) }
        var blocked: sigset_t = 0
        var defaults: sigset_t = ~0
        defaults &= ~(sigset_t(1) << sigset_t(SIGKILL - 1))
        defaults &= ~(sigset_t(1) << sigset_t(SIGSTOP - 1))
        posix_spawnattr_setsigmask(&attributes, &blocked)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        // SETEXEC replaces the forked child. CLOEXEC_DEFAULT keeps the app's other files out of the shell.
        let flags: Int32 =
            POSIX_SPAWN_SETEXEC | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var settings = TerminalProcess.settings()
        var window = size.window
        var descriptor: Int32 = -1
        let child = forkpty(&descriptor, nil, &settings, &window)
        if child == 0 {
            if chdir(path) != 0 { _exit(126) }
            _ = posix_spawn(nil, executable, &actions, &attributes, arguments, environment)
            _exit(127)
        }
        guard child > 0 else {
            throw TerminalFailure(message: "无法创建终端：\(String(cString: strerror(errno)))")
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, O_RDWR | O_NONBLOCK)

        pid = child
        master = descriptor
        self.onOutput = onOutput
        self.onExit = onExit

        let owned = descriptor
        let reader = DispatchSource.makeReadSource(fileDescriptor: owned, queue: queue)
        reader.setEventHandler { [weak self] in self?.readAvailable() }
        reader.setCancelHandler { _ = Darwin.close(owned) }
        self.reader = reader
        let watcher = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        watcher.setEventHandler { [weak self] in self?.shellExited() }
        self.watcher = watcher
        reader.resume()
        watcher.resume()
    }

    func write(_ data: Data) {
        queue.async { [self] in
            guard !finished else { return }
            // An interrupt should not wait behind a paste the program never reads.
            if data == Data([3]) { input.removeAll() }
            input.append(data)
            flush()
        }
    }

    func resize(_ size: TerminalSize) {
        queue.async { [self] in
            guard master >= 0 else { return }
            var window = size.window
            _ = ioctl(master, TIOCSWINSZ, &window)
        }
    }

    /// Reports output as displayed, which lets reading continue.
    func consumed(_ count: Int) {
        queue.async { [self] in
            outstanding = max(0, outstanding - count)
            updateReading()
        }
    }

    /// Ends the shell and everything it started before returning. Must not be called from a callback.
    func terminate() {
        queue.sync {
            guard !finished else { return }
            finished = true
            sweep(Self.family(of: pid), untilReaped: true)
            closeMaster()
        }
    }

    // MARK: Queue only

    private func readAvailable() {
        guard !finished, master >= 0 else { return }
        let data = readChunk(limit: 1 << 16)
        if !data.isEmpty {
            outstanding += data.count
            onOutput(data)
        }
        updateReading()
    }

    private func readChunk(limit: Int) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 14)
        while data.count < limit {
            let count = Darwin.read(master, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer[..<count])
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                if count == 0 || errno != EAGAIN { ended = true }
                break
            }
        }
        return data
    }

    private func updateReading() {
        guard let reader, !finished else { return }
        if !suspended, ended || outstanding >= Self.backlog {
            suspended = true
            reader.suspend()
        } else if suspended, !ended, outstanding <= Self.backlog / 4 {
            suspended = false
            reader.resume()
        }
    }

    private func flush() {
        guard !retrying else { return }
        while !input.isEmpty, master >= 0 {
            let count = input.withUnsafeBytes { Darwin.write(master, $0.baseAddress, min($0.count, 4096)) }
            if count > 0 {
                input.removeFirst(count)
            } else if count < 0 && errno == EINTR {
                continue
            } else if count == 0 || errno == EAGAIN {
                retrying = true
                queue.asyncAfter(deadline: .now() + 0.01) { [weak self] in
                    self?.retrying = false
                    self?.flush()
                }
                return
            } else {
                input.removeAll()
            }
        }
    }

    private func shellExited() {
        guard !finished else { return }
        finished = true
        let rest = readChunk(limit: Self.backlog)
        if !rest.isEmpty { onOutput(rest) }
        // The unreaped shell still reserves its pid, so its session cannot be confused with another.
        sweep(Self.family(of: pid), untilReaped: false)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        closeMaster()
        onExit(TerminalExit(status: status))
    }

    /// Asks politely, then kills. Keeps draining because an exiting shell waits for its output to be read.
    private func sweep(_ family: Set<Identity>, untilReaped: Bool) {
        var targets = family
        var reaped = !untilReaped
        for target in targets {
            kill(target.pid, SIGHUP)
            kill(target.pid, SIGCONT)
        }
        for round in 0..<80 {
            _ = readChunk(limit: Self.backlog)
            targets = Self.survivors(targets)
            if !reaped { reaped = waitpid(pid, nil, WNOHANG) != 0 }
            if targets.isEmpty && reaped { return }
            if round >= 15 { for target in targets { kill(target.pid, SIGKILL) } }
            usleep(10_000)
        }
        if !reaped {
            let shell = pid
            DispatchQueue.global(qos: .utility).async {
                while waitpid(shell, nil, 0) < 0 && errno == EINTR {}
            }
        }
    }

    private func closeMaster() {
        guard let reader else { return }
        master = -1
        input.removeAll()
        // Dispatch does not deliver cancellation to a suspended source.
        if suspended { reader.resume() }
        suspended = false
        reader.cancel()
        watcher?.cancel()
        self.reader = nil
        watcher = nil
    }

    // MARK: Process table

    /// The start time separates a process from a later one that reuses its pid.
    private struct Identity: Hashable {
        let pid: pid_t
        let seconds: Int
        let micros: Int
    }

    private static func processes() -> [(id: Identity, parent: pid_t)] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = table.count * stride
        guard sysctl(&mib, 3, &table, &size, nil, 0) == 0 else { return [] }
        let zombie = 5
        return table.prefix(size / stride).compactMap { info in
            let process = info.kp_proc
            guard process.p_pid > 1, Int(process.p_stat) != zombie else { return nil }
            let start = process.p_un.__p_starttime
            let id = Identity(pid: process.p_pid, seconds: Int(start.tv_sec), micros: Int(start.tv_usec))
            return (id: id, parent: info.kp_eproc.e_ppid)
        }
    }

    /// Job control gives every job its own group, but all of them stay in the shell's session.
    private static func family(of root: pid_t) -> Set<Identity> {
        let table = processes()
        return descendants(
            of: Set(table.filter { $0.id.pid == root || getsid($0.id.pid) == root }.map { $0.id }), in: table)
    }

    private static func survivors(_ family: Set<Identity>) -> Set<Identity> {
        guard !family.isEmpty else { return [] }
        let table = processes()
        return descendants(of: family.intersection(table.map { $0.id }), in: table)
    }

    private static func descendants(
        of roots: Set<Identity>, in table: [(id: Identity, parent: pid_t)]
    ) -> Set<Identity> {
        var found = roots
        var pids = Set(roots.map { $0.pid })
        var grew = !roots.isEmpty
        while grew {
            grew = false
            for entry in table where pids.contains(entry.parent) && found.insert(entry.id).inserted {
                pids.insert(entry.id.pid)
                grew = true
            }
        }
        return found
    }

    // MARK: Launch values

    private static func loginShell() -> String {
        if let record = getpwuid(getuid()), let value = record.pointee.pw_shell {
            let shell = String(cString: value)
            if shell.hasPrefix("/"), access(shell, X_OK) == 0 { return shell }
        }
        return "/bin/zsh"
    }

    private static func environment(directory: String, shell: String) -> [String] {
        var values = ProcessInfo.processInfo.environment
        for key in ["TERM_SESSION_ID", "TERM_PROGRAM_VERSION", "OLDPWD", "COLUMNS", "LINES"] { values[key] = nil }
        values["TERM"] = "xterm-256color"
        values["COLORTERM"] = "truecolor"
        values["TERM_PROGRAM"] = "Liny"
        values["SHELL"] = shell
        values["PWD"] = directory
        // Apps opened from Finder have no locale, which breaks Chinese in line editors.
        if ["LC_ALL", "LC_CTYPE", "LANG"].allSatisfy({ (values[$0] ?? "").isEmpty }) {
            values["LANG"] = "zh_CN.UTF-8"
        }
        return values.map { "\($0.key)=\($0.value)" }
    }

    private static func settings() -> termios {
        var value = termios()
        value.c_iflag = tcflag_t(BRKINT | ICRNL | IXON | IMAXBEL | IUTF8)
        value.c_oflag = tcflag_t(OPOST | ONLCR)
        value.c_cflag = tcflag_t(CREAD | CS8 | HUPCL)
        let echo: Int32 = ECHO | ECHOE | ECHOK | ECHOKE | ECHOCTL
        value.c_lflag = tcflag_t(ICANON) | tcflag_t(ISIG) | tcflag_t(IEXTEN) | tcflag_t(echo)
        // EOF, EOL, EOL2, ERASE, WERASE, KILL, REPRINT, -, INTR, QUIT, SUSP, DSUSP,
        // START, STOP, LNEXT, DISCARD, MIN, TIME, STATUS, -
        value.c_cc = (4, 255, 255, 127, 23, 21, 18, 255, 3, 28, 26, 25, 17, 19, 22, 15, 1, 0, 20, 255)
        cfsetspeed(&value, speed_t(B38400))
        return value
    }

    private static func cStrings(_ values: [String]) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> {
        let list = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: values.count + 1)
        list.initialize(repeating: nil, count: values.count + 1)
        for (index, value) in values.enumerated() { list[index] = strdup(value) }
        return list
    }

    private static func release(_ list: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) {
        var index = 0
        while let value = list[index] {
            free(value)
            index += 1
        }
        list.deallocate()
    }
}

/// A shell and the page that displays it. Keep the object to keep the session, its screen and scroll position.
@MainActor final class WorkspaceTerminal: ObservableObject {
    enum State: Equatable {
        case preparing, running
        case exited(TerminalExit)
        case failed(String)
        case closed
    }

    let directory: String
    let webView: WKWebView
    @Published private(set) var state = State.preparing
    @Published fileprivate(set) var notice: String?
    private(set) var size = TerminalSize()
    var processID: pid_t? { process?.pid }

    private let shell: String?
    let remote: String?
    private let resources: Bundle
    private let bridge = TerminalBridge()
    private var process: TerminalProcess?
    private var generation = 0
    private var pending = Data()
    private var writing = false
    private var pageReady = false
    private var pageLoads = 0

    /// `shell` and `resources` exist for tests. The app uses the login shell and its own bundle.
    init(directory: String, shell: String? = nil, remote: String? = nil, resources: Bundle = .main) {
        self.remote = remote
        self.directory = directory
        self.shell = shell
        self.resources = resources
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // A hidden tab still has to consume output, or a build running in it would block.
        config.preferences.inactiveSchedulingPolicy = .none
        config.userContentController.add(bridge, name: "terminal")
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 480), configuration: config)
        webView.navigationDelegate = bridge
        webView.underPageBackgroundColor = .textBackgroundColor
        bridge.owner = self
        loadPage()
    }

    deinit { process?.terminate() }

    /// Closes the session and leaves no process behind, including background jobs.
    func terminate() {
        generation += 1
        process?.terminate()
        process = nil
        pending.removeAll()
        state = .closed
    }

    func restart() {
        guard process == nil, state != .preparing else { return }
        state = .preparing
        notice = nil
        guard pageReady else {
            loadPage()
            return
        }
        // The previous program may have left mouse reporting or the alternate screen on.
        call("await linyTerminal.prepare(); return true") { [weak self] in self?.start() }
    }

    func focus() {
        guard pageReady else { return }
        call("linyTerminal.focus(); return true")
    }

    func fit() {
        guard pageReady else { return }
        call("linyTerminal.fit(); return true")
    }

    private func start() {
        guard state == .preparing, process == nil else { return }
        generation += 1
        let current = generation
        do {
            process = try TerminalProcess(
                directory: directory, shell: shell, remote: remote, size: size,
                onOutput: { @Sendable [weak self] data in
                    DispatchQueue.main.async { [weak self] in self?.receive(data, from: current) }
                },
                onExit: { @Sendable [weak self] exit in
                    DispatchQueue.main.async { [weak self] in self?.exited(exit, from: current) }
                })
            state = .running
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func receive(_ data: Data, from source: Int) {
        guard source == generation else { return }
        pending.append(data)
        pump()
    }

    private func exited(_ exit: TerminalExit, from source: Int) {
        guard source == generation else { return }
        process = nil
        state = .exited(exit)
    }

    /// One chunk at a time. Bytes travel as a Base64 argument and are never part of the script text.
    private func pump() {
        guard pageReady, !writing, !pending.isEmpty else { return }
        let chunk = Data(pending.prefix(1 << 18))
        pending.removeFirst(chunk.count)
        writing = true
        let page = pageLoads
        call("await linyTerminal.write(data); return true", ["data": chunk.base64EncodedString()]) { [weak self] in
            guard let self else { return }
            self.process?.consumed(chunk.count)
            guard page == self.pageLoads else { return }
            self.writing = false
            self.pump()
        }
    }

    private func call(_ body: String, _ arguments: [String: Any] = [:], then: (() -> Void)? = nil) {
        webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { _ in then?() }
    }

    // MARK: Page

    private func loadPage() {
        guard let scriptURL = resources.url(forResource: "xterm", withExtension: "js"),
            let styleURL = resources.url(forResource: "xterm", withExtension: "css"),
            let library = try? String(contentsOf: scriptURL, encoding: .utf8),
            let style = try? String(contentsOf: styleURL, encoding: .utf8)
        else {
            state = .failed("应用缺少终端组件，请重新安装 Liny。")
            return
        }
        pageLoads += 1
        pageReady = false
        writing = false
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        for source in [library, Self.script] {
            controller.addUserScript(
                WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page))
        }
        webView.loadHTMLString(Self.page(style: style), baseURL: nil)
    }

    fileprivate func pageStopped() {
        guard pageReady else {
            pageFailed()
            return
        }
        if process != nil { notice = "终端画面已重新载入，之前的滚动内容无法恢复，会话仍在运行。" }
        loadPage()
    }

    private func pageFailed() {
        // Without a page there is no way to see or stop the shell.
        terminate()
        pageReady = false
        state = .failed("终端画面载入失败。")
    }

    fileprivate func handle(_ message: [String: Any]) {
        switch message["type"] as? String {
        case "ready":
            guard !pageReady else { return }
            pageReady = true
            updateSize(message)
            start()
            pump()
            if let responder = webView.window?.firstResponder as? NSView, responder.isDescendant(of: webView) {
                focus()
            }
        case "failed":
            pageFailed()
        case "resize":
            updateSize(message)
        case "input":
            if let text = message["data"] as? String { process?.write(Data(text.utf8)) }
        case "binary":
            // Legacy mouse reports use one character per byte.
            if let text = message["data"] as? String {
                process?.write(Data(text.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }))
            }
        case "copy":
            if let text = message["data"] as? String, !text.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        default: break
        }
    }

    private func updateSize(_ message: [String: Any]) {
        guard let columns = message["cols"] as? Int, let rows = message["rows"] as? Int, columns > 1, rows > 0
        else { return }
        let next = TerminalSize(columns: columns, rows: rows)
        guard next != size else { return }
        size = next
        process?.resize(next)
    }

    private static func page(style: String) -> String {
        """
        <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
        <style>\(style)</style>
        <style>
        :root { color-scheme: light dark; }
        html, body { margin: 0; height: 100%; overflow: hidden; background: #ffffff; }
        #terminal { position: absolute; inset: 8px 2px 6px 10px; overflow: hidden; }
        #terminal .xterm { height: 100%; }
        @media (prefers-color-scheme: dark) { html, body { background: #1e1e1e; } }
        </style></head><body><div id="terminal"></div></body></html>
        """
    }

    private static let script = #"""
        (() => {
          const post = message => window.webkit.messageHandlers.terminal.postMessage(message);
          try {
            const host = document.getElementById("terminal");
            const dark = matchMedia("(prefers-color-scheme: dark)");
            const theme = () => dark.matches
              ? { background: "#1e1e1e", foreground: "#dedede", cursor: "#dedede", cursorAccent: "#1e1e1e",
                  selectionBackground: "#4a5a70" }
              : { background: "#ffffff", foreground: "#262626", cursor: "#262626", cursorAccent: "#ffffff",
                  selectionBackground: "#b9d4f5" };
            const term = new Terminal({
              cols: 80, rows: 24, scrollback: 10000, cursorBlink: true, fontSize: 13, lineHeight: 1.15,
              fontFamily: 'Menlo, "PingFang SC", monospace', minimumContrastRatio: 4.5,
              macOptionClickForcesSelection: true, theme: theme(), linkHandler: { activate() {} }
            });
            term.open(host);
            dark.addEventListener("change", () => { term.options.theme = theme(); });

            // xterm postpones its layout while hidden, so a later reading can pair the old width
            // with the new column count. Accept only small corrections to the first measurement.
            let cell = null, ratio = 0;
            const measure = () => {
              const box = host.querySelector(".xterm-screen")?.getBoundingClientRect();
              if (!box) return;
              const next = { width: box.width / term.cols, height: box.height / term.rows };
              if (!(next.width > 0 && next.height > 0)) return;
              const close = key => Math.abs(next[key] / cell[key] - 1) < 0.12;
              if (!cell || (close("width") && close("height"))) cell = next;
              ratio = devicePixelRatio;
            };
            const fit = () => {
              if (!cell || ratio !== devicePixelRatio) measure();
              if (!cell || host.clientWidth < 60 || host.clientHeight < cell.height) return;
              const limit = (value, low) => Math.max(low, Math.min(1000, Math.floor(value)));
              const cols = limit((host.clientWidth - 14) / cell.width, 2);
              const rows = limit(host.clientHeight / cell.height, 1);
              if (cols !== term.cols || rows !== term.rows) term.resize(cols, rows);
            };
            let timer = 0;
            const later = delay => { clearTimeout(timer); timer = setTimeout(fit, delay); };
            new ResizeObserver(() => later(40)).observe(host);
            const watchRatio = () => matchMedia("(resolution: " + devicePixelRatio + "dppx)")
              .addEventListener("change", () => { later(120); watchRatio(); }, { once: true });
            watchRatio();

            term.onData(data => post({ type: "input", data }));
            term.onBinary(data => post({ type: "binary", data }));
            term.attachCustomKeyEventHandler(event => {
              if (event.type === "keydown" && event.metaKey && !event.ctrlKey && !event.altKey &&
                  event.key.toLowerCase() === "c" && term.hasSelection()) {
                event.preventDefault();
                post({ type: "copy", data: term.getSelection() });
                return false;
              }
              return true;
            });
            // WebKit enables Copy in the menu only when this event is cancelled or the page has a selection.
            document.addEventListener("beforecopy", event => {
              if (term.hasSelection()) event.preventDefault();
            }, true);
            // An escape in pasted text could end bracketed paste early and run what follows.
            document.addEventListener("paste", event => {
              const text = event.clipboardData?.getData("text/plain") || "";
              event.preventDefault();
              event.stopImmediatePropagation();
              if (text) term.paste(text.replace(/[\x1b\x9b]/g, ""));
            }, true);

            globalThis.linyTerminal = {
              fit,
              focus: () => term.focus(),
              write: data => new Promise(done => {
                try {
                  const raw = atob(data), bytes = new Uint8Array(raw.length);
                  for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
                  term.write(bytes, done);
                } catch { done(); }
              }),
              prepare: () => new Promise(done => term.write("\x18", () => {
                const leave = term.buffer.active.type === "alternate" ? "\x1b[?1049l" : "";
                term.write(leave + "\x1b[?9l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1004l\x1b[?1006l" +
                  "\x1b[?2004l\x1b[?1l\x1b>\x1b[?25h\x1b[!p\x1b[0m\r\n", done);
              }))
            };
            fit();
            term.onResize(({ cols, rows }) => post({ type: "resize", cols, rows }));
            post({ type: "ready", cols: term.cols, rows: term.rows });
          } catch {
            post({ type: "failed" });
          }
        })();
        """#
}

/// WebKit retains its message handler. This object keeps the page from owning the terminal.
@MainActor private final class TerminalBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    weak var owner: WorkspaceTerminal?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let owner, message.webView === owner.webView, message.frameInfo.isMainFrame,
            let body = message.body as? [String: Any]
        else { return }
        owner.handle(body)
    }

    /// Dropped files, links and Reload must not replace the terminal page.
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        navigationAction.navigationType == .other && navigationAction.request.url?.absoluteString == "about:blank"
            ? .allow : .cancel
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        owner?.pageStopped()
    }
}

struct WorkspaceTerminalView: View {
    @ObservedObject var terminal: WorkspaceTerminal

    var body: some View {
        VStack(spacing: 0) {
            if let notice = terminal.notice {
                HStack(spacing: 8) {
                    Text(notice).lineLimit(2).help(notice)
                    Spacer(minLength: 4)
                    Button("知道了") { terminal.notice = nil }
                }.font(.system(size: 12)).padding(.horizontal, 12).padding(.vertical, 7)
                Divider()
            }
            TerminalSurface(terminal: terminal).frame(maxWidth: .infinity, maxHeight: .infinity)
            if let status {
                Divider()
                HStack(spacing: 8) {
                    Text(status).foregroundStyle(.secondary).lineLimit(2).help(status).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button("重新启动") { terminal.restart() }.help("在同一文件夹中启动新的 Shell")
                }.font(.system(size: 12)).padding(.horizontal, 12).padding(.vertical, 7)
            }
        }.background(Color(nsColor: .textBackgroundColor))
    }

    private var status: String? {
        switch terminal.state {
        case .preparing, .running: nil
        case .exited(let exit): exit.label
        case .failed(let message): message
        case .closed: "终端已关闭"
        }
    }
}

private struct TerminalSurface: NSViewRepresentable {
    let terminal: WorkspaceTerminal
    func makeNSView(context: Context) -> TerminalContainer { TerminalContainer() }
    func updateNSView(_ nsView: TerminalContainer, context: Context) { nsView.show(terminal) }
}

/// SwiftUI may keep this view while the tab changes, so the terminal's page is swapped inside it.
@MainActor private final class TerminalContainer: NSView {
    private weak var terminal: WorkspaceTerminal?

    func show(_ next: WorkspaceTerminal) {
        guard terminal !== next else { return }
        terminal = next
        attach()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { attach() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fill()
    }

    private func attach() {
        guard let terminal else { return }
        let page = terminal.webView
        for view in subviews where view !== page { view.removeFromSuperview() }
        if page.superview !== self { addSubview(page) }
        fill()
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, let terminal = self.terminal,
                terminal.webView.superview === self
            else { return }
            window.makeFirstResponder(terminal.webView)
            terminal.focus()
        }
    }

    private func fill() {
        // A transition passes through an empty frame. Keep the last size instead of reflowing the shell.
        guard let terminal, terminal.webView.superview === self, bounds.width > 1, bounds.height > 1,
            terminal.webView.frame != bounds
        else { return }
        terminal.webView.frame = bounds
        terminal.fit()
    }
}
