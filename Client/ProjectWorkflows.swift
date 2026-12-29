import CryptoKit
import Darwin
import Foundation

/// A queued submission retains these bytes even if the project later changes.
struct ProjectWorkflowInvocation: Codable, Equatable, Sendable {
    let id, name, trigger, command: String
}

struct ProjectWorkflow: Identifiable, Equatable, Sendable {
    enum Trigger: String, CaseIterable, Sendable {
        case manual, afterChanges
        var title: String { self == .manual ? "手动运行" : "文件改动后" }
    }
    var id = ""
    var name = ""
    var description = ""
    var trigger = Trigger.manual
    var command = ""
    fileprivate var revision: Data?
    var digest: String { Data(SHA256.hash(data: Data(command.utf8))).base64EncodedString() }
    var invocation: ProjectWorkflowInvocation {
        .init(id: id, name: name, trigger: trigger.rawValue, command: command)
    }
    func request(for turn: Turn) -> [String: String]? {
        guard !turn.files.isEmpty, var request = turn.verifyRequest(command: command) else { return nil }
        request["workflowID"] = id
        request["workflowName"] = name
        request["requestID"] = Identity.new()
        return request
    }
}

struct ProjectWorkflowCatalog: Sendable {
    let root: URL
    struct Listing: Sendable {
        var items: [ProjectWorkflow] = []
        var issues: [String] = []
    }

    private func directory(create: Bool = false) throws -> URL? {
        var dir = root
        for component in [".liny", "workflows"] {
            dir.appendPathComponent(component, isDirectory: true)
            if create, mkdir(dir.path, 0o755) != 0, errno != EEXIST {
                throw DispatchFailure("无法创建 .liny/workflows，请检查项目位置。")
            }
            var info = stat()
            if lstat(dir.path, &info) != 0 {
                if errno == ENOENT && !create { return nil }
                throw DispatchFailure("无法打开项目工作流目录。")
            }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                throw DispatchFailure("请使用项目内的普通 .liny/workflows 文件夹。")
            }
        }
        return dir
    }

    func folder() throws -> URL {
        guard let url = try directory(create: true) else { throw DispatchFailure("找不到工作流目录。") }
        return url
    }

    private func file(_ id: String, in dir: URL) throws -> URL {
        guard !id.trimmed.isEmpty, !id.hasPrefix("."), !id.contains(where: { "/\\\0".contains($0) }) else {
            throw DispatchFailure("请填写不带路径的工作流文件名。")
        }
        return dir.appendingPathComponent(id + ".json")
    }

    private func contents(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw DispatchFailure("无法打开工作流文件，请刷新列表。") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw DispatchFailure("请使用项目内的普通 JSON 文件。")
        }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    }

    private func decode(id: String, data: Data) throws -> ProjectWorkflow {
        guard String(data: data, encoding: .utf8) != nil,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DispatchFailure("无法读取工作流，请检查 UTF-8 和 JSON 格式。")
        }
        guard let version = json["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              version == 1 else { throw DispatchFailure("不支持此版本，请使用 version 1。") }
        guard let trigger = ProjectWorkflow.Trigger(rawValue: json["trigger"] as? String ?? "") else {
            throw DispatchFailure("触发方式须为 manual 或 afterChanges。")
        }
        guard let required = (json["requires"] ?? ["shell"]) as? [String],
              required.allSatisfy({ $0 == "shell" }) else { throw DispatchFailure("当前电脑只支持 shell 能力。") }
        guard let name = (json["name"] ?? "") as? String, !name.utf8.contains(0),
              let description = (json["description"] ?? "") as? String else {
            throw DispatchFailure("名称和说明须为文本。")
        }
        guard let command = json["command"] as? String, TeamFlow.validCheckCommand(command) else {
            throw DispatchFailure("请填写要运行的命令。")
        }
        return ProjectWorkflow(id: id, name: name.trimmed.isEmpty ? id : name.trimmed, description: description.trimmed,
                               trigger: trigger, command: command, revision: Data(SHA256.hash(data: data)))
    }

    func load(_ id: String) throws -> ProjectWorkflow {
        guard let dir = try directory() else { throw DispatchFailure("工作流已移除，请刷新列表。") }
        return try decode(id: id, data: contents(file(id, in: dir)))
    }

    func list() -> Listing {
        var result = Listing()
        do {
            guard let dir = try directory() else { return result }
            for filename in try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
            where filename.hasSuffix(".json") && !filename.hasPrefix(".") {
                do { result.items.append(try load(String(filename.dropLast(5)))) }
                catch { result.issues.append(filename + " · " + error.localizedDescription) }
            }
        } catch { result.issues.append(error.localizedDescription) }
        return result
    }

    /// Keep extension fields written by other tools. Do not overwrite external edits.
    func save(_ value: ProjectWorkflow) throws {
        _ = try file(value.id, in: root)
        var json: [String: Any] = ["version": 1, "requires": ["shell"]]
        if let revision = value.revision {
            guard let dir = try directory() else { throw DispatchFailure("工作流已移除，请刷新列表。") }
            let data = try contents(file(value.id, in: dir))
            guard Data(SHA256.hash(data: data)) == revision,
                  let existing = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw DispatchFailure("文件已在别处修改，请刷新列表后再编辑。")
            }
            json = existing
        }
        json["name"] = value.name.trimmed.isEmpty ? value.id : value.name.trimmed
        json["trigger"] = value.trigger.rawValue
        json["description"] = value.description
        json["command"] = value.command
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data([10])
        _ = try decode(id: value.id, data: data)
        let url = try file(value.id, in: folder())
        do { try data.write(to: url, options: value.revision == nil ? .withoutOverwriting : .atomic) }
        catch CocoaError.fileWriteFileExists { throw DispatchFailure("同名工作流已存在，请换一个文件名。") }
    }
}

