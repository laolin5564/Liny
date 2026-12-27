import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import Liny

final class PhoneImageRegressionTests: XCTestCase {
    // Synthetic pixels only. A non-square tile and four different corners expose both
    // a missed quarter turn and a double-applied mirror, even with the right dimensions.
    private func photo(orientation: Int? = nil, portrait: Bool = false) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let width = portrait ? 80 : 128
        let height = portrait ? 128 : 80
        let canvas = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let bitmap = canvas.image { context in
            for i in 0..<4 {
                UIColor(white: CGFloat(i) / 3, alpha: 1).setFill()
                context.fill(
                    CGRect(x: i % 2 * width / 2, y: i / 2 * height / 2, width: width / 2, height: height / 2))
            }
        }
        guard let orientation else { return try XCTUnwrap(bitmap.pngData()) }
        let bytes = NSMutableData()
        let writer = try XCTUnwrap(
            CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        let options: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation, kCGImageDestinationLossyCompressionQuality: 0.99,
        ]
        CGImageDestinationAddImage(writer, try XCTUnwrap(bitmap.cgImage), options as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return bytes as Data
    }

    private func pixels(_ data: Data, width: Int, height: Int) throws -> CGImage {
        let image = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(image.imageOrientation, .up)
        let bitmap = try XCTUnwrap(image.cgImage)
        XCTAssertEqual(bitmap.width, width)
        XCTAssertEqual(bitmap.height, height)
        return bitmap
    }

