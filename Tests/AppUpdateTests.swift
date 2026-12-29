import Foundation
import Security

/// Uses synthetic bundles in a temporary folder. The installed app and its data are never touched.
@main
struct AppUpdateTests {
    static let app = "cn.laolin.minicode"
    static let feed = URL(string: "https://example.test/app/latest/")!

    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("liny-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        testVersions()
        try testManifest()
        testAddress()
        try testArchive(folder.appendingPathComponent("archive"))
        try testSwap(folder.appendingPathComponent("swap"))
        try testRollback(folder.appendingPathComponent("rollback"))
        try testFailedReplacement(folder.appendingPathComponent("replace"))
        print("AppUpdateTests passed")
    }

    static func testVersions() {
        precondition(UpdateRelease.isNewer("37", than: "36"))
        precondition(UpdateRelease.isNewer("22.1", than: "22"))
        precondition(UpdateRelease.isNewer("100", than: "99.9"))
        precondition(!UpdateRelease.isNewer("36", than: "36"))
        precondition(!UpdateRelease.isNewer("36.0", than: "36"))
        precondition(!UpdateRelease.isNewer("9", than: "36"))
        for value in ["", "36.", "-1", "36a", "1..2", "９"] { precondition(!UpdateRelease.isNewer(value, than: "1")) }
    }

    static func manifest(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        var value: [String: Any] = [
            "app": app, "version": "2.3.0", "build": "37", "minimumSystem": "14.0", "size": 5,
            "sha256": String(repeating: "a", count: 64), "notes": "说明",
        ]
        change(&value)
        return try JSONSerialization.data(withJSONObject: value)
    }

    static func testManifest() throws {
        let release = try UpdateRelease.read(manifest(), app: app, feed: feed)
        let file = String(repeating: "a", count: 64) + ".zip"
        precondition(release.file == file && release.published == nil)
        precondition(release.archive(from: feed).absoluteString == "https://example.test/app/latest/\(file)")
        // Releases on GitHub name their own archive. Fields for other platforms are ignored.
        let link = "https://example.test/app/v2.3.0/Liny-2.3.0-macOS-arm64.zip"
        let hosted = try UpdateRelease.read(manifest { $0["url"] = link; $0["desktop"] = "2.3.0" }, app: app, feed: feed)
        precondition(hosted.archive(from: feed).absoluteString == link && hosted.file == file)
        let broken: [(inout [String: Any]) -> Void] = [
            { $0["app"] = "other" }, { $0["build"] = "new" }, { $0["size"] = 0 }, { $0["size"] = 3_000_000_000 },
            { $0["sha256"] = "../" + String(repeating: "a", count: 61) }, { $0["sha256"] = "aa" },
            { $0["notes"] = nil }, { $0["minimumSystem"] = "" },
            { $0["url"] = "http://example.test/Liny.zip" }, { $0["url"] = "https://other.test/Liny.zip" },
            { $0["url"] = "https://example.test:8443/Liny.zip" }, { $0["url"] = "https://a:b@example.test/Liny.zip" },
            { $0["url"] = "Liny.zip" }, { $0["url"] = "file:///tmp/Liny.zip" },
        ]
        for change in broken {
            precondition(fails { _ = try UpdateRelease.read(manifest(change), app: app, feed: feed) })
        }
        precondition(fails { _ = try UpdateRelease.read(Data("<html>".utf8), app: app, feed: feed) })
    }

    static func testAddress() {
        precondition(AppUpdater.feed("https://example.test:18443/updates/") != nil)
        precondition(AppUpdater.feed("https://github.com/laolin5564/Liny/releases/latest/download/") != nil)
        precondition(AppUpdater.feed("http://localhost:8000/") != nil)
        for value in [nil, "", "http://example.test/", "https://example.test/updates", "https://a:b@example.test/",
            "https://example.test/?a/", "file:///tmp/"] as [String?]
        {
            precondition(AppUpdater.feed(value) == nil)
        }
    }

    // MARK: Bundles

    /// A signed bundle whose program records its own version in `ran`.
    static func bundle(_ url: URL, build: String, body: String) throws {
        let folder = url.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": app, "CFBundleExecutable": "Liny", "CFBundlePackageType": "APPL",
            "CFBundleVersion": build, "CFBundleShortVersionString": "2.3.0",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        let program = folder.appendingPathComponent("Liny")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        precondition(run("/usr/bin/codesign", "--force", "--sign", "-", "--identifier", app, url.path) == 0)
    }

