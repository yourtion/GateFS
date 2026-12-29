# GateFS `UF_IMMUTABLE`（`uchg`）保护边界实测报告

- 环境：macOS 27.3.1（Build 26C91），arm64，非 root（用户 `yourtionguo`，全程无 `sudo`）
- 日期：2026-12-29
- 实验目录：`/tmp/gatefs-probe/lock/`（已按 F 节清理并删除）
- 脚本：`/tmp/gatefs-probe/lock-probe.sh`；辅助脚本：`/tmp/gatefs-probe/{atomic,handle,mmap}.swift`
- flags 数值取自 `stat -f '%f'`：`0` = 无，`1` = `UF_NODUMP`，`2` = `UF_IMMUTABLE`，`3` = 两者兼有
- 准备基线：`cfg.json` 内容为 `cfg`（按准备步骤写入），`inode=175983292 flags=0`；后续重跑脚本的基线 inode 以此为准

结论列定义：
- **被拒绝**：目标对象未被改动，操作失败
- **成功**：操作达到目的（若针对防护实验，表示保护存在缺口）
- **部分**：中间步骤成功（如临时文件已创建）但最终目标未被改动，留下残留文件
- **N/A**：命令本身无效或前置条件不成立，无法得出防护结论

## 实测结果

| 编号 | 操作 | 退出码 | errno 文案 | 结论 |
|---|---|---|---|---|
| PREP | 创建 `dir/f.txt`、`dir/g.txt`、`cfg.json`（`cfg`）；记录基线 | 0 | 无；`cfg.json inode=175983292 flags=0` | — |
| A0 | `chflags uchg cfg.json` | 0 | 无；flags `0→2`，`ls -lO` 显示 `uchg` | 成功 |
| A1 | 直接覆盖 `printf 'new\n' > cfg.json` | 1 | `cfg.json: Operation not permitted`（shell 重定向失败） | 被拒绝 |
| A2 | 追加 `printf 'more\n' >> cfg.json` | 1 | `cfg.json: Operation not permitted` | 被拒绝 |
| A3 | 截断 `: > cfg.json` | 1 | `cfg.json: Operation not permitted` | 被拒绝 |
| A4 | 删除 `rm cfg.json` | 1 | `rm: cfg.json: Operation not permitted` | 被拒绝 |
| A5 | 临时文件替换 `printf 'tmp\n' > cfg.json.tmp && mv -f cfg.json.tmp cfg.json` | 1 | `mv: rename cfg.json.tmp to cfg.json: Operation not permitted`；`cfg.json.tmp` 已创建并残留（flags=0） | 部分（替换被拒，tmp 残留） |
| A6 | rename 移走 `mv cfg.json cfg.json.moved` | 1 | `mv: rename cfg.json to cfg.json.moved: Operation not permitted` | 被拒绝 |
| A7 | 规格原文 Python 原子保存（`d=tempfile.mkstemp(...); os.write(d,...)`） | 1 | `TypeError: an integer is required (got type tuple)`；`mkstemp` 在 Python 3 返回 `(fd, path)`，未执行到 `os.replace` | N/A（规格片段本身报错） |
| A7b | 修正后的 Python 原子保存（解包 `fd,p=tempfile.mkstemp(...)` 后 `os.replace(p,'cfg.json')`） | 1 | `PermissionError: [Errno 1] Operation not permitted: '.../.cfg07h7vpfi' -> 'cfg.json'`；临时文件 `.cfg07h7vpfi` 残留 | 部分（替换被拒，tmp 残留） |
| A8 | Swift Foundation `try "swift".write(toFile: "cfg.json", atomically: true, encoding: .utf8)` | 0（脚本捕获并打印错误，进程返回 0） | `atomic write: FAILED: You don't have permission to save the file "cfg.json" in the folder "lock".` `NSCocoaErrorDomain code=513`，底层 `NSPOSIXErrorDomain Code=1 "Operation not permitted"` | 被拒绝 |
| A9 | 校验 `cat cfg.json` + `stat -f '%i %f'` | 0 | 无；内容仍为 `cfg`，`inode=175983292`（与基线一致），`flags=2` | 成功（内容/inode 未变） |
| A10 | `chflags nouchg cfg.json && printf 'new\n' > cfg.json` | 0 | 无；flags `→0`，内容变为 `new`（无需 sudo） | 成功（所有者可自行解锁） |
| B0 | 重建 `dir` 并 `chflags uchg dir` | 0 | 无；`dir inode=175983313 flags=2`，`ls -ldO` 显示 `uchg` | 成功（加锁） |
| B1 | 在锁目录内新建 `dir/new.txt` | 1 | `dir/new.txt: Operation not permitted`；文件不存在 | 被拒绝 |
| B2 | 删除已有子文件 `rm dir/f.txt` | 1 | `rm: dir/f.txt: Operation not permitted`；文件仍在，flags=0 | 被拒绝 |
| B3 | 重命名已有子文件 `mv dir/f.txt dir/f2.txt` | 1 | `mv: rename dir/f.txt to dir/f2.txt: Operation not permitted` | 被拒绝 |
| B4 | 修改已有子文件内容 `printf 'edited\n' > dir/f.txt` | 0 | 无；`dir/f.txt` 内容变为 `edited`（inode 不变，flags=0） | 成功（目录锁不阻止已有子文件改内容） |
| B5 | 重命名锁目录本身 `mv dir dir-moved` | 1 | `mv: rename dir to dir-moved: Operation not permitted`；`dir-moved` 不存在 | 被拒绝 |
| B5b | 移回 `mv dir-moved dir`（因 B5 被拒而跳过） | — | 无（`dir-moved` 不存在） | N/A（跳过） |
| B6 | 删除锁目录 `rm -rf dir` | 1 | `rm: dir/f.txt: Operation not permitted`；`rm: dir/g.txt: Operation not permitted`；`rm: dir: Operation not permitted` | 被拒绝 |
| B7 | 嵌套新增 `mkdir -p dir/sub && printf 'x\n' > dir/sub/x.txt` | 1 | `mkdir: dir/sub: Operation not permitted` | 被拒绝 |
| B8 | 子树删除 `rm -rf dir/sub`（因 B7 被拒无 sub） | 0 | 无（对不存在路径的 `rm -rf` 返回 0） | N/A（跳过） |
| B8alt | 补充：预先建好 `dir/sub/x.txt`，锁 `dir` 后 `rm -rf dir/sub` | `rm_rc=1`（整条命令 rc=0） | `rm: dir/sub: Operation not permitted`；`dir/sub` 仍在 | 被拒绝 |
| B9 | 解锁 `chflags -R nouchg dir; chflags nouchg dir` | 0 | 无；`dir flags=0` | 成功 |
| Bess | 校验 B4 最终内容 | 0 | 无；`dir/f.txt` 仍为 `edited`，flags=0 | 成功（B4 结果保留） |
| C0 | 恢复 `cfg.json` 为 `orig`（flags=0） | 0 | 无；`inode=175983292 flags=0` | 成功（准备） |
| C1 | 先 `FileHandle(forWritingAtPath: "cfg.json")` 打开写句柄，再 `chflags(UF_IMMUTABLE)`，后经句柄 `write(contentsOf: "late\n")`，最后 `chflags(0)` | 0 | 无错误：`open for writing: success`；`chflags rc=0 errno=0`；`write via held handle: success`；`chflags(0) rc=0` | 成功（已打开写句柄绕过 uchg；内容变为 `late`） |
| C2 | `open(O_RDWR)` + `mmap(PROT_READ\|PROT_WRITE, MAP_SHARED)`，再 `chflags(UF_IMMUTABLE)`，经映射写首字节并 `msync(MS_SYNC)`，最后 `chflags(0)` | 0 | 无错误：`open O_RDWR: success`；`mmap: success`；`chflags rc=0 errno=0`；`write via mapping + msync: rc=0 errno=0 (Undefined error: 0)`；`chflags(0) rc=0` | 成功（可写 mmap 绕过 uchg；内容变为 `Xrig`） |
| C2b | 解锁并重置 `cfg.json` 为 `orig` | 0 | 无；`flags=0` | 成功（准备） |
| D0 | 准备 `parent/c.txt`（`orig`） | 0 | 无 | 成功（准备） |
| D1 | 锁文件后移动父目录 `chflags uchg parent/c.txt && mv parent parent-moved` | 0 | 无；`parent-moved/c.txt` 存在，`flags=2`（标志随 inode 保留） | 成功（父目录未锁可整体搬移） |
| D1b | `mv parent-moved parent` | 0 | 无；`parent/c.txt flags=2` | 成功 |
| D2a | 在已有 `uchg` 文件上执行 `chflags nodump parent/c.txt` | 0 | 无；flags `2→3`（`uchg,nodump`），即 CLI 保留了未提及的 `uchg` | 成功 |
| D2b | `chflags uchg parent/c.txt`（此时有 nodump） | 0 | 无；flags `3→3`（`uchg,nodump`），`nodump` 保留 | 成功 |
| D2c | `chflags nouchg parent/c.txt` | 0 | 无；flags `3→1`，只撤销了 `uchg`，`UF_NODUMP` 仍在 | 成功（只撤销指定的位） |
| D3a | Swift `chflags(path, UInt32(UF_IMMUTABLE \| UF_NODUMP))` | 0 | `rc=0 errno=0`；flags=3 | 成功 |
| D3b | Swift `chflags(path, UInt32(UF_IMMUTABLE))` | 0 | `rc=0 errno=0`；flags `3→2`，原有的 `UF_NODUMP` 被清掉 | 成功（syscall 为整体替换语义） |
| D3c | CLI 先设 `nodump`（flags=1）再 `chflags uchg` | 0 | 无；`before-cli-uchg flags=1`、`after-cli-uchg flags=3`，`nodump` 保留 | 成功（CLI 对未提及位保留） |
| D3d | 清理 `parent/c.txt` 全部标志（`chflags nouchg` 后仍为 1，改用 `chflags 0`） | 0 | 无；`before=1`，`after=0` | 成功（`chflags 0` 清空全部位） |
| D4a | 对比 chflags 前后 inode | 0 | 无；before/locked/unlocked 均 `inode=175983379`，flags `0→2→0` | 成功（inode 不变） |
| E0 | 准备未锁的 `cfg.json`（`orig`） | 0 | 无；`inode=175983292 flags=0` | 成功（准备） |
| E1a | `ln -s cfg.json link && chflags uchg link` | 0 | 无；`ls -lO`：`cfg.json` 显示 `uchg`，`link` 显示 `-`；`stat cfg flags=2`、`link flags=0`（默认跟随链接） | 成功（默认锁到目标文件） |
| E1b | `chflags -h uchg link` | 0 | 无；`link` 自身 `flags=2`，`ls -lO link` 显示 `uchg`；`cfg.json flags=2` | 成功（`-h` 作用于链接本身） |
| E1c | 清理 `chflags -h nouchg link`、`chflags nouchg cfg.json`、`rm link` | 0 | 无；`cfg flags=0` | 成功 |
| E2 | `ln cfg.json hard && chflags uchg hard`，再 `printf 'x\n' > cfg.json` | 写操作 rc=1（整条命令 rc=0） | `cfg.json: Operation not permitted`；`cfg`/`hard` 同 `inode=175983292`，两者均显示 `flags=2`；内容仍 `orig` | 被拒绝（硬链接共享 inode，锁任一链接即锁 inode） |
| E2b | 清理 `chflags nouchg hard`、`rm hard` | 0 | 无；`cfg flags=0` | 成功 |
| F1 | `chflags -R nouchg /tmp/gatefs-probe/lock` | 0 | 无 | 成功 |
| F2 | 遍历列出剩余 flags | 0 | 无；目录内全部 `flags=0` | 成功 |
| F3 | `rm -rf /tmp/gatefs-probe/lock` | 0 | 无；目录已删除 | 成功 |

