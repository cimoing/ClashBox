# ClashBox VPN 全链路问题与内存占用分析

> 分析基线：`140485c0`（P0/P1 告警清理后）+ 工作区未提交的 P2 废弃 API 替换改动
> 构建产物：`entry/build/default/outputs/default/entry-default-signed.hap`（57.46 MB）
> 分析日期：2026-12-24
> 后续更新：已移除 `xb_components` 依赖，HAP 降至 51.97 MB（`-5.49 MB`），`libxb_components.so` 与 `libs/x86_64` 不再打包；下文体积数据为移除前的基线快照。

---

## 第一部分：从应用打开到开启/关闭 VPN 的全链路结论

### 1.1 链路总览

整个链路横跨 **2 个进程、3 个本地 socket、4 层异步回调**：

```
【主进程 EntryAbility】
  onCreate → ClashViewModel.context = this.context
           → await ChangeCore(undefined, false)
           → startVpnExtensionAbility("ClashVpnAbility", requestId)

【:vpn 扩展进程 ClashVpnAbility】
  onCreate → SocketStubService.startService(requestId)
           → vpnService.init() → initClash(home, version, workerThreads)
           → startIpc(clash_go.sock)      // Rust IPC 监听
           → server.listen(ClashBox.sock) // ArkTS RPC 监听
           → lockVpn(requestId)           // 写 vpn_ipc.lock

【主进程 onWindowStageCreate】
  loadContent → ensureCoreReady() → ClashViewModel.init() → initGeoIp()
              → ClashCoreInit() → initProfile() → loadConfig()
              → 1s 看门狗 + 3s 延迟启动自动更新服务

【开启 VPN】
  HomePage / PXSecScreen / 卡片
    → StartVpn() → ensureConfigLoaded() → loadVpnOptions()（未 await）
    → ClashBox.sock method 13
    → MeowVpnService.onRemoteMessage → startListener() → startVpn()
    → getTunFd(config) → startClash(tunFd)
    → clash_go.sock method 13 + tunFd
    → Rust ipc::start_clash → tun::start(fd) → engine::mark_started()
    → protect 帧通道（clash_go.sock 长连接）

【关闭 VPN】
  StopVpn()（未 await）→ ClashBox.sock method 14
    → MeowVpnService.stopVpn() → stopTun() → super.stopVpn()
    → stopListener() → resolve(true)
    → 立即发 StopedClash / StopedClashEntry / checkIpInfo
```

**系统性根因**：UI 开关状态由「调用是否发出」决定，而非「TUN 是否真正建立/销毁」；同时存在多条恢复路径但共享状态不完整。

---

### 1.2 P0：直接导致假状态 / 断网 / 崩溃

| # | 位置 | 问题与后果 |
|---|---|---|
| 1 | `MeowVpnService.ets:94-104, 265-270`<br>`ipc.rs:97-113`<br>`ClashViewModel.ets:1091` | **`startClash` 三层 fire-and-forget**。`onRemoteMessage` 用 `new Promise(async...)`，只以 `startVpn()` 返回 `tunFd > -1` 判定成功；`startClash(tunFd)` 的 `tcp.connect().catch()` 只打日志；Rust `start_clash` 成功时**不回包**，ArkTS `handleProtectMessage` 把空 `result` 直接忽略。结果：`tun::start` 失败时 UI 开关、卡片、计时器、常驻通知全显示「已开启」，但小钥匙与流量都不通。 |
| 2 | `ClashViewModel.ets:1142-1152`<br>`Index.ets:972` | **`StopVpn()` 不 await**。发完 `stopClash()` 立即发 `StopedClash` / `checkIpInfo` 并清流量定时器，此时 `stopTun()` / `vpnConnection.destroy()` 可能尚未完成，出口 IP 查询会走进尚未拆除的 TUN，出现「已关闭但显示代理 IP / 仍有流量」。 |
| 3 | `ClashViewModel.ets:1128, 1136` | **`loadVpnOptions()` 未 await `setOptionStates`**。两次调用走不同 unix socket 连接，不保证服务端先处理完，导致 `ParseConfig()` 的 `getVpnOptions()` 可能读到旧的 tunIp / 路由 / 访问控制列表；异常成为未捕获 rejection。 |
| 4 | `MeowVpnService.ets:78`<br>`SocketStubService.ets:36`<br>`SocketProxyService.ets:474` | **`:vpn` 进程 IPC 入站 JSON 解析在 try 之外**。`JSON.parse` 位于 `try` 前，且 `sendMessageRequest` 发送帧**不带 EOF 分帧**，一旦 LocalSocket 消息被拆分，就在扩展进程抛出未捕获异常并导致 `:vpn` 崩溃，触发整条恢复链。 |
| 5 | `MeowVpnService.ets:296-308`<br>`protect.rs:38` | **protect 5s 超时后的 fd 复用窗口**。超过 `PROTECT_GO_WAIT_MS=5000` 才成功时跳过 `setFdMap`，但 Rust 侧 `HarmonyProtector::protect` 超时后仍可能继续拨号 → 该 fd 未绕过 TUN → 流量回环进 TUN，直连与代理全断。 |

