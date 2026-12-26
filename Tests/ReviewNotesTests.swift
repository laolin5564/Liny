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
}
