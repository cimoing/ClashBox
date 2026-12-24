# ClashBox VPN 全链路问题与内存占用分析

> 分析基线：`fc6cfe0a` 初版修订 → 最新代码含 `4d5298a2`（移除 `@cxy/sandboxfinder`）及**本次 P0 集中修复（当前工作区改动，重编了 `libmeow.so`）**
> 构建产物：`entry/build/default/outputs/default/entry-default-signed.hap`（本次 P0 修复重编 `libmeow.so` 后为 **52.40 MB** / 49.97 MiB，41/41 任务全执行、项目源码 ArkTS WARN = 0，已真机通过开启/关闭/短间隔重启验证）
> 最初分析日期：2026-12-24；本文修订日期：2026-12-24
> 单位约定：下文体积与内存数值**统一使用十进制 MB（bytes / 10^6）**；`hidumper` 输出的 `kB`（1024 bytes）按 `kB × 1.024 / 1000` 换算，与 DevEco Profiler 显示口径一致。括号内标注的 MiB 为二进制口径（1 MiB = 1.048576 MB），避免旧版将 MiB 误标为 MB 的偏差。

---

## 演进说明：自 `140485c0` 以来已完成的相关改动

原文档基于 `140485c0` 编写，期间已完成多项结构优化与问题收敛，阅读下文 P0–P2 列表时请结合各表「状态」列：

| 提交 | 已完成内容 | 对包体 / 内存的影响 |
|---|---|---|
| `31a4f184` | 移除 `xb_components` 依赖，所用组件本地化到 `xbcompat` | HAP 不再打包 `libxb_components.so` 与对应 HAR 字节码 |
| `553bdcf0` | 移除 Cloudflare 网页测速残留并收敛 ArkWeb 初始化 | 主进程不再初始化 ArkWeb 引擎，`ArkWeb PA = 0` |
| `5fb4b4e1` | 隔离主进程对 `libmeow.so` 的加载链路 | 主进程 smaps 确认不再映射 `libmeow.so`，仅 `:vpn` 进程加载 |
| `53806235` | 优化 meow-rs `mimalloc` 页回收（`MemoryReclaimer` epoch 门控 + 低频 scavenger） | 替换原先「worker park 即直接 `mi_collect`」的激进/粗放描述，机制见 2.4 阶段 D |
| `34e1c756` | 首页网速卡移除 `McLineChart` 折线图改为实时速率小卡；编译项目源码 WARN 清零与高频路径异常加固 | 移除 `@mcui/mccharts` 依赖及图表渲染开销；`Speed` 卡仅在「代理开启 + 前台 + 首页 Tab」时跑 1s 定时器 |
| `fc6cfe0a` | 移除无调用方的 QuickJS 订阅脚本链路（`ScriptExecutor`、相关 YAML 脚本注入逻辑、`@devzeng/quickjs` 依赖） | HAP 仅含 `libmeow.so` 与 `libc++_shared.so` 两个原生库；三方编译告警随之减少（注：此前提交对该文档只局部更新了 2 处，导致部分段落仍写旧值，本次修订已全部对齐） |

---

## 第一部分：从应用打开到开启/关闭 VPN 的全链路结论

### 1.1 链路总览

整个链路横跨 **2 个进程、3 个本地 socket、4 层异步回调**：

```
【主进程 EntryAbility】
  onCreate → ClashViewModel.context = this.context → AppContext.setAbilityContext()
           → await ChangeCore(undefined, false)
           → startVpnExtensionAbility("ClashVpnAbility", requestId)

【:vpn 扩展进程 ClashVpnAbility】
  onCreate → SocketStubService.startService(requestId)
           → vpnService.init() → initClash(home, version, workerThreads)
           → startIpc(clash_go.sock)      // Rust/meow-rs IPC 监听
           → server.listen(ClashBox.sock) // ArkTS RPC 监听
           → lockVpn(requestId)           // 写 vpn_ipc.lock

【主进程 onWindowStageCreate】
  loadContent → ensureCoreReady() → ClashViewModel.init() → initGeoIp()
              → ClashCoreInit() → initProfile() → loadConfig()
              → 1s 看门狗 + 3s 延迟启动自动更新服务

【开启 VPN】（P0 修复后）
  HomePage / PXSecScreen / 卡片
    → await StartVpn()（startVpnInFlight 并发合并）→ ensureConfigLoaded()
    → await loadVpnOptions()（内层 setOptionStates 已全部 await）
    → ClashBox.sock method 13 + EOF（客户端带 EOF 分帧请求）
    → MeowVpnService.onRemoteMessage → startListener() → await startVpn()
    → await getTunFd(config) → await startClash(tunFd)（等待核心确认，非 fire-and-forget）
    → clash_go.sock method 13 + tunFd
    → Rust ipc::start_clash → tun::start(fd) → engine::mark_started()
    → Rust 经共用 writer 锁回 `{"result":"ok","method":13,...}EOF` 确认帧 → MeowVpnService 回 true 给 UI
    → UI 收到 result=true 后才置 vpnStarted=true、发 StartedClash/checkIpInfo、起计时器、返回 true
    → 任一步失败：MeowVpnService.stopVpn() 回滚 TUN 与 vpnConnection，UI 回滚 vpnStarted=false 并返回 false

【关闭 VPN】（P0 修复后）
  UI await StopVpn()（HomePage.ets:487/498）
    → ClashViewModel.StopVpn() 内部 await socketProxy.stopClash()（带 12s 超时兜底）
    → ClashBox.sock method 14 → MeowVpnService.stopVpn() → stopTun() / vpnConnection.destroy() → stopListener() → 回包
    → 确认回包到达后才发 StopedClash / StopedClashEntry / checkIpInfo、重置计时器与卡片状态
```

**系统性根因收敛说明**：此前「假开启 / 假关闭 / 旧参数生效 / `:vpn` 入站未捕获 JSON 异常」四条 P0 链路在本次修复中全部闭环（1.2 #1–#4 已修复，#5 内核取消竞态与 ArkTS 并发闸门已落地，仅剩 fd 系统复用的理论极限窗口）。

---

### 1.2 P0：直接导致假状态 / 断网 / 崩溃