## 关键观测与说明

- **A9 的规格文字与准备步骤不一致**：准备步骤写的是 `printf 'cfg\n' > cfg.json`，而 A9 要求确认内容仍是 `orig`。实测基线内容是 `cfg`，A1–A8 后内容仍为 `cfg`（字节未变）、inode 未变、flags 仍为 2。这不影响"目标未被改动"的结论。
- **A7 规格片段有脚本 bug**：`tempfile.mkstemp()` 在 Python 3 返回 `(fd, path)` 元组，原文直接 `os.write(d, ...)` 抛 `TypeError`，并未触达 `os.replace`。补充的 A7b 使用解包后的正确写法，确认 `os.replace` 被 `PermissionError [Errno 1] Operation not permitted` 拒绝，并留下临时文件。
- **A5/A7b/A8 的原子保存路径**：写临时文件可以成功，但最后一步 `rename`/`replace` 覆盖 `cfg.json` 被 EPERM 拒绝；临时文件可能残留（A5 的 `cfg.json.tmp`、A7b 的 `.cfg07h7vpfi`）。A8 Foundation 的原子保存在内部报 `NSCocoaErrorDomain 513`（底层 EPERM），Swift 脚本捕获后进程退出码仍为 0。
- **B4（关键缺口确认）**：`chflags uchg dir` 只锁目录项增删/改名，不锁已有子文件的数据写入；`dir/f.txt` 内容从 `orig` 变为 `edited`（rc=0，inode 未变）。PRD 的预期成立：目录 immutable **不**阻止修改已有子文件内容。
- **目录锁自身**：B5 显示锁目录不能被改名（即使父目录未锁），B6 显示不能被递归删除，B7/B8alt 显示不能新增/删除目录项。
- **C1/C2（关键缺口确认）**：在加锁前已经打开的可写 fd（C1）或在加锁前建立的可写 mmap（C2）都能在加锁后成功修改文件内容，且系统调用均返回成功、无 errno；文件内容实际被改写（`late` / `Xrig`）。
- **D1（关键缺口确认）**：只锁文件、不锁父目录时，父目录可以被整体 `mv` 搬走（rc=0）；`uchg` 标志绑定在 inode 上，随文件一起移动并继续生效，但基于原路径的引用会失效。
- **D2/D3 标志语义**：`chflags(2)` 系统调用是**整体替换**标志字（D3b 用 `UF_IMMUTABLE` 覆盖时把 `UF_NODUMP` 清掉了）；命令行 `chflags` 工具对未提及的位是**保留**（D2a/D2b/D3c，表现为按位设置/清除指定 flags）；`chflags nouchg` 只清除 `uchg`，不动 `nodump`（D2c 留下 flags=1）；`chflags 0` 清空所有位（D3d）。
- **E1 符号链接**：默认 `chflags`（及 `chflags(2)`）跟随符号链接，设置在目标 inode 上；`chflags -h`（`lchflags`）作用于符号链接自身，且符号链接本身也可以带 `uchg` 标志（`ls -lO` 在链接上显示 `uchg`）。
- **E2 硬链接**：硬链接与原名共享 inode，在任一链接上设置 `uchg`，另一名字 `stat` 也显示 flags=2，写入被拒；保护是 inode 级的。
- **F 清理**：F1 `chflags -R nouchg` 后 F2 确认目录内所有文件 flags=0，F3 `rm -rf` 成功，`/tmp/gatefs-probe/lock/` 已不存在。`/tmp/gatefs-probe/` 下的脚本文件与既有的 `xpc` 目录未触碰。

