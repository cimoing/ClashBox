import { Logger } from '../utils/Logger'
import { vpnExtension, socket } from '@kit.NetworkKit';
import {
  startTun, stopTun, setFdMap, getVpnOptions, startLog, getProxies, getTraffic,
  getTotalTraffic,
  getExternalProviders,
  asyncTestDelay,
  updateConfig,
  initClash,
  changeProxy,
  forceGc,
  updateExternalProvider,
  getCountryCode,
  updateGeoData,
  sideLoadExternalProvider,
  getConnections,
  closeConnections,
  closeConnection,
  validateConfig,
  registerMessage,
  getRequestList,
  clearRequestList,
  startListener,
  stopListener,
  updateDns
} from './NativeCore';
import { Address, AddressWithPrefix, CommonVpnService, cidrToRoute, VpnConfig } from './CommonVpnService';
import { JSON, util } from '@kit.ArkTS';
import { RpcRequest, RpcResult } from './RpcRequest';
import { ClashRpcType } from './IClashManager';
import { ConnectionInfo, LogInfo, Proxy, Provider, ProxyGroup, ProxyMode, ProxyType, Traffic } from '../models/Common';
import { getHome, getProfilePath } from '../appPath';
import { ClashConfig, Tun, UpdateConfigParams } from '../models/ClashConfig';
import { readFile, readFileUri, readText } from '../fileUtils';
import { NetworkChangeMonitor } from './NetworkChangeMonitor';
import { getMeowWorkerThreads } from './MeowRuntimeConfig';
import { Fd, VpnOptions } from './VpnIpcShared';

export { AccessControl, Fd, VpnOptions, ParseProxyGroup } from './VpnIpcShared';

/** Go SocketHook 等待 protect 的上限，见 lib_linux.go */
const PROTECT_GO_WAIT_MS = 5000
/** 仅用于决定是否发起新的 protect 重试 */
const PROTECT_RETRY_BUDGET_MS = 4000
/** 等待进行中的 protect 结束，留出余量避免踩到内核 5s 等待窗口 */
const PROTECT_SETTLE_WAIT_MS = 4800
/** 请求/回包统一以 EOF 作为帧分隔符 */
const EOF_DELIMITER = "EOF"
/** 单条入站 RPC 最大字符数，超出即丢弃残包防止内存膨胀 */
const MAX_RPC_BUFFER_LEN = 1024 * 1024
/** 等待 clash_go.sock 回 startClash 确认的上限 */
const START_CLASH_ACK_TIMEOUT_MS = 15000
/** protect 全局最大并发与排队上限（防止 UDP 突发打满 Promise/IPC） */
const MAX_PROTECT_CONCURRENCY = 32
const MAX_PROTECT_QUEUE = 512

interface ClientRequestSession {
  buffer: string
  decoder: util.TextDecoder
}

interface ProtectTask {
  id: number
  value: number
  startedAt: number
  generation: number
}

export class MeowVpnService extends CommonVpnService {
  vpnConnection: vpnExtension.VpnConnection | undefined
  public configPath: string = ""
  protectSocketPath: string = ""
  private clashSocket: socket.LocalSocket | undefined
  private requestSessions: Map<number, ClientRequestSession> = new Map()
  private protectQueue: ProtectTask[] = []
  private protectActive: number = 0
  private protectGeneration: number = 0
  private networkMonitor: NetworkChangeMonitor = new NetworkChangeMonitor(800)
  /** VPN 刚拉起时系统会在注册监听后连发 netAvailable/属性变化，用时间窗整体忽略而非只吞一次 */
  private ignoreNetworkChangeUntil: number = 0
  private static readonly STARTUP_NETWORK_IGNORE_MS: number = 4000

  override onClientClosed(clientId: number): void {
    this.requestSessions.delete(clientId)
  }