| # | 状态 | 位置（当前行号） | 问题与后果（已按当前代码核实更新） |
|---|---|---|---|
| 1 | **已修复（本次）** | `MeowVpnService.ets:155-181, 247-285, 328-405`<br>`ClashViewModel.ets:1063-1147`<br>`ipc.rs`（`start_clash`） | **startClash 成功确认已闭环到 UI**。① Rust `start_clash` 在 `tun::start` 成功、`mark_started()` 后，经与 protect 共用的 `writer` 锁写 `{"result":"ok","method":13,...}EOF` 确认帧（不会与 protect 帧字节交错；失败帧仍带 `error`）；② `MeowVpnService.startClash(tunFd)` 返回 `Promise<boolean>`，按 EOF 跨 chunk 拼帧并靠 `method` 字段区分命令回包与 protect 推送帧，connect 失败/error/提前 close/15s 超时均 reject；③ `startVpn()` 内 `await startClash(tunFd)`，失败或抛错立即 `this.stopVpn()` 销毁 `vpnConnection`、关 TUN 并停 listener 返回 `false`；④ `ClashViewModel.StartVpn()` 加 `startVpnInFlight` 并发互斥，失败时仅间隔 500ms 重试一次，按真实 `result` 赋 `vpnStarted`，失败时 reset 计时器、推卡片关闭、发 `StopedClash` 并 `return false`；成功才发 `StartedClash`/`checkIpInfo` 并起计时器。 |
| 2 | **已修复（本次）** | `ClashViewModel.ets:1197-1240`<br>`MeowVpnService.ets:168-176, 504-520` | **StopVpn 已 await 跨进程停止结果**。`doStopVpn()` 先置 `vpnStarted=false` 防自愈拉起，随后 `Promise.race` 等待 `socketProxy.stopClash()`（12s 本地超时兜底，`sendMessageRequest` 对 start/stop 的 RPC 超时调为 25s），捕获异常不中断收尾。只有 RPC 确认（或超时/失败兜底）后才发 `StopedClash` / `StopedClashEntry` / `checkIpInfo` 并推卡片关闭与 `proxyStartedTimer.reset()`。而服务端 `stopClash` 在 `stopVpn()`（`stopTun()` + `vpnConnection.destroy()`）与 `stopListener()` 同步完成后才回包，因此正常路径下 `checkIpInfo` 查询时隧道已确定拆除。并发重复停止由 `stopVpnInFlight` 合并。 |
| 3 | **已修复（本次）** | `ClashViewModel.ets:1149-1195` | **`loadVpnOptions` 内两处 `setOptionStates` 均已 `await`**，且 `doStartVpn()` 用 `try/catch` 包裹 `await this.loadVpnOptions()`——参数下发失败直接取消启动、清理状态并返回 false，确保 `:vpn` 侧 `ParseConfig()` 读取到最新 VPN 参数。 |
| 4 | **已修复（本次）** | `MeowVpnService.ets:85-153`<br>`SocketProxyService.ets:402-580`<br>`ipc.rs`（`handle`） | **双向 EOF 分帧与异常闭环已落地**。① `MeowVpnService` 按 `client.clientId` 维护独立 `TextDecoder` 和半包缓冲，优先切 `EOF` 完整帧、无 EOF 时兼容已完整的 JSON 单帧，单包超 1MB 丢弃；`handleRpcFrame` 内所有 `JSON.parse` 都在 `try` 中且全程 catch 不向外抛，`sendClient` 失败也有二次兜底；`SocketStubService` 对返回 Promise 补 `.catch`、连接 close/destroy 时调 `onClientClosed` 清理缓冲。② `SocketProxyService` 对 `ClashBox.sock`（startClash/stopClash）请求追加 `EOF`，回包按 EOF 精确切帧立即 resolve（去掉 200ms debounce 和会误伤字符串内容的 `replaceAll("}EOF","}")`），保留 250ms 无 EOF 完整 JSON 兜底，且每个 socket 独立 `TextDecoder`；`callbackRequest` 日志回调同样改为跨 chunk 留尾拼帧。③ 顺手修复 Rust `ipc.rs::handle` 原先单次 `read(64KB)` + 裸 `from_slice` 的拆包/64KB 限制缺陷：改为循环读到完整 JSON（`err.is_eof()` 续读，末尾 EOF 剥离，上限 4MB，读超时 15s 仅作用于请求读取阶段，进入长连接前恢复 `None`），现在 `clash_go.sock` 也兼容 EOF 请求。④ 删除了旧版残留的同名文件 `CommonVpnService.ts`（其 `sendClient` 不带 EOF、`stopVpn` 反建连接），消除模块解析歧义。 |
| 5 | **大幅收敛（并发与取消竞态已根治，重编 libmeow.so）** | `MeowVpnService.ets:408-500`<br>`protect.rs`、`ipc.rs` | **protect 机制两项新事实与两项新修复**：① **纠正旧判断**——当前 `protect.rs::protect_blocking` 在 5s 超时后本就返回 `Err(TimedOut)`，`meow_common::SocketProtector` 收到 `Err` 会直接中止 connect（不会未保护继续拨号）。② 真正存在的是**取消/完成共用一个 `done: bool` 的竞态**：`set_tun_active(false)` 把 `done=true` 后若立即重启将 `TUN_ACTIVE` 再置 true，被取消的旧请求醒来后可能误返回 `Ok`。本次将 `WaitSlot` 拆为 `SlotState { done, cancelled }` 并优先判 `cancelled`，`complete()` 不覆盖 cancelled，彻底关闭该竞态（已重编 `libmeow.so`）。③ ArkTS 侧新增 **32 并发 / 512 队列上限** 与按 `protectGeneration` 代次失效保护，排队超时或旧会话任务直接丢弃，`stopVpn` 时清空队列；迟到成功（≥5s）不再调 `setFdMap`。④ 剩余理论极限仅为 `vpnConnection.protect(fd)` 系统 binder 调用自身跨进程阻塞与 OS fd 号复用的物理时间窗（`protectWithRetry` 4.8s settle 窗口已大幅压缩该概率）。 |

---

### 1.3 P1：状态不一致与恢复竞态（本次 #6–#10 全部处理）

