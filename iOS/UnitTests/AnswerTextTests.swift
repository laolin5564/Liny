import XCTest

@testable import Liny

final class AnswerTextTests: XCTestCase {
    private func item(_ blocks: MDBlock..., checked: Bool? = nil) -> MDListItem {
        MDListItem(checked: checked, blocks: blocks)
    }

    private func list(_ items: MDListItem..., start: Int? = nil) -> MDBlock {
        .list(MDList(ordered: start != nil, start: start ?? 1, loose: false, items: items))
    }

    func testEmptyInputHasNoBlocks() {
        XCTAssertEqual(MDParser.parse(""), [])
        XCTAssertEqual(MDParser.parse("\n  \n"), [])
    }

    func testHeadingsAndParagraphs() {
        XCTAssertEqual(
            MDParser.parse("# 概览\n第一行\n第二行\n\n另一段\n### 细节 ###\n## C#"),
            [
                .heading(level: 1, text: "概览"), .paragraph("第一行\n第二行"), .paragraph("另一段"),
                .heading(level: 3, text: "细节"), .heading(level: 2, text: "C#"),
            ])
        XCTAssertEqual(MDParser.parse("#标签\n####### 七级\n#"), [.paragraph("#标签\n####### 七级")])
    }

    func testListsKeepNumbersNestingAndContinuations() {
        let inner = list(item(.paragraph("丙")))
        let nested = list(item(.paragraph("乙"), inner))
        XCTAssertEqual(
            MDParser.parse("3. 甲\n   续行\n   - 乙\n     * 丙\n4) 丁\n\n   补充\n\n正文"),
            [
                list(item(.paragraph("甲\n续行"), nested), start: 3),
                list(item(.paragraph("丁"), .paragraph("补充")), start: 4),
                .paragraph("正文"),
            ])
    }

    func testTaskListRetainsCheckedUncheckedAndOrdinaryItems() {
        XCTAssertEqual(
            MDParser.parse("- [x] 整理\n- [ ] 导出\n- 备注"),
            [
                list(
                    item(.paragraph("整理"), checked: true), item(.paragraph("导出"), checked: false),
                    item(.paragraph("备注")))
            ])
    }

    func testQuoteKeepsParagraphsAndNestedQuoteSeparate() {
        XCTAssertEqual(
            MDParser.parse("> 第一行\n> 第二行\n>\n> > 嵌套\n\n下一段"),
            [.quote([.paragraph("第一行\n第二行"), .quote([.paragraph("嵌套")])]), .paragraph("下一段")])
    }

    func testLiteralTextAndRulesAreNotMistakenForLists() {
        let text = "-5 度\n1.5 倍\n*强调*"
        XCTAssertEqual(MDParser.parse(text + "\n---"), [.paragraph(text), .rule])
    }

    func testIndentedCodeAndParagraphWhitespace() {
        XCTAssertEqual(
            MDParser.parse("    # 缩进   文本  \n\t- 原样"), [.code(language: "", text: "# 缩进   文本  \n- 原样")])
        XCTAssertEqual(MDParser.parse("段落   中间 \n下一行  "), [.paragraph("段落   中间\n下一行")])
    }

    func testCodeKeepsMarkdownBlankLinesAndIndentation() {
        XCTAssertEqual(
            MDParser.parse("说明\n```swift\n\n  # 原样\n\n\t- **值**  \n\n```\n结束"),
            [.paragraph("说明"), .code(language: "swift", text: "\n  # 原样\n\n\t- **值**  \n"), .paragraph("结束")])
    }

    func testFenceOnlyClosesWithMatchingMarker() {
        XCTAssertEqual(
            MDParser.parse("````md\n```\n~~~~\n``` x\n````\n~~~\n```\n~~~"),
            [.code(language: "md", text: "```\n~~~~\n``` x"), .code(language: "", text: "```")])
        XCTAssertEqual(MDParser.parse("```a``` 行内"), [.paragraph("```a``` 行内")])
    }