---

### 1.3 P1：状态不一致与恢复竞态

| # | 位置 | 问题与后果 |
|---|---|---|
| 6 | `Index.ets:1282`<br>`EntryAbility.ets:367` | **开关状态五处各自维护**：`Index.proxyEnabled`、`ClashViewModel.vpnStarted`、`cardManager.getProxyEnabled()`、`MeowVpnService.isStopped`、系统 VpnConnection。`proxyEnabled` 只在 `onPageShow` 用 `vpnStarted` 覆盖一次；卡片在当前 UI 可见时启停不会同步。`EntryAbility.onDestroy()` 还无条件把卡片写成关闭，但 `:vpn` 隧道仍在跑。 |
| 7 | `EntryAbility.ets:90, 487`<br>`ClashViewModel.ets:168, 885, 508-517` | **冷启动时序重叠**：`onCreate` 先 `await ChangeCore(undefined,false)`，此时 `ClashViewModel.init()` 未执行，`onConnectionRefused` 未注册；就绪轮询仅 3s，超时后 `ensureCoreReady` 可能再次拉起。`isChangeCore=true` 会让看门狗首次检测到离线时只把标志置 false 而不重启，白吞一次故障。 |
| 8 | `ClashViewModel.ets:948-982, 1067-1069` | **恢复路径仍可能叠加**：`ReStartVpn()` 不受 `changeCoreInFlight` 与退避/熔断限制，仅靠 `restartVpnInFlight` + 12s cooldown；`StartVpn` 失败后无间隔连调两次 `startClash()`，叠加 `tryConnect` 的 3 次重试，放大 EAWorkers 与 2s 冷却。 |
| 9 | `EntryAbility.ets:157`<br>`ClashViewModel.ets:1085`<br>`EntryAbility.ets:489` | **EventHub / CommonEvent 重复注册**：`commonEventManager.subscribe` 回调内每次 `EventHub.on(StopedClashEntry)`，`onDestroy` 未退订 `subscriber`；`StartVpn` 每次启动注册 `StopedClashEntry`；`ClashCoreInit` 每次初始化注册 `LoadClashConfig`。反复启停后监听器线性累积。 |
| 10 | `SocketProxyService.ets:48`<br>`MeowVpnService.ets:73, 225-229` | **切网双通道去抖不同步**：两个 `NetworkChangeMonitor(800)` 各自独立；UI 侧只进 5s 宽限 + `setNetIpMacInfo`，`:vpn` 侧 `closeConnections()` + `updateDns()`。`ignoreStartupNetworkChange` 只吞第一次 netAvailable，开机连发时第二次会清掉刚建立的隧道连接。 |

---

### 1.4 P2：长稳与体验

- `MeowVpnService.ets:187-196`：重复启动时固定 `sleep(500)`，而非等待旧 TUN 真正释放；`startListener()` 在 `startVpn()` 前调用，若 `getTunFd` 失败则 traffic listener 遗留。
- `EntryAbility.onDestroy()` 未停止 `ClashViewModel.proxyStartedTimer`；`Index.logListData` 无上限增长。
- `AppState.ets:284`：`ResetConfig()` 调 `StopVpn()` 未 await 就清空配置库与 AppStorage。
- `SocketStubService.ets:45-50`：启动失败 catch 只打日志不向上抛，`ClashVpnAbility.onCreate` 仍打印「启用核心成功」，且失败分支未清理 `vpn_ipc.lock`。

