import CryptoKit
import Darwin
import Foundation

// MARK: - Errors

enum RepoWorkspaceError: LocalizedError, Equatable {
    case notAGitRepository(String)
    case emptyWorkspaceName
    case workspaceNotFound(String)
    case repoNotFound(String)
    case taskNotFound(String)
    case duplicateRepository(String)
    case identityMismatch(expectedRoot: String, actualRoot: String)
    case branchMismatch(expected: String, actual: String)
    case invalidRelativePath(String)
    case dirtyConflict([String])
    case rollbackModifiedLocally([String])
    case nothingToRollback
    case gitFailed(String)

    var errorDescription: String? {
        switch self {
        case .notAGitRepository(let path):
            return "该目录不属于有效的 Git 仓库：\(path)"
        case .emptyWorkspaceName:
            return "请输入联合工作区名称。"
        case .workspaceNotFound:
            return "找不到指定的联合工作区。"
        case .repoNotFound:
            return "找不到指定的仓库记录。"
        case .taskNotFound:
            return "找不到指定的联合任务。"
        case .duplicateRepository(let path):
            return "该仓库已加入当前联合工作区：\(path)"
        case .identityMismatch(let expected, let actual):
            return "仓库身份校验失败：期望 \(expected)，实际为 \(actual)，已阻止操作。"
        case .branchMismatch(let expected, let actual):
            return "当前分支为 \(actual)，与任务记录的目标分支 \(expected) 不一致，已阻止写回。"
        case .invalidRelativePath(let path):
            return "无效的仓库内相对路径：\(path)"
        case .dirtyConflict(let paths):
            return "目标文件存在未提交改动（\(paths.joined(separator: "、"))），已保留本地改动并阻止覆盖。"
        case .rollbackModifiedLocally(let paths):
            return "文件在写回后已有新的本地修改（\(paths.joined(separator: "、"))），已保留本地改动并中止撤回。"
        case .nothingToRollback:
            return "该仓库没有可撤回的写回记录。"
        case .gitFailed(let message):
            return message
        }
    }
}

// MARK: - Repository Identity & Inspection

/// Repository identity is defined by canonicalized root path + canonicalized git directory.
/// Two repositories sharing the same branch name or folder basename never collide.
struct RepoIdentity: Codable, Hashable, Sendable {
    var rootPath: String
    var gitDir: String

    var stableKey: String { "\(rootPath)\u{0}\(gitDir)" }

    static func canonicalizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let resolved = realpath(trimmed, nil) {
            defer { free(resolved) }
            let path = String(cString: resolved)
            return stripTrailingSlash(path)
        }
        let expanded = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL.path
        return stripTrailingSlash(expanded)
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

struct RepoInspection: Equatable, Sendable {
    var identity: RepoIdentity
    var branch: String
    var isDetached: Bool
    var headCommit: String
    var branches: [String]
    var uncommittedPaths: [String]

    var isDirty: Bool { !uncommittedPaths.isEmpty }
    var shortHeadCommit: String { String(headCommit.prefix(8)) }
}

// MARK: - Core Data Models

struct WorkspaceRepoEntry: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var alias: String
    var identity: RepoIdentity
    var branch: String
    var baseCommit: String
    var owner: String
    var testCommand: String
    var addedAt: TimeInterval

    var displayName: String {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (identity.rootPath as NSString).lastPathComponent : trimmed
    }

    var shortBaseCommit: String { String(baseCommit.prefix(8)) }

    init(
        id: String = RepoWorkspaceID.new(),
        alias: String,
        identity: RepoIdentity,
        branch: String,
        baseCommit: String,
        owner: String = "",
        testCommand: String = "",
        addedAt: TimeInterval = Date.now.timeIntervalSince1970
    ) {
        self.id = id
        self.alias = alias
        self.identity = identity
        self.branch = branch
        self.baseCommit = baseCommit
        self.owner = owner
        self.testCommand = testCommand
        self.addedAt = addedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, alias, identity, branch, baseCommit, owner, testCommand, addedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? RepoWorkspaceID.new()
        identity = try container.decode(RepoIdentity.self, forKey: .identity)
        alias = try container.decodeIfPresent(String.self, forKey: .alias)
            ?? (identity.rootPath as NSString).lastPathComponent
        branch = try container.decodeIfPresent(String.self, forKey: .branch) ?? ""
        baseCommit = try container.decodeIfPresent(String.self, forKey: .baseCommit) ?? ""
        owner = try container.decodeIfPresent(String.self, forKey: .owner) ?? ""
        testCommand = try container.decodeIfPresent(String.self, forKey: .testCommand) ?? ""
        addedAt = try container.decodeIfPresent(TimeInterval.self, forKey: .addedAt) ?? 0
    }
}

enum MultiRepoTaskStatus: String, Codable, Equatable, Sendable {
    case pending
    case running
    case completed
    case partialCompleted
    case failed
    case reverted

    var title: String {
        switch self {
        case .pending: return "待执行"
        case .running: return "进行中"
        case .completed: return "已完成"
        case .partialCompleted: return "部分完成"
        case .failed: return "失败"
        case .reverted: return "已撤回"
        }
    }
}

enum RepoDeliveryState: String, Codable, Equatable, Sendable {
    case pending
    case running
    case staged
    case applied
    case failed
    case reverted

    var title: String {
        switch self {
        case .pending: return "待处理"
        case .running: return "执行中"
        case .staged: return "待写回"
        case .applied: return "已写回"
        case .failed: return "失败"
        case .reverted: return "已撤回"
        }
    }
}

enum RepoTestStatus: String, Codable, Equatable, Sendable {
    case notRun
    case running
    case passed
    case failed

    var title: String {
        switch self {
        case .notRun: return "未运行"
        case .running: return "测试中"
        case .passed: return "通过"
        case .failed: return "失败"
        }
    }
}

struct RepoFileChange: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        case write
        case delete
    }

    var relativePath: String
    var kind: Kind
    var content: String?
    var executable: Bool?

    static func write(_ relativePath: String, content: String, executable: Bool? = nil) -> Self {
        Self(relativePath: relativePath, kind: .write, content: content, executable: executable)
    }

    static func delete(_ relativePath: String) -> Self {
        Self(relativePath: relativePath, kind: .delete, content: nil, executable: nil)
    }
}

struct RepoBackupEntry: Codable, Equatable, Sendable {
    var relativePath: String
    var existedBefore: Bool
    var originalContentBase64: String?
    var appliedContentHash: String
    var deletedByDelivery: Bool
    var fileMode: UInt16?
}

struct RepoTestSummary: Codable, Equatable, Sendable {
    var status: RepoTestStatus = .notRun
    var command: String = ""
    var exitCode: Int?
    var output: String = ""
    var durationMs: Int?
    var ranAt: TimeInterval?

    init(
        status: RepoTestStatus = .notRun,
        command: String = "",
        exitCode: Int? = nil,
        output: String = "",
        durationMs: Int? = nil,
        ranAt: TimeInterval? = nil
    ) {
        self.status = status
        self.command = command
        self.exitCode = exitCode
        self.output = output
        self.durationMs = durationMs
        self.ranAt = ranAt
    }
}

struct RepoFileDiffSummary: Codable, Identifiable, Equatable, Sendable {
    var path: String
    var kind: String
    var plus: Int
    var minus: Int
    var binary: Bool

    var id: String { path }

    init(path: String, kind: String, plus: Int, minus: Int, binary: Bool = false) {
        self.path = path
        self.kind = kind
        self.plus = plus
        self.minus = minus
        self.binary = binary
    }
}

struct RepoDiffSummary: Codable, Equatable, Sendable {
    var files: [RepoFileDiffSummary] = []
    var patch: String = ""

    var totalPlus: Int { files.reduce(0) { $0 + $1.plus } }
    var totalMinus: Int { files.reduce(0) { $0 + $1.minus } }
    var isEmpty: Bool { files.isEmpty }

    init(files: [RepoFileDiffSummary] = [], patch: String = "") {
        self.files = files
        self.patch = patch
    }
}

struct RepoTaskRecord: Codable, Identifiable, Equatable, Sendable {
    var repoID: String
    var repoAlias: String
    var identity: RepoIdentity
    var branch: String
    var baseCommit: String
    var owner: String
    var state: RepoDeliveryState
    var test: RepoTestSummary
    var diff: RepoDiffSummary
    var writebackState: String
    var errorMessage: String
    var attemptCount: Int
    var preservedUncommittedPaths: [String]
    var backups: [RepoBackupEntry]
    var deliveredFiles: [RepoFileChange]
    var updatedAt: TimeInterval