    func testFenceInsideListRemovesOnlyItsOwnIndent() {
        XCTAssertEqual(
            MDParser.parse("1. 执行\n   ```sh\n   if true\n     echo ok\n   ```\n2. 完成"),
            [
                list(
                    item(.paragraph("执行"), .code(language: "sh", text: "if true\n  echo ok")),
                    item(.paragraph("完成")), start: 1)
            ])
    }

    func testUnclosedFenceStreamsAsCode() {
        XCTAssertEqual(MDParser.parse("```"), [.code(language: "", text: "")])
        XCTAssertEqual(MDParser.parse("```py\nx = 1\n"), [.code(language: "py", text: "x = 1\n")])
        XCTAssertEqual(MDParser.parse("```py\nx = 1\n``"), [.code(language: "py", text: "x = 1\n``")])
        XCTAssertEqual(MDParser.parse("```py\nx = 1\n```"), [.code(language: "py", text: "x = 1")])
    }

    func testEveryStreamingPrefixKeepsFinishedBlocks() {
        let text = "# 标题\n\n段落\n\n- 项目\n\n```swift\nlet x = 1\n```\n\n结束"
        let complete = MDParser.parse(text)
        XCTAssertEqual(complete.count, 5)
        for end in text.indices {
            let partial = MDParser.parse(String(text[..<end]))
            XCTAssertEqual(Array(partial.dropLast()), Array(complete.prefix(max(0, partial.count - 1))))
        }
    }

    func testWindowsLineEndings() {
        XCTAssertEqual(
            MDParser.parse("## 标题\r\n正文\r\n```\r\na\r\nb\r\n```\r\n"),
            [.heading(level: 2, text: "标题"), .paragraph("正文"), .code(language: "", text: "a\nb")])
    }

    func testInlineEmphasisAndCode() throws {
        let value = MDInline.parse("**重点** 与 *强调* 和 `a  *b*`")
        XCTAssertEqual(String(value.characters), "重点 与 强调 和 a  *b*")
        func intent(_ text: String) throws -> InlinePresentationIntent? {
            value[try XCTUnwrap(value.range(of: text))].inlinePresentationIntent
        }
        XCTAssertEqual(try intent("重点"), .stronglyEmphasized)
        XCTAssertEqual(try intent("强调"), .emphasized)
        XCTAssertEqual(try intent("a  *b*"), .code)
    }

    func testBoldNextToChinesePunctuation() throws {
        let value = MDInline.parse("**重点：**已完成，使用**“示例”**测试")
        XCTAssertEqual(String(value.characters), "重点：已完成，使用“示例”测试")
        for text in ["重点：", "“示例”"] {
            let range = try XCTUnwrap(value.range(of: text))
            XCTAssertEqual(value[range].inlinePresentationIntent, .stronglyEmphasized)
        }
        let suffix = try XCTUnwrap(value.range(of: "测试"))
        XCTAssertNil(value[suffix].inlinePresentationIntent)
    }

    func testInlineBreakTagsLeaveCodeLiteral() {
        let value = MDInline.parse("第一行<br/>第二行<br>末尾 `<br>`")
        XCTAssertEqual(String(value.characters), "第一行\n第二行\n末尾 <br>")
    }

    func testUnclosedInlineSyntaxAndWhitespaceStayLiteral() {
        for text in ["正在 **输出", "运行 `swift", "查看 [说明](https://example", "  甲   乙\n    丙"] {
            XCTAssertEqual(String(MDInline.parse(text).characters), text)
        }
    }
}

extension AnswerTextTests {
    @MainActor func testCopiedMarkdownRetainsCanonicalUnicodeSpelling() {
        let old = "let symbol = \"\u{e9}\""
        let new = "let symbol = \"e\u{301}\""
        XCTAssertEqual(old, new)
        XCTAssertNotEqual(AnswerText(text: old), AnswerText(text: new))
        XCTAssertNotEqual(
            MDParser.parse("~~~swift\n" + old + "\n~~~"),
            MDParser.parse("~~~swift\n" + new + "\n~~~"))
        XCTAssertNotEqual(
            MDBlock.quote([.paragraph(old)]), MDBlock.quote([.paragraph(new)]))
    }
}