---

### 1.5 修复优先级

| 批次 | 内容 | 收益 |
|---|---|---|
| 1 | Rust `start_clash` 成功回包 + `MeowVpnService.startClash` 等待确认 + `StartVpn`/`StopVpn` 全链路 await | 消除「假开启」「假关闭」 |
| 2 | `onRemoteMessageRequest` 入站加 try/catch + `EOF` 分帧缓冲 | 消除 `:vpn` 进程解析崩溃 |
| 3 | `loadVpnOptions` await + 开关状态统一由 `StartedClash`/`StopedClash` 事件驱动 + `onDestroy` 不覆盖真实 VPN 状态 | 消除状态错位与旧配置生效 |
| 4 | EventHub/CommonEvent 去重退订、`ReStartVpn` 纳入统一闸门、切网单一权威通道 | 消除恢复叠加与长稳泄漏 |

---

## 第二部分：内存占用分析（按生命周期展开）

### 2.1 静态体积基线（HAP 57.46 MB，全部 Stored 无二次压缩）

| HAP 路径 | 大小 | 占比 | 是否进入运行时内存 |
|---|---:|---:|---|
| `resources/resfile/`（3 个 GEO） | 23.65 MB | 41.2% | 按需 mmap / 部分解析，见 2.3 |
| `libs/arm64-v8a/` | 16.22 MB | 28.2% | 动态库映射，代码段按需分页 |
| `ets/modules.abc` + `widgets.abc` | 6.26 MB | 10.9% | 字节码按需加载 |
| `resources/rawfile/` | 5.08 MB | 8.8% | 按需读取 |
| `ets/sourceMaps.map` | 2.35 MB | 4.1% | **仅 Debug，真机不加载** |
| `libs/x86_64/` | 1.43 MB | 2.5% | **仅模拟器，arm64 不加载** |
| `resources/base` + `dark` + `resources.index` | 2.46 MB | 4.3% | `resources.index` 常驻（0.12 MB） |

GEO 明细：`Country.mmdb` 7.30 MB、`GeoLite2-ASN.mmdb` 9.75 MB、`geosite.dat` 4.28 MB。
`libs/arm64-v8a` 明细：`libmeow.so` 13.81 MB、`libc++_shared.so` 1.20 MB、`libxb_components.so` 0.20 MB（`libquickjs.so` 1.00 MB 已随无调用方的订阅脚本功能一并移除）。
> 注意：`libmeow.so` 的 NEEDED 包含 `libc++_shared.so`（取自 OHOS NDK `native/llvm/lib/aarch64-linux-ohos/libc++_shared.so`），已放入 `proxy_core/libs/arm64-v8a/` 随仓打包；该库原先由 quickjs HAR 顺带带入 HAP，移除 QuickJS 后必须保留，否则 `:vpn` 进程无法加载 `libmeow.so`，表现为「VPN服务未启动」、代理页为空。

> 关键结论：**HAP 体积 ≠ 运行时内存**。真正对常驻内存有决定性影响的是 `.so` 映射、GEO 索引、ArkTS 堆对象与缓存，而非 5 MB 的 rawfile 或 2.35 MB 的 sourceMaps。

---

### 2.2 内存域划分

应用实际有 **3 个独立内存域**：

1. **主进程 ArkTS 堆**（`EntryAbility` / `Index` / 各页面）
   - UI 组件树、`@Provide`/`@Consume` 状态、`logListData`、连接/请求列表、YAML 文本、图片解码缓存、RPC 临时数组与 socket 对象。
2. **`:vpn` 扩展进程 ArkTS 堆**（`ClashVpnAbility` / `SocketStubService` / `MeowVpnService`）
   - `clientPool`、`startClash` 的 protect socket 与 Promise 链、VPN 配置对象、切网回调。
   - 该进程**常驻**，与 UI Ability 生命周期解耦；即使关闭 VPN 也不会退出，因此其堆不会随 UI 关闭归零。
3. **`:vpn` 进程内 `libmeow.so` 原生堆 + 文件映射**
   - mimalloc 分配器 + Tokio runtime；MMDB mmap；GEO 索引；TCP/UDP 会话表；请求/连接环形缓冲；日志 broadcast channel。

---

### 2.3 按生命周期阶段的内存轨迹