    private func brightness(_ image: CGImage, x: Int, y: Int) throws -> Int {
        let tile = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(tile, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let rgba = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (Int(rgba[0]) + Int(rgba[1]) + Int(rgba[2])) / 3
    }

    private func assertCorners(_ image: CGImage, _ levels: [Int], context: String) throws {
        for (i, level) in levels.enumerated() {
            let x = image.width * (i % 2 == 0 ? 1 : 3) / 4
            let y = image.height * (i < 2 ? 1 : 3) / 4
            let value = try brightness(image, x: x, y: y)
            XCTAssertLessThanOrEqual(abs(value - 85 * level), 12, "\(context) · 角 \(i) · 亮度 \(value)")
        }
    }

    func testPortraitAndLandscapeScreenshotsClipAnEdgeCropAndRejectEmptySelections() throws {
        for portrait in [true, false] {
            let width = portrait ? 80 : 128
            let height = portrait ? 128 : 80
            let png = try PhoneImageRaster.prepare(photo(portrait: portrait))
            let imported = try pixels(png, width: width, height: height)
            try assertCorners(imported, [0, 1, 2, 3], context: "PNG")
            let edge = PhoneImageEdit.crop(CGRect(x: -0.25, y: 0, width: 0.75, height: 1))
            let cropped = try pixels(PhoneImageRaster.render(png, edits: [edge]), width: width / 2, height: height)
            try assertCorners(cropped, [0, 0, 2, 2], context: "超出左边界")
            XCTAssertThrowsError(try PhoneImageRaster.render(png, edits: [.crop(.zero)]))
            XCTAssertThrowsError(
                try PhoneImageRaster.render(png, edits: [.crop(CGRect(x: 1, y: 1, width: 1, height: 1))]))
        }
    }

    func testImportNormalizesAllEightExifOrientationsIncludingMirroredScreens() throws {
        // Row-major order, from the viewer's top left.
        let expected = [
            [0, 1, 2, 3], [1, 0, 3, 2], [3, 2, 1, 0], [2, 3, 0, 1],
            [0, 2, 1, 3], [2, 0, 3, 1], [3, 1, 2, 0], [1, 3, 0, 2],
        ]
        for orientation in 1...8 {
            let input = try photo(orientation: orientation)
            let normalized = try PhoneImageRaster.prepare(input)
            let rotated = orientation >= 5
            let image = try pixels(normalized, width: rotated ? 80 : 128, height: rotated ? 128 : 80)
            try assertCorners(image, expected[orientation - 1], context: "EXIF \(orientation)")
        }
    }

    func testCropInDisplayedCoordinatesAndUndoOneCircleWithoutLosingCrop() throws {
        let original = try PhoneImageRaster.prepare(photo(orientation: 6))
        var edits: [PhoneImageEdit] = [
            .crop(CGRect(x: 0, y: 0.5, width: 1, height: 0.5)),
            .circle(CGRect(x: 0.10, y: 0.125, width: 0.30, height: 0.25)),
        ]
        let marked = try pixels(PhoneImageRaster.render(original, edits: edits), width: 80, height: 64)
        // The new left half is white and the annotation crosses x ≈ 8 at y = 16.
        let stroke = try (3...16).map { try brightness(marked, x: $0, y: 16) }
        XCTAssertTrue(stroke.contains { $0 < 225 }, "裁完再圈，圈应落在新画布左半边")
        let mirror = try (3...16).map { try brightness(marked, x: $0, y: 48) }
        XCTAssertTrue(mirror.allSatisfy { $0 > 238 }, "标注不能上下颠倒")
        edits.removeLast()
        let cropped = try pixels(PhoneImageRaster.render(original, edits: edits), width: 80, height: 64)
        try assertCorners(cropped, [3, 1, 3, 1], context: "撤销圈选后保留底半张图")
        let cleared = try (3...16).map { try brightness(cropped, x: $0, y: 16) }
        XCTAssertTrue(cleared.allSatisfy { $0 > 238 })
        edits.removeLast()
        let restored = try pixels(PhoneImageRaster.render(original, edits: edits), width: 80, height: 128)
        try assertCorners(restored, [2, 0, 3, 1], context: "再撤销裁剪恢复原图")
    }

    private func item(bytes: Int = 128) -> PhoneImageItem {
        let id = UUID()
        return PhoneImageItem(original: id, rendered: id, byteCount: bytes)
    }

    func testCancelThenReselectAndUndoRemovalInReorderedSelection() throws {
        let a = item(), b = item(), c = item()
        var draft = PhoneImageDraft()
        draft.append([a])
        var selection: [String] = []
        XCTAssertTrue(PhoneImageDraft.takeSelection(&selection).isEmpty)
        draft.append([])
        XCTAssertEqual(draft.items.map(\.id), [a.id])
        selection = ["second", "third"]
        let batch = PhoneImageDraft.takeSelection(&selection)
        XCTAssertEqual(batch, ["second", "third"])
        XCTAssertTrue(selection.isEmpty, "解码前就清空系统选择，失败后才能重选同一张图")
        XCTAssertThrowsError(try PhoneImageRaster.prepare(Data([0xFF, 0xD8, 0x00])))
        XCTAssertEqual(draft.items.map(\.id), [a.id])
        selection = ["second", "third"]
        XCTAssertEqual(PhoneImageDraft.takeSelection(&selection), batch)
        draft.append([b, c])
        XCTAssertEqual(draft.items.map(\.id), [a.id, b.id, c.id])
        draft.move(c.id, by: -1)
        draft.remove(c.id)
        XCTAssertEqual(draft.items.map(\.id), [a.id, b.id])
        // The undo stack must survive leaving the editor or a process restart.
        draft = try JSONDecoder().decode(PhoneImageDraft.self, from: JSONEncoder().encode(draft))
        draft.restore()
        XCTAssertEqual(draft.items.map(\.id), [a.id, c.id, b.id])
        draft.restore()
        XCTAssertEqual(draft.items.map(\.id), [a.id, c.id, b.id], "不能重复插入同一张图")
    }

    private func host() -> Catalog {
        var provider = Provider(
            id: "codex", title: "合成模型", available: true, message: "", version: "",
            models: [ModelOption(id: "fixture", title: "合成模型", efforts: [])], defaultModel: "fixture")
        provider.images = true
        var catalog = Catalog(
            projects: [], sessions: [], providers: [provider], bots: [], selected: "", revision: 1)
        catalog.imageSend = true
        catalog.imageMaxBytes = 4_194_304
        return catalog
    }

    private func task(_ images: [PhoneImageItem]) -> Submission {
        var request = Submission(
            pid: "scratch", sid: "example-thread", prompt: "按图中顺序检查", auto: false,
            targets: [Target(provider: "codex", model: "fixture", mode: "ask")])
        request.images = images
        return request
    }

    func testUnsupportedImageOrCombinedSizeKeepsTheWholeRequestForCorrection() {
        var catalog = host()
        let request = task([item(bytes: 120), item(bytes: 80)])
        XCTAssertEqual(request.route, "/send-images")
        XCTAssertNil(request.imageProblem(in: catalog))
        catalog.imageSend = nil
        XCTAssertNotNil(request.imageProblem(in: catalog), "旧电脑仍可能上报模型支持图片")
        catalog.imageSend = true
        catalog.providers[0].images = false
        XCTAssertNotNil(request.imageProblem(in: catalog))
        catalog.providers[0].images = true
        catalog.imageMaxBytes = 199
        XCTAssertNotNil(request.imageProblem(in: catalog), "逐张未超额，但合计已超额")
        catalog.imageMaxBytes = 200
        XCTAssertNil(request.imageProblem(in: catalog))
        XCTAssertEqual(request.images?.count, 2)
        XCTAssertEqual(request.prompt, "按图中顺序检查")
        var steer = request
        steer.steerTo = "active-job"
        XCTAssertNotNil(steer.imageProblem(in: catalog))
        var plain = request
        plain.images = nil
        XCTAssertEqual(plain.route, "/send")
        var photoOnly = Submission(pid: "scratch", sid: "", prompt: "", auto: false, targets: request.targets)
        XCTAssertFalse(photoOnly.hasContent)
        photoOnly.images = [item()]
        XCTAssertTrue(photoOnly.hasContent)
        XCTAssertNil(photoOnly.imageProblem(in: catalog))
        XCTAssertEqual(photoOnly.route, "/send-images")
    }

    private struct ImageBody: Decodable, Equatable {
        struct Image: Decodable, Equatable { let data: Data }
        let requestID, prompt: String
        let images: [Image]
    }

    private final class Vault: DeviceVault {
        private var bytes: Data?

        func load() throws -> DeviceRecord? {
            try bytes.map { try JSONDecoder().decode(DeviceRecord.self, from: $0) }
        }

        func save(_ record: DeviceRecord?) throws {
            bytes = try record.map { try JSONEncoder().encode($0) }
        }
    }

    private final class Peer: PhoneAPI {
        let catalog: Catalog
        let files: PhoneImageFiles
        var bodies: [ImageBody] = []

        init(catalog: Catalog, files: PhoneImageFiles) {
            self.catalog = catalog
            self.files = files
        }

        func send(_ token: String, value: Submission) async throws -> Receipt {
            let data = try JSONEncoder().encode(PhoneImageRequest(value: value, files: files))
            let json = String(decoding: data, as: UTF8.self).lowercased()
            for image in value.images ?? [] {
                for id in [image.original, image.rendered] {
                    XCTAssertFalse(json.contains(id.uuidString.lowercased()), "本地图片标识不应发给电脑")
                }
            }
            bodies.append(try JSONDecoder().decode(ImageBody.self, from: data))
            if bodies.count == 1 { throw LinkFailure.offline }
            return Receipt(sids: [value.sid], jids: ["fixture-job"])
        }

        func pair(_ raw: String) async throws -> String { "test-" + raw }
        func state(_ token: String) async throws -> Catalog { catalog }
        func session(_ token: String, id: String) async throws -> Conversation { throw LinkFailure.invalidReply }
        func sources(_ token: String, id: String) async throws -> Conversation { throw LinkFailure.invalidReply }
        func diff(_ token: String, id: String, path: String) async throws -> String { throw LinkFailure.invalidReply }
        func answer(_ token: String, value: QuestionReply) async throws { throw LinkFailure.invalidReply }
        func act(_ token: String, action: TurnAction, id: String) async throws { throw LinkFailure.invalidReply }
        func revoke(_ token: String) async throws { throw LinkFailure.invalidReply }
    }

    @MainActor func testPendingAfterRelaunchRetainsEditedPixelsAndOrderUntilReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PhoneImageFiles(root: root)
        let raw = try PhoneImageRaster.prepare(photo(orientation: 8))
        let changes: [PhoneImageEdit] = [.crop(CGRect(x: 0.5, y: 0, width: 0.5, height: 1))]
        let modified = try PhoneImageRaster.render(raw, edits: changes)
        let firstID = try files.store(raw)
        let editedID = try files.store(modified)
        let edited = PhoneImageItem(original: firstID, rendered: editedID, byteCount: modified.count, edits: changes)
        let second = try PhoneImageRaster.prepare(photo(orientation: 2))
        let secondID = try files.store(second)
        let untouched = PhoneImageItem(original: secondID, rendered: secondID, byteCount: second.count)
        var draft = PhoneImageDraft()
        draft.append([edited, untouched])
        draft.move(untouched.id, by: -1)
        let sent = task(draft.items)
        let suite = "liny.images." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let peer = Peer(catalog: host(), files: files)
        let vault = Vault()
        do {
            let store = PhoneStore(api: peer, vault: vault, preferences: preferences)
            await store.pair(UUID().uuidString)
            await store.refresh()
            do {
                try await store.send(sent)
                XCTFail("模拟已受理但丢失回执")
            } catch {
                XCTAssertEqual(error as? LinkFailure, .offline)
            }
            XCTAssertEqual(store.pending, sent)
            files.release(draft, keeping: [], pending: store.pending)
        }
        let first = try XCTUnwrap(peer.bodies.first)
        XCTAssertEqual(first.requestID, sent.requestID)
        XCTAssertEqual(first.prompt, sent.prompt)
        XCTAssertEqual(first.images.map(\.data), [second, modified])
        let restored = PhoneStore(api: peer, vault: vault, preferences: preferences)
        let retry = try XCTUnwrap(restored.pending)
        XCTAssertEqual(retry, sent)
        XCTAssertEqual(peer.bodies.count, 1, "重启本身不应再次发送")
        try await restored.send(retry, fromOutbox: true)
        XCTAssertEqual(peer.bodies, [first, first], "只核对原编号、原顺序、原裁剪图")
        XCTAssertNil(restored.pending)
        XCTAssertNil(try vault.load()?.pending)
        // Releasing a sent draft must not destroy another draft's undo history.
        var newer = draft
        newer.remove(edited.id)
        files.release(draft, keeping: [newer], pending: nil)
        XCTAssertEqual(try files.read(editedID), modified)
        XCTAssertEqual(try files.read(firstID), raw)
        files.release(newer, keeping: [], pending: nil)
        XCTAssertThrowsError(try files.read(editedID))
        XCTAssertThrowsError(
            try JSONEncoder().encode(PhoneImageRequest(value: retry, files: files)),
            "丢图时不能把正文当成完整请求发送")
    }
}
