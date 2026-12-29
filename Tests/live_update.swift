import AppKit
import SwiftUI

// Built and driven by Tests/live_update.sh. Each launch appends one line to the shared log.
@main
@MainActor
final class Harness: NSObject, NSApplicationDelegate {
    static let delegate = Harness()
    let info = Bundle.main.infoDictionary!
    lazy var root = URL(fileURLWithPath: info["HarnessRoot"] as! String)
    lazy var updater = AppUpdater(
        bundle: .main, root: root.appendingPathComponent("Updates"),
        defaults: .standard)

    static func main() {
        NSApplication.shared.delegate = delegate
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.run()
    }

    func log(_ line: String) {
        let file = root.appendingPathComponent("events")
        let text = ((try? String(contentsOf: file, encoding: .utf8)) ?? "") + "\(updater.build) \(line)\n"
        try! text.write(to: file, atomically: true, encoding: .utf8)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if info["HarnessCrash"] != nil { exit(9) }
        let message = updater.launched()
        log("launched enabled=\(updater.enabled) message=\(message ?? "-")")
        // An open sheet normally refuses to quit. The real button sits in one.
        let window = NSWindow(contentRect: .init(x: -9000, y: -9000, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.orderFront(nil)
        window.beginSheet(NSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 50), styleMask: [.titled], backing: .buffered, defer: false))
        Task {
            guard message == nil else { return finish("stay") }
            updater.check()
            await settle()
            guard updater.phase == .available else { return finish("check \(updater.phase)") }
            updater.download()
            await settle()
            guard updater.phase == .ready else { return finish("download \(updater.phase)") }
            log("ready \(updater.release!.build)")
            updater.restart()
        }
    }

    func settle() async {
        repeat { try? await Task.sleep(for: .milliseconds(50)) } while updater.busy
    }

    func finish(_ line: String) {
        log(line)
        exit(0)
    }
}
