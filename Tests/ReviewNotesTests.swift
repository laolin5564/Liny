import Foundation

@main
struct ReviewNotesTests {
    static func main() throws {
        let rows = ReviewLine.parse(
            """
            diff --git a/file b/file
            index 001..002
            --- a/file
            +++ b/file
            @@ -11,2 +14,3 @@ fn
             one
            -old
            +新值 🧪
            +
            @@ -99 +123 @@
            --- source
            +++ source
            \\ No newline at end of file
            """)
        precondition(rows.count == 9)
        precondition(rows[1].location == .init(old: 11, new: 14))
        precondition(rows[2].location == .init(old: 12, new: nil))
        precondition(rows[3].location == .init(old: nil, new: 15))
        precondition(rows[4].location == .init(old: nil, new: 16))
        precondition(rows[6].location == .init(old: 99, new: nil))
        precondition(rows[7].location == .init(old: nil, new: 123))
        for index in [-1, 0, 5, 8, 9] {
            precondition(ReviewNote(file: "test", rows: rows, index: index) == nil)
        }
        precondition(ReviewLine.parse("Binary files differ").first?.location == nil)
        precondition(ReviewLine.parse("@@ bad @@\n+abc").last?.location == nil)
        precondition(ReviewLine.parse("@@ -0,0 +1 @@\n+abc").last?.location == .init(old: nil, new: 1))
        precondition(ReviewLine.parse("@@ -1 +0,0 @@\n-abc").last?.location == .init(old: 1, new: nil))

        testSourceBytes()
        testBoundaries()
        testMalformedHeaders()
        testManyRows()

        let fiveDigits = ReviewLine.parse("@@ -10000 +10001 @@\n same")
        precondition(ReviewLine.Gutter(fiveDigits).numbers(fiveDigits[1].location!) == "10000 10001 ")
        let wide = ReviewLine.parse("@@ -99999,2 +99999,2 @@\n same\n-removed\n+added")
        let gutter = ReviewLine.Gutter(wide)
        let numbers = wide.compactMap(\.location).map(gutter.numbers)
        precondition(numbers == [" 99999  99999 ", "100000        ", "       100000 "])
        precondition(numbers.allSatisfy { $0.count == gutter.columns })

        var a = ReviewNote(file: "src/one.swift", rows: rows, index: 2)!
        var b = ReviewNote(file: "src/two.swift", rows: rows, index: 2)!
        var c = ReviewNote(file: "src/one.swift", rows: rows, index: 3)!
        var d = ReviewNote(file: "src/one.swift", rows: rows, index: 1)!
        precondition(a.excerpt == "   one\n› -old\n  +新值 🧪")
        precondition(d.excerpt == "›  one\n  -old")
        precondition(ReviewNote(file: "test", rows: rows, index: 4)?.excerpt == "  +新值 🧪\n› +")
        var store = ReviewNotes()
        a.message = " \n "
        store.set(a, for: "taskA")
        precondition(store["taskA"].isEmpty)
        a.message = "第一版"
        b.message = "删除我"
        c.message = "改新行"
        d.message = "上下文"
        for note in [a, b, c, d] { store.set(note, for: "taskA") }
        store.set(a, for: "taskB")
        store.remove(b.id, for: "taskA")
        a.message = "  保留旧行\n"
        store.set(a, for: "taskA")
        precondition(store["taskA"].map(\.message) == ["保留旧行", "改新行", "上下文"])
        b.message = "另一个文件"
        store.set(b, for: "taskA")
        let data = try JSONEncoder().encode(store)
        let restored = try JSONDecoder().decode(ReviewNotes.self, from: data)
        precondition(restored == store)
        store = restored
        let result = store.append(to: "草稿\n", for: "taskA")
        precondition(result.hasPrefix("草稿\n\n\n请按"))
        precondition(result.contains("src/one.swift · 旧行 12"))
        precondition(result.contains("src/one.swift · 新行 15"))
        precondition(result.contains("src/one.swift · 旧行 11 → 新行 14"))
        precondition(result.contains("4. src/two.swift · 旧行 12"))
        precondition(result.contains("› +新值 🧪"))
        precondition(!result.contains("删除我") && !result.contains("第一版"))
        precondition(store["taskA"].isEmpty)
        precondition(store["taskB"].first?.message == "第一版")
        precondition(store.append(to: result, for: "taskA") == result)
        print("ReviewNotesTests OK")
    }

