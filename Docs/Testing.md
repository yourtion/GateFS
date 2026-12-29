# GateFS 测试与验证记录

本文件对应 PRD（[Docs/PRD-v0.3.md](PRD-v0.3.md)）PR7 的完成标准："恢复记录、权限边界和未支持项有据可查"。这里只记录可复现的证据；没有做过的验证一律写"未验证"，不写成已支持或已通过。

本机基准环境（2026-12-29）：macOS 27.3.1（Build 26C91），Xcode 27.3（Build 27C47），Swift 6.4.4（swiftlang-6.4.4.3.6 clang-2100.5.3.3），arm64，APFS（卷名 Macintosh HD）。

## 1. 测试层次

| 层次 | 命令 | 覆盖内容 | 本机结果 |
|---|---|---|---|
| 单元 · Core | `swift test`（`Tests/GateFSCoreTests`） | 清单与清单差异、恢复计划、文本差异（含密钥脱敏）、手工时钟、变更跟踪状态机、单元规划、错误退出码 | 56 个 `@Test` 通过 |
| 单元 · Store | `swift test`（`Tests/GateFSStoreTests`） | SQLite 封装与事务、状态库（规则/单元/清单/变更/锁/事件）、内容库与文件权限 | 25 个 `@Test` 通过 |
| 单元 · Local | `swift test`（`Tests/GateFSLocalTests`） | Preflight、扫描与清单、稳定读取、对象身份校验、`chflags` 锁管理、FSEvents 监听 | 53 个 `@Test` 通过 |
| 单元 · Engine | `swift test`（`Tests/GateFSEngineTests`） | ProtectionActor、自动回滚、恢复执行、可重放恢复、重启恢复、monitor、block 策略（含锁释放幂等）、状态目录锁、UI API / text-diff | 98 个 `@Test` 通过 |
| 单元 · IPC | `swift test`（`Tests/GateFSIPCTests`） | Unix socket 准入（allow / 拒绝）、对端身份与签名校验、并发请求不饿死线程池 | 10 个 `@Test` 通过 |
| 单元合计 | `swift test` | 242 个 `@Test` 函数全部通过；`@Test(arguments:)`（`GateFSErrorTests`）在 Swift Testing 摘要中按 1 个测试统计，运行时展开 9 组参数 | 通过（242） |
| 端到端 | `bash Scripts/e2e/run-all.sh` | 16 个脚本（`01`–`16`），真实 FSEvents + 手工时钟，`01`–`15` 由 `gatefs-lab` 独立进程驱动，`16` 直接驱动 headless `GateFSApp`；每个脚本以 `PASS <脚本名>` / `OK <脚本名>` 或 `FAIL <脚本名>` 汇报 | 通过（16/16） |
| 打包冒烟 | `./Scripts/package_app.sh` | release 构建、组装 `GateFS.app`、内嵌 `gatefs` CLI（先签 CLI 后签 App）、`codesign --verify --deep --strict`、快照 ≥ 6 张、headless 服务 + 内嵌 CLI 查询冒烟；无 Developer ID 时走 ad-hoc 分支 | 通过（ad-hoc 分支；快照 7 张） |
| CI 矩阵 | `.github/workflows/ci.yml` | `macos-26` 与 `xcode-27` 两个 runner 上依次执行 Select Xcode、Environment summary、`swift build`、`swift test`、`run-all.sh`、`package_app.sh`、Snapshot smoke、上传 artifact 通过（两个 runner 全绿，见第 4 节） |

数字核实命令与输出：

```sh
$ grep -rc "@Test" Tests/ | awk -F: '{split($1,a,"/"); s[a[2]]+=$2} END {for (k in s) print k, s[k]}' | sort
GateFSCoreTests 56
GateFSEngineTests 98
GateFSIPCTests 10
GateFSLocalTests 53
GateFSStoreTests 25
# 合计 242

$ swift test 2>&1 | grep "Test run with"
✔ Test run with 25 tests in 0 suites passed ...
✔ Test run with 53 tests in 0 suites passed ...
✔ Test run with 10 tests in 0 suites passed ...
✔ Test run with 98 tests in 0 suites passed ...
✔ Test run with 56 tests in 0 suites passed ...
# SwiftPM 并行执行，摘要顺序为 Store / Local / IPC / Engine / Core

$ ls Scripts/e2e/[0-9][0-9]-*.sh | wc -l
16

$ ./GateFS.app/Contents/MacOS/GateFSApp --snapshot /tmp/snap-check >/dev/null && ls /tmp/snap-check/*.png | wc -l
7
```