#### 阶段 A：应用打开（冷启动）

| 动作 | 内存影响 |
|---|---|
| `ChangeCore` → `startVpnExtensionAbility` | 拉起 `:vpn` 进程，加载 `libmeow.so`（13.81 MB 映射，代码段按需调页）、`libc++_shared.so`、`libxb_components.so`；Lua/ArkTS 运行时初始化。（原 `libquickjs.so` 随订阅脚本功能移除，不再映射。） |
| `MeowVpnService.init()` → `initClash(home, version, workers)` | 初始化 `mimalloc::MiMalloc`；`runtime()` 建 Tokio 多线程 runtime，**默认 4 worker，用户可配 1–16**（`lib.rs:25-27`、`MeowRuntimeConfig.ets`）。每个 worker 自带栈与 mimalloc 堆；`on_thread_park` 挂 `MemoryReclaimer` 调 `mi_collect(true)` 回收空闲页。 |
| `ClashViewModel.init()` → `initGeoIp()` | 逐个校验 3 个 GEO 文件：`geoContentError` 读 64 B 头 + 128 KB 尾（短时）；缺失/损坏时用 `copyFileInChunks` 以 **1 MB 固定缓冲**从 `resourceDir` 复制到 `${home}`（`fileUtils.ts` `COPY_CHUNK_SIZE`）。**不会一次性把 22 MB 读进 ArkTS 堆**，但磁盘上 GEO 由 23.65 MB 放大为 ~47 MB（HAP 内副本 + home 副本），页缓存由内核按需回收。 |
| `onWindowStageCreate` → `loadContent('pages/Index')` | 加载 `modules.abc`（6.24 MB 字节码映射）、`resources.index`（0.12 MB）、页面组件树与图片资源；`Xb_KVdbUtil` / 首选项 / `accessControlRdb` 初始化。 |

#### 阶段 B：配置初始化与加载（`initProfile` / `loadConfig`）

- 读 `profiles/<id>/config.yaml` 到 Rust 字符串，解析 YAML 并构建规则索引；配置订阅较大时（数十万行规则）是**冷启动原生堆峰值的主要来源**。
- `build_parser_context_at`（`meow-config/src/lib.rs:6162-6235`）：
  - 仅当规则引用 `GEOIP`/`SRC-GEOIP` 时，用 `maxminddb::Reader::open_mmap` 映射 `Country.mmdb`，构建**只包含规则实际引用国家码**的 `CountryIndex`，然后 `drop(reader)` 释放 mmap。ASN 同理。
  - 仅当规则引用 `GEOSITE` 时，`GeositeDB::load_from_path` 用 `std::fs::read(path)` **一次性把 4.28 MB `geosite.dat` 整文件读入 Rust 堆**，再按 `allowed` 分类解析出索引。这是 GEO 加载中唯一整文件入堆的部分。
  - 未被引用的 GEO 数据库完全不加载。
- 订阅更新 / 配置编辑路径：`Index.ets:1063-1093` 的 `LoadConfigStr` 事件会 `new ArrayBuffer(fileSize)` 整文件读入 + `decodeToString` 生成 `configStr`，同时保留 Buffer 与字符串两份，编辑大配置时主进程堆瞬时翻倍。
- `ClashViewModel.loadConfig()` 内 `logGeoFiles()` 只做 `stat`，无内容读取。

#### 阶段 C：开启 VPN

| 动作 | 内存影响 |
|---|---|
| `ensureConfigLoaded` → `waitForCoreSocket` | 每次探测创建 1 个 `LocalSocket`；50 ms 延迟 close，短时堆积有限。 |
| `loadVpnOptions` → `setOptionStates` | 读取访问控制数据库白/黑名单包名数组，序列化为 JSON 发 RPC。 |
| `getTunFd` → `createVpnConnection` | 系统分配 TUN fd 与路由表，属于系统侧内存。 |
| `startClash` → `tun::start(fd)` | `dup(fd)`；`engine::reset_flows()` 清空会话；建 Tokio TUN 读写循环；`MAX_FLOWS = 1024` 限制 UDP NAT 表规模。 |
| protect 通道 | **突发风险点**：每个出站 fd 独立调用 `handleProtectMessage` → `protectWithRetry`（最多 4 次）+ `waitProtectSettle` 定时器（最长 4.8 s）。UDP 突发时每个 fd 一个 Promise 链与定时器；Rust 侧 `HarmonyProtector::protect` 用 `tokio::task::block_in_place` 阻塞 worker 线程最多 5 s，线程与帧缓冲同时抬升。 |
| `StartedClash` 事件 | `Index.ets:938-948` 启动 1 s 流量轮询；`appFlowingState.traffics = new TrafficQueue(12)` 有界，仅 12 个点；发布常驻通知。 |

