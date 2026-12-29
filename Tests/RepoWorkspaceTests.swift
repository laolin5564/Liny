import Darwin
import Foundation

@main enum RepoWorkspaceTests {
    static func main() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("liny-repo-ws-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        try testLegacySingleRepoFallback(in: temp)
        try testIdentitySameBranchAndPersistence(in: temp)
        try testCrossRepoSearchSameNameFiles(in: temp)
        try testPartialFailureRetryAndRollback(in: temp)
        print("RepoWorkspaceTests passed")
    }

    // MARK: - Helpers

    @discardableResult
    private static func makeGitRepo(
        at url: URL,
        branch: String = "main",
        files: [String: String]
    ) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try RepoWorkspaceGit.runGit(url, ["init", "-b", branch])
        for (rel, content) in files {
            let fileURL = url.appendingPathComponent(rel)
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: fileURL)
        }
        try RepoWorkspaceGit.runGit(url, ["add", "."])
        try RepoWorkspaceGit.runGit(url, [
            "-c", "user.name=Test",
            "-c", "user.email=test@example.org",
            "-c", "commit.gpgsign=false",
            "commit", "-m", "initial",
        ])
        return try RepoWorkspaceGit.runGit(url, ["rev-parse", "HEAD"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func writeText(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private static func readText(_ url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    private static func expectText(_ url: URL, _ expected: String, line: UInt = #line) throws {
        let actual = try readText(url)
        precondition(actual == expected, "第 \(line) 行：期望 \(expected.debugDescription)，实际 \(actual.debugDescription)")
    }

    // MARK: - Test 1: Legacy Single-Repo Fallback

    private static func testLegacySingleRepoFallback(in root: URL) throws {
        let storeURL = root.appendingPathComponent("legacy/RepoWorkspaces.json")
        let singleRepo = root.appendingPathComponent("legacy-single", isDirectory: true)
        try makeGitRepo(at: singleRepo, branch: "main", files: ["README.md": "single\n"])

        // 1. Missing store file -> empty catalog, opens as single repo.
        let store = RepoWorkspaceStore(storeURL: storeURL)
        precondition(store.catalog.workspaces.isEmpty)
        precondition(store.openResolution(forProjectPath: singleRepo.path) == .singleRepo(path: singleRepo.path))

        // 2. Non-git directory also falls back cleanly to single repo.
        let plainDir = root.appendingPathComponent("plain-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
        precondition(store.openResolution(forProjectPath: plainDir.path) == .singleRepo(path: plainDir.path))

        // 3. Minimal legacy JSON without newer fields (tasks/owner/testCommand/version) decodes cleanly.
        let identity = try RepoWorkspaceGit.resolveIdentity(at: singleRepo)
        let minimalJSON = """
        {
          "workspaces": [
            {
              "name": "旧版工作区",
              "repos": [
                {
                  "identity": {
                    "rootPath": "\(identity.rootPath)",
                    "gitDir": "\(identity.gitDir)"
                  }
                }
              ]
            }
          ]
        }
        """
        try writeText(minimalJSON, to: storeURL)
        let loaded = RepoWorkspaceStore(storeURL: storeURL)
        precondition(loaded.catalog.workspaces.count == 1)
        precondition(loaded.catalog.workspaces[0].name == "旧版工作区")
        precondition(loaded.catalog.workspaces[0].repos.count == 1)
        precondition(loaded.catalog.workspaces[0].tasks.isEmpty)
        if case .workspace(_, let wsName, _) = loaded.openResolution(forProjectPath: singleRepo.path) {
            precondition(wsName == "旧版工作区")
        } else {
            preconditionFailure("Expected matching repo to resolve to workspace")
        }
    }

    // MARK: - Test 2: Repo Identity (Root + GitDir), Same Branch & Persistence

    private static func testIdentitySameBranchAndPersistence(in root: URL) throws {
        let area = root.appendingPathComponent("identity-case", isDirectory: true)
        let frontRepo = area.appendingPathComponent("front/app", isDirectory: true)
        let backRepo = area.appendingPathComponent("back/app", isDirectory: true)

        // Both repositories share the EXACT same branch name ("feat/w6") and folder basename ("app").
        let frontHead = try makeGitRepo(at: frontRepo, branch: "feat/w6", files: [
            "src/index.ts": "export const side = 'front';\n",
        ])
        let backHead = try makeGitRepo(at: backRepo, branch: "feat/w6", files: [
            "src/index.ts": "export const side = 'back';\n",
        ])
        precondition(frontHead != backHead)

        let storeURL = area.appendingPathComponent("store/RepoWorkspaces.json")
        let store = RepoWorkspaceStore(storeURL: storeURL)
        let ws = try store.createWorkspace(name: "全栈联合工作区")

        let fe = try store.addRepository(
            to: ws.id,
            directory: frontRepo,
            owner: "前端/Gemini",
            testCommand: "true"
        )
        let be = try store.addRepository(
            to: ws.id,
            directory: backRepo,
            owner: "后端/Claude",
            testCommand: "true"
        )

        // Distinct identities despite identical branch name and folder basename.
        precondition(fe.identity != be.identity)
        precondition(fe.identity.rootPath != be.identity.rootPath)
        precondition(fe.identity.gitDir != be.identity.gitDir)
        precondition(fe.branch == "feat/w6" && be.branch == "feat/w6")
        precondition(fe.baseCommit == frontHead && be.baseCommit == backHead)
        precondition(fe.owner == "前端/Gemini" && be.owner == "后端/Claude")
        precondition(fe.displayName != be.displayName)

        // Symlink and subdirectory to frontRepo must resolve to the exact same RepoIdentity and be deduplicated.
        let symlinkURL = area.appendingPathComponent("front-link")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: frontRepo)
        let subdirURL = frontRepo.appendingPathComponent("src", isDirectory: true)

        do {
            _ = try store.addRepository(to: ws.id, directory: symlinkURL)
            preconditionFailure("Symlink duplicate should have been rejected")
        } catch RepoWorkspaceError.duplicateRepository {
            // Expected
        }
        do {
            _ = try store.addRepository(to: ws.id, directory: subdirURL)
            preconditionFailure("Subdirectory duplicate should have been rejected")
        } catch RepoWorkspaceError.duplicateRepository {
            // Expected
        }

        // Resolving openResolution via symlink still finds the workspace and repo.
        precondition(
            store.openResolution(forProjectPath: symlinkURL.path)
                == .workspace(workspaceID: ws.id, workspaceName: "全栈联合工作区", repoID: fe.id)
        )

        // A git worktree of frontRepo has a distinct (rootPath, gitDir) and can be added separately.
        let worktreeURL = area.appendingPathComponent("front-wt", isDirectory: true)
        try RepoWorkspaceGit.runGit(frontRepo, ["worktree", "add", "-b", "feat/wt", worktreeURL.path, "HEAD"])
        let wtEntry = try store.addRepository(to: ws.id, directory: worktreeURL, alias: "front-wt", owner: "联调")
        precondition(wtEntry.identity != fe.identity)
        precondition(wtEntry.identity.gitDir != fe.identity.gitDir)
        precondition(wtEntry.branch == "feat/wt")

        // External GIT_DIR / GIT_WORK_TREE environment variables must not hijack identity resolution.
        setenv("GIT_DIR", backRepo.appendingPathComponent(".git").path, 1)
        setenv("GIT_WORK_TREE", backRepo.path, 1)
        defer {
            unsetenv("GIT_DIR")
            unsetenv("GIT_WORK_TREE")
        }
        let isolated = try RepoWorkspaceGit.resolveIdentity(at: frontRepo)
        precondition(isolated == fe.identity)

        // Reload from disk and verify persistence.
        let reloaded = RepoWorkspaceStore(storeURL: storeURL)
        precondition(reloaded.catalog.workspaces.count == 1)
        let saved = reloaded.catalog.workspaces[0]
        precondition(saved.id == ws.id && saved.name == "全栈联合工作区")
        precondition(saved.repos.count == 3)
        precondition(saved.repos[0].identity == fe.identity && saved.repos[0].owner == "前端/Gemini")
        precondition(saved.repos[1].identity == be.identity && saved.repos[1].owner == "后端/Claude")
    }

    // MARK: - Test 3: Cross-Repo Search Distinguishes Same-Name Frontend/Backend Files

    private static func testCrossRepoSearchSameNameFiles(in root: URL) throws {
        let area = root.appendingPathComponent("search-case", isDirectory: true)
        let frontend = area.appendingPathComponent("frontend", isDirectory: true)
        let backend = area.appendingPathComponent("backend", isDirectory: true)

        try makeGitRepo(at: frontend, branch: "feat/order", files: [
            "src/config.ts": "export const API_URL = '/api/v1';\nexport const TIMEOUT = 5000;\n",
            "src/OrderPage.tsx": "export function OrderPage() { return 'order'; }\n",
            "README.md": "# Frontend Docs\n",
        ])
        try makeGitRepo(at: backend, branch: "feat/order", files: [
            "src/config.ts": "export const DB_HOST = '127.0.0.1';\nexport const TIMEOUT = 3000;\n",
            "src/OrderService.ts": "export function createOrder() { return true; }\n",
            "README.md": "# Backend Docs\n",
        ])

        let store = RepoWorkspaceStore(storeURL: area.appendingPathComponent("RepoWorkspaces.json"))
        let ws = try store.createWorkspace(name: "订单联合工作区")
        let fe = try store.addRepository(to: ws.id, directory: frontend, alias: "frontend", owner: "前端")
        let be = try store.addRepository(to: ws.id, directory: backend, alias: "backend", owner: "后端")

        // 1. Filename search matches both repos' src/config.ts and tags both as duplicate names.
        let configHits = try store.searchFiles(in: ws.id, query: "config.ts")
        precondition(configHits.count == 2)
        precondition(configHits.allSatisfy { $0.relativePath == "src/config.ts" && $0.hasDuplicateName })
        precondition(Set(configHits.map(\.repoAlias)) == ["frontend", "backend"])
        precondition(Set(configHits.map(\.repoIdentity)) == [fe.identity, be.identity])
        precondition(Set(configHits.map(\.qualifiedPath)) == ["[frontend] src/config.ts", "[backend] src/config.ts"])
        precondition(Set(configHits.map(\.id)).count == 2)

        // 2. Repo-qualified query narrows cleanly to frontend only.
        let feOnly = try store.searchFiles(in: ws.id, query: "frontend config.ts")
        precondition(feOnly.count == 1 && feOnly[0].repoID == fe.id && feOnly[0].repoOwner == "前端")

        // 3. Explicit repo filter narrows to backend only.
        let beOnly = try store.searchFiles(in: ws.id, query: "README.md", repoIDs: [be.id])
        precondition(beOnly.count == 1 && beOnly[0].repoID == be.id && beOnly[0].qualifiedPath == "[backend] README.md")

        // 4. Content search distinguishes same-name files with line numbers and snippets.
        let sharedContent = try store.searchFiles(in: ws.id, query: "TIMEOUT", includeContent: true)
        precondition(sharedContent.count == 2)
        precondition(sharedContent.allSatisfy { $0.hasDuplicateName && $0.matchLine == 2 })
        let feSnippet = sharedContent.first { $0.repoID == fe.id }?.snippet ?? ""
        let beSnippet = sharedContent.first { $0.repoID == be.id }?.snippet ?? ""
        precondition(feSnippet.contains("5000") && beSnippet.contains("3000"))

        let dbHits = try store.searchFiles(in: ws.id, query: "DB_HOST", includeContent: true)
        precondition(dbHits.count == 1 && dbHits[0].repoID == be.id && dbHits[0].matchLine == 1)
    }

    // MARK: - Test 4: Single-Repo Failure, Partial Completion, Preserved Uncommitted Edits, Retry & Rollback

    private static func testPartialFailureRetryAndRollback(in root: URL) throws {
        let area = root.appendingPathComponent("task-case", isDirectory: true)
        let frontend = area.appendingPathComponent("frontend", isDirectory: true)
        let backend = area.appendingPathComponent("backend", isDirectory: true)

        try makeGitRepo(at: frontend, branch: "feat/pay", files: [
            "README.md": "fe-base\n",
            "src/ui.ts": "export const ui = 'v1';\n",
            "src/feature.ts": "export const feature = 'v1';\n",
        ])
        try makeGitRepo(at: backend, branch: "feat/pay", files: [
            "README.md": "be-base\n",
            "src/server.ts": "export const server = 'v1';\n",
            "src/handler.ts": "export const handler = 'v1';\n",
        ])

        // Pre-existing uncommitted edits in BOTH repositories that MUST survive failure, retry, and rollback.
        let feWipFile = frontend.appendingPathComponent("local-fe-wip.txt")
        let feReadme = frontend.appendingPathComponent("README.md")
        let beWipFile = backend.appendingPathComponent("local-be-wip.txt")
        try writeText("frontend-uncommitted-wip\n", to: feWipFile)
        try writeText("fe-base\nlocal-readme-note\n", to: feReadme)
        try writeText("backend-uncommitted-wip\n", to: beWipFile)

        let storeURL = area.appendingPathComponent("RepoWorkspaces.json")
        let store = RepoWorkspaceStore(storeURL: storeURL)
        let ws = try store.createWorkspace(name: "支付联调")
        let fe = try store.addRepository(
            to: ws.id,
            directory: frontend,
            alias: "frontend",
            owner: "前端",
            testCommand: "grep -q \"v2\" src/ui.ts"
        )
        let be = try store.addRepository(
            to: ws.id,
            directory: backend,
            alias: "backend",
            owner: "后端",
            testCommand: "grep -q \"v2\" src/server.ts"
        )

        // --- Scenario A: Dirty target conflict in backend fails ONLY backend -> "部分完成" ---
        let beServerURL = backend.appendingPathComponent("src/server.ts")
        try writeText("export const server = 'local-dirty-edit';\n", to: beServerURL)

        let taskA = try store.executeTask(
            in: ws.id,
            title: "支付接口升级",
            prompt: "前后端同步升级至 v2",
            plans: [
                RepoDeliveryPlan(
                    repoID: fe.id,
                    changes: [
                        .write("src/ui.ts", content: "export const ui = 'v2';\n"),
                        .write("src/badge.ts", content: "export const badge = true;\n"),
                    ]
                ),
                RepoDeliveryPlan(
                    repoID: be.id,
                    changes: [
                        .write("src/server.ts", content: "export const server = 'v2';\n"),
                    ]
                ),
            ]
        )

        precondition(taskA.status == .partialCompleted && taskA.status.title == "部分完成")
        let feRecA = taskA.records.first { $0.repoID == fe.id }!
        let beRecA = taskA.records.first { $0.repoID == be.id }!

        // Frontend succeeded, diff & passed test recorded, uncommitted edits preserved.
        precondition(feRecA.state == .applied && feRecA.writebackState == "已写回")
        precondition(feRecA.test.status == .passed && feRecA.test.exitCode == 0)
        precondition(feRecA.diff.files.count == 2 && feRecA.diff.totalPlus >= 2)
        precondition(feRecA.attemptCount == 1)
        precondition(feRecA.preservedUncommittedPaths.contains("local-fe-wip.txt"))
        precondition(feRecA.preservedUncommittedPaths.contains("README.md"))
        try expectText(frontend.appendingPathComponent("src/ui.ts"), "export const ui = 'v2';\n")
        try expectText(frontend.appendingPathComponent("src/badge.ts"), "export const badge = true;\n")
        try expectText(feWipFile, "frontend-uncommitted-wip\n")
        try expectText(feReadme, "fe-base\nlocal-readme-note\n")

        // Backend failed cleanly without overwriting dirty target or unrelated WIP file.
        precondition(beRecA.state == .failed && beRecA.writebackState == "写回失败")
        precondition(beRecA.errorMessage.contains("未提交改动"))
        precondition(beRecA.attemptCount == 1)
        try expectText(beServerURL, "export const server = 'local-dirty-edit';\n")
        try expectText(beWipFile, "backend-uncommitted-wip\n")

        // --- Single-repo retry ("单仓重试") on backend after clearing conflict ---
        try RepoWorkspaceGit.runGit(backend, ["checkout", "--", "src/server.ts"])
        let taskARetried = try store.retryRepo(in: ws.id, taskID: taskA.id, repoID: be.id)
        precondition(taskARetried.status == .completed && taskARetried.status.title == "已完成")
        let feAfterRetry = taskARetried.records.first { $0.repoID == fe.id }!
        let beAfterRetry = taskARetried.records.first { $0.repoID == be.id }!
        precondition(feAfterRetry.attemptCount == 1) // Frontend was NOT re-executed
        precondition(beAfterRetry.attemptCount == 2 && beAfterRetry.state == .applied && beAfterRetry.test.status == .passed)
        try expectText(beServerURL, "export const server = 'v2';\n")
        try expectText(beWipFile, "backend-uncommitted-wip\n")
        try expectText(feWipFile, "frontend-uncommitted-wip\n")

        // --- Scenario B: Test failure -> "部分完成" -> retry with fix -> single-repo rollback ---
        let taskB = try store.executeTask(
            in: ws.id,
            title: "回调处理重构",
            plans: [
                RepoDeliveryPlan(
                    repoID: fe.id,
                    changes: [.write("src/feature.ts", content: "export const feature = 'ready';\n")],
                    testCommand: "grep -q \"ready\" src/feature.ts"
                ),
                RepoDeliveryPlan(
                    repoID: be.id,
                    changes: [
                        .write("src/handler.ts", content: "export const handler = 'broken';\n"),
                        .write("src/helper.ts", content: "export const helper = 1;\n"),
                    ],
                    testCommand: "grep -q \"fixed\" src/handler.ts"
                ),
            ]
        )

        precondition(taskB.status == .partialCompleted && taskB.status.title == "部分完成")
        let beRecB = taskB.records.first { $0.repoID == be.id }!
        precondition(beRecB.state == .failed && beRecB.test.status == .failed && beRecB.test.exitCode != 0)
        precondition(beRecB.canRollback)

        // Retry backend ONLY with fixed code; original pre-task backup ("v1") must be kept.
        let taskBRetried = try store.retryRepo(
            in: ws.id,
            taskID: taskB.id,
            repoID: be.id,
            overrideChanges: [
                .write("src/handler.ts", content: "export const handler = 'fixed';\n"),
                .write("src/helper.ts", content: "export const helper = 2;\n"),
            ]
        )
        precondition(taskBRetried.status == .completed)
        try expectText(backend.appendingPathComponent("src/handler.ts"), "export const handler = 'fixed';\n")

        // Rollback safety guard: local edit on top of delivered file must block silent overwrite.
        let beHandlerURL = backend.appendingPathComponent("src/handler.ts")
        try writeText("export const handler = 'manual-after-delivery';\n", to: beHandlerURL)
        do {
            _ = try store.rollbackRepo(in: ws.id, taskID: taskB.id, repoID: be.id)
            preconditionFailure("Rollback should refuse to overwrite newer local edits")
        } catch RepoWorkspaceError.rollbackModifiedLocally(let paths) {
            precondition(paths == ["src/handler.ts"])
        }
        try expectText(beHandlerURL, "export const handler = 'manual-after-delivery';\n")

        // Restore delivered bytes and execute single-repo rollback ("单仓撤回") on backend ONLY.
        try writeText("export const handler = 'fixed';\n", to: beHandlerURL)
        let taskBRolledBack = try store.rollbackRepo(in: ws.id, taskID: taskB.id, repoID: be.id)
        precondition(taskBRolledBack.status == .partialCompleted && taskBRolledBack.status.title == "部分完成")
        let beRolled = taskBRolledBack.records.first { $0.repoID == be.id }!
        let feKept = taskBRolledBack.records.first { $0.repoID == fe.id }!
        precondition(beRolled.state == .reverted && beRolled.writebackState == "已撤回")
        precondition(feKept.state == .applied)

        // Backend restored to exact pre-task v1, new helper.ts removed, unrelated WIP file intact, frontend delivery intact.
        try expectText(beHandlerURL, "export const handler = 'v1';\n")
        precondition(!FileManager.default.fileExists(atPath: backend.appendingPathComponent("src/helper.ts").path))
        try expectText(beWipFile, "backend-uncommitted-wip\n")
        try expectText(frontend.appendingPathComponent("src/feature.ts"), "export const feature = 'ready';\n")
        try expectText(feWipFile, "frontend-uncommitted-wip\n")

        // Branch mismatch guard: switching backend branch blocks writeback on backend without harming frontend.
        try RepoWorkspaceGit.runGit(backend, ["checkout", "-b", "wrong-branch"])
        let taskBWrongBranch = try store.writebackRepo(in: ws.id, taskID: taskB.id, repoID: be.id)
        let beMismatch = taskBWrongBranch.records.first { $0.repoID == be.id }!
        precondition(beMismatch.state == .failed && beMismatch.errorMessage.contains("wrong-branch"))
        try expectText(beHandlerURL, "export const handler = 'v1';\n")
        try RepoWorkspaceGit.runGit(backend, ["checkout", "feat/pay"])

        // Standalone writeback re-applies backend, then rolling back both repos marks task as reverted.
        let taskBReapplied = try store.writebackRepo(in: ws.id, taskID: taskB.id, repoID: be.id)
        precondition(taskBReapplied.status == .completed)
        _ = try store.rollbackRepo(in: ws.id, taskID: taskB.id, repoID: be.id)
        let taskBAllReverted = try store.rollbackRepo(in: ws.id, taskID: taskB.id, repoID: fe.id)
        precondition(taskBAllReverted.status == .reverted && taskBAllReverted.status.title == "已撤回")
        try expectText(frontend.appendingPathComponent("src/feature.ts"), "export const feature = 'v1';\n")
        try expectText(feWipFile, "frontend-uncommitted-wip\n")
        try expectText(feReadme, "fe-base\nlocal-readme-note\n")
        try expectText(beWipFile, "backend-uncommitted-wip\n")
    }
}
