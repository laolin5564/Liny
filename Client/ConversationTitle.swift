import Foundation

enum TitleSource: String, Codable {
    case provisional, automatic, manual
}

/// Extract a topic from the user's own words. No extra model turn, tool output or network request.
enum ConversationTitle {
    private static let identifier = #"(?i)[a-z0-9_-]{28,}|[a-f0-9]{16,}|\d{9,}"#
    private static let greeting = #"(?i)^(?:你好|您好|嗨|哈[喽啰]|在吗|早上好|晚上好|hello|hi|hey)[呀啊\s~～]*$"#
    private static let placeholders = ["", "新对话", "未命名会话", "Codex 对话", "Claude 对话", "图片或附件"]
    private static let action =
        "排查|修复|优化|完善|支持|添加|增加|新增|实现|修改|更新|升级|改进|检查|分析|解决|设计|整理|总结"
        + "|生成|开发|创建|配置|部署|对比|比较|介绍|解释|重构|调整|清理|删除|测试|查找|查看|查询|写|做"
    private static let leadIn =
        #"(?i)^(?:请问|请你|请(?!求|假)|麻烦你?|能不能|能否|可以帮我|帮我|帮忙|给我|我想要?|我需要"#
        + #"|你能|全面[的地]?|认真|仔细|看看|看一下|please\s+|could you\s+|can you\s+|\s)+"#

    static func needsTopic(_ label: String) -> Bool {
        placeholders.contains(label) || label.matchesTitlePattern(identifier)
            || label.trimmingCharacters(in: .punctuationCharacters).matchesTitlePattern(greeting)
    }

    static func isSourceLabel(_ label: String, native: String, first: String?) -> Bool {
        if placeholders.contains(label) || label == native { return true }
        guard let first = first?.trimmed else { return false }
        // Codex keeps the first line. Antigravity joins the lines. Both normalize whitespace.
        func header(_ text: Substring) -> String {
            let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return flat.prefix(121).count > 120 ? String(flat.prefix(119)) + "…" : flat
        }
        let line = first.prefix(while: { !$0.isNewline })
        return label == header(line) || (line.endIndex != first.endIndex && label == header(first[...]))
            || label == first.shortened
    }