| # | 状态 | 位置（当前行号） | 问题与本次修复结果 |
|---|---|---|---|
| 6 | **已修复（本次）** | `EntryAbility.ets:353-390`<br>`ClashVpnAbility.ets:23-33`<br>`ClashViewModel.ets:962-1025, 1085-1190` | **开关状态一致性收敛**。纠正旧描述：`vpnStarted` 在 P0 后已按 `startClash` 真实确认结果赋值（非启动前置 true），`StartVpn` 也已有 500ms 重试间隔与并发合并。本次进一步处理：① `EntryAbility.onDestroy()` **完全移除** `pushCartProxyMode` 覆写——UI Ability 销毁既不把仍在运行的 `:vpn` 隧道刷成 false，也不在系统随后连带停 VPN 前把持久化状态写成 true。② 在真正销毁隧道扩展的 `ClashVpnAbility.onDestroy()` 中同步 `cardManager.init` + `pushCartProxyMode(false)`（`putSync`/`flushSync` 立即落盘），保证进程退出后 `cardPreference` 不残留 `proxyEnabled=true`。③ `ReStartVpn` 补齐 `startClash` 结果对 `vpnStarted` 的真实赋值：失败置 false 并推卡片关闭、发 `StopedClash`；成功推卡片 true、重启单例计时器并发 `StartedClash`。`Index.proxyEnabled` 继续经 `StartedClash`/`StopedClash` 与 `onPageShow` 同源同步。 |
| 7 | **已修复（本次）** | `EntryAbility.ets:83-104`<br>`ClashViewModel.ets:155-180` | **冷启动回调晚于首次 ChangeCore 已解决**：`ClashViewModel` 新增轻量幂等 `bindSocketContext(context, promptAction?)`（仅绑定 context、`socketProxy.init`（内部 `NetworkChangeMonitor.start` 本身幂等）与 `onConnectionRefused` 回调，不依赖数据库/GEO 初始化）；`EntryAbility.onCreate` 在 `await ChangeCore(undefined, false)` **之前**调用它，并将 `cardManager.init` 提前到 ChangeCore 之前。`ClashViewModel.init()` 内部也复用同一方法。`onDestroy` 继续清理 `coreWatchdogTimer` / `cardDelayTimer` 并复位为 -1。 |
| 8 | **已修复（本次）** | `ClashViewModel.ets:172-190, 960-1025` | **恢复与重试路径闸门补齐**。① `ReStartVpn` 在进入 `restartVpnInFlight`/cooldown 检查前，新增拒绝与 `changeCoreInFlight`、`startVpnInFlight`、`stopVpnInFlight` 重叠；非 `force` 时同时受 `isAutoRecoveryPaused()`（退避/熔断）约束；`restoreCoreAfterRestart` 在 `ChangeCore` 完成后才调用 `ReStartVpn(true)`，不会自锁。② `recoverVpnAfterIpcRefuse` 入口增加 `startVpnInFlight \|\| stopVpnInFlight` 检查，手动启停进行中不触发 IPC 自愈重建。③ P0 已将 `StartVpn` 失败重试改为间隔 500ms 且合并并发调用，不再无间隔连击。 |
| 9 | **已修复（本次）** | `EntryAbility.ets:93-100, 139-181, 353-381`<br>`ClashViewModel.ets:1160-1180` | **EventHub / CommonEvent 固定注册与对称退订、计时器去重**。① `StopedClashEntry` 与 `LoadClashConfig` 的 `EventHub.on` 统一移到 `EntryAbility.onCreate` 各注册一次（从 commonEvent 回调和 `ClashCoreInit` 中移除），`onDestroy` 中 `EventHub.off` 对称注销。② `onDestroy` 对已成功订阅的 `commonEvent` 执行 `commonEventManager.unsubscribe(this.subscriber, callback)`（带 try/catch 与错误回调日志），置空引用与订阅标志；并加 `destroyed` 标志处理 `createSubscriber` 异步返回晚于 `onDestroy` 的边界，避免漏退订。③ 删除 `EntryAbility` 自带的第二个 `proxyStartedTimer`，commonEvent 时长广播与 `StartVpn` 统一走 `ClashViewModel.startProxyTimer()`（`Timer.start` 内部先清旧 interval 的单例计时器）：`vpnStarted=true` 时即使 UI Ability 销毁也继续刷新后台卡片时长，`vpnStarted=false` 时 `onDestroy` 复位。 |
| 10 | **已修复（本次）** | `SocketProxyService.ets:33, 55-60`<br>`MeowVpnService.ets:78-80, 269-270, 299-304, 510` | **启动切网事件由单次布尔吞改时间窗忽略**。`MeowVpnService` 用 `ignoreNetworkChangeUntil`（4s 启动窗口 `STARTUP_NETWORK_IGNORE_MS`）替代 `ignoreStartupNetworkChange` 布尔，覆盖注册监听后连发的 `netAvailable` 与 `netConnectionPropertiesChange` 多次事件；`onNetworkChanged` 同时检查 `this.isStopped`，`stopVpn()` 清零该时间戳。其余切网职责划分保持：UI 侧 `SocketProxyService` 只设 5s 看门狗宽限期并刷邻居表，`:vpn` 侧经 NAPI 关连接与刷 DNS（两侧 `NetworkChangeMonitor.start` 均幂等）。 |

---

### 1.4 P2：长稳与体验

- `MeowVpnService.ets:172-181, 78`：重复启动时固定 `await sleep(500)` 等待旧 TUN 回收，而非监听确认释放事件；`onRemoteMessage` 中 `startListener()` 在 `this.startVpn()` 前调用（`:78`），若 `startVpn` 内部 `getTunFd` 失败提前返回，traffic listener 遗留运行。
- `ClashViewModel.proxyStartedTimer` 现为唯一计时器（P1 已合并 `EntryAbility` 重复计时器）；`vpnStarted=false` 时 `EntryAbility.onDestroy` 会复位，VPN 在后台继续运行时有意保留以刷新卡片时长，不属于泄漏。
- `AppState.ets:283-284`：`ResetConfig()` 已 `await ClashViewModel.StopVpn()` 后再清空配置库与 AppStorage（P0 已修）。
- `SocketStubService.ets:45-51` + `ClashVpnAbility.ets:14-19`：`startService` 的 `catch` 只打日志**不向上 rethrow**，但已新增清理 `ClashBox.sock` / `clash_go.sock` 残留文件的动作；未清理 `vpn_ipc.lock`。由于内层吞错，外层 `ClashVpnAbility` 的 `try` 正常走完并打印「启用核心 meow-rs 成功」（`:17`），外层自身的 `catch` 不会触发。

---

### 1.5 修复优先级（按当前剩余缺口排序）

| 批次 | 内容 | 收益 | 进度 |
|---|---|---|---|
| 1 | `startClash` 确认闭环到 UI、`StartVpn()` 返回真实布尔值、`StopVpn()` await `stopClash()` 后再发 `checkIpInfo` | 消除「假开启」「假关闭」与提前查询出口 IP | **已完成（本次）** |
| 2 | 入站 `JSON.parse` 入 try、双向 EOF 分帧缓冲与跨 chunk 拼帧、客户端 `ClashBox.sock` 请求补 EOF（含 Rust `clash_go.sock` 循环读完整帧） | 消除拆包粘包导致的解析异常 | **已完成（本次）** |
| 3 | `loadVpnOptions` 内两处 `setOptionStates` 加 `await`；`StartedClash`/`StopedClash` 同步 `Index.proxyEnabled`；删除 `StartVpn` 里会挤掉 `EntryAbility` 监听的 `EventHub.on(StopedClashEntry)`；卡片开关由 `ClashVpnAbility.onDestroy` 按真实隧道退出同步 | 消除旧配置生效与开关/卡片状态错位 | **已完成**（含 P1 #6） |
| 4 | `EventHub` / `CommonEvent` 退订对称（`unsubscribe`）；`ReStartVpn` 纳入 `changeCoreInFlight` 等统一闸门；`SocketStubService` 失败 rethrow 以阻止误报成功 | 消除监听器泄漏与恢复风暴 | **大部分已完成**（前两项与看门狗清理、单例计时器防重入、StartVpn 重试间隔均已落地；剩余 `SocketStubService.startService` 失败 rethrow 归 P2） |

