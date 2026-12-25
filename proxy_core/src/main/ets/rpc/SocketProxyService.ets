import { Logger } from '../utils/Logger'
import { socket, vpnExtension } from '@kit.NetworkKit';
import {  RpcResult } from './RpcRequest';
import { JSON, util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { ClashRpcType, IClashManager, VpnRawOptions, HealthCheckBatchParams, HealthCheckResult } from './IClashManager';
import { ConnectionInfo, IpInfo, LogInfo, Provider, ProxyGroup, ProxyMode,
  Traffic } from '../models/Common';
import  fs from  "@ohos.file.fs"
import { fileIo, fileUri } from "@kit.CoreFileKit";
import { UpdateConfigParams } from '../models/ClashConfig';
import { queryCurrentIpInfo, flushHttpConnections } from '../Request';
import { ParseProxyGroup, VpnOptions } from './VpnIpcShared';
import { Address, isIpv4, isIpv6, VpnConfig } from './CommonVpnService';
import { connection } from '@kit.NetworkKit';
import { NetworkChangeMonitor } from './NetworkChangeMonitor';
import { isCoreFullyAlive } from './CoreRecoveryPolicy';

interface Snapshot{
  connections: ConnectionInfo[]
}
interface TrafficInfo{
  up: number
  down: number
}
interface PendingQuery {
  resolve: (value: boolean) => void
  reject: (err: Error) => void
}



@ObservedV2
export class SocketProxyService implements IClashManager {
  context?: common.Context
  active: boolean = false
  @Trace offlineTime: number[] = []
  private networkMonitor: NetworkChangeMonitor = new NetworkChangeMonitor(800)
  /** 切网宽限期截止时间戳：期间不把 active 打成 false，避免看门狗误重启 */
  private networkChangeGraceUntil: number = 0
  /** 核心重启/恢复宽限期：刚拉起的进程套接字尚未稳定，期间失败不判死、不二次重建 */
  private coreRestartGraceUntil: number = 0
  private consecutiveConnectFailures: number = 0
  /** 本轮拒绝风暴已通知过恢复回调，成功连接或恢复结束后再允许下一次 */
  private ipcRecoverNotified: boolean = false
  /** 同一次核心死亡只记一条离线，避免看门狗与 IPC 自愈各记一次 */
  private offlineRecordedForCurrentDeath: boolean = false
  /**
   * Go IPC socket 连接被拒(Connection refused)时的全局回调,
   * 由 ClashViewModel 注册为自动重建 VPN 进程。任意 RPC(含测速)失败都会触发,
   * 解决"运行中 VPN 进程崩溃/被回收后所有操作 connection refused 无法恢复"的问题。
   */
  onConnectionRefused?: () => void
  /**
   * queryVpnRunning 专用 ClashBox.sock 常驻长连接：
   * 原 3s 状态轮询每次新建并 50ms 后 close LocalSocket，必现 NETSTACK recv errno 9；
   * 服务端按 clientId 维护 EOF 会话缓冲，支持同一连接串行复用多个查询。
   */
  private querySocket: socket.LocalSocket | undefined = undefined
  private querySocketConnecting: Promise<socket.LocalSocket> | undefined = undefined
  private querySocketChain: Promise<void> = Promise.resolve()
  private queryBuffer: string = ''
  private queryDecoder: util.TextDecoder = new util.TextDecoder()
  private queryTimerId: number | undefined = undefined
  private queryPending: PendingQuery | undefined = undefined

  init(context: common.Context) {
    this.context = context
    this.networkMonitor.start(async () => {
      await this.onNetworkChanged()
    })
  }

  /**
   * 切网：只进入看门狗宽限期，并尽量刷新网卡邻居表。
   * DNS / closeConnections 由 VPN 扩展进程内 MeowVpnService 经 NAPI 直接处理，
   * 避免 UI↔内核双通道重复 RPC（sock 抖动时更容易打满连接重试）。
   */
  private async onNetworkChanged(): Promise<void> {
    this.networkChangeGraceUntil = Date.now() + 5000
    this.consecutiveConnectFailures = 0
    // 切网瞬间 RPC 可能失败，但进程通常仍活着；保持 active 以免误重启
    this.active = true
    Logger.info('SocketProxy', 'SocketProxyService network changed, enter grace (DNS/conn refresh on VPN side)')
    try {
      await this.setNetIpMacInfo()
    } catch (e) {
      Logger.warn('SocketProxy', `SocketProxyService setNetIpMacInfo on net change: ${(e as Error).message}`)
    }
  }

  isInNetworkChangeGrace(): boolean {
    return Date.now() < this.networkChangeGraceUntil
  }

  isInCoreRestartGrace(): boolean {
    return Date.now() < this.coreRestartGraceUntil
  }

  /** 切网或核心重启期间，瞬时 IPC 失败不触发看门狗/自愈重建 */
  isInIpcGrace(): boolean {
    return this.isInNetworkChangeGrace() || this.isInCoreRestartGrace()
  }

  /**
   * 开始 stop/start 核心进程：清掉上一轮死亡留下的失败计数和僵死查询连接，
   * 并进入宽限期，避免恢复过程中的 Connection refused 再次触发重建。
   */
  beginCoreRestart(graceMs: number = 12000): void {
    this.coreRestartGraceUntil = Date.now() + graceMs
    this.consecutiveConnectFailures = 0
    this.active = true
    this.ipcRecoverNotified = false
    resetIpcRefusedCooldown()
    this.resetQuerySocket()
    Logger.info('SocketProxy', `SocketProxyService beginCoreRestart graceMs=${graceMs}`)
  }

  /** 核心已重新可连：允许记录下一次真实死亡，并再留一段恢复宽限 */
  markCoreRecovered(graceMs: number = 5000): void {
    this.coreRestartGraceUntil = Date.now() + graceMs
    this.consecutiveConnectFailures = 0
    this.active = true
    this.offlineRecordedForCurrentDeath = false
    this.clearIpcRefusedCooldown()
    this.resetQuerySocket()
    Logger.info('SocketProxy', `SocketProxyService markCoreRecovered graceMs=${graceMs}`)
  }

  /** 探测发现核心仍可连：撤销误判，不记离线、不重建进程 */
  acknowledgeCoreAlive(): void {
    this.consecutiveConnectFailures = 0
    this.active = true
    this.ipcRecoverNotified = false
    resetIpcRefusedCooldown()
  }

  endCoreRestartGrace(): void {
    this.coreRestartGraceUntil = 0
  }

  /** 记录一次核心离线恢复，只保留最近 10 分钟 / 最多 20 条，避免长运行无界增长 */
  recordOffline(): number {
    const now = Date.now()
    this.offlineTime = this.offlineTime.filter((t: number) => now - t < 10 * 60 * 1000)
    if (this.offlineRecordedForCurrentDeath) {
      return this.offlineTime.length
    }
    this.offlineRecordedForCurrentDeath = true
    this.offlineTime.push(now)
    if (this.offlineTime.length > 20) {
      this.offlineTime = this.offlineTime.slice(-20)
    }
    return this.offlineTime.length
  }

  /** 恢复流程结束后清掉僵死 sock 快速失败窗口，允许重新探测 */
  clearIpcRefusedCooldown(): void {
    resetIpcRefusedCooldown()
    this.ipcRecoverNotified = false
  }

  /** 检测 connection refused 类错误并触发全局自愈回调（连续失败达到阈值才通知） */
  private notifyConnectionRefused(e: Error): void {
    if (this.isInIpcGrace()) {
      Logger.warn('SocketProxy', 'SocketProxyService skip connection-refused recovery during IPC grace')
      return
    }
    const msg = e?.message ?? String(e)
    if (!(msg.includes('Connection refused') || msg.includes('VPN服务未启动'))) {
      return
    }
    if (this.consecutiveConnectFailures < 3) {
      return
    }
    if (this.ipcRecoverNotified) {
      return
    }
    this.ipcRecoverNotified = true
    this.onConnectionRefused?.()
  }

  async setLogObserver(observer: (message: LogInfo) => void): Promise<()=>void> {
    return this.callbackRequest(ClashRpcType.setLogObserver, [], (message)=>{
      if(message != ""){
        observer(JSON.parse(message) as LogInfo)
      }
    })
  }
  async registerMessage(observer: (message: string) => void): Promise<()=>void> {
    return this.callbackRequest(ClashRpcType.registerOnMessage, [], observer)
  }
  async loadConfig(config: UpdateConfigParams): Promise<string> {
    config['profile-id'] = config['profile-id'] + "/config"
    Logger.info('SocketProxy', `[ClashLoad] RPC load profileId=${config['profile-id']}`)
    try {
      let result = await this.sendMessageRequest(ClashRpcType.load, [JSON.stringify(config)])
      const text = (result ?? "") as string
      Logger.info('SocketProxy', `[ClashLoad] RPC load 返回 length=${text.length}`)
      return text
    } catch (e) {
      Logger.error('SocketProxy', `[ClashLoad] RPC load 异常 err=${String(e)}`)
      throw e as Error
    }
  }
  async vailConfig(filepath: string){
    Logger.info('SocketProxy', `[ClashLoad] RPC validConfig path=${filepath}`)
    try {
      let result = await this.sendMessageRequest(ClashRpcType.validConfig, [filepath])
      const text = (result ?? "") as string
      Logger.info('SocketProxy', `[ClashLoad] RPC validConfig 返回 length=${text.length}`)
      return text
    } catch (e) {
      Logger.error('SocketProxy', `[ClashLoad] RPC validConfig 异常 err=${String(e)}`)
      throw e as Error
    }
  }
  async downloadConfig(url: string, agent: string, filePath: string){
    Logger.info('SocketProxy', `[ClashLoad] RPC downloadConfig urlLen=${url.length} agent=${agent} path=${filePath}`)
    try {
      let result = await this.sendMessageRequest(ClashRpcType.downloadConfig, [url, agent, filePath])
      const text = (result ?? "") as string
      Logger.info('SocketProxy', `[ClashLoad] RPC downloadConfig 返回 length=${text.length}`)
      return text
    } catch (e) {
      Logger.error('SocketProxy', `[ClashLoad] RPC downloadConfig 异常 err=${String(e)}`)
      throw e as Error
    }
  }
  async setNetIpMacInfo(){
    try {
      // @SuppressWarnings permission
      const table = await connection.getIpNeighTable()
      const jsonParams = JSON.stringify(table);
      let result = await this.sendMessageRequest(ClashRpcType.SetNetInterfaces, [jsonParams])
      return result as string;
    }catch (e) {
      Logger.warn('SocketProxy', "setNetIpMacInfo 不支持注入网卡信息")
    }
    return "";
  }
  async setSystemDns(dns: string){
    try {
      await this.sendMessageRequest(ClashRpcType.SetSystemDns, [dns])
    }catch (e) {
      Logger.warn('SocketProxy', "setSystemDns 不支持注入DNS")
    }
  }
  async queryTrafficTotal(onlyProxy: boolean): Promise<Traffic> {
    let result = await this.sendMessageRequest(ClashRpcType.queryTrafficTotal, [onlyProxy])
    const json = JSON.parse(result as string) as TrafficInfo
    return new Traffic(json.up, json.down);
  }
  async queryTrafficNow(onlyProxy: boolean): Promise<Traffic> {
    let result = await this.sendMessageRequest(ClashRpcType.queryTrafficNow,  [onlyProxy])
    const json = JSON.parse(result as string) as TrafficInfo
    return new Traffic(json.up, json.down);
  }
  async getVersion(): Promise<string> {
    let result = await this.sendMessageRequest(ClashRpcType.GetVersion, [])
    return result as string
  }

  /**
   * 轻量探测 Go IPC socket 是否可连接(只 connect, 不发任何 RPC)。
   * 用于冷启动等待核心就绪: 部分核心不支持 GetVersion RPC,
   * 用 getVersion() 探测会在 socket 就绪后仍持续失败, 导致等待超时。
   * @returns true=可连接; 文件不存在/连接失败均返回 false
   */
  async isSocketReady(): Promise<boolean> {
    return await this.probeLocalSocket('/clash_go.sock')
  }

  /** ClashBox.sock 可连才说明启停/对账控制通道已起来。 */
  async isControlSocketReady(): Promise<boolean> {
    return await this.probeLocalSocket('/ClashBox.sock')
  }

  /** 内核 IPC 与控制通道都可连，才允许跳过重建或判定恢复成功。 */
  async isCoreAlive(): Promise<boolean> {
    const goReady = await this.isSocketReady()
    const boxReady = await this.isControlSocketReady()
    return isCoreFullyAlive(goReady, boxReady)
  }

  private async probeLocalSocket(suffix: string): Promise<boolean> {
    const socketPath = this.context?.filesDir + suffix;
    if (!socketPath) return false;
    try {
      if (!await fileIo.access(socketPath)) return false;
      const client = socket.constructLocalSocketInstance();
      return await new Promise<boolean>((resolve) => {
        client.connect({ address: { address: socketPath }, timeout: 1000 }).then(() => {
          closeLocalSocket(client)
          resolve(true);
        }).catch(() => {
          closeLocalSocket(client)
          resolve(false);
        });
      });
    } catch (e) {
      return false;
    }
  }

  async checkIpInfo(enableIpv6: boolean = true): Promise<IpInfo> {

    this.setNetIpMacInfo();

    await flushHttpConnections();

    // 首次尝试：通过 HTTP API 查询 IP
    // enableIpv6=false 时禁止通过内置 IPv6 专用地址(api6.ipify.org/v6.ident.me)查询 IPv6
    let ipInfo = await queryCurrentIpInfo(enableIpv6)

    if (ipInfo) {
      Logger.info('SocketProxy', `IPtest SocketProxyService#checkIpInfo IP: ${ipInfo.ip}, Country: ${ipInfo.country}`)
      return {
        ip: ipInfo.ip,
        country: ipInfo.country
      } as IpInfo
    }

    // API 失败时再试 1 次，缩短首页最坏等待
    Logger.warn('SocketProxy', `IPtest SocketProxyService#checkIpInfo 首次 API 请求失败，准备重试`)
    await new Promise<void>((r: Function) => { setTimeout(r, 1000); });
    ipInfo = await queryCurrentIpInfo(enableIpv6)
    if (ipInfo) {
      Logger.info('SocketProxy', `IPtest SocketProxyService#checkIpInfo 重试成功 IP: ${ipInfo.ip}`)
      return {
        ip: ipInfo.ip,
        country: ipInfo.country
      } as IpInfo
    }
    Logger.warn('SocketProxy', `IPtest SocketProxyService#checkIpInfo 重试仍失败`)

    // 两轮 HTTP 都失败后不再查出口 IP，避免首页再空等一轮
    Logger.warn('SocketProxy', `IPtest SocketProxyService#checkIpInfo 所有 API 请求失败，回退 Unknown`)
    let country = ''
    try {
      country = await this.sendMessageRequest(ClashRpcType.getCountryCode, ['Unknown']) as string
    } catch (e) {
      Logger.warn('SocketProxy', `IPtest SocketProxyService#checkIpInfo getCountryCode failed: ${(e as Error).message}`)
    }

    return {
      ip: 'Unknown',
      country: country
    } as IpInfo
  }

  async queryConnections(): Promise<ConnectionInfo[]> {
    let result = await this.sendMessageRequest(ClashRpcType.queryConnections)
    const json = JSON.parse(result as string) as Snapshot
    return json.connections ?? [];
  }
  async getRequestList(): Promise<ConnectionInfo[]>{
    let result = await this.sendMessageRequest(ClashRpcType.getRequestList)
    return JSON.parse(result as string) as ConnectionInfo[]
  }
  async  clearRequestList(): Promise<boolean>{
    await this.sendMessageRequest(ClashRpcType.clearRequestList)
    return true
  }
  async closeConnection(id: string): Promise<string> {
    let result = await this.sendMessageRequest(ClashRpcType.closeConnection, [id])
    return result as string;
  }
  async clearConnections(): Promise<ConnectionInfo[]> {
    let result = await this.sendMessageRequest(ClashRpcType.clearConnections)
    const json = JSON.parse(result as string) as ConnectionInfo[]
    return json;
  }

  async queryProxyGroups(model: ProxyMode): Promise<ProxyGroup[]> {
    let result = await this.sendMessageRequest(ClashRpcType.queryProxyGroup,[model])
    return ParseProxyGroup(model, result as string)
  }
  async queryProviders(): Promise<Provider[]> {
    let result = await this.sendMessageRequest(ClashRpcType.queryProviders)
    return JSON.parse(result as string) as Provider[]
  }
  async getVpnOptions(): Promise<VpnOptions> {
    let result = await this.sendMessageRequest(ClashRpcType.vpnOptions)
    return JSON.parse(result as string) as VpnOptions
  }
  async setOptionStates(options: VpnRawOptions): Promise<string> {
    let result = await this.sendMessageRequest(ClashRpcType.setOptionState, [JSON.stringify(options)])
    return result as string
  }
  async updateProvider(provider: Provider): Promise<string> {
    return  (await this.sendMessageRequest(ClashRpcType.updateProvider,[provider.name])) as string
  }
  async upLoadProvider(provider: Provider, uri: string): Promise<string> {
    const temp = this.context?.filesDir + "/temp_provider"
    try {
      await fs.copy(uri, fileUri.getUriFromPath(temp))
    } catch (e) {
      Logger.error('SocketProxy', `upLoadProvider copy failed: ${String(e)}`)
      throw e as Error
    }
    return  (await this.sendMessageRequest(ClashRpcType.uploadProvider,[provider.name, temp])) as string
  }
  async updateGeoData(geoName: string, geoType: string): Promise<string>{
    return await (this.sendMessageRequest(ClashRpcType.updateGeoData,[geoName, geoType])) as string
  }
  async changeProxy(group: string, name: string): Promise<string> {
    let result = await this.sendMessageRequest(ClashRpcType.changeProxy,[group, name])
    return result as string
  }
  async healthCheck(proxyName: string, timeout: number = 5000, testUrl: string = ""): Promise<HealthCheckResult> {
    let result = await this.sendMessageRequest(ClashRpcType.healthCheck, [proxyName, timeout, testUrl])
    if (result === undefined || result === "") {
      throw new Error("延迟测试无返回")
    }
    let info = JSON.parse(result as string) as HealthCheckResult
    return {
      name: info.name ?? proxyName,
      value: info.value,
      error: info.error ?? ""
    }
  }

  async healthCheckAll(): Promise<void> {
    await this.sendMessageRequest(ClashRpcType.healthCheckAll, [])
  }

  async healthCheckBatch(names: string[], timeout: number, testUrl?: string): Promise<Map<string, number>> {
    const params: HealthCheckBatchParams = {
      "proxy-names": names,
      timeout: timeout,
      "test-url": testUrl ?? ""
    }
    let result = await this.sendMessageRequest(ClashRpcType.healthCheckBatch, [JSON.stringify(params)])
    const list = JSON.parse(result as string) as HealthCheckResult[]
    const map = new Map<string, number>()
    for (const item of list) {
      map.set(item.name, item.value)
    }
    return map
  }

  async startClash():Promise<boolean>{
    let json = await this.sendMessageRequest(ClashRpcType.startClash, [])
    return json as boolean
  }
  // TODO 返回运行时间,卡片和ui统一使用 需要测试,
  async getRuntime(): Promise<number> {
    let result = await this.sendMessageRequest(ClashRpcType.GetVpnRunTime)
    return result as number
  }
  // startClash 前由 ClashViewModel.ensureConfigLoaded 确认配置已加载
  async vpnConfigIsLoad(): Promise<boolean> {
    try {
      let result = await this.sendMessageRequest(ClashRpcType.VpnConfigInited)
      Logger.info('SocketProxy', `[ClashLoad] RPC VpnConfigInited raw=${result}`)
      return result  == "true"
    }catch (e) {
      Logger.error('SocketProxy', `[ClashLoad] RPC VpnConfigInited 异常 err=${String(e)}`)
      return false;
    }
  }
  vpnConnection : vpnExtension.VpnConnection | undefined
  async getTunFd(config: VpnConfig): Promise<number> {
    let tunFd = -1
    try {
      this.vpnConnection = vpnExtension.createVpnConnection(this.context as common.VpnExtensionContext);
      tunFd = await this.vpnConnection.create(config)
      Logger.info('ClashVPN', `获取tunFd: ${tunFd}`)
      return tunFd;
    } catch (error) {
      Logger.error('ClashVPN', `Clash启动失败 ${error.message} => ${error.stack}`)
      try {
        this.vpnConnection?.destroy()
      } catch (e) {
        Logger.warn('ClashVPN', `destroy VpnConnection failed: ${String(e)}`)
      }
      this.vpnConnection = undefined
      return -1
    }
  }
  async stopClash():Promise<boolean>{
    let json = await this.sendMessageRequest(ClashRpcType.stopClash, [])
    return json as boolean
  }
  /** 查询 :vpn 进程内真实 TUN 运行状态（轻量 3.5s 超时，供卡片/UI 状态对账使用；走常驻长连接避免频繁建删 socket） */
  async queryVpnRunning(): Promise<boolean> {
    const task = this.querySocketChain.then(() => this.doQueryVpnRunning())
    this.querySocketChain = task.then(() => {}, () => {})
    return await task
  }

  private async doQueryVpnRunning(): Promise<boolean> {
    const socketPath = (this.context?.filesDir ?? '') + '/ClashBox.sock'
    if (!await fileIo.access(socketPath)) {
      throw new Error('VPN服务未启动')
    }
    let client: socket.LocalSocket
    try {
      client = await this.ensureQuerySocket(socketPath)
    } catch (e) {
      this.consecutiveConnectFailures++
      if (!this.isInIpcGrace() && this.consecutiveConnectFailures >= 3) {
        this.active = false
      }
      this.notifyConnectionRefused(e as Error)
      throw e as Error
    }
    return new Promise<boolean>((resolve, reject) => {
      this.queryPending = { resolve, reject }
      this.queryTimerId = setTimeout(() => {
        // 超时后丢弃该连接：避免迟到回包被错配给下一次查询
        this.resetQuerySocket()
        reject(new Error('请求超时'))
      }, 3500)
      const payload = JSON.stringify({ method: ClashRpcType.queryVpnRunning, params: [] }) + 'EOF'
      client.send({ data: payload }).catch((e: Error) => {
        this.resetQuerySocket()
        reject(e)
      })
    })
  }

  private ensureQuerySocket(socketPath: string): Promise<socket.LocalSocket> {
    if (this.querySocket !== undefined) {
      return Promise.resolve(this.querySocket)
    }
    if (this.querySocketConnecting !== undefined) {
      return this.querySocketConnecting
    }
    const task = new Promise<socket.LocalSocket>((resolve, reject) => {
      const client = socket.constructLocalSocketInstance()
      client.on('message', (value: socket.LocalSocketMessageInfo) => {
        this.onQuerySocketMessage(client, value)
      })
      client.on('error', () => {
        if (this.querySocket === client) {
          const pending = this.queryPending
          this.resetQuerySocket()
          pending?.reject(new Error('rpc client error'))
        }
      })
      client.on('close', () => {
        if (this.querySocket === client) {
          const pending = this.queryPending
          this.resetQuerySocket()
          pending?.reject(new Error('VPN服务未启动'))
        }
      })
      tryConnect(client, socketPath, 3, 500).then(() => {
        this.active = true
        this.consecutiveConnectFailures = 0
        this.ipcRecoverNotified = false
        this.queryBuffer = ''
        this.queryDecoder = new util.TextDecoder()
        this.querySocket = client
        Logger.info('SocketProxy', 'queryVpnRunning long-lived socket connected')
        resolve(client)
      }).catch((e: Error) => {
        closeLocalSocket(client)
        reject(e)
      })
    })
    this.querySocketConnecting = task
    task.then(() => {
      if (this.querySocketConnecting === task) {
        this.querySocketConnecting = undefined
      }
    }, () => {
      if (this.querySocketConnecting === task) {
        this.querySocketConnecting = undefined
      }
    })
    return task
  }

  private onQuerySocketMessage(client: socket.LocalSocket, value: socket.LocalSocketMessageInfo): void {
    if (this.querySocket !== client) {
      return
    }
    this.queryBuffer += this.queryDecoder.decodeToString(new Uint8Array(value.message), { stream: true })
    if (this.queryBuffer.length > 1024 * 1024) {
      this.queryBuffer = ''
      this.queryBufferOverflowReset()
      return
    }
    let idx = this.queryBuffer.indexOf('EOF')
    while (idx >= 0) {
      const frame = this.queryBuffer.substring(0, idx)
      this.queryBuffer = this.queryBuffer.substring(idx + 3)
      if (frame.trim() !== '' && this.queryPending !== undefined) {
        const pending = this.queryPending
        this.queryPending = undefined
        this.clearQueryTimer()
        this.ParseMessage(frame, (v) => pending.resolve(v === true), (err) => pending.reject(new Error(err)))
      }
      idx = this.queryBuffer.indexOf('EOF')
    }
  }

  private queryBufferOverflowReset(): void {
    const pending = this.queryPending
    this.resetQuerySocket()
    pending?.reject(new Error('rpc frame buffer overflow'))
  }

  private clearQueryTimer(): void {
    if (this.queryTimerId !== undefined) {
      clearTimeout(this.queryTimerId)
      this.queryTimerId = undefined
    }
  }

  private resetQuerySocket(): void {
    this.clearQueryTimer()
    this.queryPending = undefined
    this.queryBuffer = ''
    this.queryDecoder = new util.TextDecoder()
    const client = this.querySocket
    this.querySocket = undefined
    if (client !== undefined) {
      Logger.info('SocketProxy', 'queryVpnRunning long-lived socket reset')
      closeLocalSocket(client)
    }
  }
  async reset():Promise<boolean>{
    let json = await this.sendMessageRequest(ClashRpcType.reset, [])
    return json as boolean
  }
  ParseMessage(messageBuffer: string, resolve: (s: string| number | boolean | undefined)=>void, reject:  (err: string)=>void): void {
    try {
      let json = JSON.parse(messageBuffer) as RpcResult
      if (!json.error || json.error == "")
        resolve(json.result)
      else{
        Logger.warn('SocketProxy', `ParseMessage error: method=${json.result} error=${json.error}`)
        reject(json.error)
      }
    } catch (e) {
      Logger.error('SocketProxy', `ParseMessage 解析异常: ${(e as Error)?.message ?? String(e)}`)
      reject("JSON解码失败: " + String(e))
    }
  }
  async sendMessageRequest(
    method: number,
    params: (string| number | boolean) [] = []
  ): Promise<string| number | boolean | undefined>{
    Logger.debug('SocketProxy', "sendMessageRequest " + method)

    return new Promise(async (resolve, reject)=>{
      const client: socket.LocalSocket = socket.constructLocalSocketInstance();
      // 每个 socket 独立的 TextDecoder：stream 模式内部有跨 chunk 状态，不能多 socket 共享
      const decoder = new util.TextDecoder()
      let buffer = ''
      let settled = false
      let timeoutId: number | undefined
      let quietTimerId: number | undefined
      let closed = false
      const finishClient = () => {
        if (closed) {
          return
        }
        closed = true
        closeLocalSocket(client)
      }
      const clearTimers = () => {
        if (timeoutId !== undefined) clearTimeout(timeoutId)
        if (quietTimerId !== undefined) clearTimeout(quietTimerId)
        timeoutId = undefined
        quietTimerId = undefined
      }
      const settleResolve = (value: string | number | boolean | undefined): void => {
        if (settled) return
        settled = true
        clearTimers()
        finishClient()
        resolve(value)
      }
      const settleReject = (err: string | Error): void => {
        if (settled) return
        settled = true
        clearTimers()
        finishClient()
        reject(err)
      }
      const handleFrame = (frame: string): void => {
        this.ParseMessage(frame, (value) => settleResolve(value), (errMsg) => settleReject(errMsg))
      }
      const drainFrames = (): void => {
        let idx = buffer.indexOf("EOF")
        while (idx >= 0 && !settled) {
          const frame = buffer.substring(0, idx)
          buffer = buffer.substring(idx + 3)
          if (frame.trim() !== '') {
            handleFrame(frame)
          }
          idx = settled ? -1 : buffer.indexOf("EOF")
        }
        if (!settled && buffer.trim() !== '') {
          if (quietTimerId !== undefined) clearTimeout(quietTimerId)
          // 兼容极少数不带 EOF 的回包：静默 250ms 后确认是完整 JSON 再解析，半包继续等
          quietTimerId = setTimeout(() => {
            quietTimerId = undefined
            if (settled || buffer.trim() === '') return
            try {
              const probe = JSON.parse(buffer) as RpcResult
              if (probe !== null && typeof probe === 'object') {
                const completeFrame = buffer
                buffer = ''
                handleFrame(completeFrame)
              }
            } catch (_) {
              // 仍为不完整 JSON，继续等待至 rpc 超时
            }
          }, 250)
        }
      }
      client.on('message', (value: socket.LocalSocketMessageInfo) => {
        if (settled) return
        buffer += decoder.decodeToString(new Uint8Array(value.message), { stream: true })
        drainFrames()
      })
      let rpcTimeout = 10000
      if (method === ClashRpcType.downloadConfig) {
        rpcTimeout = 15000
      } else if (method === ClashRpcType.startClash || method === ClashRpcType.stopClash) {
        // 扩展进程内包含旧 TUN 回收、createVpnConnection 与核心 start/stop 往返，给足预算
        rpcTimeout = 25000
      } else if (method === ClashRpcType.queryVpnRunning) {
        rpcTimeout = 3500
      } else if (method === ClashRpcType.healthCheck) {
        const kernelTimeout = typeof params[1] === "number" ? params[1] as number : 8000
        rpcTimeout = Math.max(12000, kernelTimeout + 5000)
      } else if (method === ClashRpcType.healthCheckBatch) {
        rpcTimeout = 60000
      }
      timeoutId = setTimeout(()=>{
        settleReject("请求超时")
      }, rpcTimeout)
      client.on("error", ()=>{
        settleReject("rpc client error")
      })
      const isBoxControlRpc = method == ClashRpcType.startClash || method == ClashRpcType.stopClash || method == ClashRpcType.queryVpnRunning
      let socketPath = this.context?.filesDir + '/clash_go.sock'
      if (isBoxControlRpc){
        socketPath = this.context?.filesDir + '/ClashBox.sock'
      }
      if(! await fileIo.access(socketPath)){
        settleReject("VPN服务未启动")
        return;
      }
      tryConnect(client, socketPath, 3, 500).then(()=>{
        this.active = true
        this.consecutiveConnectFailures = 0
        this.ipcRecoverNotified = false
        // ClashBox.sock 走带 EOF 分帧的 ArkTS 服务端；clash_go.sock 发送纯 JSON（Rust 端同时兼容 EOF）
        const payload = JSON.stringify({method, params}) + (isBoxControlRpc ? "EOF" : "")
        client.send({ data: payload }).catch((e: Error) => {
          settleReject(e)
        });
      }).catch((e:Error)=>{
        this.consecutiveConnectFailures++
        // 切网宽限期内或偶发失败不立刻判死，避免看门狗叠加 TUN 启停竞态
        if (!this.isInIpcGrace() && this.consecutiveConnectFailures >= 3) {
          this.active = false
        }
        this.notifyConnectionRefused(e)
        settleReject(e)
      });
    })
  }
  async callbackRequest(
    method: number,
    params: (string | number | boolean) [] = [],
    callBack: (message: string) => void
  ): Promise<() => void> {
    return new Promise(async (resolve, reject)=>{
      let tcp: socket.LocalSocket = socket.constructLocalSocketInstance();
      const decoder = new util.TextDecoder()
      let buffer = ''
      tcp.on('message', (value: socket.LocalSocketMessageInfo) => {
        buffer += decoder.decodeToString(new Uint8Array(value.message), { stream: true })
        let list = buffer.split("EOF")
        // 最后一段可能是被拆开的半包，留在 buffer 里拼下一帧
        buffer = list.pop() ?? ''
        if (buffer.length > 1024 * 1024) {
          Logger.error('SocketProxy', "callbackRequest frame buffer overflow, reset")
          buffer = ''
        }
        for (let index = 0; index < list.length; index++) {
          const element = list[index];
          try {
            if (element != ""){
              let json = JSON.parse(element) as RpcResult
              callBack(json.result as string)
            }
          }catch (e) {
            Logger.warn('SocketProxy', `callbackRequest 帧解析失败: ${(e as Error)?.message ?? String(e)}`)
          }
        }
      })
      tcp.on('error', (e: Error) => {
        closeLocalSocket(tcp)
        reject("失败")
      });
      const socketPath = this.context?.filesDir + '/clash_go.sock'
      // 与 sendMessageRequest 保持一致：先检查 socket 文件是否存在，再带重试连接，
      // 解决启动时 socket 文件已存在但服务端尚未 listen 的竞态问题，避免日志订阅静默失败
      if (!await fileIo.access(socketPath)) {
        closeLocalSocket(tcp)
        reject("VPN服务未启动")
        return;
      }
      tryConnect(tcp, socketPath, 3, 500).then(()=>{
        this.active = true
        this.consecutiveConnectFailures = 0
        this.ipcRecoverNotified = false
        tcp.send({ data: JSON.stringify({method, params}) });
        resolve(()=>{
          closeLocalSocket(tcp)
        })
      }).catch((e: Error)=>{
        Logger.warn('SocketProxy', "socketProxy error", e.message)
        this.consecutiveConnectFailures++
        if (!this.isInIpcGrace() && this.consecutiveConnectFailures >= 3) {
          this.active = false
        }
        this.notifyConnectionRefused(e)
        closeLocalSocket(tcp)
        reject(e)
      });
    })
  }
}

/** 僵死 sock（文件在、无人 listen）时的快速失败窗口，合并多路 RPC 的重试风暴 */
let ipcRefusedUntil = 0
const IPC_REFUSED_COOLDOWN_MS = 2000
/** 同时进行的 LocalSocket connect 上限，避免 EAWorkers 打满 */
let connectInFlight = 0
const MAX_CONNECT_IN_FLIGHT = 2

function markIpcRefused(): void {
  ipcRefusedUntil = Date.now() + IPC_REFUSED_COOLDOWN_MS
}

function resetIpcRefusedCooldown(): void {
  ipcRefusedUntil = 0
}

function isIpcRefusedCooldown(): boolean {
  return Date.now() < ipcRefusedUntil
}

/**
 * 带重试的 socket 连接，解决启动时 socket 文件已存在但服务端尚未 listen 的竞态问题。
 * 一旦判定 Connection refused，进入短冷却：后续调用快速失败，不再各自重试 3 次。
 */
async function tryConnect(
  client: socket.LocalSocket,
  socketPath: string,
  retries: number,
  delayMs: number
): Promise<void> {
  if (isIpcRefusedCooldown()) {
    throw new Error('Connection refused')
  }
  while (connectInFlight >= MAX_CONNECT_IN_FLIGHT) {
    if (isIpcRefusedCooldown()) {
      throw new Error('Connection refused')
    }
    await new Promise<void>((r: Function) => { setTimeout(r, 40); })
  }
  connectInFlight++
  try {
    for (let attempt = 1; attempt <= retries; attempt++) {
      if (isIpcRefusedCooldown()) {
        throw new Error('Connection refused')
      }
      try {
        await new Promise<void>((resolve, reject) => {
          client.connect({ address: { address: socketPath }, timeout: 1000 }).then(() => {
            resolve();
          }).catch((e: Error) => {
            reject(e);
          });
        });
        resetIpcRefusedCooldown()
        return
      } catch (e) {
        const errMsg = (e as Error).message;
        if (errMsg === 'Connection refused') {
          if (attempt < retries) {
            Logger.warn('SocketProxy', `tryConnect 第 ${attempt} 次连接被拒，${delayMs}ms 后重试 (path=${socketPath})`);
            await new Promise<void>((r: Function) => { setTimeout(r, delayMs); });
            continue
          }
          markIpcRefused()
        }
        throw e as Error
      }
    }
  } finally {
    connectInFlight--
  }
}

/**
 * 先取消监听，再等当前接收回调结束，最后关闭。
 * 立刻 close 时，NETSTACK 接收线程仍可能 recv，从而打出 errno 9。
 */
function closeLocalSocket(client: socket.LocalSocket | undefined): void {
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

export default new SocketProxyService()
