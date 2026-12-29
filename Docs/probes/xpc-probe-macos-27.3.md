# GateFS XPC 可行性探测报告

## 1. 环境

- 机器/系统：macOS 27.3.1（Build 26C91），arm64
- Xcode：27.3（Build 27C47），macOS SDK 27.3
- Swift：Swift 6.4.4（swiftlang-6.4.4.3.6 clang-2100.5.3.3），目标 `arm64-apple-macosx27.3.0`
- 当前用户：`yourtionguo`，uid 501（服务端日志中的 `euid=501 egid=20 asid=100014`）
- 工作目录：`/tmp/gatefs-probe/xpc/`
- 未修改 `/Users/yourtionguo/codes/open/GateFS`；未使用 sudo、未安装任何东西、未修改系统签名策略。

构建命令：`swift build -c debug`，成功。产物：`.build/debug/ProbeServer`、`.build/debug/ProbeClient`。

## 2. 先说关键结论

1. **P1 按规格实现不可行。** `NSXPCListener.anonymous()` 的 `listener.endpoint`（`NSXPCListenerEndpoint`）**不能**用 `NSKeyedArchiver` 归档成 `Data` 写到文件。实测 `NSKeyedArchiver.archivedData(withRootObject:requiringSecureCoding: true)` 抛出：

   ```
   Error Domain=NSCocoaErrorDomain Code=4866 "Caught exception during archival:
   *** -[NSXPCListenerEndpoint encodeWithCoder:]: This class may only be encoded by an NSXPCCoder."
   ```

   `requiringSecureCoding: false` 同样得到 4866；旧的 `NSKeyedArchiver.archivedData(withRootObject:)` 直接触发未捕获 `NSException` 终止进程。SDK 头文件也明确写的是该 endpoint “may be retrieved from an NSXPCListener instance and sent over existing NSXPCConnections”。因此 **规格中的“归档到文件 → 另一进程反归档 → `NSXPCConnection(listenerEndpoint:)`”这条发现链路在真机上走不通**。规格要求的 8 轮 endpoint 文件矩阵全部在 server 启动阶段失败（见第 4 节）。
2. 为了让 P2/P3 的“`setCodeSigningRequirement` 语义”仍然有实测数据，额外做了一个**补充实验**：App 内嵌 XPC Service + 把客户端放在 App bundle 内用 `NSXPCConnection(serviceName:)` 连接（见第 5 节）。这**不是**规格要求的发现机制，不能据此认为 P1 可行；外部独立 CLI 连这个内嵌 service 会失败（`NSCocoaErrorDomain 4099`，lookup error 3）。
3. 在补充实验中，ad-hoc 签名下：
   - `identifier "com.example.probe.client"` 能通过合法客户端 A、拒绝不同 identifier 的 B/U，但**任何同用户进程都可以用 `codesign -s - --identifier com.example.probe.client` 重新签一个自己的二进制并通过校验**（已实测 SpoofClient 通过）。单独用 `identifier` 在 ad-hoc 下不具备认证强度。
   - `cdhash H"<codesign -dvvv 输出的 40 位 CDHash>"` 能通过 A、拒绝 B。注意必须使用 `CDHash=` 的 40 位十六进制值；使用 `CandidateCDHashFull sha256` 的 64 位值会让 `setCodeSigningRequirement` 抛出 NSException 并导致服务进程 SIGABRT。
   - `anchor apple generic` 对 ad-hoc 客户端 A 被拒绝，符合预期。
   - 拒绝发生在 XPC 层：`shouldAcceptNewConnection` **仍然被调用并返回 true**，`setCodeSigningRequirement` 返回后 `resume()`，随后连接失效（服务端 `invalidationHandler` 触发，`ping` 从未到达导出的对象）。客户端 `remoteObjectProxyWithErrorHandler` 收到 **`NSCocoaErrorDomain Code=4097`**（不是 4099）。4099 只在“service 名 lookup 失败”时观察到。
   - 公共 SDK 中 `NSXPCConnection` **没有** `codeSigningIdentifier`、`isPeerCodeSigned`、`auditToken` 属性；运行时 `responds(to:)` 显示 `auditToken` selector 存在（公共头文件/编译期不可见，未调用；疑似私有/SPI），`codeSigningIdentifier`/`isPeerCodeSigned` 不存在。公共 API 的 `processIdentifier` + Security framework `SecCodeCopyGuestWithAttributes(kSecGuestAttributePid)` 可以成功读取 peer 的 identifier/cdhash/flags/team。因此“用 `auditToken` 做进一步校验”在当前公共 API 下拿不到 auditToken；基于 PID 的校验本探测已验证可用，但存在 PID 复用竞态。