    var id: String { repoID }
    var shortBaseCommit: String { String(baseCommit.prefix(8)) }
    var canRollback: Bool { !backups.isEmpty }
    var canRetry: Bool { state == .failed || state == .reverted || state == .pending || state == .staged }

    init(
        repoID: String,
        repoAlias: String,
        identity: RepoIdentity,
        branch: String,
        baseCommit: String,
        owner: String,
        state: RepoDeliveryState = .pending,
        test: RepoTestSummary = RepoTestSummary(),
        diff: RepoDiffSummary = RepoDiffSummary(),
        writebackState: String = "未写回",
        errorMessage: String = "",
        attemptCount: Int = 0,
        preservedUncommittedPaths: [String] = [],
        backups: [RepoBackupEntry] = [],
        deliveredFiles: [RepoFileChange] = [],
        updatedAt: TimeInterval = Date.now.timeIntervalSince1970
    ) {
        self.repoID = repoID
        self.repoAlias = repoAlias
        self.identity = identity
        self.branch = branch
        self.baseCommit = baseCommit
        self.owner = owner
        self.state = state
        self.test = test
        self.diff = diff
        self.writebackState = writebackState
        self.errorMessage = errorMessage
        self.attemptCount = attemptCount
        self.preservedUncommittedPaths = preservedUncommittedPaths
        self.backups = backups
        self.deliveredFiles = deliveredFiles
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case repoID, repoAlias, identity, branch, baseCommit, owner, state, test, diff
        case writebackState, errorMessage, attemptCount, preservedUncommittedPaths
        case backups, deliveredFiles, updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        repoID = try container.decode(String.self, forKey: .repoID)
        identity = try container.decode(RepoIdentity.self, forKey: .identity)
        repoAlias = try container.decodeIfPresent(String.self, forKey: .repoAlias)
            ?? (identity.rootPath as NSString).lastPathComponent
        branch = try container.decodeIfPresent(String.self, forKey: .branch) ?? ""
        baseCommit = try container.decodeIfPresent(String.self, forKey: .baseCommit) ?? ""
        owner = try container.decodeIfPresent(String.self, forKey: .owner) ?? ""
        state = try container.decodeIfPresent(RepoDeliveryState.self, forKey: .state) ?? .pending
        test = try container.decodeIfPresent(RepoTestSummary.self, forKey: .test) ?? RepoTestSummary()
        diff = try container.decodeIfPresent(RepoDiffSummary.self, forKey: .diff) ?? RepoDiffSummary()
        writebackState = try container.decodeIfPresent(String.self, forKey: .writebackState) ?? "未写回"
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage) ?? ""
        attemptCount = try container.decodeIfPresent(Int.self, forKey: .attemptCount) ?? 0
        preservedUncommittedPaths = try container.decodeIfPresent([String].self, forKey: .preservedUncommittedPaths) ?? []
        backups = try container.decodeIfPresent([RepoBackupEntry].self, forKey: .backups) ?? []
        deliveredFiles = try container.decodeIfPresent([RepoFileChange].self, forKey: .deliveredFiles) ?? []
        updatedAt = try container.decodeIfPresent(TimeInterval.self, forKey: .updatedAt) ?? 0
    }
}

struct MultiRepoTask: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var prompt: String
    var records: [RepoTaskRecord]
    var status: MultiRepoTaskStatus
    var createdAt: TimeInterval
    var updatedAt: TimeInterval

    init(
        id: String = RepoWorkspaceID.new(),
        title: String,
        prompt: String = "",
        records: [RepoTaskRecord],
        status: MultiRepoTaskStatus? = nil,
        createdAt: TimeInterval = Date.now.timeIntervalSince1970,
        updatedAt: TimeInterval = Date.now.timeIntervalSince1970
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.records = records
        self.status = status ?? Self.aggregateStatus(for: records)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    static func aggregateStatus(for records: [RepoTaskRecord]) -> MultiRepoTaskStatus {
        guard !records.isEmpty else { return .pending }
        if records.contains(where: { $0.state == .running }) { return .running }
        let applied = records.filter { $0.state == .applied }.count
        let failed = records.filter { $0.state == .failed }.count
        let reverted = records.filter { $0.state == .reverted }.count
        let untouched = records.filter { $0.state == .pending || $0.state == .staged }.count
        if applied == records.count { return .completed }
        if reverted == records.count { return .reverted }
        if untouched == records.count { return .pending }
        if applied > 0 { return .partialCompleted }
        if failed > 0 && untouched > 0 { return .partialCompleted }
        if failed > 0 { return .failed }
        return .partialCompleted
    }

    mutating func recomputeStatus() {
        status = Self.aggregateStatus(for: records)
        updatedAt = Date.now.timeIntervalSince1970
    }
}

struct RepoWorkspace: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var repos: [WorkspaceRepoEntry]
    var tasks: [MultiRepoTask]
    var createdAt: TimeInterval
    var updatedAt: TimeInterval

    init(
        id: String = RepoWorkspaceID.new(),
        name: String,
        repos: [WorkspaceRepoEntry] = [],
        tasks: [MultiRepoTask] = [],
        createdAt: TimeInterval = Date.now.timeIntervalSince1970,
        updatedAt: TimeInterval = Date.now.timeIntervalSince1970
    ) {
        self.id = id
        self.name = name
        self.repos = repos
        self.tasks = tasks
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, repos, tasks, createdAt, updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? RepoWorkspaceID.new()
        name = try container.decode(String.self, forKey: .name)
        repos = try container.decodeIfPresent([WorkspaceRepoEntry].self, forKey: .repos) ?? []
        tasks = try container.decodeIfPresent([MultiRepoTask].self, forKey: .tasks) ?? []
        createdAt = try container.decodeIfPresent(TimeInterval.self, forKey: .createdAt) ?? 0
        updatedAt = try container.decodeIfPresent(TimeInterval.self, forKey: .updatedAt) ?? 0
    }
}

struct RepoWorkspaceCatalog: Codable, Equatable, Sendable {
    var version: Int
    var workspaces: [RepoWorkspace]
    var activeWorkspaceID: String?

    init(version: Int = 1, workspaces: [RepoWorkspace] = [], activeWorkspaceID: String? = nil) {
        self.version = version
        self.workspaces = workspaces
        self.activeWorkspaceID = activeWorkspaceID
    }

    enum CodingKeys: String, CodingKey {
        case version, workspaces, activeWorkspaceID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        workspaces = try container.decodeIfPresent([RepoWorkspace].self, forKey: .workspaces) ?? []
        activeWorkspaceID = try container.decodeIfPresent(String.self, forKey: .activeWorkspaceID)
    }
}

/// Resolution used when opening a project folder: legacy data without a joint workspace
/// always falls back to opening the original single repository.
enum RepoOpenResolution: Equatable, Sendable {
    case singleRepo(path: String)
    case workspace(workspaceID: String, workspaceName: String, repoID: String)
}

/// Delivery payload for one repository inside a multi-repo task execution.
struct RepoDeliveryPlan: Sendable {
    var repoID: String
    var changes: [RepoFileChange]
    var testCommand: String?
    var requireMatchingBranch: Bool
    var allowOverwriteDirty: Bool

    init(
        repoID: String,
        changes: [RepoFileChange],
        testCommand: String? = nil,
        requireMatchingBranch: Bool = true,
        allowOverwriteDirty: Bool = false
    ) {
        self.repoID = repoID
        self.changes = changes
        self.testCommand = testCommand
        self.requireMatchingBranch = requireMatchingBranch
        self.allowOverwriteDirty = allowOverwriteDirty
    }
}

// MARK: - Cross-Repo Search Result

struct CrossRepoSearchHit: Identifiable, Equatable, Sendable {
    var repoID: String
    var repoAlias: String
    var repoIdentity: RepoIdentity
    var repoBranch: String
    var repoOwner: String
    var relativePath: String
    var absolutePath: String
    var hasDuplicateName: Bool
    var matchLine: Int?
    var snippet: String?

    var id: String { "\(repoIdentity.stableKey)\u{0}\(relativePath)\u{0}\(matchLine ?? 0)" }
    var fileName: String { (relativePath as NSString).lastPathComponent }
    var qualifiedPath: String { "[\(repoAlias)] \(relativePath)" }
}