---

## 第二部分：内存占用分析（按生命周期展开）

### 2.1 静态体积基线（当前 HAP：52.58 MB / 50.14 MiB）

实测最新 `assembleHap` 产物：HAP 文件大小 **52,575,058 bytes（52.58 MB）**，包内条目解压/未压缩合计 **52.31 MB**，所有条目均为 `Stored`（`compress_type = 0`，无二次压缩），文件数 137 个。

| HAP 路径 | 未压缩大小 | 占比 | 是否进入运行时内存 |
|---|---:|---:|---|
| `resources/resfile/`（3 个 GEO） | **22.36 MB** | 42.7% | MMDB 走 `mmap` 按需分页并即用即弃；`geosite.dat` 仅被规则引用时整文件读入 Rust 堆（见 2.4） |
| `libs/arm64-v8a/`（2 个 so） | **15.75 MB** | 30.1% | **仅 `libmeow.so`（14.49 MB）+ `libc++_shared.so`（1.26 MB）**；只在 `:vpn` 进程加载，`libmeow.so` 代码段按需分页 |
| `resources/rawfile/`（64 个文件） | **5.32 MB** | 10.2% | 按需读取（含 Web 面板 HTML/JS、品牌图标等） |
| `ets/modules.abc` + `widgets.abc` | **4.86 MB** | 9.3% | 字节码按需映射加载（移除 mccharts、quickjs、xb_components 后明显下降） |
| `ets/sourceMaps.map` | **1.66 MB** | 3.2% | **仅 Debug 定位用，真机运行不加载** |
| `resources/base` + `dark` 等 | **2.23 MB** | 4.3% | 资源表与图标按需解码（解码后的位图进入 native heap） |
| `resources.index` | **0.12 MB** | 0.2% | 资源索引常驻 |

GEO 明细（十进制 MB / 二进制 MiB）：`Country.mmdb` **7.65 MB（7.30 MiB）**、`GeoLite2-ASN.mmdb` **10.22 MB（9.75 MiB）**、`geosite.dat` **4.49 MB（4.28 MiB）**。
`libs/arm64-v8a` 明细：`libmeow.so` **14.49 MB（13.81 MiB）**、`libc++_shared.so` **1.26 MB（1.20 MiB）**。

> 包体演进确认：`libxb_components.so`（随 `31a4f184`）、`libquickjs.so` 及 `@devzeng/quickjs` HAR（随 `fc6cfe0a`）、`libs/x86_64` 模拟器库在当前 HAP 的 zip 清单中**均已确认不存在**。当前 `libs/` 目录下仅 arm64-v8a 两个库。
>
> `libc++_shared.so` 仍需保留：`libmeow.so` 的 ELF `NEEDED` 依赖它（取自 OHOS NDK `libc++_shared.so`），随 `proxy_core/libs/arm64-v8a/` 打包；若误删，`:vpn` 进程无法加载 `libmeow.so`，会表现为「VPN 服务未启动」、代理页为空。
>
> 关键结论：**HAP 体积 ≠ 运行时内存**。`resources.index` 才 0.12 MB 常驻；真正决定物理内存的是 `.so` 分页映射、MMDB 页缓存、GEO 解析索引、ArkTS 堆对象，以及 **C++ 侧 native heap**。

---

### 2.2 内存域与分配器划分（按真实堆归属）

旧版只划分了「ArkTS 堆 + `libmeow` 原生堆」3 个域，漏掉了**主进程自身巨大的 native heap（jemalloc）**，也容易让人误以为图片/字形缓存都在 ArkTS 堆里。按分配器与进程准确划分应为 **5 个内存池**：

1. **主进程 ArkTS 堆（`ark ts heap`）**
   - ArkTS 对象、`@Provide`/`@Consume` 状态、`logListData`、连接/请求 JS 数组、字符串、RPC 解析出的 JSON 对象。ArkTS GC 管理对象回收，但 GC 只释放「无引用对象」，长生命周期状态持有仍会导致常驻增长。
2. **主进程 native heap（`native heap` / jemalloc）—— 当前主进程第一大内存块**
   - ArkUI C++ 引擎对象（`FrameNode`/`RenderNode`/布局与绘制属性/事件与动画对象）、Skia/Harfbuzz 文本排版与字形缓存、图片解码 PixelMap 位图、系统服务 C++ 客户端（IPC、RenderService、WindowManager、ResourceManager）、FFRT 任务队列。
   - **`ArrayBuffer` 的底层字节区（backing store）也在 native heap 分配**（对象壳在 ArkTS 堆）。
   - 不包括独立列在 `GL` / `Graph` 分类下的图形缓冲（这两类合计约 5 MB）。
3. **`:vpn` 进程 ArkTS 堆（`ark ts heap`）**
   - `ClashVpnAbility` / `SocketStubService` / `MeowVpnService` 的 ArkTS 对象、RPC Promise 闭包与 socket 包装。
   - 该进程常驻，与 UI Ability 生命周期解耦，关闭 VPN 不退出，但实测其 ArkTS 堆很小（PSS 仅 ~3 MB）。
4. **`:vpn` 进程 jemalloc 堆（`native heap`）**
   - `:vpn` 中系统 C++ 运行时与 NAPI/IPC/socket 库使用的仍是 **musl jemalloc**，与 Rust 的 mimalloc **并存**，不是同一个堆。
5. **`:vpn` 进程 mimalloc 堆（`[anon:mimalloc]`）与 Rust 映射**
   - `libmeow.so` 以 Rust 全局分配器 **MiMalloc** 分配的 Tokio runtime、TUN/代理会话缓冲、连接池与请求/连接环形缓冲、规则索引、`geosite.dat` 读入缓冲、日志 broadcast channel 都在这里。
   - mimalloc 在虚拟地址空间预留 **1 GiB**（`Size` 约 1024 MiB）——**这只是虚拟地址预留，不占物理 RAM**；实际物理占用看它的 Rss/Pss 与 Swap。
   - 另外 MMDB 通过 `mmap` 映射属文件页，不进匿名堆，用多少调多少，用完 `drop(reader)` 解除映射。

---

### 2.3 真机实测内存快照与统计口径（2026-12-24）

#### 统计口径先讲清（否则 Swap、VmSize 极易误读）

