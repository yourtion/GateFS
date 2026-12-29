# GateFS Peer ID Probe 报告

日期：2026-12-29（真机）

## 环境

- macOS 27.3.1（Build 26C91），Darwin 27.3.0 arm64
- Swift 6.4.4（swift-driver 1.168.6，swiftlang-6.4.4.3.6，clang-2100.5.3.3），Xcode 位于 `/Applications/Xcode.app/Contents/Developer`
- 探针目录：`/tmp/gatefs-probe/peerid/`（未触碰 GateFS 仓库，未使用 sudo）
- 构建：`swift build`（debug），`Package.swift` 使用 `swift-tools-version:6.2`、`platforms: [.macOS(.v26)]`，两个 executableTarget：`PeerServer`、`PeerClient`
- 产物签名：linker 自动 ad-hoc 签名；`PeerClientOther` 为 `PeerClient` 的副本，执行 `codesign --force -s - --identifier com.example.other PeerClientOther`
- 服务端 socket：`/tmp/gatefs-probe/peerid/ipc.sock`，`chmod 0600`，bind 前/结束后 unlink

## 关键偏差（先说明）

1. **LOCAL_PEERPID / LOCAL_PEERTOKEN 的 getsockopt level 是 `SOL_LOCAL`（值为 0），不是 `SOL_SOCKET`。**
   按任务原文用 `SOL_SOCKET` 时，两次 getsockopt 全部失败，`errno = 42`（`ENOPROTOOPT: Protocol not available`），`byPid` 随之返回 `100003`。查阅 SDK 头文件 `sys/un.h`：

   ```c
   /* Level number of get/setsockopt for local domain sockets */
   #define SOL_LOCAL               0
   #define LOCAL_PEERPID           0x002           /* retrieve peer pid */
   #define LOCAL_PEERTOKEN         0x006           /* retrieve peer audit token */
   ```

   将 level 改为 `SOL_LOCAL` 后全部成功。**这是 GateFS 正式实现必须注意的。**
2. **SDK 中没有公开的 `kSecCodeInfoCDHash` 符号，也没有 `SecCodeCreateWithPath`。**
   - 头文件 `SecCode.h`/`CSCommon.h` 里只有 `kSecCodeInfoUnique`（CFData）和 `kSecCodeInfoCdHashes`（数组）。运行时 `dlsym` 查 `kSecCodeInfoCDHash` / `kSecCodeInfoCdHash` 均不存在。探针取 `kSecCodeInfoUnique` 的 20 字节 CFData 转 40 位 hex 作为 cdhash，另有 `kSecCodeInfoCdHashes` 首个元素作回退；实测与 `codesign -dvvv` 的 `CDHash=` 40 位值一致。
   - `SecCodeCreateWithPath` 在当前 SDK 头文件与 Swift 模块中均不可用（编译报 `cannot find 'SecCodeCreateWithPath' in scope`）。Q3 改用 `SecStaticCodeCreateWithPath`，再用 `SecCodeCopySigningInformation` 取同样的签名信息。
   - `SecCodeCopySigningInformation` 的 Swift 签名要求 `SecStaticCode`，对 `SecCode`（动态 guest）需先 `SecCodeCopyStaticCode(code, [], &staticCode)`。
3. **`audit_token_t` 是 32 字节（8 个 UInt32），不是 10 个 UInt8。** `/tmp/gatefs-probe/peerid` 的测试证实 `MemoryLayout<audit_token_t>.size == 32`，`LOCAL_PEERTOKEN` 需要 `socklen_t` 初始为 32。JSON 中 `auditToken` 以 8 个 UInt32 打印。
4. **`PeerClient`（debug 构建）带有 `com.apple.security.get-task-allow=true` entitlement**，不是预期的空（见 Q6）。
5. **`kSecGuestAttributeAudit` 的 value 类型**：`SecCode.h` 只声明了 `extern const CFStringRef kSecGuestAttributeAudit;`，没有注释说明 value 类型；实测传 32 字节 `audit_token_t` 的 `NSData`（桥接为 CFData）成功。传参方式：`[kSecGuestAttributeAudit as String: tokenData as NSData] as CFDictionary`。

## Q1 取对端身份的两种方式

**结论：可行（必须用 SOL_LOCAL）**