## 3. 与规格/API 的偏差记录

- `NSXPCListener` **没有** `exportedInterface` / `exportedObject` 属性（编译期报错 `value of type 'NSXPCListener' has no member 'exportedInterface'`）。两者是 `NSXPCConnection` 的属性，已改为在 `listener(_:shouldAcceptNewConnection:)` 中设置到 `newConnection` 上。
- `NSXPCListenerDelegate` 在该 SDK 中只有 `listener(_:shouldAcceptNewConnection:)`，**不存在**规格提到的可选 `listener(_:didAcceptConnection:)`；未实现（API 不存在）。
- `NSXPCConnection` 的 `codeSigningIdentifier` / `isPeerCodeSigned` / `auditToken` 在该 SDK 的公共头文件中不存在（用 `swiftc -typecheck` 验证均报 `has no member`）。服务端记录改为：
  - 用 `responds(to:)` 记录运行时 selector 可用性：`auditToken=true`、`codeSigningIdentifier=false`、`isPeerCodeSigned=false`；
  - 用公共属性 `processIdentifier`、`effectiveUserIdentifier`、`effectiveGroupIdentifier`、`auditSessionIdentifier`；
  - 用 `SecCodeCopyGuestWithAttributes`（`kSecGuestAttributePid`）→ `SecCodeCopyStaticCode` → `SecCodeCopySigningInformation` 读取 `identifier`、`cdhash`、`flags`、`team`。
- `NSXPCListenerEndpoint` 归档失败导致规格矩阵无法产生 endpoint；补充实验额外增加了 `--service <name>` 客户端模式和 `ProbeServer` 的 `XPC_SERVICE_NAME`/bundle 检测 service 模式，并新增了内嵌 `ProbeService.xpc`、`SpoofClient`、`ProbeClientUnsigned` 等文件。规格要求的 `--endpoint` 模式与匿名 listener 路径仍保留并已实际运行（失败）。
- `ProbeClientU` 实际不是“完全未签名”：SwiftPM 在 Apple Silicon 上给出的产物本身带链接器 ad-hoc 签名，其 identifier 自动生成 `ProbeClient-55554944540c6b43291b3844aba6e4f4c9c8d0e4`；另外用 `codesign --remove-signature` 生成 `ProbeClientUnsigned`，`codesign -dv` 报 `code object is not signed at all`，在本机运行直接 `SIGKILL`（exit 137，原因：arm64 要求有效签名，进程无法启动）。
- 客户端最初用顶层（Swift 6 下为 main actor）闭包接收 XPC 错误回调，在拒绝路径触发 `dispatch_assert_queue` 的 SIGTRAP；已改成 file-scope 非隔离函数 `handleError`/`handleReply`/`handleInvalidation`，之后成功拿到 `NSCocoaErrorDomain 4097`。这是探测代码问题，不影响服务端结论。

## 4. 规格要求的 endpoint 文件路径实验（全部被 P1 阻塞）

状态目录：`/Users/yourtionguo/Library/Application Support/gatefs-xpc-probe`（实际 `ls -ld` 显示 `drwx------`，即 0700）；endpoint 文件从未创建，因此 0600 无法实测。客户端读取的是该目录下的 `endpoint`。

每一轮：先删除 `endpoint` 与 `PROBE_STOP`，启动 `ProbeServer.app/Contents/MacOS/ProbeServer`（`PROBE_REQ=<该轮值>`），等待 `endpoint` 出现；server 立即在归档 `listener.endpoint` 时失败退出 1，`endpoint` 不存在；再运行对应客户端，客户端报文件不存在（`NSCocoaErrorDomain Code=260`，底层 `NSPOSIXErrorDomain Code=2`），退出 1。