| 指标 | 含义 | 是否代表独占物理内存占用 |
|---|---|---|
| **PSS（Pss Total）** | 私有页全额计入 + 共享页按映射进程数分摊后的实际 RAM 占用 | **是，评估单进程物理占用的首选指标** |
| **RSS（VmRSS / Rss）** | 当前驻留在 RAM 的所有映射页，共享库全额重复计入 | 否（主进程 VmRSS ~190 MB 但 PSS 仅 ~80 MB，差值主要是共享库重复计入） |
| **VmSize** | 虚拟地址空间预留 | 否（含 ArkTS 堆数 GB 预留、CFI shadow 预留等）。实测主进程 VmSize ~6.6 GB 中仅 `cfi_shadow` 就预留 ~2.1 GB，实际 Rss 仅 0.02 MB；mimalloc 1 GiB 同理 |
| **Swap Total（VmSwap）** | 本进程页表名下已换出到 zRAM 的页槽位（未压缩逻辑大小） | 含共享换出页全额，不区分共享份数 |
| **Swap PSS（SwapPss）** | 换出页按 `mapcount`（共享进程数）分摊后的值（独占页比值 1.0，共享 N 进程则 `Swap/N`） | **代表该进程净承担的换出份额（压缩前）** |
| **zRAM 物理开销** | Swap 页压缩后存放在内存的压缩块中 | 实际占 RAM 通常只有未压缩 Swap 值的 **1/2～1/3**，且这些页当前不在物理 RAM 中 |

#### A. 主进程 `com.imoing.clashoh` 实测

两个典型观测时点（均为正常交互后稳态，非压测瞬间峰值）：

| 分类 | Profiler 录制 12s 时点（十进制 MB） | 后续 hidumper 时点（kB 原始值 → 十进制 MB） | 说明 |
|---|---:|---:|---|
| **Total PSS** | **93.1～93.8 MB**（首帧 81.9 MB） | **80.3 MB**（78,439 kB） | 时段不同负载不同，均非异常泄漏 |
| **Total Swap / SwapPss** | Swap **54.2 MB**（恒定）/ SwapPss **0.6 MB** | Swap **57.4 MB** / SwapPss **2.4 MB** | Swap 多为共享映射与冷页换出 |
| **native heap PSS** | **Avg 58.9 MB**（首秒 48.6 → 59.7 MB，之后横盘） | **41.7 MB**（40,679 kB；jemalloc heap 38.8 MB + meta 1.2 MB + brk 1.6 MB） | 主进程最大头 |
| **native heap Alloc / Free** | — | Alloc **71.4 MB** / Free **4.5 MB**（Heap Size **75.8 MB**） | `Free` 很小，说明不是空堆囤页 |
| **native heap Swap** | Avg **26.6 MB** | **27.7 MB**（jemalloc heap Swap 26.9 MB） | 约 27 MB 冷对象已被换出到 zRAM |
| **ark ts heap PSS** | **Avg 18.8 MB**（18.5～18.9 MB，极平稳） | **14.5 MB**（14,198 kB） | ArkTS 对象堆稳定、无线性增长 |
| **.so PSS** | **5.97 MB**（Shared Clean **77.7 MB**） | **10.4 MB**（Shared Clean ~96.7 MB） | 大量共享系统库映射，PSS 只摊一小部分 |
| **GL / Graph / AnonPage other** | GL 3.2 MB / AnonPage 3.1 MB | GL 2.6 MB / Graph 2.6 MB / AnonPage 2.5 MB | 图形与零散匿名页 |
| **ArkWeb PA / JS Heap** | **0 / 0** | — | 主进程 ArkWeb 与 JS 引擎彻底未启用 |
| **`libmeow.so` 映射** | **无**（smaps 确认） | **无**（smaps 确认） | 核心库隔离生效 |

**主进程 `native heap` 为什么有 ~70 MB `Heap Alloc`（驻留 PSS 40～59 MB）？**
- 实测 smaps 守恒关系完全对得上：jemalloc 主 arena 段 `Rss ≈ 43.4 MB` + `Swap ≈ 26.9 MB` = **70.3 MB ≈ Heap Alloc 71.4 MB**。即分配器层面确实有 ~70 MB 已分配对象，其中约 27 MB 冷页已被系统换到 zRAM，所以物理 PSS 只剩 40 MB 左右。
- 分配来源主要为：
  1. **ArkUI C++ 节点树与多页缓存**：首页 `Tabs`（Home / Proxy / Configuration / More 四个一级页，`Index.ets:434-470`）或悬浮态 `Swiper`（`FloatTab`，`.cachedCount(0)` 仍缓存相邻页），外层再套 `Navigation(pageInfos)`（`:328`）——**压在页面栈里未 pop 的二级页 C++ 节点树不会随返回首页而销毁**。
  2. **Skia 字形与排版缓存**：中文字形栅格化后的位图缓存在 native heap 匿名页，不在 `.ttf` 映射 PSS 中（`.ttf` PSS 常不足 1 MB 具有迷惑性）。
  3. **图片解码位图**：1024×1024 RGBA 一张就是 4 MB；包内 PNG/JPG 压缩体积小，解码后翻倍膨胀。
  4. **C++ 系统运行时与 `ArrayBuffer` backing store**：大 `ArrayBuffer`（如 `Index.ets:1063` 读配置文件）释放后若与长生命周期小对象混在同一个 jemalloc extent 中，会因碎片化无法整块归还 OS。

#### B. `:vpn` 扩展进程 `com.imoing.clashoh:vpn` 实测（解释高 Swap 与 SwapPss）

以当前一次实测为准（其余时段 PSS 在 70～79 MB 之间波动）：
- **Total PSS ≈ 70.5 MB（68,866 kB）**；`VmRSS ≈ 89.8 MB`；线程 **42 条**（多为 Tokio worker/阻塞池线程，栈 PSS 合计仅 ~1.4 MB，不是负担）。
- **Total Swap = 101.0 MB（98,616 kB）**，而 **SwapPss = 23.0 MB（22,487 kB）**。这正好解释了「为什么 `:vpn` 有 ~98 MB Swap 却只有 ~23 MB SwapPss」：

| `:vpn` 内存块 | PSS（驻留） | Swap（换出毛值） | SwapPss（独占/分摊后） | Swap ÷ SwapPss | 解读 |
|---|---:|---:|---:|---:|---|
| **jemalloc（native heap，含 brk/meta）** | 10.3 MB | **41.8 MB**（纯 jemalloc heap 35.5 MB） | 4.6 MB | ~8～30 | `Heap Alloc` 48.1 MB 中大量是初始化后不再访问的冷 C++ 对象，已被换出；部分映射带共享属性被摊薄 |
| **共享库 `.so` / `.bss` 等共享映射** | 11.1 MB | **~23 MB** | **仅 0.3 MB** | 40～50 | 大量库数据/bss 页被 **40～50 个进程共同映射**，按 `mapcount` 分摊到每进程只剩零点几 MB，**不是 `:vpn` 独占负担** |
| **`[anon:mimalloc]`（Rust 核心堆）** | 19.1 MB | **16.0 MB** | **16.0 MB** | **1.0（完全独占）** | Rust 流量/建连高峰期的缓冲池冷页；这 16 MB 是 `:vpn` **SwapPss 的最大单一来源** |
| **ArkTS Heap（含 appspawn 共享区）** | 3.2 MB | 8.1 MB | 0.9 MB | ~6～15 | `appspawn space` 为共享空间，PSS 仅 3.2 MB |
| 其余（FilePage / 栈 / 零散匿名页） | ~1.7 MB | ~7 MB | ~0.3 MB | — | 占比较小 |