- `getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, …)`：成功，返回 `pid_t`。
- `getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, …)`：成功，返回 32 字节 `audit_token_t`（`socklen_t = 32`）。
- 返回的 pid 与客户端自己打印的 `getpid()` 一致。第一次正式运行（已改用 SOL_LOCAL）：

  - 连接 1：服务端 `pid=24218`，客户端输出 `client pid=24218`；token `[501,501,20,501,20,24218,100014,762794]`
  - 连接 2：服务端 `pid=24219`，客户端输出 `client pid=24219`；token `[501,501,20,501,20,24219,100014,762796]`
  - 连接 3：服务端 `pid=24220`，客户端输出 `client pid=24220`；token `[501,501,20,501,20,24220,100014,762798]`

  重复运行（server2.out）同样一致：`24248`/`24249`/`24250`。

token 字段解读（`audit_token_t.val[0..7]`）：`[auid=501, euid=501, egid=20, ruid=501, rgid=20, pid, asid=100014, pidversion]`。其中 `val[5]` 是 pid，`val[7]` 是 pidversion（三次分别为 762794/762796/762798）。

使用 SOL_SOCKET 的错误证据（首次运行 server.out 被覆盖前记录）：

```json
{"auditToken":[],"auditTokenError":42,"auditTokenLength":32,"byAudit":{"error":42},"byPid":{"error":100003},"bytesRead":1,"connection":1,"pid":0,"pidError":42,...}
```

## Q2 用 pid 或 audit token 查代码签名

**结论：可行，两种属性都能拿到，cdhash 与 `codesign -dvvv` 一致**

`SecCodeCopyGuestWithAttributes(nil, attrs, [], &code)` 后：
- `kSecGuestAttributePid`：value 为 `NSNumber(value: pid)`（CFNumber），成功。
- `kSecGuestAttributeAudit`：value 为 32 字节 `audit_token_t` 的 `NSData`（CFData），成功。
- 两者随后都经 `SecCodeCopyStaticCode(code, [], &staticCode)` + `SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)` 读取。
- 返回字典实际键为小写无前缀形式：`identifier`、`unique`、`cdhashes`、`teamid`、`flags` 等。`unique` 为 CFData（20 字节），即 40 位 hex CDHash；`flags=2`（adhoc）；ad-hoc 签名无 team，`team` 字段缺失（`TeamIdentifier=not set`）。

原始输出摘录（server.out，server2.out 相同模式）：

```json
{"auditToken":[501,501,20,501,20,24218,100014,762794],"auditTokenError":0,"auditTokenLength":32,
 "byAudit":{"cdhash":"86cd0535508d8ec1376856f6017da4d25a5ec9fc","error":0,"flags":2,"identifier":"PeerClient-555549447d7f77dfb52c35abba1d4f19634f28a4"},
 "byPid":{"cdhash":"86cd0535508d8ec1376856f6017da4d25a5ec9fc","error":0,"flags":2,"identifier":"PeerClient-555549447d7f77dfb52c35abba1d4f19634f28a4"},
 ...}
```

`codesign -dvvv .build/debug/PeerClient`：

```
Identifier=PeerClient-555549447d7f77dfb52c35abba1d4f19634f28a4
CDHash=86cd0535508d8ec1376856f6017da4d25a5ec9fc
Signature=adhoc
TeamIdentifier=not set
```

byPid 与 byAudit 的 `identifier`、`cdhash`、`flags` 在两次正常连接中完全一致，且匹配 `codesign` 的 `CDHash=86cd0535508d8ec1376856f6017da4d25a5ec9fc`。

（当进程已退出时，两种属性都返回 OSStatus `100003`，`SecCopyErrorMessageString(100003)` 为 `UNIX[No such process]`，不是头文件里的 `errSecCSNoSuchCode (-67065)`；见 Q5。）

## Q3 服务端自算可信 cdhash

**结论：可行（用 `SecStaticCodeCreateWithPath` 替代不存在的 `SecCodeCreateWithPath`）**

`SecStaticCodeCreateWithPath(URL(fileURLWithPath: "/tmp/gatefs-probe/peerid/.build/debug/PeerClient") as CFURL, [], &staticCode)` + `SecCodeCopySigningInformation` 得到：

```json
"selfComputed":{"cdhash":"86cd0535508d8ec1376856f6017da4d25a5ec9fc","error":0,"flags":2,"identifier":"PeerClient-555549447d7f77dfb52c35abba1d4f19634f28a4"}
```

与 Q2 从对端拿到的 cdhash（86cd…9fc）完全一致。连接 2 中，对端是重签的 `PeerClientOther`，cdhash 为 `416001bc16e78c0bf747bb7f988506cb5f10d8d8`，而 `selfComputed` 仍为原 `PeerClient` 的 `86cd…9fc`，二者不同——证明运行时按 bundle 内 CLI 路径计算的 cdhash 能用于白名单比对。

## Q4 拒绝不同签名的客户端