本机结果（2026-12-29）：

- 单元测试：242/242 通过。其中 `GateFSEngineTests/BlockPolicyTests.swift` 的 `releaseLocks_isIdempotent_andReconcileDoesNotCallOwnReleaseADrift` 是卸载演练期间补的回归测试：它暴露并锁定了引擎的两处修正——锁计划不再包含 `phase == "released"` 的记录（此前重复 `release` 会把已释放项再计一次，且 `verify` 会把 GateFS 自己释放的锁误报为 `lock lost` 漂移）；单规则 `releaseLocks(ruleID:)` 释放后与 `releaseAllLocks()` 一样把规则标为 degraded + "lock was rolled back"（此前该规则会在下一次 reconcile 被误判回 running，而文件其实已可写）。
- 端到端：16/16 通过，`run-all.sh` 退出码 0。
- 打包冒烟：`./Scripts/package_app.sh` 通过，输出 `Ad-hoc signed — runs on this Mac only`，快照为 7 张（`01-protection.png` 到 `07-wizard-verified.png`）。

## 2. PRD 8.1 场景对照（T01–T16）

单元测试文件名相对于 `Tests/<target>/`；函数名均已用 `grep "@Test" Tests/` 核实存在。

| ID | 操作摘要 | 单元测试 | 端到端脚本 | 状态 |
|---|---|---|---|---|
| T01 | 新增含说明、脚本和资源的 Skill：一条记录、三个文件，超时撤回该目录 | `GateFSEngineTests/AutoRevertTests.swift`: `T01_autoRevertRemovesNewSkillAtDeadline`、`watch_detectsNewFileAfterQuietPeriod` | `01-roll-on-timeout.sh` | 通过（自动化） |
| T02 | A 连续改为 B、C、D：恢复 A，首个截止时间不变 | `GateFSCoreTests/UnitChangeTrackerTests.swift`: `T02_consecutiveEditsKeepFirstDeadline`；`GateFSEngineTests/AutoRevertTests.swift`: `T02_consecutiveEditsKeepFirstDeadline` | `02-accept-then-restore-accepted.sh` | 通过（自动化） |
| T03 | 保留 B 后再写 C：恢复到 B | `GateFSCoreTests/UnitChangeTrackerTests.swift`: `T03_acceptThenNewChangeRestoresToAccepted`；`GateFSEngineTests/AutoRevertTests.swift`: `T03_acceptThenEditRestoresAcceptedVersion` | `02-accept-then-restore-accepted.sh` | 通过（自动化） |
| T04 | 查看 B 时磁盘变为 C：旧审批失败，未把 C 自动设为基线 | `GateFSCoreTests/UnitChangeTrackerTests.swift`: `T04_staleApprovalFailsAfterObservedEdit`、`T04_staleApprovalFailsBeforeRescanSeesEdit`；`GateFSEngineTests/AutoRevertTests.swift`: `T04_staleAcceptThrowsRevisionConflict`、`decide_revertWithStaleGenerationThrows` | —（无专门脚本；由上述单元测试覆盖） | 通过（自动化） |
| T05 | 删除已有 Skill：恢复原字节、空目录和可执行位 | `GateFSEngineTests/AutoRevertTests.swift`: `T05_revertRestoresDeletedSkillWithExecutableBit`；`GateFSEngineTests/RestoreExecutorTests.swift`: `apply_recreatesMissingFileExclusively`、`apply_restoresModifiedFileWithExecutableBit` | `03-restore-deleted-skill.sh` | 通过（自动化） |
| T06 | 临时文件替换配置：按最终路径生成一份差异，保留注释和末尾换行 | `GateFSEngineTests/AutoRevertTests.swift`: `T06_tempFileReplacementIsOneChangeAndRestoresExactly`；`GateFSEngineTests/RestoreExecutorTests.swift`: `apply_restoresModifiedFileWithExecutableBit`、`apply_staleCurrentDigestThrowsBusy`；`GateFSEngineTests/ResumableRestoreTests.swift`: `apply_resumeFrom_skipsCompletedSteps`；`GateFSCoreTests/TextDiffTests.swift`: `trailingNewline_noPhantomEmptyLine`、`crlf_preserved`、`oneLineChanged_removedThenAdded` | —（无专门脚本；由上述单元测试覆盖） | 通过（自动化） |
| T07 | 两个 Skill 并发修改：独立决策，恢复一个不影响另一个 | `GateFSEngineTests/AutoRevertTests.swift`: `T07_twoSkillsDecideIndependently` | `04-independent-skills.sh` | 通过（自动化） |
| T08 | 同一 Skill 到期仍在写：冲突并暂停，不强制覆盖 | `GateFSEngineTests/AutoRevertTests.swift`: `T08_stillWritingAtDeadlineBecomesConflict`；`GateFSEngineTests/MovesAndPausesTests.swift`: `pauseAfterThreeAutomaticReverts`；`GateFSEngineTests/RecoveryTests.swift`: `deadline_candidateChangedAtDeadlineConflicts` | `10-pause-after-repeated-reverts.sh` | 通过（自动化） |
| T09 | 根目录移走、链接替换或跨单元改名：停止危险操作，不触碰边界外文件 | `GateFSEngineTests/MovesAndPausesTests.swift`: `T09_crossUnitMove_waitsForReview`、`T09_rootReplacedBySymlink_degrades`；`GateFSEngineTests/ProtectionActorTests.swift`: `reconcileRootReplacedDegrades` | `08-cross-unit-move-waits-for-review.sh` | 通过（自动化） |
| T10 | 事件丢失、休眠、重启：重扫恢复待处理状态，未把新内容默认为可信 | `GateFSEngineTests/RecoveryTests.swift`: `T10_pendingDeadlineSurvivesRestart`、`T10_expiredAtRestartRestoresOnlyMatchingCandidate`、`T10_expiredAtRestartWithChangedCandidateConflicts`、`handleWake_reconcilesAfterEventsWereMissed`；`GateFSEngineTests/AutoRevertTests.swift`: `T10_restartRebuildsPendingDeadline`；`GateFSEngineTests/ProtectionActorTests.swift`: `loadRebuildsPendingState` | `05-restart-recovers-pending.sh` | 通过（自动化） |
| T11 | 恢复中途终止、磁盘满：可重放或明确冲突，基线仍可读 | `GateFSEngineTests/ResumableRestoreTests.swift`: `T11_crashAfterFirstStep_resumesAfterRestart`、`T11_progressMismatchAfterCrash_conflicts`；`GateFSEngineTests/RecoveryTests.swift`: `T11_interruptedRestore_treeEqualsBaseline_completesAfterRestart`、`T11_interruptedRestore_treeEqualsCandidate_resumes`、`T11_interruptedRestore_unexpectedTree_conflicts`、`T11_diskFullLeavesBaselineReadableAndDegradesRule` | `06-crash-during-restore-resumes.sh`、`07-disk-full-then-repair.sh` | 通过（自动化） |
| T12 | monitor 写入后等待多个周期：无恢复，无内容备份 | `GateFSEngineTests/MonitorModeTests.swift`: `T12_monitorRecordsChangesWithoutRestoreOrBackup`、`register_storesManifestButNoContent`、`monitor_newFileAndDeletionAreRecorded` | `09-monitor-records-only.sh` | 通过（自动化） |
| T13 | block 直接写、原子替换、子目录变更：逐项验证 PRD 5.3 矩阵，解锁不破坏原标志 | `GateFSLocalTests/LockManagerTests.swift`: `apply_setsImmutable_blocksWriteRenameUnlink`、`apply_preservesUserFlags_releaseRestoresThem`、`release_skipsReplacedIdentity`、`verify_detectsClearedFlag_identityChanged_missing`、`directoryLockAlone_doesNotStopChildWrites_perEntryDoes`；`GateFSEngineTests/BlockPolicyTests.swift`: `register_block_directory_locksWholeTree`、`U3_block_file_leavesNeighboursWritable`、`remove_block_releasesOnlyOwnBits`、`reconcile_block_detectsDrift_doesNotRelock`、`releaseLocks_isIdempotent_andReconcileDoesNotCallOwnReleaseADrift`、`releaseAllLocks_thenRemove`；`GateFSLocalTests/PreflightTests.swift`: `symlinkComponentThrowsUnsupported` | `11-block-single-file.sh`、`12-block-directory.sh`、`13-block-preserves-user-flags.sh` | 通过（自动化） |
| T14 | 正式 CLI 尝试解除或批准：请求无法执行，实验命令不可通向生产实例 | `GateFSIPCTests/UnixSocketAdmitTests.swift`: `admitFalse_clientSeesUnauthorized`、`admitReceivesPeerTokenWithOwnPid`、`client_connectMissingSocketThrowsNotRunning`；`GateFSIPCTests/PeerIdentityTests.swift`: `signature_matchesCodesignOfSelf`、`cdHash_ofUnsignedFileIsNil`、`signature_ofGarbageTokenIsNil`；`GateFSIPCTests/UnixSocketAdmitTests.swift`: `concurrentSends_allAnswered`（16 个并发请求全部应答） | `14-cli-readonly-against-app.sh` | 通过（自动化） |
| T15 | 自身写回产生新系统通知：不产生第二组待处理项，外部夹杂写入仍可见 | `GateFSEngineTests/AutoRevertTests.swift`: `T15_selfWriteDoesNotOpenSecondChange` | —（无专门脚本；`10-pause-after-repeated-reverts.sh` 的反复回滚路径间接涉及自身写回） | 通过（自动化） |
| T16 | 两个服务实例同时启动、通知过期或重复点击：同一状态目录只有一位写入者，一次决定最多生效一次 | `GateFSEngineTests/StateDirectoryLockTests.swift`: `createsDirectoryWith0700AndTakesLock`、`secondLockOnSamePathThrowsServiceUnavailable`、`lockIsRetakenAfterRelease`；过期决定：`GateFSCoreTests/UnitChangeTrackerTests.swift` `T04_staleApprovalFailsAfterObservedEdit`；`GateFSEngineTests/AutoRevertTests.swift` `T04_staleAcceptThrowsRevisionConflict`、`decide_revertWithStaleGenerationThrows` | `15-single-writer.sh` | 通过（自动化） |