  override async onRemoteMessageRequest(client: socket.LocalSocketConnection, message: socket.LocalSocketMessageInfo): Promise<void> {
    // 同步完成「解码 + 切帧 + 更新 session.buffer」，本段不跨 await，因此同一 client 并发回调不会交错改缓冲。
    let session = this.requestSessions.get(client.clientId)
    if (session === undefined) {
      session = { buffer: '', decoder: new util.TextDecoder() }
      this.requestSessions.set(client.clientId, session)
    }
    session.buffer += session.decoder.decodeToString(new Uint8Array(message.message), { stream: true })

    const frames: string[] = []
    let delimiterIdx = session.buffer.indexOf(EOF_DELIMITER)
    while (delimiterIdx >= 0) {
      const frame = session.buffer.substring(0, delimiterIdx).trim()
      session.buffer = session.buffer.substring(delimiterIdx + EOF_DELIMITER.length)
      if (frame !== '') {
        frames.push(frame)
      }
      delimiterIdx = session.buffer.indexOf(EOF_DELIMITER)
    }

    if (session.buffer.length > MAX_RPC_BUFFER_LEN) {
      Logger.error('ClashVPN', `ClashVPN rpc buffer overflow from client=${client.clientId}, dropping`)
      session.buffer = ''
    } else if (frames.length === 0 && session.buffer.trim() !== '') {
      // 兼容不带 EOF 的旧客户端：整段已是完整 JSON 时立即派发；否则视为半包留给下一 chunk。
      try {
        const probe = JSON.parse(session.buffer) as RpcRequest
        if (probe && typeof probe.method === 'number') {
          frames.push(session.buffer)
          session.buffer = ''
        }
      } catch (_) {
        // 半包，等待后续数据
      }
    }
    if (session.buffer === '') {
      // 完整请求已切走，及时释放会话，避免短连接残留堆积
      this.requestSessions.delete(client.clientId)
    }

    for (const frame of frames) {
      await this.handleRpcFrame(client, frame)
    }
  }

  /** 单帧处理保证不向外抛错，避免 SocketStubService 侧未捕获异常把 :vpn 进程打挂 */
  private async handleRpcFrame(client: socket.LocalSocketConnection, frame: string): Promise<void> {
    let code: number = -1
    try {
      const request = JSON.parse(frame) as RpcRequest
      if (!request || typeof request.method !== 'number') {
        throw new Error('invalid rpc request: missing numeric method')
      }
      code = request.method
      const result = await this.onRemoteMessage(code, request.params ?? [])
      await this.sendClient(client, JSON.stringify({ result: result, error: undefined }))
    } catch (e) {
      const err = e as Error
      const message = err?.message ?? String(e)
      Logger.error('ClashVPN', `socket stub ${code} failed: ${message}`)
      try {
        await this.sendClient(client, JSON.stringify({ error: message }))
      } catch (sendErr) {
        Logger.warn('ClashVPN', `socket stub reply error failed: ${(sendErr as Error)?.message ?? String(sendErr)}`)
      }
    }
  }
  /** 防止多次调用 stopVpn 导致 stopTun 重复执行 */
  private isStopped: boolean = false
  /** 当前 TUN 隧道真实运行标记：仅在核心确认 startClash 成功后置 true，stopVpn/启动回滚置 false */
  private tunnelActive: boolean = false
  /** 启停操作串行队列与后到 stop 优先标记：杜绝 startVpn 与 stopVpn 并发改 vpnConnection/TUN */
  private vpnControlChain: Promise<void> = Promise.resolve()
  private pendingStop: boolean = false

  private enqueueVpnControl(task: () => Promise<boolean>): Promise<boolean> {
    const prev = this.vpnControlChain
    let release: () => void = () => {}
    this.vpnControlChain = new Promise<void>((resolve) => {
      release = resolve
    })
    return prev.then(task).finally(() => {
      release()
    })
  }

  async onRemoteMessage(code: number, data: (string | number | boolean)[]): Promise<string | number | boolean> {
    switch (code) {
      case ClashRpcType.queryVpnRunning: {
        // 查询类立即响应（不入启停队列），供 UI/卡片对账真实隧道状态
        return this.tunnelActive && !this.isStopped && this.vpnConnection !== undefined
      }
      case ClashRpcType.startClash: {
        this.pendingStop = false
        return await this.enqueueVpnControl(async (): Promise<boolean> => {
          if (this.pendingStop) {
            Logger.warn('ClashVPN', 'ClashVPN startClash skipped: superseded by pending stop')
            return false
          }
          startListener()
          const ok = await this.startVpn()
          if (!ok) {
            // 启动失败立即停掉已拉起的 listener，避免无 TUN 空转
            try {
              stopListener()
            } catch (e) {
              Logger.warn('ClashVPN', `stopListener after failed start failed: ${(e as Error)?.message ?? String(e)}`)
            }
          }
          // 执行 startVpn 期间若收到了新的 stop 请求，立即回滚本次 TUN，保证停止意图最终生效
          if (this.pendingStop) {
            Logger.warn('ClashVPN', 'ClashVPN startClash rolled back: stop arrived during start')
            this.stopVpn()
            try {
              stopListener()
            } catch (_) {}
            return false
          }
          return ok
        })
      }
      case ClashRpcType.stopClash: {
        // 同步标记停止意图，唤醒任何正在执行中的启动分支在结束后立即回滚
        this.pendingStop = true
        return await this.enqueueVpnControl(async (): Promise<boolean> => {
          // ★ 先停止 tun 再停止 listener；全部同步完成后才 resolve，UI await 回包即可确认 TUN 已拆除
          this.stopVpn()
          stopListener()
          return true
        })
      }
      default: {
        return "不支持当前操作"
      }
    }
  }