**结论：可行，重签后 identifier/cdhash 都变化，服务端能看到**

`codesign --force -s - --identifier com.example.other PeerClientOther` 后：

```json
"byAudit":{"cdhash":"416001bc16e78c0bf747bb7f988506cb5f10d8d8","error":0,"flags":2,"identifier":"com.example.other"},
"byPid":{"cdhash":"416001bc16e78c0bf747bb7f988506cb5f10d8d8","error":0,"flags":2,"identifier":"com.example.other"}
```

`codesign -dvvv PeerClientOther` 对应：

```
Identifier=com.example.other
CDHash=416001bc16e78c0bf747bb7f988506cb5f10d8d8
Signature=adhoc
TeamIdentifier=not set
```

与原始 `PeerClient`（identifier `PeerClient-5555...`，cdhash `86cd…9fc`）均不同。服务端对比 cdhash 即可拒绝。

## Q5 pid 复用窗口（客户端写 1 字节后立即 exit(0)）

**结论：部分（本次 1 秒内未观察到 pid 复用；进程消失后两种查询都失败，行为可区分的是 getsockopt 与 token 内容）**

连接 3 原始输出（server.out）：

```json
{"auditToken":[501,501,20,501,20,24220,100014,762798],"auditTokenError":0,
 "byAudit":{"error":100003},
 "byPid":{"error":100003},
 "bytesRead":1,
 "connection":3,
 "pid":24220,"pidError":0,
 "q5":{
   "auditTokenAfter1s":[],"auditTokenAfter1sError":57,
   "auditTokenAtAccept":[501,501,20,501,20,24220,100014,762798],"auditTokenAtAcceptError":0,
   "byAuditAfter1s":{"error":100003},
   "byAuditImmediate":{"error":100003},
   "byPidAfter1s":{"error":100003},
   "byPidImmediate":{"error":100003},
   "bytesRead":1,
   "pidAfter1s":0,"pidAfter1sError":57,
   "pidAliveAfter1s":false,
   "pidAliveAtAccept":true,
   "pidAtAccept":24220,"pidAtAcceptError":0,
   "sleepSeconds":1
 },
 "selfComputed":{"cdhash":"86cd0535508d8ec1376856f6017da4d25a5ec9fc","error":0,"flags":2,"identifier":"PeerClient-555549447d7f77dfb52c35abba1d4f19634f28a4"}}
```

重复运行（server2.out）结果一致（pid 24250，token `[...,24250,100014,762857]`，所有 `100003`/`57` 相同）。

观察：
- accept 时抓到的 pid（24220）和 audit token（32 字节，pidversion=762798）均有效且与客户端 `getpid()` 一致。
- 客户端 `exit(0)` 后立刻查签名（`byPidImmediate` / `byAuditImmediate`）也已返回 `100003`（`UNIX[No such process]`），说明查询时进程已不可用（kill(pid,0) 的 `pidAliveAtAccept=true` 是退出瞬间/僵尸态竞态，不能作为可用依据）。
- `sleep 1` 后：
  - `LOCAL_PEERPID`：返回 `pid=0`、`errno=57`（`ENOTCONN: Socket is not connected`）
  - `LOCAL_PEERTOKEN`：返回 `errno=57`
  - `kSecGuestAttributePid`：OSStatus `100003`
  - `kSecGuestAttributeAudit`：OSStatus `100003`
- 本次 1 秒内没有发生 pid 复用，因此**未实测到"pid 被另一个进程复用后"的误匹配场景**。但从 token 结构可见 `val[5]=pid`、`val[7]=pidversion`：`kSecGuestAttributeAudit` 携带 pidversion，内核按 (pid, pidversion) 定位进程；而 `kSecGuestAttributePid` 只有 pid，存在 pid 复用窗口下匹配到新进程（TOCTOU）的理论风险。`LOCAL_PEERTOKEN` 在 accept 时一次性带走 pid+pidversion，是本探针推荐身份来源。

补充：两种方式在进程存活时（连接 1/2）结果完全等价；进程已消失时两者都失败（100003）。也就是说 Q5 实测中 audit token 并没有比 pid 多查到"别的进程"，但它在 pid 复用场景下语义更安全，且本次实验也证明必须在连接存活期间立即完成签名查询（查询应放在 accept 后、响应前，不能等客户端退出）。

## Q6 沙盒/entitlement 影响

**结论：探针未启用沙盒，签名查询在上述结果中不受沙盒影响；entitlement 实测不为空（与预期不同）**

`codesign -d --entitlements - .build/debug/PeerClient`：

