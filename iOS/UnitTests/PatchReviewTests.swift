import Foundation
import XCTest
@testable import Liny

final class PatchReviewTests: XCTestCase {
    func testReviewsScopeVersionsWithoutStoringPathsOrContents() throws {
        let suite = "test-review-\(UUID())"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        func history(_ device: String = "device", _ pid: String = "project", _ sid: String = "thread") -> PatchReviews {
            PatchReviews(defaults: prefs, device: device, pid: pid, sid: sid)
        }
        let a = FileChange(path: "a/caf\u{e9}.txt", plus: 1, minus: 1)
        let b = FileChange(path: "a/cafe\u{301}.txt", plus: 1, minus: 1)
        let c = FileChange(path: "b/caf\u{e9}.txt", plus: 1, minus: 1)
        let all = [a, b, c]
        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(a.id, b.id)
        let digest = LinkClient.Patch.digest("first candidate")
        history().record(path: a.path, version: digest)
        XCTAssertEqual(history().previous(all), [a.id: digest])
        for other in [history("two"), history("device", "other"), history("device", "project", "other")] {
            XCTAssertEqual(other.previous(all), [:])
        }
        let bytes = try JSONSerialization.data(withJSONObject: prefs.dictionaryRepresentation().filter {
            $0.key == PhoneStore.patchReviewKey
        })
        let encoded = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(encoded.contains(".txt"))
        XCTAssertFalse(encoded.contains("first candidate"))
        XCTAssertTrue(encoded.contains(digest))
        let next = LinkClient.Patch.digest("later candidate")
        history().record(path: a.path, version: next)
        XCTAssertEqual(history().previous(all), [a.id: next])
    }

    func testHideOnlyUnchangedAndNeverHideConflictedPaths() {
        let files = ["a/X", "b/X", "c/X", "d/X", "new/X"].map { FileChange(path: $0, plus: 1, minus: 1) }
        let checked: [Data: PatchReviews.Result] = [
            files[0].id: .same, files[1].id: .same, files[2].id: .changed, files[3].id: .unknown
        ]
        XCTAssertEqual(PatchReviews.visible(files, checked: nil, conflicts: []), files)
        XCTAssertEqual(PatchReviews.visible(files, checked: checked, conflicts: ["b/X"]), Array(files.dropFirst()))
    }

    func testVersionOnlyRequiresExactSourceAndCannotOpenAsAnEmptyDiff() throws {
        let file = "sources/Code+A.swift", raw = "@@ -1 +1 @@\r\n-old\r\n+new\r\n"
        let digest = LinkClient.Patch.digest(raw)
        let valid = ["pid": "p", "sid": "s", "jid": "j", "path": file, "revision": digest]
        func patch(_ values: [String: String]) throws -> LinkClient.Patch {
            try JSONDecoder().decode(LinkClient.Patch.self, from: JSONEncoder().encode(values))
        }
        func read(_ values: [String: String]) throws -> String {
            try patch(values).version(id: "j", file: file, sid: "s", pid: "p")
        }
        XCTAssertEqual(try read(valid), digest)
        XCTAssertEqual(try read(["text": raw]), digest)
        XCTAssertThrowsError(try patch(valid).resolved(id: "j", file: file, sid: "s", pid: "p"))
        for key in valid.keys {
            var fields = valid
            fields[key] = nil
            XCTAssertThrowsError(try read(fields))
            fields[key] = "other"
            XCTAssertThrowsError(try read(fields))
        }
        var old = valid
        old["text"] = raw.replacingOccurrences(of: "new", with: "NEW")
        XCTAssertThrowsError(try read(old))
    }
}