映射说明（与交接说明中的建议不同处）：

- 交接说明写 T15 对应 `15-single-writer.sh`；实读该脚本只验证第二个服务实例以退出码 3 被拒绝并检查 `endpoint.json` 清理，属 T16（单写入者）。T15 因此只列 `T15_selfWriteDoesNotOpenSecondChange`。
- T16 的"通知过期"在工程里由 `Sources/GateFSApp/NotificationService.swift` 的 `handleAction` 比对 `changeID` 与 `generation`、不匹配时发过期通知实现。`GateFSEngineTests/UIAPITests.swift` 中没有通知过期相关测试（该类也没有测试目标）；自动化的只有上表列出的过期决定（stale generation）与单写入者断言。**系统通知的过期展示与重复点击 UI 行为：未验证（手动）**。这部分的自动化缺口如实记录在此。
- T04 / T06 没有专门的 e2e 脚本，按交接说明由单元测试覆盖。

## 3. PRD 2.3 验收故事（U1–U4）

| 故事 | 结论 | 依据 / 手动步骤 |
|---|---|---|
| U1 空技能根安装含 3 个文件的 Skill，不操作，到期仅移除该组 | 引擎逻辑：通过（自动化）；菜单栏 UI 操作部分：**未验证（手动）** | 引擎路径由 `01-roll-on-timeout.sh` 自动化覆盖（`T01_autoRevertRemovesNewSkillAtDeadline` 用 3 个文件的 Skill 校验 `added == 3` 与到期整体移除）。手动步骤：`./Scripts/package_app.sh` → `open GateFS.app` → 在向导里添加 `~/.agents/skills`，策略选 auto-revert 30s → `mkdir -p ~/.agents/skills/demo` 并放入 3 个文件 → 在 Changes 页确认只出现一条记录且计数为 3 个文件 → 等待 30 秒，目录被完整移除、相邻 Skill 未改动 |
| U2 修改现有 Skill 并点击保留，再修改后恢复 | **未验证（手动）** | 引擎路径可先用 `.build/debug/gatefs-lab` 的 `accept` / `advance` 走通（即 `02-accept-then-restore-accepted.sh`，已自动化通过）。手动步骤：对已保护的 Skill 修改内容 → 在 Changes 页点 Keep / 保留 → 再修改同一 Skill → 等计数到期，文件回到第一次保留的版本，相邻 Skill 内容完全不动 |
| U3 受锁配置被同目录临时文件替换 | 通过（自动化） | `11-block-single-file.sh`（单文件 block 与原子替换被拒、旁边文件仍可写、解锁后恢复可写）、`12-block-directory.sh`（整目录 block 覆盖新建/改写/删除/搬移/建子目录）、`13-block-preserves-user-flags.sh`（保留用户原有 `nodump` 等标志） |
| U4 仅记录模式连续覆盖 | 引擎路径：通过（自动化）；UI 入口部分：**未验证（手动）** | 引擎路径由 `09-monitor-records-only.sh` 覆盖（文件保持工具写入结果，`changes` 为空，推进 120 秒不恢复）。手动步骤：在 UI 向导里以 monitor 模式添加一个配置目录 → 连续两次改写同一文件 → 文件保持最后写入内容，Changes 页不提供恢复操作，仅记录观察到的事件 |