| 轮次 | PROBE_REQ | 客户端 | 期望 | 实际（server exit / endpoint / client exit / client error） |
|---|---|---|---|---|
| 1 | `none` | A (`com.example.probe.client`) | 通 | server exit 1 / endpoint 未生成 / client exit 1 / NSCocoaErrorDomain 260 |
| 2 | `none` | B (`com.example.evil`) | 通 | server exit 1 / endpoint 未生成 / client exit 1 / NSCocoaErrorDomain 260 |
| 3 | `identifier "com.example.probe.client"` | A | 通 | server exit 1 / endpoint 未生成 / client exit 1 / NSCocoaErrorDomain 260 |
| 4 | `identifier "com.example.probe.client"` | B | 拒 | server exit 1 / endpoint 未生成 / client exit 1 / NSCocoaErrorDomain 260 |
| 5 | `identifier "com.example.probe.client"` | U (`ProbeClient-55554944...`) | 拒 | server exit 1 / endpoint 未生成 / client exit 1 / NSCocoaErrorDomain 260 |
| 6 | `cdhash H"482927726817987a368de10ca423b7c4cf447262"` | A | 通 | server exit 1 / endpoint 未生成 / client exit 1 / NSCocoaErrorDomain 260 |
| 7 | `cdhash H"482927726817987a368de10ca423b7c4cf447262"` | B | 拒 | server exit 1 / endpoint 未生成 / client exit 1 / NSCocoaErrorDomain 260 |
| 8 | `anchor apple generic` | A | 记录实际 | server exit 1 / endpoint 未生成 / client exit 1 / NSCocoaErrorDomain 260 |

所有轮次 server stdout/stderr 均相同（除 pid）：

```
[server] FATAL: cannot archive endpoint: Error Domain=NSCocoaErrorDomain Code=4866
"Caught exception during archival: *** -[NSXPCListenerEndpoint encodeWithCoder:]:
This class may only be encoded by an NSXPCCoder. (...)"
```

客户端输出均相同（除 pid）：

```
ERROR: read endpoint .../gatefs-xpc-probe/endpoint: Error Domain=NSCocoaErrorDomain Code=260
"The file “endpoint” couldn’t be opened because there is no such file."
```

## 5. 补充实验：内嵌 XPC Service 的 `setCodeSigningRequirement` 矩阵

### 5.1 补充实验配置（明确区别于规格路径）

- `ProbeServer.app`：`CFBundleIdentifier=com.example.probe.server`，`LSUIElement=true`，ad-hoc 签名。
- 内嵌 service：`ProbeServer.app/Contents/XPCServices/ProbeService.xpc`，`CFBundleIdentifier=com.example.probe.service`，ad-hoc 签名；server 代码用 `NSXPCListener.service()`，`shouldAcceptNewConnection` 中调用 `newConnection.setCodeSigningRequirement(...)`，从 `/tmp/gatefs-probe/xpc/probe-requirement` 读取每轮 requirement（空/`none` 表示不设置）。
- 客户端副本放在 `ProbeServer.app/Contents/MacOS/` 内（A/B/U/Spoof），以便 `NSXPCConnection(serviceName: "com.example.probe.service")` 能在自身 bundle 找到内嵌 XPC service；每个客户端独立签名，外层 bundle 最后重新签名并 `codesign --verify --deep --strict` 通过。
- 每轮 server 日志写入 `/tmp/gatefs-probe/xpc/probe.log`（XPC service 的 stderr 不回到调用 shell，所以额外写文件）。
- 客户端参数：`--service com.example.probe.service`；调用 `ping("hi")`。
- 补充说明：从 **bundle 外部**直接运行 `ProbeClientA --service com.example.probe.service`（round 11）失败：`NSCocoaErrorDomain 4099`，`The connection to service named com.example.probe.service was invalidated: Connection init failed at lookup with error 3 - No such process.`。所以该补充机制本身也要求 CLI 在 App bundle 内，不是原路线的独立外部 CLI 方案。

### 5.2 结果表

服务端日志公共格式：

