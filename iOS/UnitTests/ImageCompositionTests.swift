import XCTest

@testable import Liny

final class ImageCompositionTests: XCTestCase {
    private func catalog() -> Catalog {
        var provider = Provider(
            id: "synthetic", title: "合成模型", available: true, message: "", version: "",
            models: [], defaultModel: nil)
        provider.images = true
        return Catalog(
            projects: [], sessions: [], providers: [provider], bots: [], selected: "", revision: 1,
            imageSend: true, imageMaxBytes: 4_194_304)
    }

    func testNewTaskCannotLoseItsImageWhenSwitchingToATemplateOrOlderHost() throws {
        var host = catalog()
        var draft = NewTaskDraft(catalog: host)
        let item = PhoneImageItem(original: UUID(), rendered: UUID(), byteCount: 240)
        draft.imageDraft.append([item])
        XCTAssertNil(draft.problem(in: host))
        XCTAssertTrue(draft.submission().hasContent)
        XCTAssertEqual(draft.submission().route, "/send-images")
        draft.prompt = "保留红圈"
        host.imageSend = nil
        XCTAssertNotNil(draft.problem(in: host))
        XCTAssertEqual(draft.submission().images, [item])
        host.imageSend = true
        let preset = TeamPreset(
            id: "fixture", name: "合成分工", revision: "rev", flow: "parallel",
            summary: "假模型", members: ["甲", "乙"])
        host.teamPresets = [preset]
        draft.teamPreset = preset
        XCTAssertNotNil(draft.problem(in: host))
        XCTAssertFalse(draft.submission().hasRecipients)
        XCTAssertEqual(draft.submission().images, [item])
        draft.teamPreset = nil
        let recovered = try JSONDecoder().decode(NewTaskDraft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(recovered.submission().images, [item])
        XCTAssertEqual(recovered.submission().prompt, "保留红圈")
        XCTAssertNil(recovered.problem(in: host))
    }

    func testInterruptedImportAndDeliberateRemovalSurviveDraftRoundTrip() throws {
        let host = catalog()
        var draft = NewTaskDraft(catalog: host)
        let batch = UUID()
        draft.imageDraft.pendingImport = batch
        XCTAssertFalse(draft.isPristine)
        draft = try JSONDecoder().decode(NewTaskDraft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(draft.imageDraft.pendingImport, batch)
        draft.imageDraft.pendingImport = nil
        XCTAssertTrue(draft.isPristine)
        let item = PhoneImageItem(
            original: UUID(), rendered: UUID(), byteCount: 320,
            edits: [.circle(CGRect(x: 0.5, y: 0.5, width: 0.3, height: 0.4))])
        draft.imageDraft.append([item])
        draft.imageDraft.remove(item.id)
        draft.prompt = "只发文字"
        let request = draft.submission()
        XCTAssertEqual(request.route, "/send")
        XCTAssertNil(request.images)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request))
        XCTAssertNil((encoded as? [String: Any])?["images"])
        draft = try JSONDecoder().decode(NewTaskDraft.self, from: JSONEncoder().encode(draft))
        draft.imageDraft.restore()
        XCTAssertEqual(draft.submission().images, [item])
        XCTAssertEqual(draft.submission().route, "/send-images")
    }

    func testSendImageProjectionKeepsTheBotSnapshotAndOnlyRenderedBytes() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PhoneImageFiles(root: root)
        let rendered = Data([0xff, 0xd8, 0xff, 0x05, 0xfe])
        let item = PhoneImageItem(
            original: try files.store(Data("original".utf8)), rendered: try files.store(rendered),
            byteCount: rendered.count, edits: [.crop(CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.3))])
        var bot = Target(provider: "synthetic", mode: "ask", botID: "fixture", auto: false)
        var request = Submission(pid: "scratch", sid: "thread", prompt: "裁好的图", auto: false, targets: [bot])
        request.images = [item]
        let bytes = try JSONEncoder().encode(PhoneImageRequest(value: request, files: files))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["requestID"] as? String, request.requestID)
        XCTAssertEqual(json["sid"] as? String, request.sid)
        XCTAssertEqual(json["pid"] as? String, request.pid)
        XCTAssertEqual(json["prompt"] as? String, request.prompt)
        XCTAssertEqual((json["targets"] as? [[String: Any]])?.first?["auto"] as? Bool, false)
        XCTAssertEqual(json["images"] as? [[String: String]], [["data": rendered.base64EncodedString()]])
        bot.auto = nil
        request.targets = [bot]
        XCTAssertNotNil(request.imageProblem(in: catalog()))
        XCTAssertThrowsError(try JSONEncoder().encode(PhoneImageRequest(value: request, files: files)))
    }
}