**结论**：
1. `:vpn` 的 Swap 大，本质是**系统积极把后台进程冷匿名页压入 zRAM**（实测整机 zRAM 逻辑换出已用 ~3.4 GB），加上 `:vpn` 里 jemalloc 和 mimalloc 两套分配器都有「峰值分配后留下的冷数据池」。PSS 没涨反而在降，**不是内存泄漏**。
2. 真正由 `:vpn` 独占背账的是 **SwapPss 23 MB**，且这 23 MB 在 zRAM 压缩存放后实际只占物理 RAM **约 8～12 MB**。
3. 潜在代价是**冷页再访问时的 swap-in 延迟抖动**（例如重新读到那 16 MB mimalloc 冷 buffer 或 37 MB jemalloc 冷页时需解压换入）。若想压低这部分独占 Swap，方向是控制 Rust 侧空闲连接/UDP NAT/DNS 缓存容量并配合 `MemoryReclaimer` 空闲回收，而非看毛 Swap 数值焦虑。

---

### 2.4 按生命周期阶段的内存轨迹

#### 阶段 A：应用打开（冷启动）

| 动作 | 内存影响 |
|---|---|
| `ChangeCore` → `startVpnExtensionAbility` | 拉起 `:vpn` 进程，在其中加载 `libmeow.so`（14.49 MB 文件映射，代码段按需调页，`:vpn` 内该库 PSS 约 7 MB）与 `libc++_shared.so`；初始化 ArkTS 扩展运行时与 Rust `libmeow`。主进程已确认**不再映射 `libmeow.so` 与 ArkWeb 引擎**（`libquickjs.so`、`libxb_components.so` 已随包体清理彻底不在 HAP 中）。 |
| `MeowVpnService.init()` → `initClash(home, version, workers)` | 初始化 `mimalloc` 全局分配器；建 Tokio 多线程 runtime，**默认 4 worker，允许范围 1–16**（`proxy_core/meow/src/lib.rs:110-125` `DEFAULT_WORKER_THREADS=4`、`MIN=1`、`MAX=16`，非法值回退 4）。`lib.rs:129-143` 配置 `MemoryReclaimer`（`reclaim_worker` 与 `reclaim_after_workers` 均调用 `mi_collect(true)`），机制细节见阶段 D。 |
| `ClashViewModel.init()` → `initGeoIp()` | 逐个校验 3 个 GEO 文件：读文件头尾校验；缺失/损坏时用 `copyFileInChunks` 以 **1 MB 固定缓冲**（`fileUtils.ts:95` `COPY_CHUNK_SIZE`）从 `resourceDir` 复制到 `${home}`。**不会一次性把 22 MB 读进 ArkTS 堆**；但磁盘上 GEO 形成双副本约 **44.7 MB**（HAP 内一份 + home 一份），内核页缓存按需回收。 |
| `onWindowStageCreate` → `loadContent('pages/Index')` | 映射 `modules.abc`（4.84 MB）、`resources.index`（0.12 MB），构建首页 ArkUI 节点树（C++ 对象进 native heap）并加载图片资源；初始化首选项、KV/RDB 等。首页网速卡 `Speed.ets` 移除折线图后，不再注册图表实例，只跑受门控的轻量 1s 文本刷新。 |

#### 阶段 B：配置初始化与加载（`initProfile` / `loadConfig`）

- 读 `profiles/<id>/config.yaml` 到 Rust 字符串，解析 YAML 并构建规则索引；规则数十万行级别的大订阅是**冷启动 `:vpn` 原生堆瞬时峰值的主要来源**。解析完成后临时字符串/中间 AST 释放，交给 `MemoryReclaimer` 后续回收。
- `build_parser_context_at`（`meow-config/src/lib.rs:6162`）：
  - 仅当规则引用 `GEOIP`/`SRC-GEOIP` 时，用 `maxminddb::Reader::open_mmap` 映射 `Country.mmdb`，构建**只包含规则实际引用国家码**的 `CountryIndex`，然后 `drop(reader)` 释放 mmap。ASN 同理。
  - 仅当规则引用 `GEOSITE` 时，`GeositeDB::load_from_path` 用 `std::fs::read(path)` **一次性把 4.49 MB `geosite.dat` 整文件读入 Rust 堆**，再按 `allowed` 分类解析出索引。这是 GEO 加载中唯一整文件入堆的部分。
  - 未被规则引用的 GEO 数据库完全不加载。
- 配置编辑路径：`Index.ets:1052` 的 `LoadConfigStr` 事件在 `:1063` `new ArrayBuffer(fileSize)` 整文件读入 + `decodeToString` 生成 `configStr`（`:1071`），Buffer（backing store 在 native heap）与字符串（ArkTS 堆）在解码瞬间同时存活，编辑超大配置时主进程内存瞬时峰值明显。注意 `Index.ets:1124` 已有 `EventHub.off(EventKey.LoadConfigStr)`，该事件本身具备离页退订。
- `ClashViewModel` 的 `logGeoFiles()`（`:1306`）只做 `stat`，不读内容。

#### 阶段 C：开启 VPN

| 动作 | 内存影响 |
|---|---|
| `ensureConfigLoaded` → `waitForCoreSocket` | 探测创建短时 `LocalSocket`，就绪即关闭，短时堆积有限。 |
| `loadVpnOptions` → `setOptionStates` | 从 RDB 读取访问控制白/黑名单包名数组（强制追加本应用包名与元服务保护包名），序列化为 JSON 经 RPC 下发（已 `await`，确认写入成功才发 startClash）。 |
| `getTunFd` → `createVpnConnection` | 系统分配 TUN fd 与路由表，属于系统侧与内核网络栈内存。 |
| `startClash` → `tun::start(fd)` | 建 TUN 读写循环并 `engine::reset_flows()`；UDP NAT 会话受规模上限约束。 |
| protect 通道 | **已加有界并发闸门**：出站 fd 帧按 EOF 拼帧解析后进入 `scheduleProtect`——并发执行不超过 32、排队不超过 512（超限丢弃并打日志），`protectWithRetry`（最多 4 次，`PROTECT_RETRY_BUDGET_MS` 控制新重试）完成后在 `<5s` 窗口内调 `setFdMap`。内核侧 `HarmonyProtector::protect` 阻塞等待最长 5s（超时返回 `Err` 中止拨号），已区分 `cancelled` 标志避免停止后重启误判成功。 |
| `StartedClash` 事件 | `Index.ets:937` 附近 `appFlowingState.traffics.enqueue(now)`；`traffics` 为 **`new TrafficQueue(12)` 固定 12 个点的有界队列**（`AppState.ets:49`）。首页 `Speed` 卡以自身 1s 定时器读取 `traffics.getLast()` 更新上下行文本，仅当 `proxyEnabled && isForward && isHomePage` 时运行（`Speed.ets:47-60`），离开首页 Tab、退后台或关闭代理即 `clearInterval`，`aboutToDisappear` 兜底停表；卡片不再订阅全量折线数据，也不再需要 `Index` 维护 `ChartData`/`DownloadSpeed`/`UploadSpeed`。 |

