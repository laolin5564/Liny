import XCTest

@testable import Liny

/// Match public answer markers against the full structured document, including
/// the first non-table line. The same text is used by the M064 WebView checks.
final class MarkdownBoundaryTests: XCTestCase {
    func testTableFollowedByPipeBearingTaskWithoutBlankLine() {
        let header = ["行", "名称", "状态"]
        let rows = (0..<192).map { index in
            [String(format: "R%03d", index), "甲|乙", "单元\(index)结束"]
        }
        let markdown = rows.map { row in
            "| \(row[0]) | 甲\\|乙 | \(row[2]) |"
        }
        let source = (["| 行 | 名称 | 状态 |", "|:---|:---:|---:|"] + markdown + [
            "- [ ] 执行 `甲 | 乙`",
            "  - 保留子项",
        ]).joined(separator: "\r\n")

        let blocks = MDParser.parse(source)
        XCTAssertEqual(blocks.count, 2)
        guard case let .table(table)? = blocks.first, case let .list(tasks)? = blocks.last else {
            return XCTFail("表格和任务列表应各自独立")
        }
        XCTAssertEqual(table.alignments, [.leading, .center, .trailing])
        XCTAssertEqual(table.rows.count, rows.count + 1)
        for (actual, expected) in zip(table.rows, [header] + rows) {
            XCTAssertEqual(actual, expected)
        }
        XCTAssertEqual(tasks.items.count, 1)
        guard let task = tasks.items.first else { return XCTFail("任务丢失") }
        XCTAssertEqual(task.checked, false)
        XCTAssertEqual(task.blocks.first, .paragraph("执行 `甲 | 乙`"))
        guard case let .list(children)? = task.blocks.last else { return XCTFail("子项错位") }
        XCTAssertEqual(children.items.first?.blocks, [.paragraph("保留子项")])
    }

    func testFourSpaceFenceAndCRKeepEveryCodeLine() {
        let literal = "首行\n    ```\n末行"
        let lines = ["```md", "首行", "    ```", "末行", "```", "后文"]
        for separator in ["\n", "\r", "\r\n"] {
            let source = lines.joined(separator: separator)
            XCTAssertEqual(MDParser.parse(source), [
                .code(language: "md", text: literal), .paragraph("后文"),
            ])
        }
    }
}