#### 阶段 D：VPN 运行中

**原生侧（有界）**
- `MAX_REQUESTS = 1000`、`MAX_RECENT_CONNECTIONS = 1000`（`engine.rs:580-584`），`VecDeque` 满时淘汰最旧项；但每条 `Value` 含完整 `metadata` + `chains` 字符串，1000 条约数百 KB～数 MB。
- `hilog::CHANNEL_CAPACITY = 1024` broadcast；日志观察者滞后时 `Lagged` 直接跳过，不堆积。
- `ipc::handle` 每次 RPC 分配 **64 KB** 读缓冲，请求结束即释放；高频轮询（流量 1 s / 连接 9 s / 请求 9 s / 卡片测速 0.8 s）会产生周期性 64 KB 短时分配。
- `mimalloc` + `MemoryReclaimer` 在 worker park 时主动 `mi_collect(true)`，有助于把空闲页还给 OS。

**主进程 ArkTS 堆（无界/半无界 — 主要风险区）**
- **`logListData` 无上限**（`Index.ets:286, 997, 1009`）：内核日志观察者 + `EventKey.AppLog` 持续 `push`，只有用户手动 `ClearLog` 才清空。长时间开启 VPN 时这是最大的堆增长源。
- **`Log.ets:205-207` 原地 `sort` + `lastLogListData` 双引用**：排序时直接改 `@Consume logListData`，并保留 `lastLogListData` 指向同一数组；`universalSearch` 还会再生成新数组，峰值出现 2～3 份日志对象同时存活。
- **`Connect.ets:121-140` / `Request.ets:92-105` 合并累积无上限**：每 9 s 把内核返回列表与本地 `getTotslData()` 合并去重后 `pushData`，**只增不减**（内核侧环形缓冲已淘汰的旧项仍留在前端数组里）。`ConnectItemDataSource` 同时持有 `dataArray` 与 `lastDataArray`。打开连接/请求页长时间不清理，数组会持续增长。
- **定时器重复创建**：`Connect.ets:87, 103, 129, 167`、`Request.ets:50, 68, 86, 129` 多处 `setInterval` 前未先 `clearInterval(this.intervalId)`；搜索/还原反复切换会有多路轮询同时跑，每路都创建 `LocalSocket` 并解析 JSON。
- **RPC 客户端开销**：`SocketProxyService.sendMessageRequest` 每次新建 `LocalSocket` + `debounce(200ms)` 闭包 + `textDecoder`；`closeLocalSocket` 延迟 50 ms 关闭。高频下同时在途 socket 与闭包数量与轮询路数成正比。
- **EventHub 监听器累积**（见 1.3 #9）：每次启停/初始化都追加闭包，闭包捕获 `this`（页面/Ability），会阻止页面实例释放。
- **图片解码缓存**：HAP 中 PNG 4.81 MB + JPG 0.97 MB（60+5 个文件），列表图标/节点图标解码后驻留 ArkUI 图像缓存；`Index.ets:526` 的 `.cachedCount(0)` 只作用于单个 List，不覆盖全局图片缓存。

#### 阶段 E：关闭 VPN

- `stopTun()` → Rust `tun::stop()` (`tun.rs:123-150`)：`STOP_NOTIFY` 唤醒、`GENERATION+1` 使旧任务无法清掉新会话、`protect::set_tun_active(false)`、等待 TUN 循环退出（超时 abort）、`close(owned)`、`engine::reset_flows()` 清空 TCP 连接与 UDP `nat_table`、清空请求/连接历史。原生流量内存应回落到基线。
- `super.stopVpn()` → `vpnConnection.destroy()`，系统回收 TUN；`closeVpnLocalSocket` 延迟 50 ms 关闭 protect 长连接。
- **不会释放的部分**：
  - `:vpn` 进程与 `libmeow.so` 原生 runtime、GEO 索引、`mimalloc` 堆全部保留（设计为常驻，供测速/配置加载/卡片使用）。
  - 主进程 `logListData`、连接/请求数据源、EventHub 监听器、EventHub 注册、图片缓存全部保留。
  - `EventHub.StopedClash` 只清 `trafficJob`、`proxyStartingDuration`、图表与通知，不清业务数据缓存。