    static func testSourceBytes() {
        precondition(ReviewLine.parse("").isEmpty)
        let classic = ReviewLine.parse("@@ -4 +9 @@\r-old\r+new\r")
        precondition(classic.compactMap(\.location) == [.init(old: 4, new: nil), .init(old: nil, new: 9)])
        // A leading combining mark can join the +/- in a Swift Character.
        let removed = "-\u{301}字\u{2028}+不是新增\r-不是删除"
        let added = "+\u{301}新\u{2029}行\u{85}尾"
        let patch = "--- a/file\r\n+++ b/file\r\n@@ -3,2 +7,2 @@ fn\r\n\(removed)\r\n\(added)\n 🧪\n"
        let rows = ReviewLine.parse(patch)
        precondition(rows.map(\.text) == ["@@ -3,2 +7,2 @@ fn", removed, added, " 🧪"])
        precondition(rows[1].location == .init(old: 3, new: nil))
        precondition(rows[2].location == .init(old: nil, new: 7))
        precondition(rows[3].location == .init(old: 4, new: 8))
        precondition(ReviewNote(file: "demo", rows: rows, index: 2)?.excerpt == "  \(removed)\n› \(added)\n   🧪")
    }

    static func testBoundaries() {
        let rows = ReviewLine.parse(
            """
            @@ -3 +7 @@
            -left
            \\ No newline at end of file
            +right
            \\ No newline at end of file
            --- a/next
            +++ b/next
            @@ -9,0 +10,2 @@
            +one
            +two
            -- patch trailer
            2.1.3
            """)
        precondition(rows.compactMap(\.location) == [
            .init(old: 3, new: nil), .init(old: nil, new: 7),
            .init(old: nil, new: 10), .init(old: nil, new: 11),
        ])
        precondition(!rows.contains { $0.text == "--- a/next" || $0.text == "+++ b/next" })
        precondition(ReviewNote(file: "demo", rows: rows, index: rows.count - 2) == nil)
        let modeOnly = "diff --git a/f b/f\nold mode 100644\nnew mode 100755\n"
        precondition(ReviewLine.parse(modeOnly).map(\.text).joined(separator: "\n") + "\n" == modeOnly)
        precondition(ReviewLine.parse("@@ -1 +1 @@\n-a\n-b\n+c").compactMap(\.location).count == 1)
        precondition(ReviewLine.parse("@@ -1 +1 @@\n-a\ndiff --git a/f b/f\n+oops").last?.location == nil)
    }

    static func testMalformedHeaders() {
        for header in [
            "@@ - +1 @@", "@@ -1 + @@", "@@ -1 +2,3,4 @@", "@@ -1 +2 @@@",
            "@@ -7xx +4,hi @@", "@@ -7, +4 @@", "@@ -7 +4,-1 @@", "@@ -0 +4 @@",
            "@@ -7,+2 +4 @@", "@@ -7 +4 @@oops", "@@ -7 +4,\(Int.max) @@", "@@ -\(Int.max),2 +1 @@",
        ] {
            let rows = ReviewLine.parse("@@ -1 +1 @@\n\(header)\n-old\n+new")
            precondition(rows.compactMap(\.location).isEmpty, header)
        }
    }

    static func testManyRows() {
        let count = 10_000
        let patch = "@@ -0,0 +1,\(count) @@\n" + String(repeating: "+new\n", count: count)
        let rows = ReviewLine.parse(patch + "@@ -7 +10007 @@\n keep")
        precondition(rows.count == count + 3)
        precondition(rows[count].location == .init(old: nil, new: count))
        precondition(rows.last?.location == .init(old: 7, new: 10007))
        precondition(ReviewNote(file: "demo", rows: rows, index: count)?.excerpt == "  +new\n› +new")
    }
}
