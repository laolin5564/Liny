# 多仓库联合工作区（Mac 端 · 本地多仓）

本文档说明 W6 多仓库联合工作区在 macOS 客户端的第一步实现（本地多仓），覆盖模型、仓库身份、跨仓搜索、任务汇总与单仓恢复机制。

## 适用范围与兼容约定

- **适用范围**：本机多个本地 Git 仓库（例如前端、服务端、共享库）的联合编排与追踪。远程仓库与 SSH 多主机联合留待结合 W5 扩展。
- **旧资料兼容**：联合工作区持久化独立保存在 `<MINICODE_HOME>/RepoWorkspaces.json`（默认 `~/Library/Application Support/MiniCode/RepoWorkspaces.json`），不改写现有 `Library.json` 结构。旧资料没有该文件或项目未归属任何联合工作区时，`RepoWorkspaceStore.openResolution(forProjectPath:)` 返回 `.singleRepo`，沿用原有单仓打开流程。

## 客户端入口

- 菜单栏 **工作区 → 多仓库联合工作区…**（`⌥⌘G`）
- 顶栏右侧 **工作区工具** 菜单 → **多仓库联合工作区…**
- 顶栏左侧 **项目菜单** → **联合工作区…**
- 顶栏 **分屏工作区** 菜单 → **联合工作区…**

在联合工作区面板中，点击任意仓库的「单仓打开」会切换回常规单仓项目；在跨仓搜索结果中点击「编辑」会直接通过 `.linyOpenEditor` 在内置代码编辑器打开对应文件及行号。

## 数据结构（`Client/RepoWorkspace.swift`）

| 类型 | 用途 | 关键字段 |
| --- | --- | --- |
| `RepoIdentity` | 仓库唯一身份 | `rootPath`（`realpath` 规范化根路径）、`gitDir`（规范化 Git 目录路径） |
| `WorkspaceRepoEntry` | 工作区内的单个仓库登记 | `id`、`alias`、`identity`、`branch`、`baseCommit`、`owner`、`testCommand` |
| `RepoWorkspace` | 命名的联合工作区 | `id`、`name`、`repos`、`tasks`、`createdAt`、`updatedAt` |
| `MultiRepoTask` | 跨仓任务汇总 | `id`、`title`、`prompt`、`records`、`status`（含「部分完成」） |
| `RepoTaskRecord` | 单仓交付与核验状态 | `state`、`test`、`diff`、`writebackState`、`attemptCount`、`preservedUncommittedPaths`、`backups`、`deliveredFiles` |
| `CrossRepoSearchHit` | 跨仓搜索命中项 | `repoID`、`repoAlias`、`repoIdentity`、`repoBranch`、`repoOwner`、`relativePath`、`absolutePath`、`hasDuplicateName`、`matchLine`、`snippet` |

## 仓库身份规则

- 仓库加入前通过隔离 Git 环境变量的 `git rev-parse --show-toplevel` 与 `git rev-parse --git-dir` 解析，再经 `realpath` 规范化为 `(rootPath, gitDir)`。
- **不依赖相同分支名关联**：两个本地仓库即使处于相同分支（如都为 `feat/w6`）或同级目录同名（如 `front/app` 与 `back/app`），仍视为不同仓库，且自动为别名消歧。
- **软链接与子目录去重**：通过符号链接或仓库内子目录重复加入同一仓库时，规范化后命中相同 `RepoIdentity` 并阻止重复登记。
- **Git 工作树独立**：同一主仓拆出的 linked worktree 拥有不同的 `rootPath` 和 `.git/worktrees/<name>` 目录，可作为独立仓库成员加入。

## 跨仓搜索

- 支持按文件名/路径或按文件内容跨仓搜索，支持 `:行号` 后缀与按仓筛选。
- 当多个仓库命中同名文件或相同相对路径（如前后端均存在 `src/config.ts`、`README.md`）时，每条结果标记 `hasDuplicateName = true`，界面显示「同名文件」徽标并附带仓库别名、分支、负责人与规范化根路径；结果 ID 包含 `repoIdentity.stableKey + relativePath`，不会互相覆盖。

## 任务汇总、部分完成与单仓操作

- **逐仓展示**：任务汇总为每个仓库独立展示 **测试**（通过/失败/未运行及退出码、日志）、**差异**（变更文件数、`+`/`-` 行数与统一补丁）、**写回**状态及 **撤回** 能力。
- **单仓失败与「部分完成」**：
  - 写回前校验 `RepoIdentity`、目标分支一致性与目标路径是否含未提交改动；
  - 单仓失败（分支不匹配、目标文件存在本地未提交改动、测试失败等）仅影响该仓，其余仓的交付与所有仓库各自的未提交改动全部保留，任务整体状态聚合为 `partialCompleted`（显示 **「部分完成」**）。
- **单仓重试**：只重试目标仓库（可复用原交付或替换新交付与测试命令），不重跑其他已成功的仓库；若首次尝试已写入文件，重试会保留最初写回前的原始备份。
- **单仓撤回**：仅依据目标仓库的精确写回前备份（`RepoBackupEntry`）恢复被本次任务修改或新增的文件，绝不执行全局 `git reset`/`git checkout -- .`，不碰无关未提交文件，也不影响其他仓库。若文件在写回后又有新的本地编辑，默认拒绝静默覆盖并提示冲突路径。

## 验证命令

```bash
tools/check.sh RepoWorkspaceTests typecheck-Client PaneLayoutTests
```
