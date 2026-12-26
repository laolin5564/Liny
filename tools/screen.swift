import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision

/// Capture a single display or window, and convert Vision boxes into global
/// macOS points. No need to share a screenshot file with the remote machine.
@main
enum LinyVision {
    struct Selection: Decodable {
        var app: String?
        var windowID: UInt32?
        var display: Int?
        var image: Bool?
    }

    struct Failure: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    static func reply(_ items: [[String: String]], error: Bool = false) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["content": items, "isError": error]) else {
            return
        }
        FileHandle.standardOutput.write(data)
    }

    struct Capture {
        let filter: SCContentFilter
        let frame: CGRect  // Global points, used to map OCR results back to the desktop.
        var source: CGRect?  // Display-local points, used only for display-bound window capture.
    }

    static func capture(_ window: SCWindow, in content: SCShareableContent) -> Capture {
        let frame = window.frame
        // Independent capture of a sheet can return the entire parent scaled into
        // the sheet's dimensions. Crop the selected window in display space instead.
        if let display = content.displays.first(where: { $0.frame.contains(frame) }) {
            return Capture(
                filter: SCContentFilter(display: display, including: [window]), frame: frame,
                source: frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY))
        }
        // A single display's crop would cut off a window spanning multiple displays.
        return Capture(filter: SCContentFilter(desktopIndependentWindow: window), frame: frame)
    }

    static func select(_ query: Selection, in content: SCShareableContent) throws -> Capture {
        if let id = query.windowID {
            guard let window = content.windows.first(where: { $0.windowID == id && $0.isOnScreen }) else {
                throw Failure("这个窗口已关闭或不在当前桌面。")
            }
            return capture(window, in: content)
        }
        if let app = query.app, !app.isEmpty {
            let visible = content.windows.filter { w in
                guard let owner = w.owningApplication, w.isOnScreen, w.windowLayer == 0, w.frame.width > 0,
                    w.frame.height > 0
                else { return false }
                return owner.applicationName.caseInsensitiveCompare(app) == .orderedSame
                    || owner.bundleIdentifier == app
                    || "PID:\(owner.processID)" == app
                    || (app == "frontmost"
                        && owner.processID == NSWorkspace.shared.frontmostApplication?.processIdentifier)
            }
            // SCShareableContent doesn't guarantee front-to-back order for sheets.
            let ordered = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            let windows = Dictionary(uniqueKeysWithValues: visible.map { ($0.windowID, $0) })
            let top = ordered.lazy.compactMap { ($0[kCGWindowNumber as String] as? UInt32).flatMap { windows[$0] } }.first
            guard let window = top ?? visible.first else { throw Failure("未找到应用的可见窗口。请先查看 desktop_list，或指定 windowID。") }
            return capture(window, in: content)
        }
        let displays = content.displays.sorted {
            ($0.displayID == CGMainDisplayID() ? 0 : $0.displayID)
                < ($1.displayID == CGMainDisplayID() ? 0 : $1.displayID)
        }
        let index = query.display ?? 0
        guard displays.indices.contains(index) else { throw Failure("未找到显示器。主屏编号为 0。") }
        let display = displays[index]
        return Capture(filter: SCContentFilter(display: display, excludingWindows: []), frame: display.frame)
    }

    static func read(_ shot: CGImage, frame: CGRect) throws -> String {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        if let devices = try? request.supportedComputeStageDevices[.main],
            let cpu = devices.first(where: {
                if case .cpu = $0 { return true }
                return false
            })
        {
            request.setComputeDevice(cpu, for: .main)
        }
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: shot).perform([request])
        var lines = [
            "屏幕文字和中心坐标（可直接传给 desktop_click 的 coords）。区域原点 \(Int(frame.minX)),\(Int(frame.minY))，尺寸 \(Int(frame.width)) × \(Int(frame.height))。"
        ]
        for observation in request.results ?? [] {
            guard let text = observation.topCandidates(1).first?.string else { continue }
            let box = observation.boundingBox
            let x = frame.minX + box.midX * frame.width
            let y = frame.minY + (1 - box.midY) * frame.height
            lines.append("\(Int(x.rounded())),\(Int(y.rounded()))  \(text)")
        }
        if lines.count == 1 { lines.append("未识别到文字。") }
        return lines.joined(separator: "\n")
    }

    static func main() async {
        if CommandLine.arguments.dropFirst() == ["--preflight"] {
            // Keep this path separate from ScreenCaptureKit, which may request access.
            let flags = [
                "screenRecording": CGPreflightScreenCaptureAccess(),
                "accessibility": AXIsProcessTrusted(),
            ]
            if let data = try? JSONEncoder().encode(flags) {
                FileHandle.standardOutput.write(data)
            }
            return
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            let query = try JSONDecoder().decode(Selection.self, from: FileHandle.standardInput.readDataToEndOfFile())
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let selection = try select(query, in: content)
            let frame = selection.frame
            let config = SCStreamConfiguration()
            if let source = selection.source { config.sourceRect = source }
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            config.width = Int(frame.width.rounded())
            config.height = Int(frame.height.rounded())
            let shot = try await SCScreenshotManager.captureImage(contentFilter: selection.filter, configuration: config)
            let recognized: String = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let text = (try? read(shot, frame: frame)) ?? "当前图像的文字识别未成功。"
                    continuation.resume(returning: text)
                }
            }
            var items = [["type": "text", "text": recognized]]
            if query.image ?? true,
                let jpeg = NSBitmapImageRep(cgImage: shot).representation(
                    using: .jpeg, properties: [.compressionFactor: 0.87])
            {
                items.append(["type": "image", "mimeType": "image/jpeg", "data": jpeg.base64EncodedString()])
            }
            reply(items)
        } catch let failure as Failure {
            reply([["type": "text", "text": failure.reason]], error: true)
        } catch is DecodingError {
            reply([["type": "text", "text": "请检查应用名、窗口编号或屏幕编号。"]], error: true)
        } catch {
            reply([["type": "text", "text": "未能读取画面，请检查 Liny 的屏幕录制权限和窗口状态。"]], error: true)
        }
    }
}