#### 阶段 D：VPN 运行中

**原生侧（大部分有界 + 新回收机制）**
- `MAX_REQUESTS = 1000`、`MAX_RECENT_CONNECTIONS = 1000`（`proxy_core/meow/src/engine.rs:580-581`），`push_capped` 满时淘汰最旧项；每条含 `metadata` + `chains`，1000 条总量约数百 KB～数 MB，**有硬上限**。
- `hilog::CHANNEL_CAPACITY = 1024` broadcast（`hilog.rs:30`）；消费者滞后时广播 `Lagged` 直接跳过，不会无限堆积。
- Rust RPC `ipc::handle` 每次请求分配 64 KB 读缓冲，结束即释放；流量 1s、连接/请求定时轮询与测速会产生周期性短时分配。
- **`MemoryReclaimer` 的真实工作方式（已按 `memory_reclaim.rs` 更新，纠正旧版「每次 park 都 `mi_collect(true)`」的过时描述）**：
  1. **热路径零开销 `on_thread_park` hook**（`lib.rs:153-158` 挂载 `reclaimer.park_hook()`）：worker 线程 park 时只做一次 relaxed atomic epoch 读取 + TLS 上次 epoch 比较（约 1 ns），**只有 epoch 推进了才真正执行 `mi_collect(true)`**。
  2. **低频 scavenger 扫描（epoch-gated sweep）**：由后台低频任务根据隧道字节/连接计数与周期 `RssAnon` 检查决定是否推进 epoch 发起 `sweep()`，在 `<= 2 ms` rendezvous 内唤醒已 park 的兄弟 worker 各自回收自己的 mimalloc heap；**高吞吐下载/测速期间主动抑制**，避免影响转发性能。
  3. **`after_workers` 补充清理**：sweep 末尾通过 `spawn_blocking` 线程执行一次 `reclaim_after_workers`，顺带清理 blocking 线程池里临时解析/分配缓冲所属的 mimalloc heap。注意 `mi_collect` 负责把 mimalloc 页标记释放/归还给 OS，但**跨线程延迟释放队列、jemalloc 冷页与共享映射不在 mimalloc 管辖内**，这正是 `:vpn` 仍会保留一定 mimalloc 驻留与 Swap 的原因。

**主进程 ArkTS 堆（线性增长源已全部加上硬上限）**
- **`logListData` 有界化已完成**：上限 **3000 条**，`appendLog` 先写入非响应式 `pendingLogs`（自身亦限 1000 条），200ms 单次定时器 `flushLogs` 一次性拼合并 `slice(-3000)` 整体替换数组引用（既触发响应式刷新又避免高频单条 `push` 抖动）；`StartLog` 与 `AppLog` 统一由 `appendLog` 检查 `enableLogger !== false`；`ClearLog` 同时清空 `pendingLogs` 与定时器，`aboutToDisappear` 清理定时器。导出日志 `saveLog` 改为每 200 条分块 `writeSync`，不再 `.map().join()` 全量拼大字符串，并新增 `TRUNC` 覆写与 `finally fs.closeSync`（修复原先导出后从不 close fd 的问题）。另外修复了 `ClashViewModel.startLog` 重复开启时不关闭旧 observer 导致的日志 socket 泄漏（开启前先 `this.job?.()`）。
- **`Log.ets` 污染全局日志与原地排序已修**：原先 `searchLogs` / `loglist` 直接给 `@Consume logListData` 重新赋值，**会把搜索结果回写到 `Index` 的 `@Provide logListData`** 造成全量日志丢失，且 `.sort()` 原地改源数组。现已改为纯函数 `sortedLogs()`：`slice().sort(...)` + 非搜索/搜索条件派生新数组，绝不修改 `@Consume` 源。
- **连接/请求合并上限已对齐内核 1000 条**：`Connect.ets` 与 `Request.ets` 合并去重排序后 `.slice(0, 1000)`（`ConnectItemDataSource.pushData` 内部再兜底 1000 上限），并加了 `fetchInFlight` 防慢 RPC 轮询重入。`empty()` 同步清空 `lastDataArray`，避免清空后再触发 restore 把已清数据「复活」。
- **轮询定时器收敛与全量打印清理已完成**：两页所有恢复轮询入口统一走 `restartPolling()`（先 `stopPolling()` 再 `setInterval`，搜索态/未启用态不启动），多路定时器并跑风险消除；`sendMessageRequest` 去掉了 200ms debounce 闭包改为 EOF 即到即解析，顺带消除每个 RPC 固定多等 200ms 的延迟；`Connect.ets` 原先每 9s `JSON.stringify` 全量连接列表打到 console 的高频字符串分配也已删除。

**主进程 native heap（稳态大头，非线性泄漏）**
- 多 Tab 缓存、Navigation 栈内页面与 Skia 字形/位图缓存共同维持 ~40～59 MB 的 `native heap` PSS（另约 27 MB 换到 Swap），属当前主要常驻基线，可通过控制页面栈与图片缓存规模继续压降（见 2.5）。

#### 阶段 E：关闭 VPN

- `MeowVpnService.stopVpn()`（`MeowVpnService.ets:301-309`）有 `isStopped` 防重入：停 networkMonitor → 关闭 protect socket → `stopTun()`（唤醒停止、递增代次防旧任务清掉新会话、清 TUN 活跃标记、等待循环退出、`close(fd)`、`engine::reset_flows()` 清空会话与历史）→ `super.stopVpn()` 销毁 `vpnConnection`。
- **不会释放的部分**：
  - `:vpn` 进程本身及其 Tokio runtime、mimalloc arena、已加载的 GEO 索引、`libmeow.so` 映射全部保留（设计为常驻，供测速/配置加载/卡片使用）；被换出的 mimalloc/jemalloc 冷页也留在 zRAM 等待下次访问或继续保留。
  - 主进程的 `logListData`（现封顶 3000 条）、连接/请求列表（现各封顶 1000 条）、图片/字形缓存、Navigation 与 Tab 页面缓存保留但不会无界增长；EntryAbility 的 EventHub/CommonEvent 监听已在 onDestroy 对称退订（P1 已收敛）。
  - 主页 `Speed` 卡因 `@Consume @Watch('syncTimer') proxyEnabled` 变化会停止自身定时器并把上下行文本置为 `'0 B'`；`Index` 的 `StoppedClash` 监听不再维护旧的 `ChartData`（该状态已随折线图一并删除）。