  ParseConfig(): VpnConfig {
    let vpnConfig = new VpnConfig();
    let option = JSON.parse(getVpnOptions()) as VpnOptions
    // 根据 ipv6 开关决定是否启用 IPv6 地址和路由
    const vpnIpv6Enabled = option.ipv6 !== false
    if (option.ipv6Address == undefined || option.ipv6Address == "") {
      option.ipv6Address = "fdfe:dcba:9876::1/126"
    }
    if (option.routeAddress == undefined) {
      option.routeAddress = []
    }
    if (option.ipv4Address != "") {
      const ips = option.ipv4Address.split("/")
      Logger.debug('ClashVPN', "tunIp ", ips)
      const prefixLength = ips.length > 1 ? parseInt(ips[1]) : 30
      vpnConfig.addresses[0] = new AddressWithPrefix(new Address(ips[0], 1), prefixLength)
      vpnConfig.isIPv4Accepted = true
    }
    if (vpnIpv6Enabled && option.ipv6Address != "") {
      const ips = option.ipv6Address.split("/")
      const prefixLength = ips.length > 1 ? parseInt(ips[1]) : 126
      vpnConfig.addresses.push(new AddressWithPrefix(new Address(ips[0], 2), prefixLength))
      vpnConfig.isIPv6Accepted = true
    }
    const routeAddresses: string[] = []
    const addRouteAddress = (cidr: string) => {
      if (cidr != "" && !routeAddresses.includes(cidr)) {
        routeAddresses.push(cidr)
      }
    }
    // Explicit defaults avoid OHOS auto-generating only fe80::/derived IPv6 coverage.
    option.routeAddress?.forEach(addRouteAddress)
    if (option.ipv4Address != "") {
      addRouteAddress("0.0.0.0/0")
    }
    if (vpnIpv6Enabled && option.ipv6Address != "") {
      addRouteAddress("::/0")
    }
    routeAddresses.forEach((cidr) => {
      const route = cidrToRoute(cidr)
      if (route != null) {
        vpnConfig.routes.push(route)
      }
    })
    if (option.accessControl?.mode) {
      if (option.accessControl?.mode == "AcceptSelected") {
        vpnConfig.trustedApplications = option.accessControl?.acceptList
      } else {
        vpnConfig.blockedApplications = option.accessControl?.rejectList
      }
    }
    if (option.dnsServerAddress && option.dnsServerAddress != "") {
      vpnConfig.dnsAddresses = [option.dnsServerAddress]
    } else {
      vpnConfig.dnsAddresses = ["172.19.0.2"]
    }
    // ★ MTU: 优先使用用户配置(1280-65535), 缺省 1400
    vpnConfig.mtu = (option.mtu && option.mtu >= 1280 && option.mtu <= 65535) ? option.mtu : 1400
    if (option.systemProxy || option.allowBypass) {
      // TODO ohos 不支持
      // not use option.bypassDomain option.port
    }
    Logger.debug('vpnConfig', `JSON.stringify(vpnConfig)`)
    return vpnConfig;
  }
  override async startVpn(): Promise<boolean> {
    // ★ 重置停止标记，允许下次 stopVpn 正常关闭资源
    this.isStopped = false
    if (this.vpnConnection) {
      try {
        this.vpnConnection.destroy()
      } catch (e) {
        Logger.warn('ClashVPN', `startVpn 清理旧 VpnConnection 失败: ${String(e)}`)
      }
      this.vpnConnection = undefined
      // 系统级 VPN 连接销毁后需要时间回收 TUN 路由/protect 通道，
      // 立即重建（卡片冷启动→关闭→UI 再启动场景）会叠加残留状态，
      // 后台大流量时 protect 超时 → 流量回环 → 代理与直连全断
      await new Promise<void>((resolve) => {
        setTimeout(resolve, 500)
      })
    }
    let config = this.ParseConfig();
    let tunFd = -1
    try {
      tunFd = await super.getTunFd(config)
      if (tunFd > -1) {
        this.ignoreNetworkChangeUntil = Date.now() + MeowVpnService.STARTUP_NETWORK_IGNORE_MS
        // 等核心在 clash_go.sock 回 startClash 确认帧后才算启动成功，失败立即回滚 TUN 与 vpnConnection
        const coreStarted = await this.startClash(tunFd)
        if (coreStarted) {
          this.tunnelActive = true
          this.startNetworkMonitor()
          return true
        }
        this.stopVpn()
        return false
      }
      return false
    } catch (error) {
      Logger.error('ClashVPN', "ClashVPN  error ", error)
      this.stopVpn()
      return false
    }
  }