## 对设计的启示

1. **单文件锁自身即可防常规修改与替换**：`uchg` 在 vnode 层拒绝 open-for-write、truncate、unlink、rename 目标；A1–A8 都失败（包括临时文件 + `mv` 替换、Python `os.replace`、Foundation 原子保存）。因此对 `settings.json` 这类单文件，只锁文件本身已能同时阻止内容修改、临时文件替换和删除后重建（常规路径下）；无需为了这三件事额外锁父目录。
2. **目录锁有明确缺口：不保护已有子文件内容**：B4 实测成功改写 `dir/f.txt`；目录 `uchg` 只阻止新增/删除/重命名目录项（B1/B2/B3/B7/B8alt）。若要保护整个目录内已有文件的内容，必须逐文件加 `uchg`，目录锁只能作为"防目录项变动"的补充。
3. **已打开句柄和可写映射完全绕过锁**：C1（加锁前打开的 `FileHandle`）和 C2（加锁前建立的可写 `mmap`）在加锁后写入均成功（rc=0，errno=0），内容真的被改写。`uchg` 只在 open/mmap 等入口检查，对已存在的写通道不生效。UI 必须提示"锁定仅对之后新发起的写入有效；请先关闭编辑器/持有该文件的进程再锁定"，且不能宣称锁定后内容绝对不可变。
4. **父目录搬移不受文件锁约束**：D1 中未锁的父目录可整体 `mv` 走，文件标志随 inode 保留但路径变化。若要阻止路径被搬移，需要锁住父目录，或至少在 UI 上说明"文件锁不锚定路径"；B5 表明锁定目录本身可阻止对该目录的重命名/删除。
5. **锁不是安全边界，只是同账户下的防误操作护栏**：A10 证明所有者可无需 sudo 自行 `chflags nouchg` 解锁；同一用户（或被其运行的任意进程）都能解除。对恶意程序或 root 无防护能力，UI 文案应定位为"防误写/提示性锁定"，而非权限隔离。
6. **解锁/加锁必须做"读-改-写"，不要覆盖整个 flags**：raw `chflags(path, UF_IMMUTABLE)` 是整体替换（D3b 清掉了既有的 `UF_NODUMP`），会破坏其他用户标志；设计上应先读取当前标志，加锁时 `current | UF_IMMUTABLE`，解锁时 `current & ~UF_IMMUTABLE`（只撤销自己加的位）。命令行 `chflags uchg/nouchg` 恰为保留未提及位的语义（D2/D3c），可作为语义参考，但 GateFS 直接调用 syscall 时务必自行做掩码运算。
7. **chflags 不改变 inode**：D4 inode 前后一致，可用于验证加锁/解锁动作没有替换文件；同时因为 `uchg` 阻止 rename 替换，被锁文件的 inode 身份保持稳定，可作为 UI 上的锁定校验依据。
8. **符号链接与硬链接的别名问题**：默认 `chflags` 跟随符号链接锁到目标（E1a），`-h` 则锁链接本身（E1b），实现时应明确路径解析策略（建议先解析真实路径并展示给用户，避免误以为锁了链接而实际锁了别处）；硬链接共享 inode（E2），锁任一名字即锁整个 inode，但删除其他链接名、创建新链接等目录项操作不受 inode 标志约束（目录项操作由父目录锁控制）。
9. **原子保存失败会产生残留临时文件**：A5/A7b 显示应用侧临时文件（`cfg.json.tmp`、`.cfg*`）已落盘但最终 rename 被拒，残留文件不影响 `cfg.json` 保护但会污染目录；UI/清理逻辑应预期这些孤儿文件并可选择提示或清理（需谨慎避免误删用户文件）。
10. **对现有设计的直接建议**：配置类单文件以文件自身 `uchg` 为主；目录保护场景需"目录锁 + 每个已有子文件逐一 `uchg`"；要在 UI 上明确标注三类已知缺口（已打开句柄、可写 mmap、父目录搬移）以及"所有者可自行解锁"的非安全属性；并在加锁/解锁实现中保留其他用户 flags（如 `UF_NODUMP`）。