```
[server pid=...] serviceMode bundle=com.example.probe.service path=.../ProbeService.xpc XPC_SERVICE_NAME=com.example.probe.service ...
[server pid=...] shouldAcceptNewConnection pid=... euid=501 egid=20 asid=100014 requirement=<req>
[server pid=...] runtime selects auditToken=true codeSigningIdentifier=false isPeerCodeSigned=false
[server pid=...] peer before resume: identifier=<peer-id> cdhash=<peer-cdhash> flags=2 team=nil
[server pid=...] calling setCodeSigningRequirement(<req>)
[server pid=...] setCodeSigningRequirement returned
[server pid=...] resumed connection pid=...; after resume: ...
[server pid=...] ping received value=hi
[server pid=...] connection invalidated pid=...
```

| 轮次 | PROBE_REQ | 客户端（签名 identifier / cdhash） | 服务端观察（shouldAccept / 设置 / 调用到达） | 客户端输出 | 退出码 | 结果 |
|---|---|---|---|---|---|---|
| 1 | none | A (`com.example.probe.client`, `482927...f262`) | 调用到；无 requirement；PING 到达；invalidated | `REPLY: pong:hi` | 0 | 通 |
| 2 | none | B (`com.example.evil`, `54c79c...8bb3`) | 调用到；无 requirement；PING 到达；invalidated | `REPLY: pong:hi` | 0 | 通（none 不校验） |
| 3 | `identifier "com.example.probe.client"` | A | 调用到；set 返回；resume；PING 到达；invalidated | `REPLY: pong:hi` | 0 | 通 |
| 4 | `identifier "com.example.probe.client"` | B | 调用到；set 返回；resume；**无 PING**；invalidated | `ERROR: domain=NSCocoaErrorDomain code=4097 ... connection to service named com.example.probe.service` | 1 | 拒 |
| 5 | `identifier "com.example.probe.client"` | U (`ProbeClient-55554944...`, `92a8c7...8b640`) | 调用到；set 返回；resume；**无 PING**；invalidated | `ERROR: ... code=4097 ...` | 1 | 拒 |
| 6 | `cdhash H"482927726817987a368de10ca423b7c4cf447262"` | A | 调用到；set 返回；resume；PING 到达；invalidated | `REPLY: pong:hi` | 0 | 通 |
| 7 | `cdhash H"482927726817987a368de10ca423b7c4cf447262"` | B | 调用到；set 返回；resume；**无 PING**；invalidated | `ERROR: ... code=4097 ...` | 1 | 拒 |
| 8 | `anchor apple generic` | A | 调用到；set 返回；resume；**无 PING**；invalidated | `ERROR: ... code=4097 ...` | 1 | 拒（ad-hoc 预期失败，实际失败） |
| 9（额外） | `cdhash H"482927726817987a368de10ca423b7c4cf447262880cd45ac91a333f3facc304"`（A 的 64 位 full hash） | A | 调用到；`setCodeSigningRequirement` **抛 NSException，服务进程 SIGABRT**；日志停在 calling 行 | `INTERRUPTED` 后 `ERROR: ... code=4097 ...` | 1 | requirement 语法不接受 64 位 CDHash |
| 10（额外） | `identifier "com.example.probe.client"` | SpoofClient（同 identifier `com.example.probe.client`，不同 cdhash `a42cd4...63f1`） | 调用到；peer identifier=com.example.probe.client、cdhash=a42cd4...；set 返回；PING 到达 | `REPLY: pong:spoof` | 0 | **通过：identifier 被伪造** |
| 11（额外） | none | ProbeClientA（在 app bundle 外运行） | 无服务日志（service 未被 lookup 到） | `INVALIDATED` / `ERROR: ... code=4099 ... Connection init failed at lookup with error 3 - No such process.` | 1 | 外部 CLI 不能连 app 内嵌 service |
| 12（额外） | none | ProbeClientUnsigned（`codesign --remove-signature`） | 无服务日志 | 无输出 | 137 (SIGKILL) | arm64 无法启动未签名二进制 |