---

### 2.5 内存与包体风险排序及优化建议（按当前进度）

#### 已完成项（无需重复排期）

| 项目 | 完成提交 / 结果 |
|---|---|
| 移除 `xb_components` / `libxb_components.so` | `31a4f184`，本地化到 `xbcompat`，HAP 不再包含该库 |
| 隔离主进程对 `libmeow.so` 的加载 | `5fb4b4e1`，主进程 smaps 实测 0 加载，`libmeow.so` 仅进 `:vpn` |
| 收敛 ArkWeb 并移除网页测速残留 | `553bdcf0`，主进程 `ArkWeb PA = 0`、无 ArkWeb 引擎初始化 |
| 移除 QuickJS 脚本链路、`@devzeng/quickjs` 与 `libquickjs.so` | `fc6cfe0a`，HAP `libs` 与依赖清单均确认移除，连带消除该 HAR 的编译/资源告警 |
| mimalloc 空闲页回收机制升级 | `53806235`，`MemoryReclaimer` epoch 门控 + 低频 scavenger + 高吞吐抑制 |
| 移除首页折线图与 `@mcui/mccharts`，改轻量实时网速卡 | `34e1c756`，去掉图表持续重绘与全量数组重算，卡片定时器有三重门控 |
| `libs/x86_64` 不进入当前 HAP | 当前产物 `libs/` 仅 arm64-v8a 的 2 个 so |

#### 仍待优化项（按收益与优先级）

| 优先级 | 状态 | 风险点 | 说明 |
|---|---|---|---|
| **P0** | **已完成（本次）** | `logListData` 无上限 | 3000 条硬上限 + 200ms 批量合并刷新 + `StartLog`/`AppLog` 统一 `enableLogger` 门控 + 导出 200 条分块写盘 + `finally closeSync`（另修复 `startLog` 旧 observer 泄漏）。 |
| **P0** | **已完成（本次）** | 连接/请求列表合并只增不减 | 合并后及 `pushData` 内双重 1000 上限截断，不再把内核已淘汰历史无限留在前端。 |
| **P1** | **已完成（本次顺带）** | `Connect.ets` / `Request.ets` 多路轮询定时器 | 统一 `restartPolling()` 先清后设，`aboutToDisappear` 幂等清理，加 `fetchInFlight` 防轮询重入。 |
| **P1** | **已完成（本次）** | EventHub / CommonEvent 监听累积与退订 | `StopedClashEntry` / `LoadClashConfig` 固定于 `EntryAbility.onCreate` 注册一次并在 `onDestroy` `EventHub.off`；commonEvent 广播不再注册 EventHub；`onDestroy` 补 `commonEventManager.unsubscribe`（含 `destroyed` 防异步订阅泄漏）与 `proxyStartedTimer` 单例去重/条件复位。 |
| **P1** | **已完成（本次）** | `Log.ets` 原地排序 + `@Consume` 回写污染 | 改纯函数 `sortedLogs()`（`slice().sort` + 搜索派生），不修改共享 `@Provide logListData`，消除搜索日志覆盖全量日志的隐藏 bug。 |
| **P1** | **已完成（本次）** | 配置全文 `ArrayBuffer` + `configStr` 双份峰值 | `Index.ets:1050-1080` `LoadConfigStr` 中 `ArrayBuffer` / `Uint8Array` / `TextDecoder` 收敛到独立块级作用域，解码赋值给 `configStr` 后立即出作用域释放引用（`finally closeSync(file)` 保持不变）；删除全量配置 `console.debug` 格式化打印，只输出字节数日志。 |
| **P2** | 主进程 `native heap` 基线偏高（~40～59 MB PSS） | `Index.ets:328, 434-551`、各 `Image` | 控制 `Navigation(pageInfos)` 栈深度，确认二级页返回时正确 pop 释放 C++ 节点树；弹窗/`bindSheet` 关闭后清理残留引用；大图按显示尺寸缩略解码（如 1024×1024 图标仅在需要时解码原尺寸），减少 PixelMap 位图驻留。精确归因可用 DevEco Profiler 的 Native Allocations 录一次「切 Tab → 进详情 → 返回」。 |
| **P2** | **大部分已完成（本次）** | protect 并发闸门与取消竞态（见 1.2 #5） | 内核 `protect` 超时本就返回 `Err` 中止拨号；本次修复了 `done/cancelled` 共用标志导致的取消误判竞态（已重编 `libmeow.so`），ArkTS 侧已加 32 并发 / 512 队列闸门与代次失效。 |
| **P2** | `:vpn` 独占 SwapPss 中的 mimalloc 冷 buffer（~16 MB） | Rust 会话/UDP NAT/DNS 缓存配置 | 合理收敛空闲连接超时、UDP NAT 老化时间与 DNS 缓存条目上限，使冷页在 mimalloc arena 中被复用/回收而非长期换到 zRAM。 |
| **P2** | `ets/sourceMaps.map` 1.66 MB 与 GEO 磁盘双副本 ~44.7 MB | HAP 打包 / `initGeoIp` | Release 打包配置排除 Debug `sourceMaps.map`；GEO 如需进一步省存储/包体可改为首次启动按需解包（会拉长首次启动时间，非运行时内存问题）。 |

### 2.6 一句话总结

**当前 HAP（约 52.6 MB）的静态大头是 GEO（42.7%）和 Rust 原生库（30.1%），而运行时的主进程物理内存大头已经变成 native heap（C++ UI 节点树、Skia 字形与图片位图缓存，PSS 约 40～59 MB，另有约 27 MB 冷页在 zRAM），而非 `libmeow.so` 或 ArkWeb（均已隔离出主进程）**；主进程 ArkTS 堆本身稳定在 ~15～19 MB，原先三处无界缓存（`logListData`、连接/请求前端合并数组）均已加上硬上限（3000 / 1000 条）与批量刷新，EventHub/CommonEvent 监听重复注册与退订不全、配置读取临时 Buffer 峰值等 P1 项也已完成收敛。`:vpn` 进程的 ~98 MB Swap 主要是共享库冷页（mapcount 40～50 分摊）与 jemalloc 冷对象被系统压入 zRAM 的正常现象，独占 SwapPss 仅 ~23 MB（物理代价约 8～12 MB）；关闭 VPN 只回收 TUN 与隧道会话，常驻进程与上述缓存不会归零。