  private startNetworkMonitor(): void {
    this.networkMonitor.start(async () => {
      await this.onNetworkChanged()
    })
  }

  /**
   * 切网交接（扩展进程唯一权威路径）：NAPI 直接关连接 + 刷 DNS。
   * UI 进程只做看门狗宽限期，不再经 clash_go.sock 重复 clearConnections/setSystemDns。
   * 不在此处销毁/重建 VPN 连接，避免与 UI 看门狗叠加成启停竞态。
   */
  private async onNetworkChanged(): Promise<void> {
    if (this.isStopped || Date.now() < this.ignoreNetworkChangeUntil) {
      Logger.info('ClashVPN', 'ClashVPN ignore network change in startup window or stopped')
      return
    }
    Logger.info('ClashVPN', 'ClashVPN network changed, refreshing DNS and connections via NAPI')
    try {
      const closeStartedAt = Date.now()
      closeConnections()
      Logger.info('ClashVPN', `ClashVPN closeConnections cost ${Date.now() - closeStartedAt} ms`)
    } catch (e) {
      Logger.warn('ClashVPN', `ClashVPN closeConnections on net change failed: ${(e as Error).message}`)
    }
    try {
      const dnsList = await NetworkChangeMonitor.readSystemDnsList()
      // 空列表也要下发：内核会回到平台发现，避免继续使用上一张网的解析器
      updateDns(dnsList)
    } catch (e) {
      Logger.warn('ClashVPN', `ClashVPN updateDns on net change failed: ${(e as Error).message}`)
    }
  }

  /**
   * 向 clash_go.sock 发起 startClash 并等待核心确认：
   * - 收到带 method 的 RPC 回包且无 error → resolve(true)
   * - 收到 error 帧 / connect 失败 / socket 断开 / 超时 → reject（由 startVpn 统一回滚）
   * 确认后该 socket 继续常驻接收 protect 帧，按 EOF 跨 chunk 拼帧，半包不丢。
   */
  startClash(tunFd: number): Promise<boolean> {
    closeVpnLocalSocket(this.clashSocket)
    const tcp: socket.LocalSocket = socket.constructLocalSocketInstance()
    this.clashSocket = tcp
    const decoder = new util.TextDecoder()
    const sessionGeneration = this.protectGeneration
    let buffer = ''

    return new Promise<boolean>((resolve, reject) => {
      let ackSettled = false
      const timeoutId = setTimeout(() => {
        if (!ackSettled) {
          ackSettled = true
          reject(new Error(`startClash ack timeout (${START_CLASH_ACK_TIMEOUT_MS}ms)`))
        }
      }, START_CLASH_ACK_TIMEOUT_MS)

      const failStart = (err: Error): void => {
        if (!ackSettled) {
          ackSettled = true
          clearTimeout(timeoutId)
          reject(err)
        }
      }

      tcp.on('message', (value: socket.LocalSocketMessageInfo) => {
        buffer += decoder.decodeToString(new Uint8Array(value.message), { stream: true })
        if (buffer.length > MAX_RPC_BUFFER_LEN) {
          Logger.error('ClashVPN', "ClashVPN clash_go.sock frame buffer overflow, reset")
          buffer = ''
          return
        }
        let idx = buffer.indexOf(EOF_DELIMITER)
        while (idx >= 0) {
          const frame = buffer.substring(0, idx)
          buffer = buffer.substring(idx + EOF_DELIMITER.length)
          if (frame.trim() !== '') {
            this.handleClashFrame(frame, sessionGeneration, ackSettled,
              () => {
                if (!ackSettled) {
                  ackSettled = true
                  clearTimeout(timeoutId)
                  resolve(true)
                }
              }, failStart)
          }
          idx = buffer.indexOf(EOF_DELIMITER)
        }
      })
      tcp.on('error', (e: Error) => {
        const msg = e?.message ?? 'clash socket error'
        if (!ackSettled) {
          failStart(new Error(msg))
        } else {
          Logger.warn('ClashVPN', `ClashVPN clash socket error after start: ${msg}`)
        }
      })
      tcp.on('close', () => {
        failStart(new Error('clash socket closed before startClash ack'))
      })

      const socketPath = (this.context?.filesDir ?? '') + '/clash_go.sock'
      Logger.debug('ClashVPN', "ClashVPN connect start", tunFd)
      tcp.connect({ address: { address: socketPath }, timeout: 3000 }).then(() => {
        if (this.clashSocket !== tcp) {
          closeVpnLocalSocket(tcp)
          failStart(new Error('clash socket superseded'))
          return
        }
        Logger.debug('ClashVPN', "ClashVPN connect ok", tunFd)
        tcp.send({ data: JSON.stringify({ method: ClashRpcType.startClash, params: [tunFd] }) }).catch((e: Error) => {
          failStart(new Error(e?.message ?? 'startClash send failed'))
        })
      }).catch((e: Error) => {
        Logger.error('ClashVPN', "ClashVPN connect failed ", e?.message ?? e)
        failStart(new Error(e?.message ?? 'startClash connect failed'))
      })
    })
  }