第 9 轮使用的完整 64 位值：`482927726817987a368de10ca423b7c4cf447262880cd45ac91a333f3facc304`。服务崩溃报告（`~/Library/Logs/DiagnosticReports/ProbeService-*.ips`）确认异常栈来自 `-[NSXPCConnection setCodeSigningRequirement:]` → `ListenerDelegate.listener(_:shouldAcceptNewConnection:)`，信号 `SIGABRT`。

### 5.3 关键服务端日志摘录

round 4（identifier 不匹配，拒绝）：

```
[server pid=96030] shouldAcceptNewConnection pid=96029 euid=501 egid=20 asid=100014 requirement=identifier "com.example.probe.client"
[server pid=96030] runtime selects auditToken=true codeSigningIdentifier=false isPeerCodeSigned=false
[server pid=96030] peer before resume: identifier=com.example.evil cdhash=54c79c538f4b37eddede1381c0139ff319608bb3 flags=2 team=nil
[server pid=96030] calling setCodeSigningRequirement(identifier "com.example.probe.client")
[server pid=96030] setCodeSigningRequirement returned
[server pid=96030] resumed connection pid=96029; after resume: identifier=com.example.evil cdhash=54c79c538f4b37eddede1381c0139ff319608bb3 flags=2 team=nil
[server pid=96030] connection invalidated pid=96029
```

round 6（cdhash 匹配，通过）：

```
[server pid=96046] shouldAcceptNewConnection pid=96045 euid=501 egid=20 asid=100014 requirement=cdhash H"482927726817987a368de10ca423b7c4cf447262"
[server pid=96046] peer before resume: identifier=com.example.probe.client cdhash=482927726817987a368de10ca423b7c4cf447262 flags=2 team=nil
[server pid=96046] calling setCodeSigningRequirement(cdhash H"482927726817987a368de10ca423b7c4cf447262")
[server pid=96046] setCodeSigningRequirement returned
[server pid=96046] resumed connection pid=96045; after resume: identifier=com.example.probe.client cdhash=482927726817987a368de10ca423b7c4cf447262 flags=2 team=nil
[server pid=96046] ping received value=hi
[server pid=96046] connection invalidated pid=96045
```

round 10（identifier 伪造，通过）：

```
[server pid=96081] peer before resume: identifier=com.example.probe.client cdhash=a42cd47402815f0478efb1df51a2c3a5ae0e63f1 flags=2 team=nil
[server pid=96081] calling setCodeSigningRequirement(identifier "com.example.probe.client")
[server pid=96081] setCodeSigningRequirement returned
[server pid=96081] ping received value=spoof
```

## 6. `codesign -dv` 摘录

```
=== ProbeServer.app
Identifier=com.example.probe.server
Format=app bundle with Mach-O thin (arm64)
CodeDirectory v=20400 size=529 flags=0x2(adhoc) hashes=10+3 location=embedded
CDHash=7fd026196a4eaa0e74a53024b6fd3deea52c95cf
Signature=adhoc
TeamIdentifier=not set

=== ProbeServer.app/Contents/XPCServices/ProbeService.xpc
Identifier=com.example.probe.service
Format=bundle with Mach-O thin (arm64)
CodeDirectory v=20400 size=530 flags=0x2(adhoc) hashes=10+3 location=embedded
CDHash=17b6d281d68cbdcffab34df5d998168e92d985e9
Signature=adhoc
TeamIdentifier=not set

=== ProbeClientA
Identifier=com.example.probe.client
Format=Mach-O thin (arm64)
CodeDirectory v=20400 size=369 flags=0x2(adhoc) hashes=6+2 location=embedded
CandidateCDHash sha256=482927726817987a368de10ca423b7c4cf447262
CandidateCDHashFull sha256=482927726817987a368de10ca423b7c4cf447262880cd45ac91a333f3facc304
CDHash=482927726817987a368de10ca423b7c4cf447262
Signature=adhoc
TeamIdentifier=not set

=== ProbeClientB
Identifier=com.example.evil
CodeDirectory v=20400 size=361 flags=0x2(adhoc) hashes=6+2 location=embedded
CandidateCDHash sha256=54c79c538f4b37eddede1381c0139ff319608bb3
CandidateCDHashFull sha256=54c79c538f4b37eddede1381c0139ff319608bb32126975fc72bc5033502f5e4
CDHash=54c79c538f4b37eddede1381c0139ff319608bb3
Signature=adhoc
TeamIdentifier=not set

=== ProbeClientU
Identifier=ProbeClient-55554944540c6b43291b3844aba6e4f4c9c8d0e4
CodeDirectory v=20400 size=557 flags=0x2(adhoc) hashes=6+7 location=embedded
CandidateCDHash sha256=92a8c7cc8fffa668ebac233e59e22ba452a8b640
CandidateCDHashFull sha256=92a8c7cc8fffa668ebac233e59e22ba452a8b640a268e08a577ca4955f9c7fb1
CDHash=92a8c7cc8fffa668ebac233e59e22ba452a8b640
Signature=adhoc
TeamIdentifier=not set

=== ProbeClientUnsigned
ProbeClientUnsigned: code object is not signed at all

=== SpoofClient (bundle 内，用于验证 identifier 可伪造)
Identifier=com.example.probe.client
CDHash=a42cd47402815f0478efb1df51a2c3a5ae0e63f1
Signature=adhoc
TeamIdentifier=not set
```