- 若 `StopVpn` 后 `ClashViewModel.proxyStartedTimer` 未 reset（仅在 `StopedClashEntry` 监听里 reset，而该监听重复注册），计时器与相关闭包继续存活。

---

### 2.4 内存风险排序与优化建议

| 优先级 | 风险点 | 位置 | 建议 |
|---|---|---|---|
| **P0** | `logListData` 无上限 | `Index.ets:286, 997, 1009` | 改为有界环形缓冲（如 2000～3000 条，超出 `shift` 或分段淘汰），并按 `@Trace` 安全方式更新；导出日志时按需流式读取而非 `.map` 全量拼接（`Index.ets:1252`）。 |
| **P0** | 连接/请求列表合并只增不减 | `Connect.ets:121-140`、`Request.ets:92-105` | 以内核返回的 1000 条为上限做交集/截断，不再无界合并历史；`pushData` 内限制 `dataArray` 最大长度。 |
| **P1** | `Connect.ets` / `Request.ets` 定时器重复创建 | `Connect.ets:87,103,129,167`、`Request.ets:50,68,86,129` | 统一 `restartPolling()`：先 `clearInterval` 再 `setInterval`；`aboutToDisappear` 只清一次。 |
| **P1** | EventHub / CommonEvent 监听累积 | `EntryAbility.ets:157`、`ClashViewModel.ets:1085`、`EntryAbility.ets:489` | 启动/初始化阶段只注册一次；`onDestroy` 对称 `EventHub.off` 与 `commonEventManager.unsubscribe`。 |
| **P1** | `Log.ets` 原地排序 + 双数组副本 | `Log.ets:198-238` | 用 `this.logListData.slice().sort(...)` 生成新数组后赋给展示数组，避免原地修改 `@Consume`。 |
| **P1** | 配置全文 `ArrayBuffer` + `configStr` 双份 | `Index.ets:1063-1093` | 用 `readText()` 直接解码并释放 Buffer，避免同时持有两份大文本。 |
| **P2** | protect 突发 Promise/定时器风暴 | `MeowVpnService.ets:252-312` | 与 Rust 侧 `MAX_CONCURRENT_UDP_DIALS = 16` 对齐，在 ArkTS 侧对 `handleProtectMessage` 也加并发闸门；内核在 protect 5 s 超时后应放弃该次连接而非继续拨号。 |
| **P2** | GEO 磁盘双副本 ~47 MB | `ClashViewModel.initGeoIp` | 若后续优化安装体积，可只随 HAP 携带一份，启动时首次按需下载/解包至 home；代价是首次启动变慢。 |
| **P2** | `libs/x86_64` + `sourceMaps.map` 3.78 MB | HAP 打包 | Release 构建排除 Debug sourceMaps 与非目标 ABI（若不需要模拟器）。 |
| **已处理** | `libquickjs.so` | HAP 打包 | 无调用方的订阅 JS 脚本链路（`ScriptExecutor` / `executeScriptAndInject` / `reapplyScript` 等）已清理，`@devzeng/quickjs` 依赖移除，HAP 不再包含该库。 |
| **P2** | `libxb_components.so` | HAP 打包 | 主仓 0 调用 `libxb_components.so`，可移除以减少映射与包体。 |

### 2.5 一句话总结

**静态体积由 GEO 资源（41.2%）与原生库（28.2%）主导，但运行时内存风险集中在主进程 ArkTS 堆的三处无界缓存——`logListData`、连接/请求合并列表、重复注册的 EventHub 监听器**；`:vpn` 进程的原生内存因 `mimalloc` 主动回收、MMDB mmap 即用即弃、请求/连接环形缓冲 1000 上限而相对可控，主要峰值来自配置加载时的 YAML 解析与 4.28 MB `geosite.dat` 整文件读入。关闭 VPN 只回收 TUN 与流量会话，常驻进程与 UI 缓存不会归零。
