import Foundation

@main
private enum PromptTemplateTests {
    private struct Expansion: Decodable {
        let template, args, expected: String
    }

    static func main() throws {
        // These examples are also run by the Windows/Linux desktop implementation.
        let fixtures = URL(fileURLWithPath: "Tests/prompt-cases.json")
        let cases = try JSONDecoder().decode([Expansion].self, from: Data(contentsOf: fixtures))
        precondition(!cases.isEmpty)
        for item in cases {
            equal(PromptTemplate.expand(item.template, arguments: item.args), item.expected)
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PromptTests-\(UUID())")
        let project = root.appendingPathComponent("测试 项目", isDirectory: true)
        let home = root.appendingPathComponent("个人", isDirectory: true)
        let actions = root.appendingPathComponent("QuickActions.json")
        let catalog = PromptCatalog(project: project, home: home, quickActions: actions)
        defer { try? FileManager.default.removeItem(at: root) }
        try testDiscovery(catalog, project: project)
        try testDefaults(catalog)
        try testEdits(catalog, project: project)
        print("Prompt Template Tests passed (\(cases.count) shared examples, discovery, scopes and draft expansion)")
    }

    private static func testDefaults(_ catalog: PromptCatalog) throws {
        var shared = catalog
        shared.bundled = URL(fileURLWithPath: "Resources/PromptDefaults", isDirectory: true)
        let items = shared.discover()
        precondition(items.first { $0.id == "review" }?.source == ".liny/prompts/Review.md")
        precondition(items.filter { $0.id == "review" }.count == 1)
        let triage = items.first { $0.id == "skill:triage" }!
        let skill = try shared.expand(triage, arguments: "复现测试")
        precondition(skill.hasPrefix("技能：triage（Liny 内置）") && skill.hasSuffix("复现测试"))
        let handoff = try shared.expand(items.first { $0.id == "handoff" }!, arguments: "")
        precondition(handoff.contains("下一位接手的人") && !handoff.contains("description:"))
    }

    private static func equal(_ actual: String, _ expected: String, line: UInt = #line) {
        precondition(actual.utf8.elementsEqual(expected.utf8), "Line \(line) received \(actual.debugDescription)")
    }

    private static func write(_ root: URL, _ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func testDiscovery(_ catalog: PromptCatalog, project: URL) throws {
        let home = catalog.home
        let review = "\u{feff}---\r\nname: ignored\r\ndescription: '审查: 项目'\r\nargument-hint: \"[范围]\"\r\n---"
        try write(project, ".liny/prompts/Review.md", review + "\r\n \r\n  检查 $1\r\n\r\n    重点 $2\r\n \r\n")
        try write(project, ".pi/prompts/review.md", "同项目低优先级")
        try write(project, ".pi/prompts/check.md", "项目检查")
        try write(project, ".liny/skills/report/SKILL.md", "---\nname: 复核\n---\n按 $1 和 $@ 记录。")
        try write(project, ".pi/skills/compare/SKILL.md", "比较文件。")
        try write(project, ".agents/skills/a/SKILL.md", "---\nname: compare\n---\n同名技能")
        try write(project, ".agents/skills/qa/SKILL.md", "检查 $1。")
        try write(home, ".liny/prompts/review.md", "个人审查")
        try write(home, ".liny/prompts/check.md", "个人检查")
        try write(home, ".pi/agent/prompts/re.md", "简短复查")
        try write(home, ".liny/skills/notes/SKILL.md", "写笔记。")
        try write(home, ".pi/agent/skills/guest/SKILL.md", "概要 $1。")
        try write(home, ".agents/skills/qa/SKILL.md", "个人技能")
        for path in [".liny/prompts/.隐藏.md", ".pi/prompts/命 令.md", ".pi/prompts/skill:qa.md",
                     ".liny/prompts/多层/子项.md", ".liny/prompts/脚本.sh", ".agents/prompts/忽略.md",
                     ".liny/skills/.隐藏/SKILL.md", ".pi/skills/多层/子项/SKILL.md", ".agents/skills/普通.md"] {
            try write(project, path, "不可发现")
        }
        let prompt = QuickAction(name: "项目 操作", content: "原文 $1", projectPath: project.path)
        let saved = [
            QuickAction(name: "全局", content: "普通提示词"), prompt,
            QuickAction(kind: .command, name: "终端", content: "echo test", projectPath: project.path),
            QuickAction(name: "另一个项目", content: "不可用", projectPath: home.path),
        ]
        try JSONEncoder().encode(saved).write(to: catalog.quickActions)
        let rows = catalog.discover()
        let table = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        precondition(Set(table.keys) == ["review", "check", "re", "skill:复核", "skill:compare",
                                       "skill:qa", "skill:notes", "skill:guest", "项目-操作", "全局"], "\(table.keys)")
        let item = table["review"]!
        equal(item.source, ".liny/prompts/Review.md")
        equal(item.description, "审查: 项目")
        equal(item.hint, "[范围]")
        equal(table["check"]!.source, ".pi/prompts/check.md")
        equal(table["re"]!.source, "~/.pi/agent/prompts/re.md")
        equal(table["skill:compare"]!.source, ".pi/skills/compare/SKILL.md")
        equal(table["skill:qa"]!.source, ".agents/skills/qa/SKILL.md")
        let global = PromptCatalog(project: nil, home: home, quickActions: catalog.quickActions)
        let personal = global.discover()
        precondition(Set(personal.map(\.id)) == ["review", "check", "re", "skill:notes", "skill:guest", "skill:qa", "全局"])
        let invocation = PromptInvocation("/REVIEW   \"手机 输入框\"  中文  ")!
        equal(invocation.arguments, "\"手机 输入框\"  中文")
        precondition(invocation.matches(rows).map(\.id) == ["review"])
        precondition(PromptInvocation("/re")!.matches(rows).map(\.id) == ["re", "review"])
        precondition(PromptInvocation("/SKILL:")!.matches(rows).allSatisfy(\.isSkill))
        precondition(PromptInvocation("/")!.matches(rows).count == rows.count)
        precondition(PromptInvocation("/未知")!.matches(rows).isEmpty)
        for draft in ["", "文本 /re", " /re", "/ review", "//host", "/tmp/file", "/a\\b", "/re\n文本", "/re \r\n"] {
            precondition(PromptInvocation(draft) == nil, "误识别 \(draft.debugDescription)")
        }
        equal(try catalog.expand(item, arguments: invocation.arguments), "  检查 手机 输入框\n\n    重点 中文")
        equal(try catalog.expand(table["项目-操作"]!, arguments: "保留 $2"), "原文 $1\n\n保留 $2")
        equal(try catalog.expand(table["skill:复核"]!, arguments: "A B"),
              "技能：复核（项目目录 .liny/skills/report）\n\n按 $1 和 $@ 记录。\n\nA B")
        equal(try catalog.expand(table["skill:guest"]!, arguments: ""), "技能：guest（个人）\n\n概要 $1。")
        try reject(global, item)
        try reject(global, table["项目-操作"]!)
        var replacement = prompt
        replacement.kind = .command
        try JSONEncoder().encode([replacement]).write(to: catalog.quickActions)
        try reject(catalog, table["项目-操作"]!)
    }

    private static func reject(_ catalog: PromptCatalog, _ item: PromptChoice, line: UInt = #line) throws {
        do {
            _ = try catalog.expand(item, arguments: "")
            preconditionFailure("Line \(line) expanded unavailable item \(item.name)")
        } catch PromptCatalog.Issue.unavailable {}
    }

    private static func testEdits(_ catalog: PromptCatalog, project: URL) throws {
        let manager = FileManager.default
        let path = ".liny/prompts/live.md"
        let url = project.appendingPathComponent(path)
        try write(project, path, "旧版")
        try write(catalog.home, path, "个人版")
        let initial = catalog.discover()
        let original = initial.first { $0.id == "live" }!
        let skill = initial.first { $0.id == "skill:复核" }!
        try write(project, ".liny/skills/report/SKILL.md", "---\nname: 其他技能\n---\n已更名")
        try reject(catalog, skill)
        let long = String(repeating: "长内容", count: 3_000) + "　$1"
        try write(project, path, long)
        equal(try catalog.expand(original, arguments: "新版本"), String(long.dropLast(2)) + "新版本")
        try write(project, path, "---\n未闭合的说明\n保留正文")
        equal(try catalog.expand(original, arguments: ""), "---\n未闭合的说明\n保留正文")
        for empty in ["", "  \n\t\n", "---\ndescription: 说明\n---\n", "$1", "文本\u{0}"] {
            try write(project, path, empty)
            try reject(catalog, original)
        }
        try Data([0xff, 0xfe, 0xff]).write(to: url)
        try reject(catalog, original)
        try manager.removeItem(at: url)
        try reject(catalog, original)
        let fallback = catalog.discover().first { $0.id == "live" }!
        equal(try catalog.expand(fallback, arguments: ""), "个人版")
        try manager.removeItem(at: catalog.home.appendingPathComponent(path))
        let other = catalog.home.appendingPathComponent("outside")
        try write(other, "live.md", "另一个目录")
        try manager.createSymbolicLink(at: url, withDestinationURL: other.appendingPathComponent("live.md"))
        try reject(catalog, original)
        precondition(!catalog.discover().contains { $0.id == "live" })
        let directory = url.deletingLastPathComponent()
        try manager.removeItem(at: directory)
        try manager.createSymbolicLink(at: directory, withDestinationURL: other)
        try reject(catalog, original)
        precondition(!catalog.discover().contains { $0.id == "live" })
    }
}
