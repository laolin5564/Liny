import XCTest

@testable import Liny

final class MarkdownTableTests: XCTestCase {
    private func table(_ alignments: [MDColumnAlignment], _ rows: [[String]]) -> MDBlock {
        .table(MDTable(alignments: alignments, rows: rows))
    }

    func testCompactChineseTableBetweenParagraphs() {
        let source = """
            对比如下：
            |项目|说明|
            |-|-|
            |苹果|红色|
            |香蕉|黄色|
            |葡萄|紫色|
            |橙子|橙色|
            |青梅|绿色|
            |椰子|**白色**果肉|
            以上为示例。
            """
        XCTAssertEqual(
            MDParser.parse(source),
            [
                .paragraph("对比如下："),
                table(
                    [.leading, .leading],
                    [
                        ["项目", "说明"], ["苹果", "红色"], ["香蕉", "黄色"], ["葡萄", "紫色"],
                        ["橙子", "橙色"], ["青梅", "绿色"], ["椰子", "**白色**果肉"],
                    ]),
                .paragraph("以上为示例。"),
            ])
    }

    func testTableWithoutOuterPipes() {
        XCTAssertEqual(
            MDParser.parse("名称 | 数量\n--- | ---:\n甲 | 1\n乙 | 2"),
            [table([.leading, .trailing], [["名称", "数量"], ["甲", "1"], ["乙", "2"]])])
    }

    func testColumnAlignments() {
        XCTAssertEqual(
            MDParser.parse("| 默认 | 左 | 中 | 右 |\n| --- | :--- | :-: | ---: |\n| a | b | c | d |"),
            [
                table(
                    [.leading, .leading, .center, .trailing],
                    [["默认", "左", "中", "右"], ["a", "b", "c", "d"]])
            ])
    }

    func testEscapedPipesStayInsideCells() {
        XCTAssertEqual(
            MDParser.parse(#"""
                |写法|含义|
                |-|-|
                |a\|b|或|
                |`x \| y`|管道|
                |\d+|数字|
                """#),
            [
                table(
                    [.leading, .leading],
                    [["写法", "含义"], ["a|b", "或"], ["`x | y`", "管道"], [#"\d+"#, "数字"]])
            ])
    }

    func testTablesInsideCodeStayLiteral() {
        let source = "|甲|乙|\n|-|-|\n|1|2|"
        XCTAssertEqual(
            MDParser.parse("```md\n\(source)\n```"), [.code(language: "md", text: source)])
        XCTAssertEqual(
            MDParser.parse("~~~\n\(source)"), [.code(language: "", text: source)], "未闭合的围栏")
        XCTAssertEqual(
            MDParser.parse("    |甲|乙|\n    |-|-|\n    |1|2|"), [.code(language: "", text: source)])
    }

    func testRowsAreNormalizedToHeaderWidth() {
        XCTAssertEqual(
            MDParser.parse("|甲|乙|丙|\n|-|-|-|\n|1|\n|1|2|\n||2|3|\n|1|2|3|4|5|"),
            [
                table(
                    [.leading, .leading, .leading],
                    [
                        ["甲", "乙", "丙"], ["1", "", ""], ["1", "2", ""], ["", "2", "3"],
                        ["1", "2", "3 | 4 | 5"],
                    ])
            ])
    }

    func testCarriageReturnLineEndings() {
        let expected: [MDBlock] = [
            .paragraph("前文"),
            table([.leading, .trailing], [["名称", "数量"], ["甲", "1"]]),
            .paragraph("后文"),
        ]
        for newline in ["\r\n", "\r"] {
            let lines = ["前文", "", "|名称|数量|", "|-|-:|", "|甲|1|", "", "后文", ""]
            XCTAssertEqual(MDParser.parse(lines.joined(separator: newline)), expected)
        }
    }

    func testTableInsideNestedQuote() {
        XCTAssertEqual(
            MDParser.parse("> 引言\n> > |键|值|\n> > |-|-:|\n> > |甲|1|\n> >\n> > 说明\n\n正文"),
            [
                .quote([
                    .paragraph("引言"),
                    .quote([
                        table([.leading, .trailing], [["键", "值"], ["甲", "1"]]),
                        .paragraph("说明"),
                    ]),
                ]),
                .paragraph("正文"),
            ])
    }

    func testFollowingBlockEndsTableEvenWithPipe() {
        let expected = table([.leading, .leading], [["甲", "乙"], ["1", "2"]])
        let source = "|甲|乙|\n|-|-|\n|1|2|\n"
        XCTAssertEqual(
            MDParser.parse(source + "## 标题 | 其他"), [expected, .heading(level: 2, text: "标题 | 其他")])
        XCTAssertEqual(
            MDParser.parse(source + "> 引用 | 其他"), [expected, .quote([.paragraph("引用 | 其他")])])
    }

    func testOrdinaryPipesAreNotTables() {
        for text in [
            "运行 ls | wc 统计",
            "甲 | 乙\n丙 | 丁",
            "|甲|乙|\n|1|2|",
            "甲 | 乙\n|---|---|---|\n列数不一致",
            "|甲|乙|\n|-|\n分隔行缺列",
            "|甲|乙|\n|:|:|\n分隔行没有短横线",
        ] {
            XCTAssertEqual(MDParser.parse(text), [.paragraph(text)], text)
        }
        XCTAssertEqual(MDParser.parse("甲 | 乙\n---"), [.paragraph("甲 | 乙"), .rule])
    }

    func testStreamingDelimiterShowsHeaderEarly() {
        for delimiter in ["|", "|-", "|-|", "|-|-", "|-|-|"] {
            XCTAssertEqual(
                MDParser.parse("|名称|说明|\n" + delimiter),
                [table([.leading, .leading], [["名称", "说明"]])], delimiter)
        }
    }

    func testEveryStreamingPrefixKeepsFinishedRows() {
        let rows = [["名称", "说明"], ["甲", "一"], ["c|d", "二"], ["丙", "三"]]
        let sources = [
            "前文\n\n|名称|说明|\n|-|-:|\n|甲|一|\n|c\\|d|二|\n|丙|三|\n\n后文",
            "前文\n\n名称 | 说明\n--- | ---:\n甲 | 一\nc\\|d | 二\n丙 | 三\n\n后文",
        ]
        for source in sources {
            for end in Array(source.indices) + [source.endIndex] {
                let prefix = String(source[..<end])
                // 前文、空行、表头、分隔行之后，每个换行表示又完成一行数据。
                let finishedLines = prefix.filter { $0 == "\n" }.count
                guard finishedLines >= 4 else { continue }
                let finishedRows = min(rows.count, finishedLines - 3)

                let blocks = MDParser.parse(prefix)
                XCTAssertEqual(blocks.first, .paragraph("前文"), prefix)
                guard blocks.count > 1, case .table(let parsed) = blocks[1] else {
                    XCTFail("表格丢失：\(prefix)")
                    continue
                }
                XCTAssertEqual(parsed.alignments, [.leading, .trailing], prefix)
                XCTAssertEqual(
                    Array(parsed.rows.prefix(finishedRows)), Array(rows.prefix(finishedRows)), prefix)
                // 至多多出一行正在输出的数据，且列数始终与表头一致。
                XCTAssertLessThanOrEqual(parsed.rows.count, min(rows.count, finishedRows + 1), prefix)
                XCTAssertTrue(parsed.rows.allSatisfy { $0.count == 2 }, prefix)
            }
            XCTAssertEqual(
                MDParser.parse(source),
                [.paragraph("前文"), table([.leading, .trailing], rows), .paragraph("后文")])
        }
    }
}