## 7. 结论与回答

### P1：匿名 listener + endpoint 文件跨进程发现

**不可行（按规格的 `NSKeyedArchiver` 文件方案）。依据：**

- `NSXPCListenerEndpoint` 的 `encodeWithCoder:` 明确拒绝非 `NSXPCCoder` 的归档器；在最基本的 `NSKeyedArchiver` 归档步骤就失败：`NSCocoaErrorDomain Code=4866`，异常原文 `*** -[NSXPCListenerEndpoint encodeWithCoder:]: This class may only be encoded by an NSXPCCoder.`。
- `requiringSecureCoding: true` / `false` 结果相同；deprecated API 直接未捕获异常终止。
- endpoint 只能在已有 `NSXPCConnection` 上传送（SDK 注释：`sent over existing NSXPCConnections`）。所以“文件里放 endpoint”必须是先有别的传输通道（LaunchAgent Mach service、内嵌 XPC service、其他 IPC）来建立首次连接，不能靠单文件自举。
- 补充验证了替代机制的限制：非 launchd 进程用 libxpc `xpc_connection_create_mach_service(..., XPC_CONNECTION_MACH_SERVICE_LISTENER)` 监听时，客户端得到 `XPCErrorDescription: Connection invalid`；App 内嵌 XPC service 用 `serviceName` 可工作，但外部独立 CLI 得到 `NSCocoaErrorDomain 4099`（lookup error 3，No such process）。
- 由于 P1 失败，规格第 8 节 8 轮 endpoint 矩阵全部未能进入客户端实际调用；这不是被测试绕过，而是 server 启动阶段失败（`exit 1`，无 endpoint 文件）。

### P2：ad-hoc 条件下用哪种 requirement

- **`identifier` 可用但不安全。** `identifier "com.example.probe.client"` 对签名 identifier 相同的 A 通过，对不同 identifier 的 B 和 U 拒绝。但 ad-hoc 签名没有可信证书链，`codesign -s - --identifier com.example.probe.client` 可由任何同用户进程对自己的二进制执行；实测不同二进制、不同 CDHash（`a42cd4...`）的 SpoofClient 用相同 identifier 后通过了 requirement。局限性：不能防止伪造，也不能证明“同一个 App 家族”；单独使用它只适合作为“快速筛选”而非安全边界。
- **`cdhash` 可用于严格固定单个客户端二进制。** 使用 `codesign -dvvv` 输出的 40 位 `CDHash=` 值（`cdhash H"4829...f262"`）可让 A 通过、拒绝 B。`cdhash` 每次重新编译、重新签名或改变二进制内容都会变化，需要随构建/发布同步更新服务端的 requirement 配置；如果 CLI 独立构建/升级，服务端必须知道并更新这个值。
- **必须使用 40 位值。** 使用 `CandidateCDHashFull sha256` 的 64 位值（`4829...c304`）会令 `-[NSXPCConnection setCodeSigningRequirement:]` 抛 NSException，服务进程 SIGABRT（客户端收到中断 + 4097）。这不是“校验失败”，而是格式错误；`CDHash=` 行本身是 40 位十六进制，应直接用该值。
- **`anchor apple generic` 对 ad-hoc 失败（符合预期）。** 服务端 `setCodeSigningRequirement` 接受并返回，客户端 A 随后被 invalidated；客户端收到 `NSCocoaErrorDomain 4097`。
- **更强保证**：`anchor apple generic and certificate leaf[subject.OU] = "TEAMID"` 需要 Developer ID 签名与对应 Team ID；本机仅 ad-hoc、无可用 Developer ID 身份，**未验证**。同理，基于 Developer ID 的 designated requirement 也**未验证**。