extension Project {
    var workflows: ProjectWorkflowCatalog { .init(root: url) }

    func workflowSnapshot() -> [ProjectWorkflowInvocation]? {
        guard let selected = automaticWorkflows, !selected.isEmpty, path != Identity.chat.path else { return nil }
        let catalog = workflows
        let plan = selected.keys.sorted().compactMap { id -> ProjectWorkflowInvocation? in
            guard let item = try? catalog.load(id), item.trigger == .afterChanges,
                  selected[id] == item.digest else { return nil }
            return item.invocation
        }
        return plan.isEmpty ? nil : plan
    }
}

@MainActor extension Workspace {
    func setWorkflow(_ item: ProjectWorkflow, projectID: String, enabled: Bool) throws {
        guard let i = library.projects.firstIndex(where: { $0.id == projectID }) else {
            throw DispatchFailure("项目已移除，请重新打开。")
        }
        let p = library.projects[i]
        var selected = p.automaticWorkflows ?? [:]
        if enabled {
            let current = try p.workflows.load(item.id)
            guard current.trigger == .afterChanges, current.digest == item.digest else {
                throw DispatchFailure("工作流已变更，请刷新列表。")
            }
            selected[item.id] = current.digest
        } else { selected[item.id] = nil }
        library.projects[i].automaticWorkflows = selected.isEmpty ? nil : selected
        guard save() else {
            library.projects[i].automaticWorkflows = p.automaticWorkflows
            throw DispatchFailure("无法保存项目工作流设置。")
        }
    }

    func runWorkflow(_ item: ProjectWorkflow, turn: Turn) throws {
        guard let session = conversation(turn.sid), let p = project(session.pid), p.matchesFolder(turn.project),
              let current = indexedTurn(turn.id, in: turn.sid), let request = item.request(for: current) else {
            throw DispatchFailure("当前轮次无法验收，请重新选择。")
        }
        guard try p.workflows.load(item.id) == item else {
            throw DispatchFailure("工作流已变更，请刷新列表。")
        }
        sendCheckRequests([request])
    }
}