    static func testArchive(_ folder: URL) throws {
        let files = UpdateFiles(root: folder.appendingPathComponent("Updates"))
        let source = folder.appendingPathComponent("Liny.app")
        try bundle(source, build: "37", body: "exit 0")
        let zip = folder.appendingPathComponent("Liny.zip")
        precondition(run("/usr/bin/ditto", "-c", "-k", "--keepParent", source.path, zip.path) == 0)
        var release = try UpdateRelease.read(
            manifest { $0["sha256"] = try! UpdateFiles.digest(zip) }, app: app, feed: feed)
        let rule = "identifier \"\(app)\""

        let staged = try files.stage(zip, release: release, requirement: rule)
        precondition(staged.lastPathComponent == "Liny.app")
        let again = try files.verified(release, requirement: rule)
        precondition(again == staged)

        // Someone else's signature, or a build that does not match its description.
        precondition(fails { _ = try files.verified(release, requirement: "identifier \"other\"") })
        release.build = "38"
        precondition(fails { _ = try files.verified(release, requirement: rule) })
        release.build = "37"

        // Ad hoc code has no identity to carry over to another build.
        var code: SecStaticCode?
        precondition(SecStaticCodeCreateWithPath(source as CFURL, [], &code) == errSecSuccess)
        precondition(UpdateSignature.requirement(of: code!) == nil)

        // A staged bundle that changed on disk is refused, as is a damaged download.
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: staged.appendingPathComponent("Contents/MacOS/Liny"))
        precondition(fails { _ = try files.verified(release, requirement: rule) })
        release.sha256 = String(repeating: "0", count: 64)
        precondition(fails { _ = try files.stage(zip, release: release, requirement: rule) })
    }

    // MARK: Installer

    struct Place {
        let app, fresh, bin: URL
        let files: UpdateFiles
    }

    static func place(_ folder: URL, new body: String) throws -> Place {
        let files = UpdateFiles(root: folder.appendingPathComponent("Updates"))
        try files.reset(files.ready)
        let item = Place(
            app: folder.appendingPathComponent("My Apps/Liny.app"), fresh: files.ready.appendingPathComponent("Liny.app"),
            bin: folder.appendingPathComponent("bin"), files: files)
        try bundle(item.app, build: "36", body: "echo 36 >> '\(folder.path)/ran'")
        try bundle(item.fresh, build: "37", body: body)
        // Stand in for Launch Services so that no synthetic app is registered or opened.
        try FileManager.default.createDirectory(at: item.bin, withIntermediateDirectories: true)
        let open = item.bin.appendingPathComponent("open")
        try Data("#!/bin/sh\n\"$1/Contents/MacOS/Liny\" &\n".utf8).write(to: open)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: open.path)
        return item
    }

    static func install(_ item: Place) -> Int32 {
        run(
            "/usr/bin/env", "PATH=\(item.bin.path):/usr/bin:/bin", "/bin/sh", "-c", UpdateInstaller.script, "liny-update",
            // A process that has already exited.
            "99999999", item.app.path, item.fresh.path, item.files.previous.path, item.files.launched.path,
            item.files.outcome.path, "Liny", "4")
    }

    static func build(_ app: URL) -> String? {
        let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let info = data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
        return info?["CFBundleVersion"] as? String
    }

    static func testSwap(_ folder: URL) throws {
        let item = try place(folder, new: "echo 37 > '\(folder.path)/Updates/launched'")
        precondition(install(item) == 0)
        precondition(build(item.app) == "37" && build(item.files.previous) == "36")
        precondition(!FileManager.default.fileExists(atPath: item.files.outcome.path))
    }

    static func testRollback(_ folder: URL) throws {
        let item = try place(folder, new: "exit 9")
        precondition(install(item) == 1)
        precondition(build(item.app) == "36" && build(item.fresh) == "37")
        let outcome = try String(contentsOf: item.files.outcome, encoding: .utf8)
        precondition(outcome == "launch\n")
        Thread.sleep(forTimeInterval: 0.3)
        precondition(FileManager.default.fileExists(atPath: folder.appendingPathComponent("ran").path))
    }

    static func testFailedReplacement(_ folder: URL) throws {
        let item = try place(folder, new: "exit 0")
        try FileManager.default.removeItem(at: item.fresh)
        precondition(install(item) == 1)
        precondition(build(item.app) == "36")
        let outcome = try String(contentsOf: item.files.outcome, encoding: .utf8)
        precondition(outcome == "replace\n")
    }

    static func fails(_ work: () throws -> Void) -> Bool {
        do { try work() } catch { return true }
        return false
    }

    static func run(_ tool: String, _ arguments: String...) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try! process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