// MARK: - Utilities

enum RepoWorkspaceID {
    static func new() -> String {
        UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Git & Command Runner

enum RepoWorkspaceGit {
    private static let strippedGitEnvKeys = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
        "GIT_PREFIX", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    ]

    private static func cleanEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in strippedGitEnvKeys { env[key] = nil }
        return env
    }

    @discardableResult
    static func runGit(_ directory: URL, _ arguments: [String], allowExitCodes: Set<Int32> = [0]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        process.environment = cleanEnvironment()
        process.standardInput = FileHandle.nullDevice

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("liny-rw-git-out-\(UUID().uuidString)")
        let errURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("liny-rw-git-err-\(UUID().uuidString)")
        try Data().write(to: outURL, options: .withoutOverwriting)
        try Data().write(to: errURL, options: .withoutOverwriting)
        defer {
            try? FileManager.default.removeItem(at: outURL)
            try? FileManager.default.removeItem(at: errURL)
        }
        let outHandle = try FileHandle(forWritingTo: outURL)
        let errHandle = try FileHandle(forWritingTo: errURL)
        defer {
            try? outHandle.close()
            try? errHandle.close()
        }
        process.standardOutput = outHandle
        process.standardError = errHandle
        try process.run()
        process.waitUntilExit()

        let outData = (try? Data(contentsOf: outURL)) ?? Data()
        let errData = (try? Data(contentsOf: errURL)) ?? Data()
        guard allowExitCodes.contains(process.terminationStatus) else {
            let errText = String(decoding: errData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if errText.localizedCaseInsensitiveContains("not a git repository") {
                throw RepoWorkspaceError.notAGitRepository(directory.path)
            }
            throw RepoWorkspaceError.gitFailed(
                errText.isEmpty ? "Git 退出，状态码 \(process.terminationStatus)。" : errText
            )
        }
        return String(decoding: outData, as: UTF8.self)
    }

    static func runShell(_ command: String, in directory: URL) -> (exitCode: Int, output: String, durationMs: Int) {
        let started = Date()
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (0, "", 0) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", trimmed]
        process.currentDirectoryURL = directory
        process.environment = cleanEnvironment()
        process.standardInput = FileHandle.nullDevice

        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("liny-rw-cmd-\(UUID().uuidString)")
        do {
            try Data().write(to: logURL, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: logURL) }
            let handle = try FileHandle(forWritingTo: logURL)
            defer { try? handle.close() }
            process.standardOutput = handle
            process.standardError = handle
            try process.run()
            process.waitUntilExit()
            let data = (try? Data(contentsOf: logURL)) ?? Data()
            let text = String(decoding: data, as: UTF8.self)
            let ms = max(0, Int(Date().timeIntervalSince(started) * 1000))
            return (Int(process.terminationStatus), text, ms)
        } catch {
            let ms = max(0, Int(Date().timeIntervalSince(started) * 1000))
            return (1, error.localizedDescription, ms)
        }
    }

    static func resolveIdentity(at directory: URL) throws -> RepoIdentity {
        let rawTop = try runGit(directory, ["rev-parse", "--show-toplevel"])
        let toplevel = stripSingleTrailingLF(rawTop)
        guard !toplevel.isEmpty else {
            throw RepoWorkspaceError.notAGitRepository(directory.path)
        }
        let canonicalRoot = RepoIdentity.canonicalizePath(toplevel)

        let rawGitDir = stripSingleTrailingLF(try runGit(URL(fileURLWithPath: canonicalRoot, isDirectory: true), ["rev-parse", "--git-dir"]))
        guard !rawGitDir.isEmpty else {
            throw RepoWorkspaceError.notAGitRepository(directory.path)
        }
        let resolvedGitDir: String
        if rawGitDir.hasPrefix("/") {
            resolvedGitDir = rawGitDir
        } else {
            resolvedGitDir = URL(fileURLWithPath: canonicalRoot, isDirectory: true)
                .appendingPathComponent(rawGitDir).path
        }
        let canonicalGitDir = RepoIdentity.canonicalizePath(resolvedGitDir)
        return RepoIdentity(rootPath: canonicalRoot, gitDir: canonicalGitDir)
    }