    static func topic(_ prompt: String, attachments: [Attachment]) -> (text: String, source: TitleSource) {
        // Bound the work even when a pasted log or code block is very large.
        let input = prompt.utf8.count > 8192 ? String(prompt.prefix(2048)) + "\n" + prompt.suffix(512) : prompt
        let text =
            input
            .titleReplacing(#"(?is)^.*(?:# My request:|<user_query>)\s*"#, "")
            .titleReplacing(#"(?s)```.*?(?:```|$)"#, "\n")
            .titleReplacing(#"(?m)^\s*(?:>|# Files mentioned|Image attachment:|Traceback |at \S+\().*$"#, "")
            .titleReplacing(#"(?i)(?:https?://|file:/{2,}|(?:^|\s)~/|/(?:Users|private|var|tmp)/)[^\s，。！？]+"#, " ")
            .titleReplacing(identifier, " ")
        var fallback = ""
        var first = ""
        // Discard the unsplit tail after the first 32 candidates.
        for raw in text.split(maxSplits: 32, whereSeparator: { "，,。；;?!！？\n\r".contains($0) }).prefix(32) {
            let line = String(raw).titleReplacing(#"\s+"#, " ").titleReplacing(#"(?<=\p{Han}) (?=\p{Han})"#, "")
                .trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
            if line.isEmpty || placeholders.contains(line) { continue }
            if line.matchesTitlePattern(greeting) {
                fallback = "打个招呼"
                continue
            }
            if line.matchesTitlePattern(#"(?i)^(?:好的?|继续|可以|谢谢|看看|看一下|帮我看看|请问|编号|ID|UUID|[^\s]{0,6}(?:编号|单号|ID)|ok)$"#)
            {
                if fallback.isEmpty { fallback = line }
                continue
            }
            // Prefer a concrete request to background information before a comma.
            let phrase =
                line
                .titleReplacing(leadIn, "")
                .titleReplacing(#"^(?:像|参考).{1,18}?(?:一样|那样)\s*"#, "")
                .titleReplacing(#"^(\#(action))(?:一下|一遍|下(?=这|那|我))"#, "$1")
                .titleReplacing(#"^(\#(action))?(?:这个|这条|这次|这份)(?=.{2})"#, "$1")
                .titleReplacing(#"(?i)手机的?\s*app(?![a-z])"#, "手机端")
                .titleReplacing(#"^(改进|优化|完善)手机端$"#, "$1手机端功能")
                .titleReplacing(#"^(?:介绍项目|项目是[做干]什么的?|项目介绍)$"#, "项目概览")
                .titleReplacing(#"(?:一下|谢谢|可以吗|好吗|行吗|吧|呢|呀|啊)$"#, "")
                .trimmed
            if phrase.isEmpty || phrase.matchesTitlePattern(#"^(?:看看|看下|看|怎么回事|为什么|怎么办|出现了以下问题|如图|如下)$"#) {
                continue
            }
            let direct = phrase.matchesTitlePattern(#"^(?:\#(action))(?!后)"#)
            let subject =
                phrase
                .titleReplacing(#"(?:为什么|为何)\s*"#, "")
                .titleReplacing(#"(?:的?原因是什么|是?怎么回事|是什么原因|为什么|怎么办|怎么解决|怎么处理|是什么问题)$"#, "")
                .titleReplacing(#"(?:一直|总是|老是)(?:各种)?(?=失败|报错|出错|闪退|超时|重试)"#, "反复")
                .titleReplacing(#"(?<=卡住|失败|报错|出错|闪退)了$"#, "").trimmed
            if subject.isEmpty { continue }
            if !direct && subject.matchesTitlePattern(#"失败|报错|闪退|卡住|超时|无法|异常|卡顿|出错|不显示|打不开|崩溃"#) {
                let reason = subject.hasSuffix("原因") || subject.hasSuffix("问题") ? subject : subject + "原因"
                return (compact("排查" + reason), .automatic)
            }
            if !direct && subject != phrase {
                return (compact(subject + (phrase.contains("怎么") ? "问题" : "原因")), .automatic)
            }
            if direct && phrase.prefix(3).count > 2 {
                return (compact(subject), .automatic)
            }
            if first.isEmpty { first = phrase }
        }
        if !first.isEmpty { return (compact(first), .automatic) }
        if let file = attachments.first {
            let name = (file.name as NSString).deletingPathExtension
            let summary = file.isImage ? "图片讨论" : "文件讨论"
            return (name.isEmpty || needsTopic(name) || file.isImage ? summary : compact(name), .provisional)
        }
        if !fallback.isEmpty { return (fallback, .provisional) }
        if input.contains("://") { return ("链接讨论", .provisional) }
        if input.contains("```") { return ("代码讨论", .provisional) }
        return (input.matchesTitlePattern(identifier) ? "编号相关问题" : "新对话", .provisional)
    }

    private static func compact(_ text: String) -> String {
        // Leave Latin product names intact where possible. SwiftUI handles narrower windows.
        var width = 0
        let head = text.prefix { character in
            width += character.isASCII ? 1 : 2
            return width <= 34
        }
        guard head.endIndex < text.endIndex else { return text }
        var result = String(head)
        if text[head.endIndex].isASCII && text[head.endIndex].isLetter {
            let stem = result.titleReplacing(#"[a-zA-Z0-9_-]+$"#, "").trimmed
            if stem.count >= 4 { result = stem }
        }
        return result.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
    }
}

extension String {
    fileprivate func matchesTitlePattern(_ pattern: String) -> Bool {
        range(of: pattern, options: .regularExpression) != nil
    }

    fileprivate func titleReplacing(_ pattern: String, _ replacement: String) -> String {
        replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
    }
}

extension Conversation {
    mutating func suggestTitle(_ prompt: String, attachments: [Attachment] = [], stage: String? = nil) {
        guard label.isEmpty || titleSource == .provisional else { return }
        let suggestion = ConversationTitle.topic(prompt, attachments: attachments)
        if suggestion.source == .provisional && !label.isEmpty { return }
        // A later message in a team session no longer carries the initial stage.
        let existing = label.range(of: " · ").map { String(label[..<$0.upperBound]) }
        let prefix = stage.map { $0 + " · " } ?? existing ?? ""
        label = prefix + suggestion.text
        titleSource = suggestion.source
    }

    /// Legacy automatic titles were the first prompt shortened to 46 characters, sometimes
    /// preceded by a team stage. Only replace a legacy label if it matches that exact recipe.
    mutating func restoreTitle(from rows: [Turn], pending: [Submission]) {
        guard titleSource != .manual, titleSource != .automatic else { return }
        let stage = rows.first?.teamStage
        let prefix = stage == "并行" ? nil : stage
        if titleSource == nil && !label.isEmpty {
            guard imported == nil, let original = rows.first?.prompt ?? pending.first?.prompt,
                label == (prefix.map { $0 + " · " } ?? "") + original.shortened
            else { return }
            label = ""
        }
        for turn in rows {
            suggestTitle(turn.prompt, attachments: turn.attachments, stage: prefix)
            if titleSource == .automatic { return }
            for note in turn.blocks where note.kind == "steer" {
                suggestTitle(note.body, attachments: note.attachments ?? [], stage: prefix)
                if titleSource == .automatic { return }
            }
        }
        for request in pending {
            suggestTitle(request.prompt, attachments: request.attachments, stage: prefix)
            if titleSource == .automatic { return }
        }
    }
}

extension Workspace {
    // The engine publishes existing turns before ready. Apply the migration as one library change,
    // preserving conversation order, timestamps, unread flags and the durable outbox.
    func restoreConversationTitles() {
        var sessions = library.sessions
        let pending = Dictionary(grouping: library.pending, by: \.sid)
        var changed = false
        for i in sessions.indices {
            var entry = sessions[i]
            guard entry.titleSource != .manual, entry.titleSource != .automatic else { continue }
            let rows = turns[entry.id]
            let requests = pending[entry.id]
            guard rows != nil || requests != nil else { continue }
            entry.restoreTitle(from: rows ?? [], pending: requests ?? [])
            if sessions[i].label != entry.label || sessions[i].titleSource != entry.titleSource {
                sessions[i] = entry
                changed = true
            }
        }
        if changed { library.sessions = sessions }
        refineImportedTitles(sessions)
    }

    func updateConversationTitle(_ id: String, rows: [Turn]) {
        guard let i = library.sessions.firstIndex(where: { $0.id == id }) else { return }
        var item = library.sessions[i]
        item.restoreTitle(from: rows, pending: [])
        if item.titleSource != library.sessions[i].titleSource || item.label != library.sessions[i].label {
            library.sessions[i] = item
        }
    }
}