```
Executable=/private/tmp/gatefs-probe/peerid/.build/out/Products/Debug/PeerClient
[Dict]
	[Key] com.apple.security.get-task-allow
	[Value]
		[Bool] true
```

`codesign -d --entitlements - PeerClientOther`：

```
Executable=/private/tmp/gatefs-probe/peerid/PeerClientOther
```

（无 entitlement 输出。原 `PeerClient` 是 debug 构建，linker 自动签名带入 `get-task-allow`；用 `codesign --force -s -` 重签后不再保留。若 GateFS 需要与发布构建一致的 entitlement 环境，应以 release 构建体验证。）

## 对 GateFS 的建议

1. **写客户端/服务端对端身份采集用 `SOL_LOCAL` level 的 `getsockopt`**：`getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len)`（`len = sizeof(audit_token_t) = 32`）。不要用 `SOL_SOCKET`（会得到 errno 42）。
2. **优先用 `LOCAL_PEERTOKEN` + `kSecGuestAttributeAudit`**，而不是 `LOCAL_PEERPID` + `kSecGuestAttributePid`：
   - 两者在进程存活时都能拿到完整 signing info（identifier、cdhash、flags；ad-hoc 无 team）。
   - audit token 含 pid 和 pidversion，可抵御 pid 复用；pid 只有 pid，存在 TOCTOU/复用误匹配风险。
   - 服务端必须在 `accept()` 后立即读取 token（并可在 accept 时刻即保存），并在客户端连接存活期间、发送任何响应前完成 `SecCodeCopyGuestWithAttributes` + `SecCodeCopySigningInformation`；如果查询失败（如 100003）或 connection 已断开，应拒绝。
   - 若因兼容性必须支持 pid，至少也要在 accept 后立刻查，且失败即拒绝。
3. **服务端可以动态计算 bundle 内 CLI 的 cdhash 作白名单，无需硬编码**：使用 `SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)` + `SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)`，从 `kSecCodeInfoUnique`（或 `kSecCodeInfoCdHashes` 首个）取 20 字节 CFData 转 40 位 hex。Q3 已证明它与对端 `byAudit`/`byPid` 拿到的 cdhash 完全一致；若 GateFS 自身在 runtime 校验 bundle 内二进制，cdhash 会随版本变化，动态计算比硬编码更稳。注意当前 SDK 无 `SecCodeCreateWithPath`、无 `kSecCodeInfoCDHash` 公开符号，正式实现不要引用这两个名字。
4. **拒绝签名不匹配客户端**：服务端在完成签名检查后比较对端 cdhash（可选同时比对 identifier；ad-hoc 无 team）与自算白名单；不匹配时**不发送任何业务响应，直接 `close(clientFD)`**，并记录拒绝日志。客户端写请求后等待响应/EOF，若在收到任何响应前遇到 EOF（或连接被关闭），`exit(4)`（身份校验失败）；服务端对查询失败的连接也同样关闭，不向客户端区分"签名不匹配"与"未找到代码"，避免暴露 oracle。客户端默认应保持连接打开直到服务端返回结果/关闭，不要像 Q5 那样发完字节立刻退出（服务端在进程消失后会得到 100003）。
5. **Q6 提醒**：调试构建的客户端带 `get-task-allow`，重签副本不带；无需依赖 entitlement 做身份判断，核心校验仍是 cdhash（audit token 提供可信来源）。若 GateFS 使用 hardened runtime/沙盒，需在真实发布签名配置下再确认 `LOCAL_PEERTOKEN` + `kSecGuestAttributeAudit` 行为；本次非沙盒环境下已验证可行。

## 证据文件

- `/tmp/gatefs-probe/peerid/server.out`（第一次正式运行，3 条 JSON）
- `/tmp/gatefs-probe/peerid/server2.out`（重复运行）
- `/tmp/gatefs-probe/peerid/client1.out`、`client2.out`、`client3.out`（客户端 pid 输出）
- `/tmp/gatefs-probe/peerid/codesign-client.txt`、`codesign-other.txt`
- `/tmp/gatefs-probe/peerid/entitlements-client.txt`、`entitlements-other.txt`
- `/tmp/gatefs-probe/peerid/Package.swift`、`Sources/PeerServer/main.swift`、`Sources/PeerClient/main.swift`

清理确认：`pgrep -fl 'PeerServer|PeerClient'` 为空；`pgrep -fl Peer` 仅剩系统进程 `TrustedPeersHelper`（`/System/Library/Frameworks/Security.framework/Versions/A/XPCServices/TrustedPeersHelper.xpc/.../TrustedPeersHelper`），无探针进程；socket 已 unlink，无残留。