  private handleClashFrame(
    frame: string,
    generation: number,
    ackSettled: boolean,
    onAckOk: () => void,
    onAckError: (err: Error) => void
  ): void {
    try {
      const json = JSON.parse(frame) as RpcResult
      // RPC 命令回包带 method 字段；protect 推送帧只有 result/error。
      if (typeof json.method === 'number') {
        if (ackSettled) {
          return
        }
        if (json.error !== undefined && json.error !== '') {
          Logger.error('ClashVPN', "ClashVPN startClash failed", json.error)
          onAckError(new Error(json.error))
        } else {
          onAckOk()
        }
        return
      }
      if (json.result === undefined || json.result === null || json.result === "") {
        if (!ackSettled && json.error !== undefined && json.error !== '') {
          Logger.error('ClashVPN', "ClashVPN startClash failed (legacy frame)", json.error)
          onAckError(new Error(json.error))
        }
        return
      }
      const fd = JSON.parse(json.result as string) as Fd
      if (fd == undefined || typeof fd.id !== 'number' || typeof fd.value !== 'number') {
        Logger.warn('ClashVPN', "ClashVPN ignore non-protect frame", frame)
        return
      }
      if (this.isStopped || generation !== this.protectGeneration) {
        return
      }
      const task: ProtectTask = {
        id: fd.id,
        value: fd.value,
        startedAt: Date.now(),
        generation: generation
      }
      this.scheduleProtect(task)
    } catch (e) {
      Logger.error('ClashVPN', "ClashVPN message parse error", (e as Error)?.message ?? String(e), frame)
    }
  }

  /** 并发上限内立即执行，超出的进入有界队列；超过内核 5s 窗口的排队任务直接淘汰 */
  private scheduleProtect(task: ProtectTask): void {
    if (this.protectActive < MAX_PROTECT_CONCURRENCY) {
      this.runProtectTask(task)
      return
    }
    if (this.protectQueue.length >= MAX_PROTECT_QUEUE) {
      Logger.error('ClashVPN', `ClashVPN protect queue full (${MAX_PROTECT_QUEUE}), drop id=${task.id} fd=${task.value}`)
      return
    }
    this.protectQueue.push(task)
  }

  private runProtectTask(task: ProtectTask): void {
    this.protectActive++
    this.protectWithRetry(task.value, 4, task.startedAt).then(() => {
      if (this.isStopped || task.generation !== this.protectGeneration) {
        return
      }
      // 超过内核 5s 等待后不再 complete，防止迟到信号落到别的连接上
      if (Date.now() - task.startedAt >= PROTECT_GO_WAIT_MS) {
        Logger.warn('ClashVPN', "ClashVPN protect succeeded after kernel wait window, skip setFdMap id=" + task.id)
        return
      }
      setFdMap(task.id)
      Logger.debug('ClashVPN', "ClashVPN protect ok id=" + task.id + " fd=" + task.value)
    }).catch((protectErr: Error) => {
      // 失败不关闭内核仍持有的 fd，也不 setFdMap 伪装成功；内核侧超时/取消会返回 Err 中止拨号。
      Logger.error('ClashVPN', "protect failed after retry, skip setFdMap for fd.id=" + task.id,
        protectErr?.message ?? String(protectErr))
    }).finally(() => {
      this.protectActive--
      this.drainProtectQueue()
    })
  }

