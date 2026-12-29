// Real shells on real pseudo terminals. Compile with Client/WorkspaceTerminal.swift only.
// swiftc -swift-version 5 -target arm64-apple-macosx14.0 -warnings-as-errors -parse-as-library \
//   Client/WorkspaceTerminal.swift Tests/WorkspaceTerminalTests.swift -o "$out" && "$out"
import AppKit
import Darwin
import SwiftUI
import WebKit

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var result: TerminalExit?

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
    }
    func finish(_ exit: TerminalExit) {
        lock.lock()
        defer { lock.unlock() }
        result = exit
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return data.count
    }
    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
    var exit: TerminalExit? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

@main @MainActor
private enum WorkspaceTerminalTests {
    private static let shell = "/bin/zsh"

    static func main() throws {
        setbuf(stdout, nil)
        let created = FileManager.default.temporaryDirectory.appendingPathComponent("终端 \(UUID())")
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: created) }
        // The shell must not read the developer's own startup files. History expansion would rewrite "$!:".
        try "PS1='> '\nunsetopt beep bang_hist\n".write(
            to: created.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        setenv("ZDOTDIR", created.path, 1)
        setenv("LC_ALL", "en_US.UTF-8", 1)

        try checkShell(created)
        try checkSSHArguments(created)
        try checkInterrupt(created)
        try checkBackpressure(created)
        try checkCleanup(created)
        try checkFailures(created)

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        try checkPage(created)
        try checkBundledTerminal(created)
        try checkSwitching(created)
        try checkMissingResources(created)
        print("WorkspaceTerminalTests passed")
    }

    // MARK: Process

    private static func checkShell(_ directory: URL) throws {
        let log = Recorder()
        let process = try launch(directory, log, size: TerminalSize(columns: 91, rows: 27))
        defer { process.terminate() }
        send(process, "stty size\r")
        try wait("初始窗口尺寸", log) { log.text.contains("27 91") }
        process.resize(TerminalSize(columns: 133, rows: 41))
        send(process, "stty size\r")
        try wait("调整窗口尺寸", log) { log.text.contains("41 133") }
        // Expected text never appears in the typed line, which the terminal echoes.
        send(process, "test -t 0 && : </dev/tty && echo tty$((3+4))\r")
        try wait("控制终端", log) { log.text.contains("tty7") }
        send(process, "printf '<%s>\\n' '中文粘贴✓'\r")
        try wait("中文输入", log) { log.text.contains("<中文粘贴✓>") }
        send(process, "echo \"$TERM:$((40+2))\"; /bin/pwd -P\r")
        try wait("环境与目录", log) { log.text.contains("xterm-256color:42") && log.text.contains(directory.resolvingSymlinksInPath().path + "\r\n") }
        send(process, "exit 7\r")
        try wait("退出码", log) { log.exit != nil }
        try expect(log.exit?.code == 7 && log.exit?.signal == nil, "退出码应为 7，实际 \(String(describing: log.exit))")
        try expect(isGone(process.pid), "退出后 Shell 应已回收")
    }

    private static func checkSSHArguments(_ directory: URL) throws {
        let log = Recorder()
        let mock = directory.appendingPathComponent("mock-ssh")
        try "#!/bin/sh\nprintf '<%s>' \"$@\"\n".write(to: mock, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mock.path)
        let process = try TerminalProcess(directory: directory.path, shell: mock.path, remote: "test@build.invalid",
            onOutput: { log.append($0) }, onExit: { log.finish($0) })
        defer { process.terminate() }
        try wait("SSH 主机参数", log) { log.exit != nil }
        try expect(log.text.contains("<-t><--><test@build.invalid>"), "SSH 参数必须独立传给客户端")
    }

    private static func checkInterrupt(_ directory: URL) throws {
        let log = Recorder()
        let process = try launch(directory, log)
        defer { process.terminate() }
        send(process, "echo go$((1+1)); sleep 60\r")
        try wait("前台命令启动", log) { log.text.contains("go2") }
        pump(0.4)
        send(process, "\u{3}")
        send(process, "echo code:$?\r")
        try wait("Ctrl+C", log) { log.text.contains("code:130") }
        send(process, "kill -9 $$\r")
        try wait("信号终止", log) { log.exit != nil }
        try expect(log.exit?.signal == 9 && log.exit?.code == 137, "应报告信号 9 与退出码 137")
    }

    private static func checkBackpressure(_ directory: URL) throws {
        let log = Recorder()
        let process = try launch(directory, log, consume: false)
        send(process, "yes 输出\r")
        try wait("大量输出", log, seconds: 20) { log.count >= TerminalProcess.backlog }
        pump(0.3)
        let stopped = log.count
        pump(0.3)
        try expect(log.count == stopped, "未显示的输出达到上限后应暂停读取")
        try expect(stopped < TerminalProcess.backlog + (1 << 17), "积压输出超过上限：\(stopped)")
        process.consumed(stopped)
        try wait("恢复读取", log) { log.count > stopped }
        // Closing while the writer is blocked must not hang.
        let began = Date()
        process.terminate()
        try expect(Date().timeIntervalSince(began) < 3, "关闭终端耗时过长")
        try expect(isGone(process.pid), "关闭后 Shell 仍在运行")
        try expect(log.exit == nil, "主动关闭不应再报告退出")
    }

    private static func checkCleanup(_ directory: URL) throws {
        let log = Recorder()
        let process = try launch(directory, log)
        defer { process.terminate() }
        send(process, "nohup sleep 300 >/dev/null 2>&1 & echo job:$!:\r")
        let job = try number(after: "job", log)
        send(process, "sh -c 'trap \"\" HUP TERM; echo sub:$$:; while :; do sleep 1; done'\r")
        let stubborn = try number(after: "sub", log)
        try expect(!isGone(job) && !isGone(stubborn), "测试进程没有启动")
        process.terminate()
        process.terminate()
        try expect(isGone(process.pid), "关闭后 Shell 仍在运行")
        try wait("后台任务清理", log) { isGone(job) }
        try wait("忽略挂断信号的任务清理", log) { isGone(stubborn) }

        let second = Recorder()
        let leaving = try launch(directory, second)
        defer { leaving.terminate() }
        send(leaving, "nohup sleep 300 >/dev/null 2>&1 &! echo job:$!:\r")
        let left = try number(after: "job", second)
        send(leaving, "exit\r")
        try wait("正常退出", second) { second.exit != nil }
        try wait("退出后的后台任务清理", second) { isGone(left) }
    }

    private static func checkFailures(_ directory: URL) throws {
        for (folder, program) in [
            (directory.appendingPathComponent("不存在").path, shell), (directory.path, "/nonexistent/shell"),
        ] {
            do {
                let process = try TerminalProcess(
                    directory: folder, shell: program, onOutput: { _ in }, onExit: { _ in })
                process.terminate()
            } catch is TerminalFailure { continue }
            throw Failure(description: "无效目录或 Shell 应报告错误")
        }
    }

    // MARK: Page

    /// Stands in for xterm.js, which the app bundles separately. Cells measure 10 by 20 points.
    private static let stub = #"""
        globalThis.Terminal = class {
          constructor(options) {
            this.options = options; this.cols = options.cols; this.rows = options.rows; this.output = "";
            this.decoder = new TextDecoder(); this.buffer = { active: { type: "normal" } }; globalThis.stub = this;
          }
          open(host) {
            this.screen = document.createElement("div"); this.screen.className = "xterm-screen";
            host.append(this.screen); this.layout();
          }
          layout() {
            this.screen.style.width = this.cols * 10 + "px"; this.screen.style.height = this.rows * 20 + "px";
          }
          resize(cols, rows) { this.cols = cols; this.rows = rows; this.layout(); this.resized?.({ cols, rows }); }
          write(data, done) {
            this.output += typeof data === "string" ? data : this.decoder.decode(data, { stream: true });
            setTimeout(() => done?.(), 0);
          }
          onData(handler) { this.typed = handler; }
          onBinary() {}
          onResize(handler) { this.resized = handler; }
          attachCustomKeyEventHandler() {}
          hasSelection() { return false; }
          getSelection() { return ""; }
          paste(text) { this.typed(text.replace(/\r?\n/g, "\r")); }
          focus() {}
        };
        """#

    private static func resources(_ directory: URL) throws -> Bundle {
        let folder = directory.appendingPathComponent("Stub.bundle")
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try stub.write(to: folder.appendingPathComponent("xterm.js"), atomically: true, encoding: .utf8)
            try ".xterm-screen { position: relative; }".write(
                to: folder.appendingPathComponent("xterm.css"), atomically: true, encoding: .utf8)
        }
        guard let bundle = Bundle(url: folder) else { throw Failure(description: "无法创建测试资源") }
        return bundle
    }

    private static func checkPage(_ directory: URL) throws {
        let terminal = WorkspaceTerminal(
            directory: directory.path, shell: shell, resources: try resources(directory))
        defer { terminal.terminate() }
        try wait("页面启动 Shell", seconds: 20) { terminal.state == .running }
        guard let first = terminal.processID else { throw Failure(description: "缺少 Shell 进程") }
        try enter(terminal, "stty size\r")
        try waitOutput(terminal, "\(terminal.size.rows) \(terminal.size.columns)")

        let before = terminal.size
        terminal.webView.setFrameSize(NSSize(width: 1100, height: 700))
        try wait("页面调整尺寸") {
            terminal.fit()
            return terminal.size.columns > before.columns && terminal.size.rows > before.rows
        }
        // Several updates may arrive while WebKit applies the new frame.
        pump(0.3)
        try enter(terminal, "stty size\r")
        try waitOutput(terminal, "\(terminal.size.rows) \(terminal.size.columns)")

        _ = try script(
            terminal,
            """
            const event = new Event("paste", { bubbles: true, cancelable: true });
            Object.defineProperty(event, "clipboardData", { value: { getData: () => text } });
            document.body.dispatchEvent(event);
            return true;
            """, ["text": "printf '[%s]\\n' '粘贴\u{1b}中文'\n"])
        try waitOutput(terminal, "[粘贴中文]")

        // Output is data: it must reach the terminal intact and never run.
        let hostile = "\"+(globalThis.hacked=1)+\"`${globalThis.hacked=1}`</script><script>hacked=1</script>"
        try hostile.write(to: directory.appendingPathComponent("hostile"), atomically: true, encoding: .utf8)
        try enter(terminal, "cat ./hostile\r")
        try waitOutput(terminal, hostile)
        let safe = try script(terminal, "return globalThis.hacked === undefined") as? Bool
        try expect(safe == true, "终端输出被当作脚本执行")

        try enter(terminal, "exit 3\r")
        try wait("页面报告退出") {
            if case .exited(let exit) = terminal.state { return exit.code == 3 }
            return false
        }
        terminal.restart()
        try wait("重新启动") { terminal.state == .running }
        guard let second = terminal.processID else { throw Failure(description: "重启后缺少 Shell 进程") }
        try expect(second != first, "重启应创建新进程")
        try enter(terminal, "echo again$((6+7))\r")
        try waitOutput(terminal, "again13")
        terminal.terminate()
        try expect(terminal.state == .closed && terminal.processID == nil, "关闭状态不正确")
        try expect(isGone(second), "关闭终端后 Shell 仍在运行")
        pump(0.2)
        try expect(terminal.state == .closed, "关闭后的迟到回调改变了状态")
    }

    private static func checkBundledTerminal(_ directory: URL) throws {
        let folder = directory.appendingPathComponent("Bundled.bundle")
        let source = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Terminal")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for name in ["xterm.js", "xterm.css"] {
            try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: folder.appendingPathComponent(name))
        }
        guard let bundle = Bundle(url: folder) else { throw Failure(description: "打包资源缺失") }
        let terminal = WorkspaceTerminal(directory: directory.path, shell: shell, resources: bundle)
        defer { terminal.terminate() }
        try wait("加载随应用分发的 xterm", seconds: 20) { terminal.state == .running }
        let found = try script(terminal, "return !!document.querySelector('.xterm-screen')") as? Bool
        try expect(found == true, "xterm 未创建终端画面")
        _ = try script(terminal, """
            const event = new Event("paste", { bubbles: true, cancelable: true });
            Object.defineProperty(event, "clipboardData", { value: { getData: () => text } });
            document.body.dispatchEvent(event);
            window.webkit.messageHandlers.terminal.postMessage({type:"input",data:String.fromCharCode(13)});
            return true;
            """, ["text": "echo 真终端 > check.txt; exit 17"])
        try wait("真实页面提交输入") { if case .exited(let code) = terminal.state { return code.code == 17 }; return false }
        let file = try String(contentsOf: directory.appendingPathComponent("check.txt"), encoding: .utf8)
        try expect(file == "真终端\n", "真实页面中文输入有误")
    }

    private static func checkSwitching(_ directory: URL) throws {
        let bundle = try resources(directory)
        let first = WorkspaceTerminal(directory: directory.path, shell: shell, resources: bundle)
        let second = WorkspaceTerminal(directory: directory.path, shell: shell, resources: bundle)
        defer {
            first.terminate()
            second.terminate()
        }
        let host = NSHostingView(rootView: WorkspaceTerminalView(terminal: first))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        // The window stays off screen, so nothing else asks SwiftUI to update.
        try wait("首个终端", seconds: 20) {
            host.layoutSubtreeIfNeeded()
            return first.state == .running && first.webView.isDescendant(of: host)
        }
        let pid = first.processID
        try enter(first, "kept=$((20+3)); echo set$kept\r")
        try waitOutput(first, "set23")

        host.rootView = WorkspaceTerminalView(terminal: second)
        try wait("切换终端", seconds: 20) {
            host.layoutSubtreeIfNeeded()
            return second.state == .running && second.webView.isDescendant(of: host) && first.webView.superview == nil
        }
        // A hidden terminal keeps receiving output.
        try enter(first, "echo hidden$((8+9))\r")
        try waitOutput(first, "hidden17")

        host.rootView = WorkspaceTerminalView(terminal: first)
        try wait("切回终端") {
            host.layoutSubtreeIfNeeded()
            return first.webView.isDescendant(of: host) && second.webView.superview == nil
        }
        try enter(first, "echo kept:${kept}:\r")
        try waitOutput(first, "kept:23:")
        try waitOutput(first, "set23")
        try expect(first.processID == pid, "切换视图不应重启 Shell")
    }

    private static func checkMissingResources(_ directory: URL) throws {
        let folder = directory.appendingPathComponent("Empty.bundle")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        guard let bundle = Bundle(url: folder) else { throw Failure(description: "无法创建测试资源") }
        let terminal = WorkspaceTerminal(directory: directory.path, shell: shell, resources: bundle)
        guard case .failed = terminal.state else { throw Failure(description: "缺少资源时应显示错误") }
        try expect(terminal.processID == nil, "缺少资源时不应启动 Shell")
    }

    // MARK: Helpers

    private static func launch(
        _ directory: URL, _ log: Recorder, size: TerminalSize = TerminalSize(), consume: Bool = true
    ) throws -> TerminalProcess {
        let relay = Relay()
        let process = try TerminalProcess(
            directory: directory.path, shell: shell, size: size,
            onOutput: { @Sendable data in
                log.append(data)
                if consume { relay.consumed(data.count) }
            },
            onExit: { @Sendable exit in log.finish(exit) })
        relay.connect(process)
        try wait("Shell 提示符", log) { log.text.contains("> ") }
        return process
    }

    /// Output can arrive before the initializer returns the process that must acknowledge it.
    private final class Relay: @unchecked Sendable {
        private let lock = NSLock()
        private weak var process: TerminalProcess?
        private var early = 0

        func connect(_ next: TerminalProcess) {
            lock.lock()
            defer { lock.unlock() }
            process = next
            next.consumed(early)
        }
        func consumed(_ count: Int) {
            lock.lock()
            defer { lock.unlock() }
            if let process { process.consumed(count) } else { early += count }
        }
    }

    private static func send(_ process: TerminalProcess, _ text: String) {
        process.write(Data(text.utf8))
    }

    private static func number(after label: String, _ log: Recorder) throws -> pid_t {
        var found: pid_t?
        try wait("进程编号 \(label)", log) {
            let text = log.text
            guard let range = text.range(of: "\(label):[0-9]+:", options: .regularExpression) else { return false }
            found = pid_t(text[range].dropFirst(label.count + 1).dropLast())
            return found != nil
        }
        guard let found else { throw Failure(description: "没有读到进程编号") }
        return found
    }

    private static func isGone(_ pid: pid_t) -> Bool {
        kill(pid, 0) != 0 && errno == ESRCH
    }

    private static func enter(_ terminal: WorkspaceTerminal, _ text: String) throws {
        _ = try script(terminal, "stub.typed(text); return true", ["text": text])
    }

    private static func waitOutput(_ terminal: WorkspaceTerminal, _ text: String) throws {
        let deadline = Date().addingTimeInterval(10)
        var output = ""
        while Date() < deadline {
            output = try script(terminal, "return stub.output") as? String ?? ""
            if output.contains(text) { return }
            pump(0.05)
        }
        throw Failure(description: "终端没有显示「\(text)」。最后输出：\(output.suffix(800).debugDescription)")
    }

    private static func script(
        _ terminal: WorkspaceTerminal, _ body: String, _ arguments: [String: Any] = [:]
    ) throws -> Any? {
        var result: Result<Any, Error>?
        terminal.webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result = $0 }
        try wait("页面脚本") { result != nil }
        return try result?.get()
    }

    private static func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            // Returns at once when the loop has no sources yet.
            if !RunLoop.main.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.02))) {
                usleep(5_000)
            }
        }
    }

    private static func wait(
        _ name: String, _ log: Recorder? = nil, seconds: TimeInterval = 10, until ready: () -> Bool
    ) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !ready() {
            guard Date() < deadline else {
                let tail = log.map { "。最后输出：\(String($0.text.suffix(800)).debugDescription)" } ?? ""
                throw Failure(description: "等待超时：\(name)\(tail)")
            }
            pump(0.03)
        }
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }
}