### 拒绝发生在哪一层、错误码、auditToken

- 在补充实验中，`setCodeSigningRequirement` 不会让 `shouldAcceptNewConnection` 返回 false：服务端日志均显示 `shouldAcceptNewConnection` 被调用，且返回 true 并 `resume()`；不匹配时 XPC 在连接建立/消息阶段使连接失效，服务端 `invalidationHandler` 触发，`ping` 从未到达导出对象。
- 客户端侧错误处理回调收到 **`NSCocoaErrorDomain Code=4097`**，`localizedDescription` 为 `Couldn’t communicate with a helper application.`，`NSDebugDescription` 为 `connection to service named com.example.probe.service`。客户端退出码 1。
- 未观察到 `NSCocoaErrorDomain 4099` 与代码签名校验有关；4099 只在“service lookup 失败（外部 CLI 找不到 app 内嵌 XPC service）”时出现，原文为 `The connection to service named ... was invalidated: Connection init failed at lookup with error 3 - No such process.`。
- `shouldAcceptNewConnection` 返回 false 的服务端主动拒绝路径：本探测的 server 没有走该分支（`setCodeSigningRequirement` 是 XPC 异步失效）；如果要在服务端主动拒绝，可在 delegate 中用 `SecCodeCopyGuestWithAttributes` 检查后返回 false，但该分支**未实测**。
- **auditToken**：公共 SDK 的 `NSXPCConnection` 没有 `auditToken` 属性（Swift 编译期 `has no member`）；运行时 `responds(to: Selector("auditToken"))` 为 **true**（未在公共头文件声明，未调用，疑似私有/SPI 选择器），`codeSigningIdentifier` 和 `isPeerCodeSigned` 的运行时 selector 都是 **false**。可用的公共身份信息是 `processIdentifier` / `effectiveUserIdentifier` / `effectiveGroupIdentifier` / `auditSessionIdentifier`；服务端用 `SecCodeCopyGuestWithAttributes(kSecGuestAttributePid)` 成功拿到了 peer 的 `identifier`、`cdhash`、`flags`、`team`（如日志 `peer before resume: identifier=... cdhash=... flags=2 team=nil`）。因此：**无法通过公共 API 获取 auditToken**；用 PID 的校验可行但需注意 PID 复用竞态；基于 auditToken 的 `SecCodeCopyGuestWithAttributes` 进一步校验**未验证/公共 API 不可用**。

### P3：同账号其他进程

- 同用户（服务端日志 `euid=501 egid=20`）、从同一 shell 启动的 B（identifier `com.example.evil`）与 A 连接的是同一个服务；A 通过，B 被拒绝。拒绝发生在 **XPC 代码签名 requirement 校验层**（服务端 `shouldAcceptNewConnection` 已接受并 resume 之后、导出对象 `ping` 被调用之前），不是 UID 层（同 uid 的 A 正常通过），也不是传输层（B 的连接确实建立了，服务端拿到了 pid/cdhash 并触发 invalidated）。客户端侧对应错误是 `NSCocoaErrorDomain 4097`。

## 8. 进程清理

- 已确认 `pgrep -fl ProbeServer`、`pgrep -fl ProbeService`、`pgrep -fl ProbeClient` 均无输出。
- 所有探测文件位于 `/tmp/gatefs-probe/xpc/`（包括 `Package.swift`、`Sources/`、`ProbeServer.app`、客户端副本、`specified/`、`supplemental/` 日志与 `probe.log`）；`~/Library/Application Support/gatefs-xpc-probe/` 仅留下空的 0700 状态目录，无 endpoint 文件。