  private drainProtectQueue(): void {
    while (this.protectActive < MAX_PROTECT_CONCURRENCY && this.protectQueue.length > 0) {
      const next = this.protectQueue.shift() as ProtectTask
      if (this.isStopped || next.generation !== this.protectGeneration ||
        Date.now() - next.startedAt >= PROTECT_GO_WAIT_MS) {
        continue
      }
      this.runProtectTask(next)
    }
  }

  stopVpn() {
    this.tunnelActive = false
    if (this.isStopped) return
    this.isStopped = true
    // 代次递增使在途/排队的 protect 完成后不再 setFdMap 到新会话
    this.protectGeneration++
    this.protectQueue = []
    this.ignoreNetworkChangeUntil = 0
    this.networkMonitor.stop()
    closeVpnLocalSocket(this.clashSocket)
    this.clashSocket = undefined
    try {
      stopTun()
    } catch (e) {
      Logger.warn('ClashVPN', `ClashVPN stopTun failed: ${(e as Error)?.message ?? String(e)}`)
    }
    super.stopVpn()
  }

  /**
   * protect 带重试：同一 fd 上串行等待当前 protect 结束。
   * 4s 只决定是否发起新重试；进行中的调用等到成功、失败或接近 Go 5s 窗口。
   */
  private async protectWithRetry(fd: number, retries: number, startedAt: number): Promise<void> {
    let lastErr: Error | undefined = undefined
    for (let i = 0; i < retries; i++) {
      if (i > 0 && Date.now() - startedAt >= PROTECT_RETRY_BUDGET_MS) {
        throw lastErr ?? new Error('protect retry budget exceeded')
      }
      const remainingSettle = PROTECT_SETTLE_WAIT_MS - (Date.now() - startedAt)
      if (remainingSettle <= 0) {
        throw lastErr ?? new Error('protect settle window exceeded')
      }
      const protectPromise = this.protect(fd)
      // 业务层可能先结束等待；吞掉迟到 rejection，避免未处理异常
      protectPromise.catch(() => {
      })
      try {
        await this.waitProtectSettle(protectPromise, remainingSettle)
        return
      } catch (e) {
        lastErr = e as Error
        if ((e as Error).message === 'protect timeout') {
          throw lastErr
        }
        const sleepMs = Math.min(100, Math.max(0, PROTECT_RETRY_BUDGET_MS - (Date.now() - startedAt)))
        if (sleepMs > 0 && i < retries - 1) {
          await new Promise<void>((resolve) => {
            setTimeout(resolve, sleepMs)
          })
        }
      }
    }
    throw lastErr ?? new Error('protect failed')
  }

  /** 等待单次 protect 结束；超时不取消系统调用，也不发起重叠 protect */
  private waitProtectSettle(protectPromise: Promise<void>, timeoutMs: number): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      let settled = false
      const timerId = setTimeout(() => {
        if (!settled) {
          settled = true
          reject(new Error('protect timeout'))
        }
      }, timeoutMs)
      protectPromise.then(() => {
        if (!settled) {
          settled = true
          clearTimeout(timerId)
          resolve()
        }
      }).catch((e: Error) => {
        if (!settled) {
          settled = true
          clearTimeout(timerId)
          reject(e)
        }
      })
    })
  }
  override async init(): Promise<void> {
    const home = await getHome(this.context)
    const workerThreads = getMeowWorkerThreads(this.context)
    Logger.info('ClashVPN', `[ClashLoad] initClash core=meow-rs home=${home} workers=${workerThreads}`)
    initClash(home, "1.0.0", workerThreads)
  }
}


function closeVpnLocalSocket(client: socket.LocalSocket | undefined): void {
  if (client === undefined) {
    return
  }
  try {
    client.off('message')
  } catch (_) {}
  try {
    client.off('error')
  } catch (_) {}
  try {
    client.off('connect')
  } catch (_) {}
  try {
    client.off('close')
  } catch (_) {}
  setTimeout(() => {
    client.close().catch(() => {})
  }, 50)
}