## 4. 系统版本矩阵

| 系统版本 | 架构 | Xcode | Swift | 卷格式 | 单元 | e2e | 打包 | 证据来源 |
|---|---|---|---|---|---|---|---|---|
| macOS 27.3.1（Build 26C91） | arm64 | 27.3（27C47） | 6.4.4 | APFS | 通过（242） | 通过（16/16） | 通过（ad-hoc，7 张快照） | 本机 2026-12-29 |
| macOS 27.0.1（26A434，CI `xcode-27`） | arm64 | 27.2（CI Select Xcode 所选的最新正式版；镜像默认 27.1，27.3 为 RC 被排除） | 6.4.2 | APFS（Macintosh HD） | 通过（242） | 通过（16/16） | 通过（ad-hoc，7 张快照，artifact 已上传） | GitHub Actions [run 52475070993](https://github.com/yourtion/GateFS/actions/runs/52475070993)（提交 `35dc60d`，与 [52473734775](https://github.com/yourtion/GateFS/actions/runs/52473734775) 连续两次全绿），镜像 20261216.0451.1，2026-12-29 |
| macOS 26.7.3（25G342，CI `macos-26`） | arm64 | 26.6（SwiftPM 单一 test bundle） | 6.3.3 | APFS（Macintosh HD） | 通过（242） | 通过（16/16） | 通过（ad-hoc，7 张快照，artifact 已上传） | GitHub Actions [run 52475070993](https://github.com/yourtion/GateFS/actions/runs/52475070993)（提交 `35dc60d`，与 [52473734775](https://github.com/yourtion/GateFS/actions/runs/52473734775) 连续两次全绿），镜像 20261215.0569.1，2026-12-29 |
| macOS 26.x 实机（用户测试） | 待填 | 待填 | 待填 | 待填 | 未验证 | 未验证 | 未验证 | 用户手动 |
| macOS 26.0（最低支持版本） | — | — | — | — | 未验证 | 未验证 | 未验证 | 无托管 runner（`macos-26` 镜像为 26.7.3） |
| macOS 26 / 27 on x86_64 | x86_64 | — | — | — | 未验证 | 未验证 | 未验证 | 不在 CI 矩阵 |

说明：

- `macos-26` runner 跟随最新的 26.x 镜像（当前为 26.7.3），不覆盖 26.0；最低支持版本 26.0 只能靠专用测试机补测，在此之前记为未验证。
- `xcode-27` 镜像是 macOS 27.0.1 的 VM guest。FSEvents 或文件标志（`uchg` 等）若在该环境表现不同，按失败记录（参考 actions/runner-images#14709）。
- CI 第 2 步 Environment summary 把 `sw_vers`（含 BuildVersion）、`uname -m`、`xcodebuild -version`、`swift --version`、`diskutil info /` 的卷格式、镜像版本 `${ImageVersion:-unknown}` 和选中的 Xcode 路径同时打印到日志与 `$GITHUB_STEP_SUMMARY`；各 runner 的结果也随 `GateFS-<runner>` artifact 保留。工作流没有 `continue-on-error`，也没有把跳过测试当成通过的路径。
- 两个 CI 行由 run 52475070993（提交 `35dc60d`）的实际结果回填；Swift 版本取自 Environment summary 步骤。首次全绿是 run 52453668862（`f7dbcd6`）；之后在慢 runner 上暴露并修掉两个只在 3 核环境出现的测试竞态（见第 5 节"协作线程池"与第 6 节 `wait --change`），修复后连续两次全绿。
- **CI 基础设施的两处事实**（2026-12-29 首次跑通时确认）：① 远程仓库是 SHA-256 对象格式，`actions/checkout`（至 v7.0.1，issue #1843 仍 open）只会用 SHA-1 init 后 fetch，必然失败，工作流改为手动 `git init --object-format=sha256` + 按提交 id 浅 fetch；② 托管 macOS arm64 runner 容量紧张，job 可能在排队约 15 分钟后被取消（`The job was not acquired by Runner of type hosted even after multiple attempts`），这与工作流无关，`gh run rerun <id> --failed` 即可。
- 两个 runner 都是 3 核，这恰好暴露了本机 8 核从未触发的协作线程池饿死问题（见第 5 节"IPC 的阻塞 I/O"）。

## 5. 已知限制与边界

- **UI 快照不是真实控件渲染。** 快照由 `ImageRenderer` 生成，`TabView` / `List` / `Form` / `TextField` 等 AppKit 控件用替代视图表示。验证的是视图逻辑不崩溃与大致布局，**不是像素级真实控件渲染**。
- **Preflight 拒绝路径中任何符号链接分量。** 例如 `/tmp` 必须写成 `/private/tmp`；App 端在注册规则前已对路径做 realpath，因此 UI/CLI 注册通常不受影响，但直接调用引擎/Preflight 的调用方必须提供无链接分量的绝对路径（`PreflightTests.symlinkComponentThrowsUnsupported`）。
- **空的 Skill 目录被删除不可检测。** 清单只记录普通文件（及需要重建的目录结构），不含空目录条目（`ScannerTests.emptyDirectoryYieldsEmptyManifest`、`ManifestDiffTests.removedEmptyDirectoryDoesNotCount`）。
- **block 策略的四条已知缺口**（原文引用 `Sources/GateFSLocal/LockManager.swift` 的 `LockManager.knownLimitations`）：
  1. `Handles opened for writing before the lock stay writable` —— 加锁前已打开的写句柄仍可写（`LockManagerTests.knownGap_handleOpenedBeforeLockStaysWritable`）。
  2. `Writable memory mappings made before the lock stay writable` —— 加锁前建立的可写映射仍可写。
  3. `The parent directory of a locked file can still be moved` —— 被锁文件的父目录仍可被搬移。
  4. `The owner can clear the lock with chflags; this guards against accidents, not against a same-user process that intends to bypass it` —— 所有者可以用 `chflags` 清除标志。该策略防普通工具误写，不防同账号蓄意绕过。
- **CLI 信任模型。** App 信任的是 bundle 内**当前** `gatefs` 二进制的 cdhash（`TrustedCLI` 在启动时计算并固定）。在 ad-hoc 签名下，能写入 `GateFS.app/Contents/MacOS/` 的同用户进程可替换该二进制并获得信任。服务端只提供只读命令（`status` / `changes` / `diff` / `text-diff` / `ping`），因此这是防御纵深而非安全边界。
- **macOS 26.0 最低版本与 x86_64 未验证**（见第 4 节）。
- **一致性窗口。** 摘要检查与文件替换之间仍存在并发窗口，多文件恢复也没有跨文件原子性（PRD 5.4 已注明）；T04 的过期修订校验只能收窄、不能消除该窗口。
- **任何不让出线程的工作都不能留在 Swift 协作线程池上。** Swift actor 与 Task 共享的协作线程池每核一个线程、不可抢占：一次阻塞的 `read(2)` 或一个没有 `await` 的循环会把线程占住直到结束，同池上的 actor 得不到线程。托管 CI runner 只有 3 核，本机 8 核，所以这类问题只在 CI 上暴露，且与本机行为无关。已遇到两个实例：
  1. **IPC 的阻塞 socket I/O**（CI 第 2 轮）。`UnixSocketClient.send` 的同步版本在测试的 Task 里直接调用，5 个并发客户端占满 3 线程的池，服务端 accept 的 Task 永远排不上，客户端全部 `timedOut`，测试进程随后以 SIGPIPE 终止。修正：async 上下文使用 `send` 的 async 重载、服务端 `serve` 的读写，阻塞工作都在 GCD 队列上（`offCooperativePool`）；同名重载在 async 上下文中由编译器强制选择 async 版本。回归测试 `concurrentSends_allAnswered`（单服务器、16 个并发请求）。
  2. **测试里的紧密写循环**（run 52464838950 的 macos-26 偶发失败）。`T08_stillWritingAtDeadlineBecomesConflict` 与 `events_conflictEmitsReason` 为让文件在截止时刻"仍在写"，用 `Task { while … { append } }` 做无 `await` 的循环；两个测试并行时两个 writer 占两个线程，加上测试本身和 `ProtectionActor` 超过 3 线程，两者一起 5 秒超时。循环是故意紧密的（加间隔会让恢复赢得竞争），所以不能靠 `Task.sleep`，而是挪到专用线程（测试辅助 `TightLoop`）。本机实证：8 个 `Task.detached` 紧密循环在 8 核上恰好让 actor 饿死 3 秒以上，8 个 `TightLoop` 线程下 actor 0.02 秒即运行。

## 6. 故障注入与手动复现

- 单个端到端脚本：`bash Scripts/e2e/06-crash-during-restore-resumes.sh`（其余脚本同理，均在 `Scripts/e2e/`）。
- `gatefs-lab wait --state <S>` 默认也会被**等待开始前已处于该状态**的记录满足（这是有意的，让已满足的等待立即返回）。因此"写入 → 回滚"循环脚本不能用 `--unit` + `--state reverted` 等本轮回滚：上一轮的记录会让它立即返回，脚本于是在回滚尚未完成时就写入下一轮。循环场景用 `wait --change <id> --state reverted` 等**本轮 change**（id 从 `wait --state pending` 的 JSON 输出取）。e2e 10 原先就有这个竞态，在慢的 CI runner 上表现为第 3 轮 `wait pending` 超时（run 52464838950 之后的 69c91c3 轮）。脚本失败时 trap 会 dump `status`/`changes`/`history`/`events` 与 `daemon.log`，便于从 CI 日志直接定位。
- lab 故障注入：先 `session="$(.build/debug/gatefs-lab start --clock manual)"` 拿到会话 token；除 `start` / `list` / `--help` 外所有子命令都必须带 `--session <token>`。可用命令：
  - `gatefs-lab --session "$session" fault show`
  - `gatefs-lab --session "$session" fault fail-next-revert "<msg>"`（下一次恢复失败并让规则降级）
  - `gatefs-lab --session "$session" fault crash-after-step <N>`（执行第 N 步后强杀 daemon）
  - `gatefs-lab --session "$session" fault clear`
- 只读 CLI 退出码表（PRD 7.1）：

| 退出码 | 含义 |
|---|---|
| 0 | 成功（查询成功但记录为空也返回 0） |
| 2 | 参数非法 |
| 3 | 服务不可用（App 未运行，或 `endpoint.json` 不存在） |
| 4 | 未获授权（对端身份 / CLI 签名不在信任范围） |
| 5 | 修订冲突 |
| 6 | IO 或存储故障 |
| 7 | 等待超时 |

- 只读 CLI 用法：`GateFS.app/Contents/MacOS/gatefs --state-dir <dir> status --json`。实际支持的命令为 `status`、`changes`、`diff <changeID>`、`text-diff <changeID>`、`--version`、`--help`，其中 `status` / `changes` / `diff` / `text-diff` 也接受不带 `--json` 的文本输出。标准输出只包含 JSON（或对应的文本行），诊断走标准错误。注意：`ping` 是服务端（`ReadOnlyCommands`）支持的 IPC 只读命令，**正式 CLI 没有暴露 `ping` 子命令**（`gatefs ping` 返回 2，`unknown command: ping (this CLI is read-only)`）。CLI 仅在 App（或 `--headless` 服务）运行时可用，否则返回 3。

## 7. 卸载演练

- 命令：`bash Scripts/uninstall.sh [--remove-app]`；环境变量 `GATEFS_APP`（默认 `./GateFS.app`）、`GATEFS_STATE_DIR`（默认 `~/Library/Application Support/GateFS`）。
- 流程：
  1. 若检测到运行中的 `GateFSApp`，先 `SIGTERM` 让其退出（App 会删除 `endpoint.json`；锁按 PRD 4.1 在退出后仍然保留）。
  2. 调用 `GateFSApp --uninstall --state-dir <dir>`，由引擎按持久化的 lock 记录逐项释放：身份校验、只清除 GateFS 自己设置的那部分 `UF_IMMUTABLE` 位；用户预先 `uchg` 的文件 `appliedMask = 0`，不会被触碰；同时注销登录项。该命令自身不删除状态目录。运行中的实例由状态目录 flock 拒绝（退出码 3）；崩溃留下的 stale `endpoint.json` 不会阻止卸载。
  3. 全部成功才删除状态目录（数据库 + 全部基线副本；之后无法再恢复）。状态目录名不是 `GateFS` 时脚本拒绝删除并以 2 退出。
- **不做**：绝不执行 `chflags -R nouchg` 递归解锁。有残留锁时 `uninstall.sh` 以退出码 6 结束且不删除任何东西，lock 记录留在数据库中，供逐项修复（`gatefs-lab` 的 `locks` / `repair` / `unlock` 或再次运行 `--uninstall`）。
- 验证脚本：`Scripts/e2e/16-uninstall-releases-locks.sh`，直接驱动 headless `GateFSApp`（不走 lab，lab 的 `release-all` 是另一条路径），断言：
  - App 退出后 GateFS 设的 `uchg` 仍保留（PRD 4.1）；
  - 有实例持锁时 `--uninstall` 以 3 退出、提示 `endpoint.json is present`，且不打扰该实例；无实例但 `endpoint.json` 残留时卸载照常进行；
  - 卸载后 GateFS 设的 `uchg` 被清除（目录规则连根目录一起，`released: 2`），用户自己的 `uchg` 保留（`skipped: 1`）；
  - `--uninstall` 幂等（第二次运行 `released: 0`）；
  - `uninstall.sh --remove-app` 删除状态目录与 bundle；状态目录名不是 `GateFS` 时以 2 退出、什么都不删。
- 本机结果（2026-12-29）：通过。演练中发现并修正了上述两处引擎问题（见第 1 节），并由 `releaseLocks_isIdempotent_andReconcileDoesNotCallOwnReleaseADrift` 锁定。
- 已知限制：`uninstall.sh` 用 `pkill -x GateFSApp` 结束进程，会命中本机所有 GateFSApp 实例（GateFS 设计为单实例，正常使用下只有一个）；登录项注销只在命令从 `GateFS.app` 内运行时生效，直接运行 `.build` 下的二进制会打印 `login-item: unavailable`。登录项注销本身**未验证（手动）**——需要在真实 bundle 中开启 "Open at login" 后跑一次卸载并在系统设置中确认条目消失。

---

最后更新：2026-12-29。本文件中的单元测试数、脚本数、快照数均已按第 1 节的命令核实；修改测试或脚本后请同步更新本文件。