    static func inspect(at directory: URL) throws -> RepoInspection {
        let identity = try resolveIdentity(at: directory)
        let rootURL = URL(fileURLWithPath: identity.rootPath, isDirectory: true)

        let branchRaw = (try? runGit(rootURL, ["symbolic-ref", "--short", "-q", "HEAD"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isDetached = branchRaw.isEmpty
        let headCommit = (try? runGit(rootURL, ["rev-parse", "--verify", "-q", "HEAD"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let branchLabel: String
        if !branchRaw.isEmpty {
            branchLabel = branchRaw
        } else if !headCommit.isEmpty {
            branchLabel = "HEAD (\(headCommit.prefix(8)))"
        } else {
            branchLabel = "HEAD"
        }

        let branchesRaw = (try? runGit(rootURL, ["for-each-ref", "--format=%(refname:strip=2)", "refs/heads"])) ?? ""
        let branches = branchesRaw.split(separator: "\n").map(String.init).sorted()

        let statusRaw = try runGit(rootURL, ["status", "--porcelain=v1", "-z", "-uall"])
        let uncommitted = parsePorcelainZ(statusRaw)

        return RepoInspection(
            identity: identity,
            branch: branchLabel,
            isDetached: isDetached,
            headCommit: headCommit,
            branches: branches,
            uncommittedPaths: uncommitted
        )
    }

    static func parsePorcelainZ(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        let entries = raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var paths: [String] = []
        var index = 0
        while index < entries.count {
            let entry = entries[index]
            index += 1
            guard entry.count >= 4 else { continue }
            let code = String(entry.prefix(2))
            let path = String(entry.dropFirst(3))
            if !path.isEmpty { paths.append(path) }
            // Renames and copies emit a second NUL-terminated original path.
            if code.contains("R") || code.contains("C") {
                index += 1
            }
        }
        return Array(Set(paths)).sorted()
    }

    /// Compute real working-tree diff summary for either a specific set of delivered paths
    /// or the whole repository against baseCommit / HEAD.
    static func computeDiff(
        at rootPath: String,
        baseCommit: String,
        scopedPaths: [String]? = nil
    ) throws -> RepoDiffSummary {
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        let inspection = try inspect(at: rootURL)
        let hasCommit = !baseCommit.isEmpty || !inspection.headCommit.isEmpty
        let ref = !baseCommit.isEmpty ? baseCommit : "HEAD"

        let targetPaths: [String]
        if let scopedPaths, !scopedPaths.isEmpty {
            targetPaths = Array(Set(scopedPaths)).sorted()
        } else {
            targetPaths = []
        }

        var filesByPath: [String: RepoFileDiffSummary] = [:]
        var patches: [String] = []

        // 1. Tracked diff against ref (if repo has commits)
        if hasCommit {
            var numstatArgs = ["diff", "--numstat", ref]
            var statusArgs = ["diff", "--name-status", ref]
            var patchArgs = ["diff", ref]
            if !targetPaths.isEmpty {
                numstatArgs.append("--")
                numstatArgs.append(contentsOf: targetPaths)
                statusArgs.append("--")
                statusArgs.append(contentsOf: targetPaths)
                patchArgs.append("--")
                patchArgs.append(contentsOf: targetPaths)
            }
            let numstatRaw = (try? runGit(rootURL, numstatArgs)) ?? ""
            let statusRaw = (try? runGit(rootURL, statusArgs)) ?? ""
            let patchRaw = (try? runGit(rootURL, patchArgs)) ?? ""
            if !patchRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                patches.append(patchRaw)
            }

            var kindByPath: [String: String] = [:]
            for line in statusRaw.split(separator: "\n") {
                let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard cols.count >= 2 else { continue }
                let code = cols[0]
                let path = cols.last ?? cols[1]
                if code.hasPrefix("A") {
                    kindByPath[path] = "added"
                } else if code.hasPrefix("D") {
                    kindByPath[path] = "deleted"
                } else {
                    kindByPath[path] = "modified"
                }
            }

            for line in numstatRaw.split(separator: "\n") {
                let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard cols.count >= 3 else { continue }
                let binary = cols[0] == "-" || cols[1] == "-"
                let plus = Int(cols[0]) ?? 0
                let minus = Int(cols[1]) ?? 0
                let path = cols[2]
                let kind = kindByPath[path] ?? "modified"
                filesByPath[path] = RepoFileDiffSummary(path: path, kind: kind, plus: plus, minus: minus, binary: binary)
            }
        }

        // 2. Untracked new files (either scopedPaths not yet in filesByPath, or repo untracked files)
        let untrackedRaw = (try? runGit(rootURL, ["ls-files", "--others", "--exclude-standard", "-z"])) ?? ""
        let untrackedSet = Set(untrackedRaw.split(separator: "\0").map(String.init).filter { !$0.isEmpty })
        let candidates = targetPaths.isEmpty ? Array(untrackedSet).sorted() : targetPaths.filter { untrackedSet.contains($0) }

        for rel in candidates where filesByPath[rel] == nil {
            let fullURL = rootURL.appendingPathComponent(rel)
            guard let data = try? Data(contentsOf: fullURL) else { continue }
            let isBinary = data.prefix(4096).contains(0)
            if isBinary {
                filesByPath[rel] = RepoFileDiffSummary(path: rel, kind: "added", plus: 0, minus: 0, binary: true)
                patches.append("diff --git a/\(rel) b/\(rel)\nnew file\nBinary files /dev/null and b/\(rel) differ\n")
            } else {
                let text = String(decoding: data, as: UTF8.self)
                let lines = splitLinesForDiff(text)
                filesByPath[rel] = RepoFileDiffSummary(path: rel, kind: "added", plus: lines.count, minus: 0, binary: false)
                var block = [
                    "diff --git a/\(rel) b/\(rel)",
                    "new file mode 100644",
                    "--- /dev/null",
                    "+++ b/\(rel)",
                    "@@ -0,0 +1,\(lines.count) @@",
                ]
                block.append(contentsOf: lines.map { "+\($0)" })
                patches.append(block.joined(separator: "\n") + "\n")
            }
        }

        let sortedFiles = filesByPath.values.sorted { $0.path < $1.path }
        return RepoDiffSummary(files: sortedFiles, patch: patches.joined(separator: "\n"))
    }

    private static func splitLinesForDiff(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private static func stripSingleTrailingLF(_ text: String) -> String {
        let bytes = text.utf8
        return bytes.last == 10 ? String(decoding: bytes.dropLast(), as: UTF8.self) : text
    }
}

// MARK: - Persistence Store & Multi-Repo Engine

final class RepoWorkspaceStore {
    let storeURL: URL
    private(set) var catalog: RepoWorkspaceCatalog

    static func defaultStoreURL() -> URL {
        let root: URL
        if let value = ProcessInfo.processInfo.environment["MINICODE_HOME"], !value.isEmpty {
            root = URL(filePath: value, directoryHint: .isDirectory)
        } else {
            root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("MiniCode", isDirectory: true)
        }
        return root.appendingPathComponent("RepoWorkspaces.json")
    }

    init(storeURL: URL = RepoWorkspaceStore.defaultStoreURL()) {
        self.storeURL = storeURL
        self.catalog = Self.loadCatalog(from: storeURL)
    }

    static func loadCatalog(from url: URL) -> RepoWorkspaceCatalog {
        guard let data = try? Data(contentsOf: url) else {
            // Legacy data without RepoWorkspaces.json opens cleanly with empty catalog.
            return RepoWorkspaceCatalog()
        }
        return (try? JSONDecoder().decode(RepoWorkspaceCatalog.self, from: data)) ?? RepoWorkspaceCatalog()
    }

    func reload() {
        catalog = Self.loadCatalog(from: storeURL)
    }

    func save() throws {
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(catalog)
        try data.write(to: storeURL, options: .atomic)
    }

    /// Legacy compatibility: when no joint workspace matches the given folder, fall back to original single repo.
    func openResolution(forProjectPath path: String) -> RepoOpenResolution {
        guard !catalog.workspaces.isEmpty else {
            return .singleRepo(path: path)
        }
        guard let identity = try? RepoWorkspaceGit.resolveIdentity(at: URL(fileURLWithPath: path, isDirectory: true)) else {
            return .singleRepo(path: path)
        }
        if let activeID = catalog.activeWorkspaceID,
           let active = catalog.workspaces.first(where: { $0.id == activeID }),
           let repo = active.repos.first(where: { $0.identity == identity })
        {
            return .workspace(workspaceID: active.id, workspaceName: active.name, repoID: repo.id)
        }
        for ws in catalog.workspaces {
            if let repo = ws.repos.first(where: { $0.identity == identity }) {
                return .workspace(workspaceID: ws.id, workspaceName: ws.name, repoID: repo.id)
            }
        }
        return .singleRepo(path: path)
    }

    // MARK: Workspace CRUD

    @discardableResult
    func createWorkspace(name: String) throws -> RepoWorkspace {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RepoWorkspaceError.emptyWorkspaceName }
        let ws = RepoWorkspace(name: trimmed)
        catalog.workspaces.append(ws)
        catalog.activeWorkspaceID = ws.id
        try save()
        return ws
    }

    @discardableResult
    func renameWorkspace(id: String, name: String) throws -> RepoWorkspace {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RepoWorkspaceError.emptyWorkspaceName }
        let idx = try workspaceIndex(id)
        catalog.workspaces[idx].name = trimmed
        catalog.workspaces[idx].updatedAt = Date.now.timeIntervalSince1970
        try save()
        return catalog.workspaces[idx]
    }

    func deleteWorkspace(id: String) throws {
        let idx = try workspaceIndex(id)
        catalog.workspaces.remove(at: idx)
        if catalog.activeWorkspaceID == id {
            catalog.activeWorkspaceID = catalog.workspaces.first?.id
        }
        try save()
    }

    func setActiveWorkspace(id: String?) throws {
        if let id { _ = try workspaceIndex(id) }
        catalog.activeWorkspaceID = id
        try save()
    }

    func workspace(_ id: String) -> RepoWorkspace? {
        catalog.workspaces.first { $0.id == id }
    }

    // MARK: Repository Management

    @discardableResult
    func addRepository(
        to workspaceID: String,
        directory: URL,
        alias: String? = nil,
        owner: String = "",
        testCommand: String = "",
        branchOverride: String? = nil,
        baseCommitOverride: String? = nil
    ) throws -> WorkspaceRepoEntry {
        let idx = try workspaceIndex(workspaceID)
        let inspection = try RepoWorkspaceGit.inspect(at: directory)

        // Match strictly by canonicalized root path + git directory, never by branch name alone.
        if catalog.workspaces[idx].repos.contains(where: { $0.identity == inspection.identity }) {
            throw RepoWorkspaceError.duplicateRepository(inspection.identity.rootPath)
        }

        let resolvedAlias = makeUniqueAlias(
            preferred: alias,
            rootPath: inspection.identity.rootPath,
            existing: catalog.workspaces[idx].repos
        )
        let entry = WorkspaceRepoEntry(
            alias: resolvedAlias,
            identity: inspection.identity,
            branch: branchOverride?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? inspection.branch,
            baseCommit: baseCommitOverride?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? inspection.headCommit,
            owner: owner.trimmingCharacters(in: .whitespacesAndNewlines),
            testCommand: testCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        catalog.workspaces[idx].repos.append(entry)
        catalog.workspaces[idx].updatedAt = Date.now.timeIntervalSince1970
        try save()
        return entry
    }

    @discardableResult
    func updateRepository(
        in workspaceID: String,
        repoID: String,
        alias: String? = nil,
        branch: String? = nil,
        baseCommit: String? = nil,
        owner: String? = nil,
        testCommand: String? = nil
    ) throws -> WorkspaceRepoEntry {
        let wIdx = try workspaceIndex(workspaceID)
        let rIdx = try repoIndex(repoID, in: catalog.workspaces[wIdx])
        if let alias {
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { catalog.workspaces[wIdx].repos[rIdx].alias = trimmed }
        }
        if let branch {
            catalog.workspaces[wIdx].repos[rIdx].branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let baseCommit {
            catalog.workspaces[wIdx].repos[rIdx].baseCommit = baseCommit.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let owner {
            catalog.workspaces[wIdx].repos[rIdx].owner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let testCommand {
            catalog.workspaces[wIdx].repos[rIdx].testCommand = testCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        catalog.workspaces[wIdx].updatedAt = Date.now.timeIntervalSince1970
        try save()
        return catalog.workspaces[wIdx].repos[rIdx]
    }

    @discardableResult
    func refreshRepositoryBaseline(in workspaceID: String, repoID: String) throws -> WorkspaceRepoEntry {
        let wIdx = try workspaceIndex(workspaceID)
        let rIdx = try repoIndex(repoID, in: catalog.workspaces[wIdx])
        let expected = catalog.workspaces[wIdx].repos[rIdx].identity
        let inspection = try RepoWorkspaceGit.inspect(at: URL(fileURLWithPath: expected.rootPath, isDirectory: true))
        guard inspection.identity == expected else {
            throw RepoWorkspaceError.identityMismatch(
                expectedRoot: expected.rootPath,
                actualRoot: inspection.identity.rootPath
            )
        }
        catalog.workspaces[wIdx].repos[rIdx].branch = inspection.branch
        catalog.workspaces[wIdx].repos[rIdx].baseCommit = inspection.headCommit
        catalog.workspaces[wIdx].updatedAt = Date.now.timeIntervalSince1970
        try save()
        return catalog.workspaces[wIdx].repos[rIdx]
    }

    func removeRepository(from workspaceID: String, repoID: String) throws {
        let wIdx = try workspaceIndex(workspaceID)
        let rIdx = try repoIndex(repoID, in: catalog.workspaces[wIdx])
        catalog.workspaces[wIdx].repos.remove(at: rIdx)
        catalog.workspaces[wIdx].updatedAt = Date.now.timeIntervalSince1970
        try save()
    }

    // MARK: Cross-Repo Search

    private static let excludedDirectories: Set<String> = [
        ".git", "node_modules", ".build", "build", "dist", "target",
        "__pycache__", "venv", ".venv", "DerivedData", "coverage",
    ]
    private static let privateFileNames: Set<String> = [
        "credentials", "credentials.json", "secrets.json", "secrets.yaml", "secrets.yml",
        "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "auth.json", "token.json", "tokens.json",
    ]
    private static let privateExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "jks", "keystore", "keychain", "keychain-db", "pyc", "p8", "ppk",
    ]

    /// Search files (and optionally file contents) across multiple repositories in a workspace.
    /// Explicitly tags duplicate filenames across repositories so front-end/back-end files are never confused.
    func searchFiles(
        in workspaceID: String,
        query rawQuery: String,
        repoIDs: Set<String>? = nil,
        includeContent: Bool = false,
        maxResults: Int = 200
    ) throws -> [CrossRepoSearchHit] {
        let wIdx = try workspaceIndex(workspaceID)
        let repos = catalog.workspaces[wIdx].repos.filter { entry in
            guard let repoIDs, !repoIDs.isEmpty else { return true }
            return repoIDs.contains(entry.id)
        }

        let parsed = parseSearchQuery(rawQuery)
        let tokens = parsed.term
            .split { $0.isWhitespace || $0 == "/" }
            .map { String($0).lowercased() }
            .filter { !$0.isEmpty }

        struct Candidate {
            var hit: CrossRepoSearchHit
            var rank: Int
        }

        var candidates: [Candidate] = []
        let fm = FileManager.default

        for repo in repos {
            let rootPath = repo.identity.rootPath
            let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
            guard fm.fileExists(atPath: rootPath) else { continue }

            let files = collectFiles(in: rootURL)
            let repoMetaLower = "\(repo.displayName) \(repo.branch) \(repo.owner)".lowercased()

            for relPath in files {
                let absPath = rootURL.appendingPathComponent(relPath).path
                let fileName = (relPath as NSString).lastPathComponent
                let fileNameLower = fileName.lowercased()
                let relLower = relPath.lowercased()
                let combinedLower = "\(repoMetaLower) \(relLower)"

                if includeContent && !parsed.term.isEmpty {
                    let contentMatches = findContentMatches(
                        at: URL(fileURLWithPath: absPath),
                        needle: parsed.term,
                        limitPerFile: 5
                    )
                    for match in contentMatches {
                        let hit = CrossRepoSearchHit(
                            repoID: repo.id,
                            repoAlias: repo.displayName,
                            repoIdentity: repo.identity,
                            repoBranch: repo.branch,
                            repoOwner: repo.owner,
                            relativePath: relPath,
                            absolutePath: absPath,
                            hasDuplicateName: false,
                            matchLine: match.line,
                            snippet: match.snippet
                        )
                        candidates.append(Candidate(hit: hit, rank: 2))
                    }
                    // Also allow path matches even when content didn't match if tokens match path+repo
                    if contentMatches.isEmpty, !tokens.isEmpty, tokens.allSatisfy({ combinedLower.contains($0) }) {
                        let hit = CrossRepoSearchHit(
                            repoID: repo.id,
                            repoAlias: repo.displayName,
                            repoIdentity: repo.identity,
                            repoBranch: repo.branch,
                            repoOwner: repo.owner,
                            relativePath: relPath,
                            absolutePath: absPath,
                            hasDuplicateName: false,
                            matchLine: parsed.line,
                            snippet: nil
                        )
                        candidates.append(Candidate(hit: hit, rank: 3))
                    }
                    continue
                }

                if !tokens.isEmpty {
                    guard tokens.allSatisfy({ combinedLower.contains($0) }) else { continue }
                }

                let rank: Int
                if parsed.term.isEmpty {
                    rank = 5
                } else if relLower == parsed.term {
                    rank = 0
                } else if fileNameLower == parsed.term || relLower.hasSuffix("/" + parsed.term) {
                    rank = 1
                } else if let last = tokens.last, fileNameLower == last {
                    rank = 2
                } else if let last = tokens.last, fileNameLower.contains(last) {
                    rank = 3
                } else {
                    rank = 4
                }

                let hit = CrossRepoSearchHit(
                    repoID: repo.id,
                    repoAlias: repo.displayName,
                    repoIdentity: repo.identity,
                    repoBranch: repo.branch,
                    repoOwner: repo.owner,
                    relativePath: relPath,
                    absolutePath: absPath,
                    hasDuplicateName: false,
                    matchLine: parsed.line,
                    snippet: nil
                )
                candidates.append(Candidate(hit: hit, rank: rank))
            }
        }

        // Detect duplicate filenames or relative paths across distinct repositories.
        var reposByFileName: [String: Set<String>] = [:]
        var reposByRelPath: [String: Set<String>] = [:]
        for item in candidates {
            reposByFileName[item.hit.fileName.lowercased(), default: []].insert(item.hit.repoIdentity.stableKey)
            reposByRelPath[item.hit.relativePath.lowercased(), default: []].insert(item.hit.repoIdentity.stableKey)
        }

        for index in candidates.indices {
            let fnCount = reposByFileName[candidates[index].hit.fileName.lowercased()]?.count ?? 0
            let rpCount = reposByRelPath[candidates[index].hit.relativePath.lowercased()]?.count ?? 0
            candidates[index].hit.hasDuplicateName = fnCount > 1 || rpCount > 1
        }

        candidates.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.hit.relativePath != rhs.hit.relativePath { return lhs.hit.relativePath < rhs.hit.relativePath }
            if lhs.hit.repoAlias != rhs.hit.repoAlias { return lhs.hit.repoAlias < rhs.hit.repoAlias }
            return (lhs.hit.matchLine ?? 0) < (rhs.hit.matchLine ?? 0)
        }

        return Array(candidates.prefix(max(1, maxResults)).map(\.hit))
    }

    // MARK: Multi-Repo Task Lifecycle (Execute, Test, Diff, Writeback, Retry, Rollback)

    @discardableResult
    func createTask(
        in workspaceID: String,
        title: String,
        prompt: String = "",
        repoIDs: [String]? = nil
    ) throws -> MultiRepoTask {
        let wIdx = try workspaceIndex(workspaceID)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = trimmedTitle.isEmpty ? "联合任务" : trimmedTitle
        let selectedRepos = catalog.workspaces[wIdx].repos.filter { entry in
            guard let repoIDs, !repoIDs.isEmpty else { return true }
            return repoIDs.contains(entry.id)
        }
        let records = selectedRepos.map { repo -> RepoTaskRecord in
            let inspection = try? RepoWorkspaceGit.inspect(at: URL(fileURLWithPath: repo.identity.rootPath, isDirectory: true))
            return RepoTaskRecord(
                repoID: repo.id,
                repoAlias: repo.displayName,
                identity: repo.identity,
                branch: repo.branch,
                baseCommit: repo.baseCommit,
                owner: repo.owner,
                test: RepoTestSummary(command: repo.testCommand),
                preservedUncommittedPaths: inspection?.uncommittedPaths ?? []
            )
        }
        let task = MultiRepoTask(title: finalTitle, prompt: prompt, records: records)
        catalog.workspaces[wIdx].tasks.insert(task, at: 0)
        catalog.workspaces[wIdx].updatedAt = Date.now.timeIntervalSince1970
        try save()
        return task
    }

    /// Execute deliveries across repositories independently.
    /// If one repository fails (branch mismatch, dirty target conflict, test failure, etc.),
    /// all other repositories keep their deliveries and uncommitted edits, and overall status is "部分完成".
    @discardableResult
    func executeTask(
        in workspaceID: String,
        title: String,
        prompt: String = "",
        plans: [RepoDeliveryPlan]
    ) throws -> MultiRepoTask {
        let repoIDs = plans.map(\.repoID)
        var task = try createTask(in: workspaceID, title: title, prompt: prompt, repoIDs: repoIDs)
        let wIdx = try workspaceIndex(workspaceID)
        let tIdx = try taskIndex(task.id, in: catalog.workspaces[wIdx])

        for plan in plans {
            guard let rIdx = catalog.workspaces[wIdx].tasks[tIdx].records.firstIndex(where: { $0.repoID == plan.repoID }) else {
                continue
            }
            let repoTestCommand = plan.testCommand ?? catalog.workspaces[wIdx].repos.first(where: { $0.id == plan.repoID })?.testCommand
            applyPlanToRecord(
                &catalog.workspaces[wIdx].tasks[tIdx].records[rIdx],
                changes: plan.changes,
                testCommand: repoTestCommand,
                runTests: true,
                requireMatchingBranch: plan.requireMatchingBranch,
                allowOverwriteDirty: plan.allowOverwriteDirty
            )
        }

        catalog.workspaces[wIdx].tasks[tIdx].recomputeStatus()
        catalog.workspaces[wIdx].updatedAt = Date.now.timeIntervalSince1970
        task = catalog.workspaces[wIdx].tasks[tIdx]
        try save()
        return task
    }

    /// Run or re-run the test command for a single repository in a task without touching other repositories.
    @discardableResult
    func runRepoTest(
        in workspaceID: String,
        taskID: String,
        repoID: String,
        commandOverride: String? = nil
    ) throws -> RepoTaskRecord {
        let wIdx = try workspaceIndex(workspaceID)
        let tIdx = try taskIndex(taskID, in: catalog.workspaces[wIdx])
        let rIdx = try recordIndex(repoID, in: catalog.workspaces[wIdx].tasks[tIdx])

        var record = catalog.workspaces[wIdx].tasks[tIdx].records[rIdx]
        let repoDefault = catalog.workspaces[wIdx].repos.first(where: { $0.id == repoID })?.testCommand ?? ""
        let command = (commandOverride ?? record.test.command).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCommand = command.isEmpty ? repoDefault : command
        record.test.command = effectiveCommand

        let rootURL = URL(fileURLWithPath: record.identity.rootPath, isDirectory: true)
        let inspection = try RepoWorkspaceGit.inspect(at: rootURL)
        guard inspection.identity == record.identity else {
            throw RepoWorkspaceError.identityMismatch(
                expectedRoot: record.identity.rootPath,
                actualRoot: inspection.identity.rootPath
            )
        }

        if effectiveCommand.isEmpty {
            record.test = RepoTestSummary(status: .notRun, command: "", output: "未配置测试命令")
        } else {
            let result = RepoWorkspaceGit.runShell(effectiveCommand, in: rootURL)
            record.test = RepoTestSummary(
                status: result.exitCode == 0 ? .passed : .failed,
                command: effectiveCommand,
                exitCode: result.exitCode,
                output: result.output,
                durationMs: result.durationMs,
                ranAt: Date.now.timeIntervalSince1970
            )
            if result.exitCode != 0 {
                record.state = .failed
                record.errorMessage = "测试未通过（退出码 \(result.exitCode)）。"
            } else if record.state == .failed && !record.backups.isEmpty {
                record.state = .applied
                record.errorMessage = ""
            }
        }
        record.updatedAt = Date.now.timeIntervalSince1970
        catalog.workspaces[wIdx].tasks[tIdx].records[rIdx] = record
        catalog.workspaces[wIdx].tasks[tIdx].recomputeStatus()
        catalog.workspaces[wIdx].updatedAt = Date.now.timeIntervalSince1970
        try save()
        return record
    }

    /// Refresh real git diff summary for a single repository in a task.
    @discardableResult
    func refreshRepoDiff(
        in workspaceID: String,
        taskID: String,
        repoID: String
    ) throws -> RepoTaskRecord {
        let wIdx = try workspaceIndex(workspaceID)
        let tIdx = try taskIndex(taskID, in: catalog.workspaces[wIdx])
        let rIdx = try recordIndex(repoID, in: catalog.workspaces[wIdx].tasks[tIdx])

        var record = catalog.workspaces[wIdx].tasks[tIdx].records[rIdx]
        let rootURL = URL(fileURLWithPath: record.identity.rootPath, isDirectory: true)
        let inspection = try RepoWorkspaceGit.inspect(at: rootURL)
        guard inspection.identity == record.identity else {
            throw RepoWorkspaceError.identityMismatch(
                expectedRoot: record.identity.rootPath,
                actualRoot: inspection.identity.rootPath
            )
        }
        let scoped = record.deliveredFiles.isEmpty ? nil : record.deliveredFiles.map(\.relativePath)
        record.diff = try RepoWorkspaceGit.computeDiff(
            at: record.identity.rootPath,
            baseCommit: record.baseCommit,
            scopedPaths: scoped
        )
        let deliveredSet = Set(record.deliveredFiles.map(\.relativePath))
        record.preservedUncommittedPaths = inspection.uncommittedPaths.filter { !deliveredSet.contains($0) }
        record.updatedAt = Date.now.timeIntervalSince1970

        catalog.workspaces[wIdx].tasks[tIdx].records[rIdx] = record
        catalog.workspaces[wIdx].updatedAt = Date.now.timeIntervalSince1970
        try save()
        return record
    }

    /// Single-repo writeback ("写回"): applies delivered files for ONLY the selected repository
    /// without touching other repositories or unrelated uncommitted edits.
    @discardableResult
    func writebackRepo(
        in workspaceID: String,
        taskID: String,
        repoID: String,
        overrideChanges: [RepoFileChange]? = nil,
        requireMatchingBranch: Bool = true,
        allowOverwriteDirty: Bool = false
    ) throws -> MultiRepoTask {
        let wIdx = try workspaceIndex(workspaceID)
        let tIdx = try taskIndex(taskID, in: catalog.workspaces[wIdx])
        let rIdx = try recordIndex(repoID, in: catalog.workspaces[wIdx].tasks[tIdx])

        let existing = catalog.workspaces[wIdx].tasks[tIdx].records[rIdx]
        let changes = overrideChanges ?? existing.deliveredFiles
        applyPlanToRecord(
            &catalog.workspaces[wIdx].tasks[tIdx].records[rIdx],
            changes: changes,
            testCommand: nil,
            runTests: false,
            requireMatchingBranch: requireMatchingBranch,
            allowOverwriteDirty: allowOverwriteDirty
        )

        catalog.workspaces[wIdx].tasks[tIdx].recomputeStatus()
        catalog.workspaces[wIdx].updatedAt = Date.now.timeIntervalSince1970
        let updated = catalog.workspaces[wIdx].tasks[tIdx]
        try save()
        return updated
    }

    /// Single-repo retry ("单仓重试"): retries ONLY the selected repository while keeping all other
    /// repositories' deliveries and uncommitted edits completely intact.
    @discardableResult
    func retryRepo(
        in workspaceID: String,
        taskID: String,
        repoID: String,
        overrideChanges: [RepoFileChange]? = nil,
        overrideTestCommand: String? = nil,
        requireMatchingBranch: Bool = true,
        allowOverwriteDirty: Bool = false
    ) throws -> MultiRepoTask {
        let wIdx = try workspaceIndex(workspaceID)
        let tIdx = try taskIndex(taskID, in: catalog.workspaces[wIdx])
        let rIdx = try recordIndex(repoID, in: catalog.workspaces[wIdx].tasks[tIdx])

        let existing = catalog.workspaces[wIdx].tasks[tIdx].records[rIdx]
        let changes = overrideChanges ?? existing.deliveredFiles
        let command = overrideTestCommand ?? existing.test.command

        applyPlanToRecord(
            &catalog.workspaces[wIdx].tasks[tIdx].records[rIdx],
            changes: changes,
            testCommand: command,
            runTests: true,
            requireMatchingBranch: requireMatchingBranch,
            allowOverwriteDirty: allowOverwriteDirty
        )

        catalog.workspaces[wIdx].tasks[tIdx].recomputeStatus()
        catalog.workspaces[wIdx].updatedAt = Date.now.timeIntervalSince1970
        let updated = catalog.workspaces[wIdx].tasks[tIdx]
        try save()
        return updated
    }

    /// Single-repo rollback ("单仓撤回"): reverts ONLY this repository's delivered files using
    /// exact pre-writeback backups, preserving unrelated uncommitted edits and all other repositories.
    @discardableResult
    func rollbackRepo(
        in workspaceID: String,
        taskID: String,
        repoID: String,
        force: Bool = false
    ) throws -> MultiRepoTask {
        let wIdx = try workspaceIndex(workspaceID)
        let tIdx = try taskIndex(taskID, in: catalog.workspaces[wIdx])
        let rIdx = try recordIndex(repoID, in: catalog.workspaces[wIdx].tasks[tIdx])

        var record = catalog.workspaces[wIdx].tasks[tIdx].records[rIdx]
        guard !record.backups.isEmpty else {
            throw RepoWorkspaceError.nothingToRollback
        }

        let rootURL = URL(fileURLWithPath: record.identity.rootPath, isDirectory: true)
        let inspection = try RepoWorkspaceGit.inspect(at: rootURL)
        guard inspection.identity == record.identity else {
            throw RepoWorkspaceError.identityMismatch(
                expectedRoot: record.identity.rootPath,
                actualRoot: inspection.identity.rootPath
            )
        }

        let fm = FileManager.default

        // Verify none of the delivered files were modified locally after writeback unless forced.
        if !force {
            var diverged: [String] = []
            for backup in record.backups {
                let targetURL = try validatedTargetURL(rootPath: record.identity.rootPath, relativePath: backup.relativePath)
                if backup.deletedByDelivery {
                    if fm.fileExists(atPath: targetURL.path) {
                        diverged.append(backup.relativePath)
                    }
                } else if let currentData = try? Data(contentsOf: targetURL) {
                    if RepoWorkspaceID.sha256Hex(currentData) != backup.appliedContentHash {
                        diverged.append(backup.relativePath)
                    }
                } else {
                    diverged.append(backup.relativePath)
                }
            }
            if !diverged.isEmpty {
                throw RepoWorkspaceError.rollbackModifiedLocally(diverged.sorted())
            }
        }

        // Restore each backed-up file precisely without touching any unrelated files.
        for backup in record.backups {
            let targetURL = try validatedTargetURL(rootPath: record.identity.rootPath, relativePath: backup.relativePath)
            if backup.existedBefore {
                let data = backup.originalContentBase64.flatMap { Data(base64Encoded: $0) } ?? Data()
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: targetURL, options: .atomic)
                if let mode = backup.fileMode {
                    try? fm.setAttributes([.posixPermissions: Int(mode)], ofItemAtPath: targetURL.path)
                }
            } else {
                if fm.fileExists(atPath: targetURL.path) {
                    try fm.removeItem(at: targetURL)
                }
                pruneEmptyParents(of: targetURL, stoppingAt: rootURL)
            }
        }

        let afterInspection = try? RepoWorkspaceGit.inspect(at: rootURL)
        record.backups = []
        record.state = .reverted
        record.writebackState = "已撤回"
        record.errorMessage = ""
        record.diff = RepoDiffSummary()
        record.preservedUncommittedPaths = afterInspection?.uncommittedPaths ?? record.preservedUncommittedPaths
        record.updatedAt = Date.now.timeIntervalSince1970

        catalog.workspaces[wIdx].tasks[tIdx].records[rIdx] = record
        catalog.workspaces[wIdx].tasks[tIdx].recomputeStatus()
        catalog.workspaces[wIdx].updatedAt = Date.now.timeIntervalSince1970
        let updated = catalog.workspaces[wIdx].tasks[tIdx]
        try save()
        return updated
    }

    // MARK: Internal Execution Helpers

    private func applyPlanToRecord(
        _ record: inout RepoTaskRecord,
        changes: [RepoFileChange],
        testCommand: String?,
        runTests: Bool = true,
        requireMatchingBranch: Bool,
        allowOverwriteDirty: Bool
    ) {
        record.attemptCount += 1
        record.deliveredFiles = changes
        if let testCommand {
            record.test.command = testCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        record.errorMessage = ""
        record.updatedAt = Date.now.timeIntervalSince1970

        let rootURL = URL(fileURLWithPath: record.identity.rootPath, isDirectory: true)
        do {
            // 1. Validate repository identity (rootPath + gitDir)
            let inspection = try RepoWorkspaceGit.inspect(at: rootURL)
            guard inspection.identity == record.identity else {
                throw RepoWorkspaceError.identityMismatch(
                    expectedRoot: record.identity.rootPath,
                    actualRoot: inspection.identity.rootPath
                )
            }

            // 2. Validate branch match if required
            if requireMatchingBranch, !record.branch.isEmpty, inspection.branch != record.branch {
                record.preservedUncommittedPaths = inspection.uncommittedPaths
                throw RepoWorkspaceError.branchMismatch(expected: record.branch, actual: inspection.branch)
            }

            // 3. Validate all target paths before modifying disk
            var validatedChanges: [(change: RepoFileChange, url: URL)] = []
            for change in changes {
                let url = try validatedTargetURL(rootPath: record.identity.rootPath, relativePath: change.relativePath)
                validatedChanges.append((change, url))
            }

            // 4. Preserve existing uncommitted edits:
            //    If a target path is dirty AND was not already written by an earlier attempt of THIS record,
            //    refuse to overwrite it so user's uncommitted changes are never clobbered.
            let existingBackupsByPath = Dictionary(uniqueKeysWithValues: record.backups.map { ($0.relativePath, $0) })
            let dirtySet = Set(inspection.uncommittedPaths)
            let targetPathSet = Set(changes.map(\.relativePath))
            let unrelatedDirty = inspection.uncommittedPaths.filter { !targetPathSet.contains($0) && existingBackupsByPath[$0] == nil }
            record.preservedUncommittedPaths = unrelatedDirty

            if !allowOverwriteDirty {
                let conflicts = changes.map(\.relativePath).filter { path in
                    dirtySet.contains(path) && existingBackupsByPath[path] == nil
                }
                if !conflicts.isEmpty {
                    record.preservedUncommittedPaths = inspection.uncommittedPaths
                    throw RepoWorkspaceError.dirtyConflict(Array(Set(conflicts)).sorted())
                }
            }

            // 5. If this is a retry after a prior attempt that had written files, first clean up any
            //    old delivered path that is no longer in the new change list while preserving original backups.
            let fm = FileManager.default
            var nextBackupsByPath = existingBackupsByPath
            for (oldPath, oldBackup) in existingBackupsByPath where !targetPathSet.contains(oldPath) {
                let oldURL = try validatedTargetURL(rootPath: record.identity.rootPath, relativePath: oldPath)
                if oldBackup.existedBefore {
                    let data = oldBackup.originalContentBase64.flatMap { Data(base64Encoded: $0) } ?? Data()
                    try fm.createDirectory(at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: oldURL, options: .atomic)
                    if let mode = oldBackup.fileMode {
                        try? fm.setAttributes([.posixPermissions: Int(mode)], ofItemAtPath: oldURL.path)
                    }
                } else if fm.fileExists(atPath: oldURL.path) {
                    try fm.removeItem(at: oldURL)
                    pruneEmptyParents(of: oldURL, stoppingAt: rootURL)
                }
                nextBackupsByPath.removeValue(forKey: oldPath)
            }

            // 6. Capture original backup (if not already captured from attempt 1) and write/delete files
            for (change, url) in validatedChanges {
                var backup: RepoBackupEntry
                if let prior = nextBackupsByPath[change.relativePath] {
                    backup = prior
                } else {
                    let existed = fm.fileExists(atPath: url.path)
                    let originalData = existed ? (try? Data(contentsOf: url)) : nil
                    let attrs = existed ? (try? fm.attributesOfItem(atPath: url.path)) : nil
                    let mode = (attrs?[.posixPermissions] as? NSNumber)?.uint16Value
                    backup = RepoBackupEntry(
                        relativePath: change.relativePath,
                        existedBefore: existed,
                        originalContentBase64: originalData?.base64EncodedString(),
                        appliedContentHash: "",
                        deletedByDelivery: false,
                        fileMode: mode
                    )
                }

                switch change.kind {
                case .write:
                    let data = Data((change.content ?? "").utf8)
                    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: url, options: .atomic)
                    if let executable = change.executable {
                        let currentMode = ((try? fm.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.uint16Value ?? 0o644
                        let updatedMode = executable ? (currentMode | 0o111) : (currentMode & ~0o111)
                        try? fm.setAttributes([.posixPermissions: Int(updatedMode)], ofItemAtPath: url.path)
                    }
                    backup.appliedContentHash = RepoWorkspaceID.sha256Hex(data)
                    backup.deletedByDelivery = false
                case .delete:
                    if fm.fileExists(atPath: url.path) {
                        try fm.removeItem(at: url)
                        pruneEmptyParents(of: url, stoppingAt: rootURL)
                    }
                    backup.appliedContentHash = ""
                    backup.deletedByDelivery = true
                }
                nextBackupsByPath[change.relativePath] = backup
            }

            record.backups = nextBackupsByPath.values.sorted { $0.relativePath < $1.relativePath }
            record.writebackState = changes.isEmpty ? "无文件变更" : "已写回"

            // 7. Compute scoped diff for this repository
            let scopedPaths = changes.isEmpty ? nil : changes.map(\.relativePath)
            record.diff = (try? RepoWorkspaceGit.computeDiff(
                at: record.identity.rootPath,
                baseCommit: record.baseCommit,
                scopedPaths: scopedPaths
            )) ?? RepoDiffSummary()

            // 8. Run per-repo test command if requested and configured
            let cmd = record.test.command.trimmingCharacters(in: .whitespacesAndNewlines)
            if runTests, !cmd.isEmpty {
                let result = RepoWorkspaceGit.runShell(cmd, in: rootURL)
                record.test = RepoTestSummary(
                    status: result.exitCode == 0 ? .passed : .failed,
                    command: cmd,
                    exitCode: result.exitCode,
                    output: result.output,
                    durationMs: result.durationMs,
                    ranAt: Date.now.timeIntervalSince1970
                )
                if result.exitCode != 0 {
                    record.state = .failed
                    record.errorMessage = "测试未通过（退出码 \(result.exitCode)）。"
                    return
                }
            } else if runTests {
                record.test = RepoTestSummary(status: .notRun, command: "")
            }

            record.state = .applied
            record.errorMessage = ""
        } catch {
            record.state = .failed
            if record.backups.isEmpty {
                record.writebackState = "写回失败"
            }
            record.errorMessage = error.localizedDescription
        }
    }

    // MARK: Index & Path Helpers

    private func workspaceIndex(_ id: String) throws -> Int {
        guard let idx = catalog.workspaces.firstIndex(where: { $0.id == id }) else {
            throw RepoWorkspaceError.workspaceNotFound(id)
        }
        return idx
    }

    private func repoIndex(_ repoID: String, in workspace: RepoWorkspace) throws -> Int {
        guard let idx = workspace.repos.firstIndex(where: { $0.id == repoID }) else {
            throw RepoWorkspaceError.repoNotFound(repoID)
        }
        return idx
    }

    private func taskIndex(_ taskID: String, in workspace: RepoWorkspace) throws -> Int {
        guard let idx = workspace.tasks.firstIndex(where: { $0.id == taskID }) else {
            throw RepoWorkspaceError.taskNotFound(taskID)
        }
        return idx
    }

    private func recordIndex(_ repoID: String, in task: MultiRepoTask) throws -> Int {
        guard let idx = task.records.firstIndex(where: { $0.repoID == repoID }) else {
            throw RepoWorkspaceError.repoNotFound(repoID)
        }
        return idx
    }

    private func makeUniqueAlias(preferred: String?, rootPath: String, existing: [WorkspaceRepoEntry]) -> String {
        let taken = Set(existing.map { $0.displayName.lowercased() })
        let baseName: String
        if let preferred, !preferred.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            baseName = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            let folder = (rootPath as NSString).lastPathComponent
            if !taken.contains(folder.lowercased()) {
                return folder
            }
            let parent = ((rootPath as NSString).deletingLastPathComponent as NSString).lastPathComponent
            if !parent.isEmpty {
                let combined = "\(parent)/\(folder)"
                if !taken.contains(combined.lowercased()) { return combined }
            }
            baseName = folder
        }
        if !taken.contains(baseName.lowercased()) { return baseName }
        var suffix = 2
        while taken.contains("\(baseName)-\(suffix)".lowercased()) { suffix += 1 }
        return "\(baseName)-\(suffix)"
    }

    private func validatedTargetURL(rootPath: String, relativePath: String) throws -> URL {
        let normalized = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              !normalized.hasPrefix("/"),
              !normalized.utf8.contains(0)
        else {
            throw RepoWorkspaceError.invalidRelativePath(relativePath)
        }
        let components = normalized.split(separator: "/").map(String.init)
        guard !components.isEmpty,
              !components.contains(".."),
              !components.contains("."),
              components.first != ".git"
        else {
            throw RepoWorkspaceError.invalidRelativePath(relativePath)
        }
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
        let candidate = rootURL.appendingPathComponent(normalized).standardizedFileURL
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard candidate.path.hasPrefix(rootPrefix) else {
            throw RepoWorkspaceError.invalidRelativePath(relativePath)
        }
        return candidate
    }

    private func pruneEmptyParents(of fileURL: URL, stoppingAt rootURL: URL) {
        let fm = FileManager.default
        let rootPath = rootURL.standardizedFileURL.path
        var dir = fileURL.deletingLastPathComponent().standardizedFileURL
        while dir.path.count > rootPath.count && dir.path.hasPrefix(rootPath + "/") {
            let contents = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            guard contents.isEmpty else { break }
            try? fm.removeItem(at: dir)
            dir = dir.deletingLastPathComponent().standardizedFileURL
        }
    }

    private func parseSearchQuery(_ raw: String) -> (term: String, line: Int?) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var line: Int?
        if let sep = text.lastIndex(where: { $0 == ":" || $0 == "：" }) {
            let suffix = text[text.index(after: sep)...].trimmingCharacters(in: .whitespaces)
            if let num = Int(suffix) {
                line = max(1, num)
                text.removeSubrange(sep...)
            }
        }
        if text.hasPrefix("./") { text.removeFirst(2) }
        return (text.trimmingCharacters(in: .whitespaces).lowercased(), line)
    }

    private func collectFiles(in rootURL: URL) -> [String] {
        let fm = FileManager.default
        var results: [String] = []
        var stack: [String] = [""]
        while let prefix = stack.popLast() {
            let dirURL = prefix.isEmpty ? rootURL : rootURL.appendingPathComponent(prefix, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: []
            ) else { continue }
            for item in items {
                let name = item.lastPathComponent
                let folded = name.lowercased()
                guard !name.isEmpty, name != ".", name != ".." else { continue }
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { continue }
                let rel = prefix.isEmpty ? name : "\(prefix)/\(name)"
                if values?.isDirectory == true {
                    if Self.excludedDirectories.contains(name) || Self.excludedDirectories.contains(folded) { continue }
                    if name.hasPrefix(".") { continue }
                    stack.append(rel)
                } else if values?.isRegularFile == true {
                    if Self.privateFileNames.contains(folded) { continue }
                    let ext = item.pathExtension.lowercased()
                    if Self.privateExtensions.contains(ext) { continue }
                    results.append(rel)
                }
            }
        }
        return results.sorted()
    }

    private func findContentMatches(at url: URL, needle: String, limitPerFile: Int) -> [(line: Int, snippet: String)] {
        guard !needle.isEmpty,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.intValue <= 512 * 1024,
              let data = try? Data(contentsOf: url),
              !data.prefix(4096).contains(0),
              let text = String(data: data, encoding: .utf8)
        else { return [] }

        var hits: [(Int, String)] = []
        let lines = text.components(separatedBy: .newlines)
        for (idx, line) in lines.enumerated() {
            if line.localizedCaseInsensitiveContains(needle) {
                hits.append((idx + 1, line.trimmingCharacters(in: .whitespaces)))
                if hits.count >= limitPerFile { break }
            }
        }
        return hits
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
