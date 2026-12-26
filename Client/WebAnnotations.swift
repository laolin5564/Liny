import Foundation

enum PreviewAddress {
    static func resolve(_ input: String, project: URL?) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        if lower.hasPrefix("file://") {
            guard let file = URL(string: text), file.isFileURL, (file.host ?? "").isEmpty || file.host == "localhost"
            else { return nil }
            return file.standardizedFileURL
        }
        if text.hasPrefix("/") || text.hasPrefix("~/") || text.hasPrefix("./") || text.hasPrefix("../")
            || (!text.contains("://") && (lower.hasSuffix(".html") || lower.hasSuffix(".htm"))
                && project.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent(text).path) } == true)
        {
            let path = (text as NSString).expandingTildeInPath
            guard path.hasPrefix("/") || project != nil else { return nil }
            return URL(fileURLWithPath: path, relativeTo: project).standardizedFileURL.absoluteURL
        }
        let address: String
        if text.contains("://") {
            address = text
        } else {
            let host = lower.prefix { $0 != "/" && $0 != ":" }
            let local =
                host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost")
                || lower.hasPrefix("[") || host.allSatisfy { $0.isNumber || $0 == "." }
            address = (local ? "http://" : "https://") + text
        }
        guard let parts = URLComponents(string: address),
            ["https", "http"].contains(parts.scheme?.lowercased()), let host = parts.host, !host.isEmpty,
            parts.port.map({ (1...65535).contains($0) }) ?? true
        else { return nil }
        return parts.url
    }

    static func label(_ url: URL, project: URL?) -> String {
        if url.isFileURL {
            let path = url.standardizedFileURL.path
            if let project {
                let base = project.standardizedFileURL.path + "/"
                if path.hasPrefix(base) { return String(path.dropFirst(base.count)) }
            }
            return path
        }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
        parts?.user = nil
        parts?.password = nil
        return parts?.string ?? url.absoluteString
    }
}

struct WebNote: Codable, Equatable, Identifiable {
    var id = UUID()
    let page: String
    let selector: String
    let text: String
    let style: String
    var includeStyle = true
    var message = ""

    var title: String { text.isEmpty ? selector : text }

    static func prompt(_ notes: [Self]) -> String {
        guard !notes.isEmpty else { return "" }
        let entries = notes.enumerated().map { i, note in
            var lines = ["\(i + 1). 页面　\(note.page)", "元素　\(note.selector)"]
            if !note.text.isEmpty { lines.append("文字　" + note.text) }
            if note.includeStyle && !note.style.isEmpty { lines.append("当前样式　" + note.style) }
            lines.append("修改意见　" + note.message)
            return lines.joined(separator: "\n")
        }
        return "请按以下网页批注修改项目，结合页面和元素定位对应源码。\n\n"
            + entries.joined(separator: "\n\n")
    }
}
