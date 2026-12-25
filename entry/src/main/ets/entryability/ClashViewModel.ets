import { Logger } from 'proxy_core'
import { ProfileRepo } from "proxy_core/src/main/ets/ProfileRepo";
import { Context, Want } from "@kit.AbilityKit";
import { SocketProxyService, Profile, ProfileType, UpdateConfigParams, ClashConfig, getHome,
  LogInfo,
  LogLevel,
  Provider,
  ProxyMode,
  ProxySort} from "proxy_core";
import { http, socket, vpnExtension } from "@kit.NetworkKit";
import { ConfigData } from "../common/entity/PageArgumentEntity";
import { convertTimeGapToMilliseconds } from "../common/entity/Constants";
import { PromptAction, promptAction as promptActionKit } from "@kit.ArkUI";
import { ProxyGroup } from "proxy_core/src/main/ets/models/Common";
import { ConfigExtendedParams } from "proxy_core/src/main/ets/models/ClashConfig";
import { EventHub, EventKey } from "../common/EventHub";
import { AppConfig, AppState, ClashCore, getPackageInfo, normalizeClashCore, normalizeDelayTestUrl } from "./AppState";
import  fs from  "@ohos.file.fs"
import { sleep } from "./EntryAbility";
import { ProxyItem } from "../common/datasources/ProxyData";
import { hilog } from "@kit.PerformanceAnalysisKit";
import { readText } from "proxy_core/src/main/ets/fileUtils";
import { AccessControl, HealthCheckResult, VpnRawOptions } from "proxy_core/src/main/ets/rpc/IClashManager";
import { url, util } from "@kit.ArkTS";
import { cardManager } from "../common/utils/CardManageUtil";
import { shouldClearVpnDesired, shouldConfirmCoreDeath, shouldRestoreTun } from "proxy_core/src/main/ets/rpc/CoreRecoveryPolicy";
import { PROXY_STARTED_DURATION_INIT_VALUE } from "../common/entity/Constants";
import { Timer } from "../common/utils/HHmmssTimer";
import { number2Time } from "../common/utils/TimeConvertUtil";
import { picker } from "@kit.CoreFileKit"
import { Xb_GetResourceString, Xb_ToastUtil } from "../xbcompat/Index";
import { accessControlRdb } from "../common/datasources/AccessControlRdb";
import { copyFileInChunks } from "proxy_core/src/main/ets/fileUtils";
import { BusinessError } from "@kit.BasicServicesKit";

function caughtDescription(error: Object): string {
  const businessError = error as BusinessError
  return businessError?.message ?? String(error)
}

export interface ProfileUpdateResult {
  success: number
  failed: number
  errors: string[]
}

interface GeoFileNameMap {
  mmdb: string
  asn: string
  geosite: string
}

const geoFileNames: GeoFileNameMap = {
  mmdb: 'Country.mmdb',
  asn: 'GeoLite2-ASN.mmdb',
  geosite: 'geosite.dat'
}

function geoFileName(geoType: string): string {
  if (geoType === 'mmdb') {
    return geoFileNames.mmdb
  }
  if (geoType === 'asn') {
    return geoFileNames.asn
  }
  if (geoType === 'geosite') {
    return geoFileNames.geosite
  }
  return ''
}

/** GEO 资源最小可接受大小：内置文件为 7.6M / 10.2M / 4.5M，1M 下限可拦截错误页与单分片残留。 */
const GEO_MIN_BYTES = 1024 * 1024
/** MaxMind DB 元数据标记：AB CD EF "MaxMind.com"，位于文件末尾 128KB 内。 */
const MMDB_METADATA_MARKER: number[] = [
  0xab, 0xcd, 0xef, 0x4d, 0x61, 0x78, 0x4d, 0x69, 0x6e, 0x64, 0x2e, 0x63, 0x6f, 0x6d
]

/** 校验 GEO 文件是否可用，返回空字符串表示通过，否则返回原因。 */
async function geoContentError(filePath: string, fileName: string): Promise<string> {
  let size = 0
  try {
    size = (await fs.stat(filePath)).size
  } catch (e) {
    return `文件不存在或无法读取：${caughtDescription(e as Error)}`
  }
  if (size < GEO_MIN_BYTES) {
    return `文件过小（${size} 字节，正常应大于 ${GEO_MIN_BYTES} 字节）`
  }
  let handle: fs.File | undefined
  try {
    handle = await fs.open(filePath, fs.OpenMode.READ_ONLY)
    const headBuffer = new ArrayBuffer(64)
    const headLen = await fs.read(handle.fd, headBuffer, { offset: 0, length: headBuffer.byteLength })
    const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true })
    const headText = decoder.decodeToString(new Uint8Array(headBuffer, 0, headLen)).trimStart().toLowerCase()
    if (headText.startsWith('<!doctype') || headText.startsWith('<html') || headText.startsWith('<?xml') || headText.startsWith('{')) {
      return '返回内容是 HTML/JSON 错误页，不是 GEO 数据文件'
    }
    if (fileName.endsWith('.mmdb')) {
      const tailLen = Math.min(size, 128 * 1024)
      const tailBuffer = new ArrayBuffer(tailLen)
      const readLen = await fs.read(handle.fd, tailBuffer, { offset: size - tailLen, length: tailLen })
      const tail = new Uint8Array(tailBuffer, 0, readLen)
      let found = false
      for (let i = 0; i <= tail.length - MMDB_METADATA_MARKER.length; i++) {
        let matched = true
        for (let j = 0; j < MMDB_METADATA_MARKER.length; j++) {
          if (tail[i + j] !== MMDB_METADATA_MARKER[j]) {
            matched = false
            break
          }
        }
        if (matched) {
          found = true
          break
        }
      }
      if (!found) {
        return 'MMDB 元数据标记缺失，文件已损坏'
      }
    }
    return ''
  } catch (e) {
    return `文件校验失败：${caughtDescription(e as Error)}`
  } finally {
    if (handle) {
      try {
        await fs.close(handle)
      } catch (e) {
        Logger.warn('ClashViewModel', `[ClashLoad] GEO 文件句柄关闭失败 file=${filePath} err=${caughtDescription(e as Error)}`)
      }
    }
  }
}

export interface DelayInfo{
    name: string
    delay: number
}

export class ClashViewModel {
  vpnRequestId = 0;
  profileRepo = new ProfileRepo()
  socketProxy = new SocketProxyService()
  context: Context | undefined
  proxyStartedTimer = new Timer()
  /** 内置 GEO 资源本次进程内已校验/补齐，避免每次 loadConfig 重复扫描。 */
  private geoInitDone: boolean = false
  static promptAction: PromptAction
  /** @description 安全弹 toast：UI 未就绪时降级为日志，避免 undefined is not callable */
  static toast(options: promptActionKit.ShowToastOptions) {
    try {
      ClashViewModel.promptAction?.showToast(options)
    } catch (e) {
      Logger.error('ClashViewModel', `[ClashViewModel] toast failed: ${String((e as Error)?.message || String(e))}`)
    }
  }
  /**
   * 轻量绑定 context 与 IPC 拒绝自愈回调，可在首次 ChangeCore 之前调用（不依赖数据库/GEO 初始化）。
   * 幂等：SocketProxyService.init 与 NetworkChangeMonitor.start 均已做幂等保护。
   */
  bindSocketContext(context: Context, promptAction?: PromptAction): void {
    this.context = context
    // UI 未就绪（卡片/快捷方式后台冷启动）时不覆盖已初始化的 promptAction，避免 undefined.showToast 崩溃
    if (promptAction) {
      ClashViewModel.promptAction = promptAction
    }
    if (!this.socketProxy.context) {
      this.socketProxy.init(context)
    }
    this.socketProxy.onConnectionRefused = () => {
      void this.recoverVpnAfterIpcRefuse()
    }
  }

  async init(context: Context, promptAction: PromptAction | undefined) {
    AppState.globalUA =  "clash.meta/1.19.5"
    this.bindSocketContext(context, promptAction)
    await this.profileRepo.init(context)
    await this.initGeoIp()
  }

  /** IPC 连续 Connection refused 时重建核心；VPN 未开启时也要拉起进程，TUN 仍按 vpnDesired 决定 */
  async recoverVpnAfterIpcRefuse() {
    if (this.recoverVpnInFlight || this.restartVpnInFlight || this.startVpnInFlight || this.stopVpnInFlight ||
      this.changeCoreInFlight) {
      return
    }
    if (this.socketProxy.isInNetworkChangeGrace()) {
      return
    }
    this.recoverVpnInFlight = true
    try {
      // 控制通道和内核 IPC 都可连才视为误判，避免 ClashBox.sock 单独挂掉时跳过重建
      if (await this.waitForCoreAlive(2000)) {
        this.socketProxy.acknowledgeCoreAlive()
        Logger.info('ClashViewModel', 'ClashViewModel recoverVpnAfterIpcRefuse: core still reachable, skip rebuild')
        return
      }
      // 宽限期内再给一次短探测，避免启动抖动被当成二次死亡
      if (this.socketProxy.isInCoreRestartGrace() && await this.waitForCoreAlive(1000)) {
        this.socketProxy.acknowledgeCoreAlive()
        return
      }
      if (this.socketProxy.isInCoreRestartGrace()) {
        this.socketProxy.endCoreRestartGrace()
      }
      // 连续拒绝且复探仍失败，才记离线并重建；叠加重启由进行中标志拦住
      Logger.warn('ClashViewModel', 'ClashViewModel recoverVpnAfterIpcRefuse: rebuilding VPN after IPC refused')
      this.socketProxy.recordOffline()
      const recoverCore = normalizeClashCore(AppStorage.get<AppConfig>("appConfig")?.clashCore)
      const result = await this.ChangeCore(recoverCore, true, true)
      if (result) {
        this.confirmCoreDeathAfterProbe(true)
        await this.restoreCoreAfterRestart('IPC恢复')
      }
    } finally {
      this.recoverVpnInFlight = false
      // 不再无条件解除 IPC 快速失败冷却：只有 ChangeCore 真正成功后才清，避免崩溃风暴
    }
  }
  // 添加配置 url
  async addOrUpdateProfileByUrl(data: ConfigData, id: string | null) {
    const ua = AppStorage.get<ClashConfig>("clashConfig")?.["global-ua"]
    let profile = new Profile(ProfileType.Url, data.configUrl)
    if(id) {
      const old = await this.profileRepo.query(id)
      if(old)
        profile = old
    }
    profile.loadContext(this.context, ua)
    profile.url = data.configUrl
    profile.name = data.configName
    profile.isUpdating = data.disableUpdate
    profile.autoUpdate = data.isConfigAutoUpdate
    // 转换为毫秒
    profile.autoUpdateDuration = convertTimeGapToMilliseconds(
      data.configAutoUpdateTimeGapValue ?? 10,
      data.configAutoUpdateTimeGapTextPickerIndex
    )
    await profile.checkAndUpdate( this.socketProxy)
    const isExists = await profile.check();
    let value: number
    if (isExists) { // 本地文件存在
      value = await this.profileRepo.addOrUpdate(profile)
    } else {
      value = -1
      Logger.error('ClashViewModel', "ClashBox文件保存失败");
      Xb_ToastUtil.showToast({message: "文件保存失败！"})
    }
    EventHub.sendEvent(EventKey.FetchProfile, null)
    Logger.info('ClashViewModel', "EditConfig&UpdateConfig&ConfigSort configSaveTestTag", `文件名${profile.name} URL: ${profile.url} 保存结果: ${value}`)
  }

  // 批量插入配置
  async addOrUpdateProfiles(data: Profile[]) {
    for (const profile of data) {
      let newProfile = new Profile(profile.type, profile.url)
      const old = await this.profileRepo.query(profile.id)
      Logger.info('ClashViewModel', `old配置 ${old ? old.name : '本地没有old配置'}`)
      if (old) {
        Logger.info('ClashViewModel', `配置${profile.name}在数据库中已存在`)
        newProfile = old
      }
      if (profile.type === ProfileType.Url) {
        // URL配置
        newProfile.loadContext(this.context)
        newProfile.name = profile.name
        newProfile.autoUpdate = profile.autoUpdate
        newProfile.autoUpdateDuration = profile.autoUpdateDuration ?? 10
        Logger.info('ClashViewModel', `配置${profile.name}基础设置完成`)
        await newProfile.checkAndUpdate(this.socketProxy)
      } else {
        // 本地文件配置
        try {
          let filePicker = new picker.DocumentViewPicker(this.context!)
          let options = new picker.DocumentSelectOptions()
          ClashViewModel.toast({ message: `${Xb_GetResourceString($r('app.string.file_config_restore_toast_1'), this.context)} ${profile.name}` })
          const documentSelectResult = await filePicker.select(options)
          newProfile.url = documentSelectResult[0]
          newProfile.name = decodeURIComponent(newProfile.url.substring(newProfile.url.lastIndexOf('/') + 1)) ?? profile.name
          Logger.info('ClashViewModel', `ClashBox Restore 配置${newProfile.name} 地址: ${newProfile.url} 选择完成`)
        } catch (err) {
          Logger.error('ClashViewModel', `ClashBox Restore 文件选择失败 ${err.name} ${err.message}`)
          // 导入失败后跳过
          continue
        }
        newProfile.loadContext(this.context)
        Logger.info('ClashViewModel', `配置${profile.name}基础设置完成`)
        try {
          await newProfile.saveByUri(profile.url)
        } catch (err) {
          Logger.error('ClashViewModel', `ClashBox Restore 配置移动读取失败 ${err.name} ${err.message}`)
        }
      }
      const isExists = await newProfile.check();
      if (isExists) {
        Logger.info('ClashViewModel', `配置${newProfile.name}已发现`)
        this.profileRepo.addOrUpdate(newProfile)
          .then((value) => {
            hilog.info(0xFF00, "Restore configSaveTestTag", `文件名${newProfile.name} URL: ${newProfile.url} 保存结果${value}`)
            EventHub.sendEvent(EventKey.FetchProfile, null)
          })
          .catch((err: Error) => {
            Logger.error('ClashViewModel', `ClashBox Restore 配置插入失败 ${err.name} ${err.message}`)
          })
      } else {
        Logger.error('ClashViewModel', "ClashBox 配置文件不存在，保存失败");
        ClashViewModel.toast({message: "文件保存失败！"})
      }
    }
  }

  async addOrUpdateProfileByFile(name: string, path: string, id: string | null) {
    let profile = new Profile(ProfileType.File, path)
    if (id) {
      const old = await this.profileRepo.query(id)
      if (old)
        profile = old
    }
    profile.loadContext(this.context)
    profile.name = name // decodeURIComponent(path.substring(path.lastIndexOf('/') + 1))
    await profile.saveByUri(path);
    const isExists = await profile.check();
    if (isExists) {
      try {
        const value = await this.profileRepo.addOrUpdate(profile)
        hilog.info(0xFF00, "EditConfig configSaveTestTag", `文件名${profile.name} URL: ${profile.url} 保存结果${value}`)
        EventHub.sendEvent(EventKey.FetchProfile, null)
      } catch (err) {
        throw new Error(err.message)
      }
    } else {
      ClashViewModel.toast({message: "文件保存失败！"})
    }
  }

  /** 订阅更新结果：全量更新时逐项统计，避免所有订阅都失败仍提示“更新成功” */
  async updateProfileConfig(id: string | null): Promise<ProfileUpdateResult> {
    const ua = AppStorage.get<ClashConfig>("clashConfig")?.["global-ua"]
    Logger.info('ClashViewModel', `[ClashLoad] updateProfileConfig 开始 id=${id} clashCore=${AppStorage.get<AppConfig>("appConfig")?.clashCore}`)
    const result: ProfileUpdateResult = { success: 0, failed: 0, errors: [] }
    if (id) {
      const profile = await this.getProfile(id)
      Logger.info('ClashViewModel', `[ClashLoad] updateProfileConfig profileName=${profile?.name} type=${profile?.type} updating=${profile?.isUpdating} urlLen=${profile?.url?.length ?? 0}`)
      if (profile && profile.type == ProfileType.Url && !profile.isUpdating) {
        try {
          profile.loadContext(this.context, ua)
          await profile.update(this.socketProxy)
          Logger.info('ClashViewModel', `[ClashLoad] updateProfileConfig 成功 id=${id} name=${profile.name}`)
          await this.profileRepo.addOrUpdate(profile)
          result.success++
          this.resetCoreRecoveryBackoff()
          if (this.context) {
            ClashViewModel.toast({ message: `${Xb_GetResourceString($r('app.string.Configuration'), this.context)} ${profile.name} ${Xb_GetResourceString($r('app.string.update_success'), this.context)}`})
          }
        } catch (e) {
          let message = ""
          Logger.error('ClashViewModel', `[ClashLoad] updateProfileConfig 失败 id=${id} name=${profile.name} err=${describeCaught(e as Error)}`)
          if (this.context) {
            message = `${Xb_GetResourceString($r('app.string.Configuration'), this.context)} ${profile.name} ${Xb_GetResourceString($r('app.string.update_failed'), this.context)}: ${e.message} ${Xb_GetResourceString($r('app.string.check_configured_URL'), this.context)}`
            Xb_ToastUtil.showToast({message: message})
          }
          return Promise.reject(message)
        }
      }
    } else {
      const list = (await this.getProfiles()).filter(d => d.type == ProfileType.Url)
      for (let p of list) {
        if (!p.isUpdating) {
          p.loadContext(this.context, ua)
          try {
            await p.update(this.socketProxy)
            await this.profileRepo.addOrUpdate(p)
            result.success++
          } catch (e) {
            const errMessage = describeCaught(e as Error)
            Logger.error('ClashViewModel', `[ClashLoad] updateProfileConfig 全部更新单项失败 id=${p.id} name=${p.name} err=${errMessage}`)
            result.failed++
            result.errors.push(`${p.name ?? p.id}: ${errMessage}`)
          }
        }
      }
    }
    if (result.failed === 0 && result.success > 0) {
      this.resetCoreRecoveryBackoff()
    }
    EventHub.sendEvent(EventKey.FetchProfile, null)
    return result
  }
  async VailConfig(config: string): Promise<string>{
    return await this.socketProxy.vailConfig(config)
  }
  async changeProxy(profile: Profile, g:string, p: string){
    try {
      profile.proxySelected?.set(g, p)
      await this.profileRepo.addOrUpdate(profile)
      await this.socketProxy.changeProxy(g, p)
      EventHub.sendEvent(EventKey.checkIpInfo)
    } catch (e) {
      ClashViewModel.toast({message: e.message, duration:3000})
    }
  }
  async setVpnOptions(options: VpnRawOptions){
    try {
      let result = await this.socketProxy.setOptionStates(options)
      Logger.info('setVpnOptions', String(result))
    } catch (e) {
      ClashViewModel.toast({message: e.message, duration:3000})
    }
  }


  delayMap: Map<string, DelayInfo> = new Map()
  /** 同一节点测速进行中时复用结果，避免卡片 800ms 定时器叠加重入 */
  private delayTesting: Set<string> = new Set()
  private readonly delayTestTimeoutMs: number = 5000
  /** HY2/TUIC 等 UDP 协议首次 QUIC 握手更慢，3s 容易误判超时 */
  private readonly delayTestUdpTimeoutMs: number = 8000

  private currentDelayTestUrl(): string {
    let appConfig = AppStorage.get<AppConfig>("appConfig") || cardManager.getAppConfig()
    return normalizeDelayTestUrl(appConfig?.testUrl)
  }

  private proxyTypeOf(proxyName: string): string {
    for (let i = 0; i < this.proxyGroups.length; i++) {
      const group = this.proxyGroups[i]
      for (let j = 0; j < group.proxies.length; j++) {
        if (group.proxies[j].name === proxyName) {
          return group.proxies[j].type as string
        }
      }
    }
    return ""
  }

  private delayTimeoutOf(proxyName: string): number {
    const type = this.proxyTypeOf(proxyName)
    if (type === "Hysteria" || type === "Hysteria2" || type === "Tuic" || type === "WireGuard") {
      return this.delayTestUdpTimeoutMs
    }
    // 类型未知时按 UDP 超时处理，避免 HY2 节点尚未入组时被 5s 截断
    if (type === "") {
      return this.delayTestUdpTimeoutMs
    }
    return this.delayTestTimeoutMs
  }

  private publishDelay(proxyName: string, delay: number): void {
    EventHub.sendEvent(EventKey.TestDelay, { name: proxyName, delay: delay } as DelayInfo)
    this.delayMap.set(proxyName, { name: proxyName, delay: delay } as DelayInfo)
  }

  private delayTestTarget(testUrl: string): string {
    try {
      const parsed = url.URL.parseURL(testUrl)
      const host = parsed.hostname
      let port = parsed.port
      if (port === undefined || port === "") {
        port = parsed.protocol === "http:" ? "80" : "443"
      }
      return `${host}:${port}`
    } catch (e) {
      return testUrl
    }
  }

  private appendDelayLog(message: string): void {
    Logger.info('ClashViewModel', String(message))
    hilog.info(0x0000, "DelayTest", "%{public}s", message)
    const log = new LogInfo()
    log.logLevel = LogLevel.Info
    log.payload = message
    log.time = Math.floor(Date.now() / 1000)
    EventHub.sendEvent(EventKey.AppLog, log)
  }

  private delayFailureReason(result: HealthCheckResult): string {
    if (result.error !== undefined && result.error !== "") {
      return result.error
    }
    return "内核返回失败，未附带原因"
  }

  async testDelay(proxyName: string): Promise<number>{
    if (this.delayTesting.has(proxyName)) {
      return this.delayMap.get(proxyName)?.delay ?? 0
    }
    this.delayTesting.add(proxyName)
    const proxyType = this.proxyTypeOf(proxyName)
    const testUrl = this.currentDelayTestUrl()
    const timeout = this.delayTimeoutOf(proxyName)
    const target = this.delayTestTarget(testUrl)
    const startedAt = Date.now()
    try {
      EventHub.sendEvent(EventKey.TestDelay, { name: proxyName, delay: 0 } as DelayInfo)
      this.appendDelayLog(`延迟测试开始 节点=${proxyName} 类型=${proxyType === "" ? "未知" : proxyType} 地址=${testUrl} 目标=${target} 超时=${timeout}ms`)
      // 内核找不到节点时会立刻返回 -1，界面会显示成 timeout。先确认配置已进内核。
      if (!(await this.vpnConfigIsLoad())) {
        const loaded = await this.ensureConfigLoaded('testDelay')
        if (!loaded) {
          this.appendDelayLog(`延迟测试失败 节点=${proxyName} 类型=${proxyType === "" ? "未知" : proxyType} 目标=${target} 耗时=${Date.now() - startedAt}ms 原因=核心配置未加载`)
          this.publishDelay(proxyName, -1)
          return -1
        }
      }
      let result = await this.socketProxy.healthCheck(proxyName, timeout, testUrl)
      const elapsed = Date.now() - startedAt
      if (result.value < 0) {
        this.appendDelayLog(`延迟测试失败 节点=${proxyName} 类型=${proxyType === "" ? "未知" : proxyType} 地址=${testUrl} 目标=${target} 超时=${timeout}ms 耗时=${elapsed}ms 原因=${this.delayFailureReason(result)}`)
      } else {
        this.appendDelayLog(`延迟测试成功 节点=${proxyName} 类型=${proxyType === "" ? "未知" : proxyType} 地址=${testUrl} 目标=${target} 耗时=${elapsed}ms 延迟=${result.value}ms`)
      }
      this.publishDelay(proxyName, result.value)
      return result.value;
    } catch (e) {
      const err = e as Error
      this.appendDelayLog(`延迟测试失败 节点=${proxyName} 类型=${proxyType === "" ? "未知" : proxyType} 地址=${testUrl} 目标=${target} 超时=${timeout}ms 耗时=${Date.now() - startedAt}ms 原因=${err.message ?? e}`)
      this.publishDelay(proxyName, -1)
    } finally {
      this.delayTesting.delete(proxyName)
    }
    return -1;
  }

  async testAllDelay(list: ProxyItem[]): Promise<number[]>{
    const result: number[] = []
    for (let i = 0; i < list.length; i++) {
      result.push(-1)
    }
    if (!(await this.ensureConfigLoaded('testAllDelay'))) {
      this.appendDelayLog('延迟测试取消 原因=核心配置未加载')
      for (let i = 0; i < list.length; i++) {
        this.publishDelay(list[i].name, -1)
      }
      return result
    }
    this.appendDelayLog(`延迟测试开始按顺序测试 ${list.length} 个节点 地址=${this.currentDelayTestUrl()} 目标=${this.delayTestTarget(this.currentDelayTestUrl())}`)
    // 按列表顺序逐个测试，等当前节点完成后再测下一个
    for (let i = 0; i < list.length; i++) {
      result[i] = await this.testDelay(list[i].name)
    }
    let successCount = 0
    for (let i = 0; i < result.length; i++) {
      if (result[i] >= 0) {
        successCount++
      }
    }
    this.appendDelayLog(`延迟测试全部完成 总数=${list.length} 成功=${successCount} 失败=${list.length - successCount}`)
    let appConfig = AppStorage.get<AppConfig>("appConfig")
    if (appConfig?.proxySort === ProxySort.Delay) {
      EventHub.sendEvent(EventKey.FetchProxyGroup)
    }
    return result;
  }

  async updateGeoData(geoType: string, _geoName: string): Promise<string>{
    const geoUrls = AppStorage.get<ClashConfig>('clashConfig')?.['geox-url']
    let sourceUrl = ''
    if (geoType === 'mmdb') {
      sourceUrl = geoUrls?.mmdb ?? ''
    } else if (geoType === 'asn') {
      sourceUrl = geoUrls?.asn ?? ''
    } else if (geoType === 'geosite') {
      sourceUrl = geoUrls?.geosite ?? ''
    }
    const fileName = geoFileName(geoType)
    if (sourceUrl.length === 0 || fileName.length === 0) {
      return `不支持的 GEO 资源：${geoType}`
    }
    if (!this.context) {
      return '应用上下文未初始化'
    }
    const home = await getHome(this.context)
    const destinationPath = `${home}/${fileName}`
    const temporaryPath = `${destinationPath}.download`
    const request = http.createHttp()
    let temporaryFile: fs.File | undefined
    let downloadedBytes = 0
    let writeError = ''
    let finishTimer: number = -1
    try {
      temporaryFile = fs.openSync(temporaryPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC)
      const output = temporaryFile
      const streamFinished = new Promise<void>((resolve, reject) => {
        finishTimer = setTimeout(() => {
          reject(new Error('GEO 下载流超时'))
        }, 120000)
        request.on('dataReceive', (data: ArrayBuffer) => {
          try {
            // 不传 WriteOptions.offset 时从当前文件指针续写，短写时只写剩余切片；
            // 若传 offset: written，每个分片都会从文件头覆盖，最终只剩单分片大小。
            let written = 0
            while (written < data.byteLength) {
              const chunk = data.slice(written, data.byteLength)
              written += fs.writeSync(output.fd, chunk)
            }
            downloadedBytes += data.byteLength
          } catch (error) {
            const exception = error as BusinessError
            writeError = exception?.message ?? String(error)
            request.destroy()
            clearTimeout(finishTimer)
            resolve()
          }
        })
        request.on('dataEnd', () => {
          clearTimeout(finishTimer)
          resolve()
        })
      })
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        usingCache: false,
        connectTimeout: 30000,
        readTimeout: 60000,
        header: { 'User-Agent': AppState.globalUA }
      }
      // requestInStream 的 Promise 在响应头到达时即返回，必须等 dataEnd 才表示响应体写完整。
      const responseCode: number = await request.requestInStream(sourceUrl, options)
      if (responseCode !== http.ResponseCode.OK) {
        throw new Error(`HTTP ${responseCode}`)
      }
      await streamFinished
      fs.closeSync(temporaryFile)
      temporaryFile = undefined
      if (writeError.length > 0) {
        throw new Error(writeError)
      }
      if (downloadedBytes <= 0) {
        throw new Error('下载文件为空')
      }
      const invalidReason = await geoContentError(temporaryPath, fileName)
      if (invalidReason.length > 0) {
        throw new Error(`GEO 资源内容无效：${invalidReason}`)
      }
      const backupPath = `${destinationPath}.previous`
      if (await fs.access(destinationPath)) {
        await fs.copyFile(destinationPath, backupPath)
      }
      try {
        fs.renameSync(temporaryPath, destinationPath)
      } catch (error) {
        // rename() 不保证替换已有文件；仍保留旧文件，只有完整新文件存在时才替换。
        if (await fs.access(destinationPath)) {
          await fs.unlink(destinationPath)
        }
        fs.renameSync(temporaryPath, destinationPath)
      }
      Logger.info('ClashViewModel', `[ClashLoad] GEO 更新完成 type=${geoType} file=${fileName} bytes=${downloadedBytes}`)
      // Country.mmdb 的国家索引在加载配置时构建；其余文件更新后也统一重建，避免继续使用旧数据。
      const loaded = await this.loadConfig(false, 'updateGeoData')
      if (!loaded) {
        if (await fs.access(backupPath)) {
          await fs.unlink(destinationPath)
          fs.renameSync(backupPath, destinationPath)
          await this.loadConfig(false, 'updateGeoData-rollback')
        }
        throw new Error('资源更新后配置加载失败，已恢复原文件')
      }
      if (await fs.access(backupPath)) {
        await fs.unlink(backupPath)
      }
      return ''
    } catch (error) {
      if (temporaryFile) {
        try {
          fs.closeSync(temporaryFile)
        } catch (_) {
        }
      }
      try {
        await fs.unlink(temporaryPath)
      } catch (_) {
      }
      try {
        await fs.unlink(`${destinationPath}.previous`)
      } catch (_) {
      }
      return caughtDescription(error)
    } finally {
      if (finishTimer >= 0) {
        clearTimeout(finishTimer)
      }
      request.destroy()
    }
  }
  async getTraffic(onlyProxy: boolean){
    return await this.socketProxy.queryTrafficNow(onlyProxy)
  }
  async getTotalTraffic(onlyProxy: boolean){
    return await this.socketProxy.queryTrafficTotal(onlyProxy)
  }
  async getProviders(): Promise<Provider[]>{
    return await this.socketProxy.queryProviders()
  }
  async checkIpInfo(){
    // 首页只展示 IPv4 与国家，不查询 IPv6 专用来源
    return await this.socketProxy.checkIpInfo(false)
  }
  async queryProviders(){
    return this.socketProxy.queryProviders()
  }
  async updateProvider(provider: Provider){
    let result = await this.socketProxy.updateProvider(provider)
    if(result && result != ""){
      ClashViewModel.toast({message: provider.name + ":" + result})
    }
  }
  async upLoadProvider(provider: Provider, fileUri: string) {
    if(!fileUri){
      return
    }
    let result = await this.socketProxy.upLoadProvider(provider, fileUri)
    if (result && result != ""){
      ClashViewModel.toast({message: provider.name + ":" + result})
    }
  }

  job?: (()=>void)
  async startLog(enable: boolean, callback: (d: LogInfo) => void){
      // 开启前先关闭旧 observer，避免重复开启时覆盖 this.job 造成日志 socket 与内核订阅泄漏
      this.job?.()
      this.job = undefined
      if(!enable){
        return
      }
      try {
        this.job = await this.socketProxy.setLogObserver((message)=>{
          callback(message)
        })
      } catch (e) {
        Logger.warn('ClashViewModel', `startLog observer failed: ${(e as Error)?.message ?? String(e)}`)
      }
  }

  async updateProfile(profile: Profile){
    await this.profileRepo.addOrUpdate(profile)
  }
  async getProfiles(): Promise<Profile[]>{
    return await this.profileRepo.queryAll()
  }
  async getProfile(id: string): Promise<Profile | null>{
    return await this.profileRepo.query(id)
  }
  async deleteProfile(id: string): Promise<void>{
    let p = await this.getProfile(id)
    p?.delete()
    await this.profileRepo.delete(id)
    EventHub.sendEvent(EventKey.FetchProfile, null)
  }
  async getConnections(){
     return await this.socketProxy.queryConnections()
  }
  async closeConnection(id:string){
    return await this.socketProxy.closeConnection(id)
  }
  async clearConnections(){
    return await this.socketProxy.clearConnections()
  }
  async getRequestList(){
    return await this.socketProxy.getRequestList()
  }
  async clearRequestList(){
    return await this.socketProxy.clearRequestList()
  }
  async getProxyGroups(model: ProxyMode): Promise<ProxyGroup[]>{
    try {
      let list = await this.socketProxy.queryProxyGroups(model)
      let favoriteProxys = AppStorage.get<Map<string, string>>("favoriteProxys")
      const groups = list.map((g)=>{
        g.proxies = g.proxies.map((p) => {
          // p.isShowFavoriteProxy = favoriteProxys?.get(g.name + "|" + p.name) != null
          p.latency = -1
          p.g = g.name
          return p
        })
        return g
      })
      this.proxyGroups = groups
      return groups
    } catch (e) {
      Logger.error('ClashViewModel', " 获取代理失败: ", e.stack)
      ClashViewModel.toast({message: "获取代理失败: " + (e.message || e) + e.stack})
    }
    return []
  }
  /** 防止崩溃时 1s 看门狗 / IPC refused 恢复 / 手动切换叠加重建 VPN 进程 */
  private changeCoreInFlight: boolean = false
  private changeCoreFailures: number = 0
  private nextAutoChangeCoreAt: number = 0
  private autoChangeCoreAlerted: boolean = false
  private readonly changeCoreBackoffMs: number[] = [2000, 5000, 10000, 20000, 30000]
  private readonly autoChangeCoreMaxFailures: number = 5

  /** 自动恢复是否处于退避/熔断/进行中，供看门狗静默跳过，避免刷屏与重复重建 */
  isAutoRecoveryPaused(): boolean {
    return this.changeCoreInFlight || Date.now() < this.nextAutoChangeCoreAt ||
      this.changeCoreFailures >= this.autoChangeCoreMaxFailures
  }

  /** 配置或 GEO 资源更新成功后重置退避/熔断，用户无需重启应用即可恢复自动重建 */
  resetCoreRecoveryBackoff(): void {
    if (this.changeCoreFailures === 0 && this.nextAutoChangeCoreAt === 0 && !this.autoChangeCoreAlerted) {
      return
    }
    this.changeCoreFailures = 0
    this.nextAutoChangeCoreAt = 0
    this.autoChangeCoreAlerted = false
    Logger.info('ClashViewModel', '[ClashLoad] 配置/资源已更新，重置核心自动恢复退避与熔断')
  }

  private recordAutoChangeCoreFailure(): void {
    this.changeCoreFailures++
    const idx = Math.min(this.changeCoreFailures - 1, this.changeCoreBackoffMs.length - 1)
    const delay = this.changeCoreBackoffMs[idx]
    this.nextAutoChangeCoreAt = Date.now() + delay
    Logger.warn('ClashViewModel', `[ClashLoad] ChangeCore 连续失败 ${this.changeCoreFailures} 次，自动恢复暂停 ${delay}ms`)
  }

  /** 重启前等待旧 :vpn 进程释放锁文件，避免新旧进程并存争抢 socket/lock */
  private async waitPreviousCoreExit(timeoutMs: number): Promise<void> {
    const lockPath = this.context?.filesDir + '/vpn_ipc.lock'
    const deadline = Date.now() + timeoutMs
    while (Date.now() < deadline) {
      try {
        if (!await fs.access(lockPath, fs.AccessModeType.EXIST)) {
          return
        }
      } catch (_) {
        return
      }
      await sleep(100)
    }
    Logger.warn('ClashViewModel', '[ClashLoad] ChangeCore 旧进程锁文件未及时清理，继续启动新进程')
  }

  /**
   * @param auto true=看门狗/IPC refused 等自动恢复路径，受退避与熔断限制；手动启动/切换内核不受限。
   */
  async ChangeCore(coreType: ClashCore | undefined = undefined, restart: boolean = true, auto: boolean = false): Promise<boolean> {
    if (this.changeCoreInFlight) {
      Logger.warn('ClashViewModel', `[ClashLoad] ChangeCore skipped: already in flight auto=${auto}`)
      return false
    }
    // UI Ability 被回收再拉起时 :vpn 往往还在跑。先按锁文件和双套接字复用，避免改写 requestId 后把存活隧道停掉。
    if (!restart && await this.adoptExistingCore()) {
      return true
    }
    if (auto) {
      if (Date.now() < this.nextAutoChangeCoreAt) {
        Logger.warn('ClashViewModel', `[ClashLoad] ChangeCore skipped: backoff until ${this.nextAutoChangeCoreAt}, failures=${this.changeCoreFailures}`)
        return false
      }
      if (this.changeCoreFailures >= this.autoChangeCoreMaxFailures) {
        if (!this.autoChangeCoreAlerted) {
          this.autoChangeCoreAlerted = true
          ClashViewModel.toast({ message: '核心连续崩溃，已暂停自动恢复，请检查配置与资源后重启应用', duration: 5000 })
        }
        Logger.error('ClashViewModel', `[ClashLoad] ChangeCore blocked: 连续失败 ${this.changeCoreFailures} 次，已熔断`)
        return false
      }
    }
    this.changeCoreInFlight = true
    this.socketProxy.beginCoreRestart()
    try {
      // 自动恢复前再探一次：active=false 可能只是上一轮死亡留下的失败计数，进程其实已恢复可连
      if (auto && restart && await this.waitForCoreAlive(3000) && await this.adoptExistingCore()) {
        Logger.info('ClashViewModel', '[ClashLoad] ChangeCore auto skipped: core still reachable')
        this.changeCoreFailures = 0
        this.nextAutoChangeCoreAt = 0
        this.autoChangeCoreAlerted = false
        return true
      }
      const result = await this.changeCoreOnce(coreType, restart)
      if (result) {
        this.changeCoreFailures = 0
        this.nextAutoChangeCoreAt = 0
        this.autoChangeCoreAlerted = false
        this.socketProxy.markCoreRecovered()
      } else {
        this.recordAutoChangeCoreFailure()
        this.socketProxy.active = false
        // 失败后保留到退避结束的宽限，避免半启动进程被下一轮立刻 stop/start
        const remainMs = Math.max(2000, this.nextAutoChangeCoreAt - Date.now())
        this.socketProxy.beginCoreRestart(remainMs)
        this.socketProxy.active = false
      }
      return result
    } finally {
      this.changeCoreInFlight = false
    }
  }

  private async changeCoreOnce(coreType: ClashCore | undefined = undefined, restart: boolean = true): Promise<boolean> {
    // onCreate 阶段可能早于 ClashViewModel.init()，确保 IPC 就绪检测有 context。
    if (this.context && !this.socketProxy.context) {
      this.socketProxy.init(this.context)
    }
    // restart=false 时锁文件还在，说明旧 :vpn 可能只是套接字尚未就绪。先等再复用，避免改写 requestId 后拉起第二份扩展。
    if (!restart && await this.hasVpnLock()) {
      if (await this.adoptExistingCore()) {
        return true
      }
      if (await this.waitForCoreAlive(3000) && await this.adoptExistingCore()) {
        return true
      }
    }
    let requestId = Date.now();
    this.vpnRequestId = requestId;
    const vpnWant = {
      deviceId: "",
      bundleName: this.context?.applicationInfo.name, // release: org.xbgroup.clashbox, debug: org.xbgroup.clashboxb
      abilityName: "ClashVpnAbility",
      parameters: { "ClashCore" : coreType, requestId }
    } as Want
    // 若vpn进程没启动直接停止，会导致卡死或闪退， 不同系统不同现象
    if (restart) {
      try {
        await vpnExtension.stopVpnExtensionAbility(vpnWant)
      } catch (error) {
        Logger.error('ClashViewModel', `ClashViewModel.ChangeCore restart过程中VPN进程终止失败: ${String((error as Error)?.message || String(error))}`)
      }
      await this.waitPreviousCoreExit(2500)
    }
    try {
      await vpnExtension.startVpnExtensionAbility(vpnWant)
    } catch (e) {
      // 不再 killAllProcesses：杀掉主进程会触发冷启动再拉核心，放大崩溃风暴；交给退避重试。
      Logger.error('ClashViewModel', `ClashViewModel.ChangeCore 启动 VPN 扩展失败: ${String((e as Error)?.message || String(e))}`)
      // 扩展已在运行时 start 会失败；若旧进程仍可连，收回旧 requestId，避免后续 ensureCoreRunning 误重启。
      if (!restart && await this.adoptExistingCore()) {
        return true
      }
      return false
    }
    // 用实际就绪信号替代固定 600ms 睡眠：vpn_ipc.lock 写入本次 requestId 且 IPC 可连即返回。
    // meow-rs initClash 在部分设备上可能超过 3s，过早判定失败会让看门狗再次 stop/start，把刚拉起的进程杀掉。
    let result = false
    const deadline = Date.now() + 8000
    while (Date.now() < deadline) {
      if (await this.checkVpnVpnAbility(requestId) && await this.socketProxy.isCoreAlive()) {
        result = true
        break
      }
      await sleep(100)
    }
    if (!result) {
      Logger.error('ClashViewModel', `[ClashLoad] ChangeCore 就绪超时 requestId=${requestId} restart=${restart}`)
      if (!restart && await this.adoptExistingCore()) {
        return true
      }
    }
    return result
  }

  /**
   * 读取仍有效的 vpn_ipc.lock，并在双套接字可连时接管该 requestId。
   * UI 进程重建后内存里的 vpnRequestId 会丢失，不能再用 0 去对锁。
   */
  private async adoptExistingCore(): Promise<boolean> {
    if (this.context && !this.socketProxy.context) {
      this.socketProxy.init(this.context)
    }
    const lockPath = this.context?.filesDir + '/vpn_ipc.lock'
    try {
      if (!await fs.access(lockPath, fs.AccessModeType.EXIST)) {
        return false
      }
      const lockId = (await readText(lockPath)).trim()
      const parsed = Number(lockId)
      if (lockId.length === 0 || !Number.isFinite(parsed) || parsed <= 0) {
        return false
      }
      if (!await this.socketProxy.isCoreAlive()) {
        return false
      }
      this.vpnRequestId = parsed
      // UI 进程重建后内存意图丢失。隧道仍在跑时恢复开启意图，避免恢复路径把存活隧道当成已关闭。
      if (!this.userStopRequested && await this.queryActualRunning()) {
        this.vpnStarted = true
        this.vpnDesired = true
      }
      this.socketProxy.markCoreRecovered()
      Logger.info('ClashViewModel', `[ClashLoad] 复用已就绪核心进程 requestId=${parsed}`)
      return true
    } catch (e) {
      Logger.warn('ClashViewModel', `[ClashLoad] 复用核心进程失败: ${(e as Error)?.message ?? String(e)}`)
      return false
    }
  }

  /** 内核进程已就绪时直接复用，避免冷启动 onCreate 与 ClashCoreInit 重复 stop/start。 */
  async ensureCoreRunning(coreType: ClashCore | undefined = undefined): Promise<boolean> {
    // 若 onCreate 或看门狗已有 ChangeCore 在进行中，先等待其落定，避免把“正在拉起”误判为未就绪而重启
    for (let i = 0; i < 50 && this.changeCoreInFlight; i++) {
      await sleep(100)
    }
    if (await this.adoptExistingCore()) {
      return true
    }
    if (await this.checkVpnVpnAbility(this.vpnRequestId) && await this.socketProxy.isCoreAlive()) {
      Logger.info('ClashViewModel', `[ClashLoad] ensureCoreRunning 复用已就绪核心进程 requestId=${this.vpnRequestId}`)
      return true
    }
    Logger.info('ClashViewModel', '[ClashLoad] ensureCoreRunning 核心进程未就绪，重新启动')
    return await this.ChangeCore(coreType)
  }

  private async hasVpnLock(): Promise<boolean> {
    const lockPath = this.context?.filesDir + '/vpn_ipc.lock'
    try {
      return await fs.access(lockPath, fs.AccessModeType.EXIST)
    } catch (_) {
      return false
    }
  }

  private async checkVpnVpnAbility(reqId: number): Promise<boolean>{
    let lockPath = this.context?.filesDir + '/vpn_ipc.lock';
    try {
      if (!await fs.access(lockPath, fs.AccessModeType.EXIST)) {
        return false;
      }
      const requestId = (await readText(lockPath)).trim()
      return requestId === String(reqId);
    } catch (error) {
      Logger.error('ClashViewModel', 'ClashViewModel.checkVpnVpnAbility 检查文件vpn_ipc.lock是否存在失败：', error)
      return false
    }
  }

  async loadProfileAndConfig(id: string, config: ClashConfig | null = null, params: ConfigExtendedParams | null= null){
    Logger.info('ClashViewModel', `[ClashLoad] loadProfileAndConfig clashCore=${AppStorage.get<AppConfig>("appConfig")?.clashCore} profileId=${id}`)
    let result = await this.socketProxy.loadConfig({
      "profile-id": id,
      config: config ?? new ClashConfig(),
      params: params ?? {} as ConfigExtendedParams
    } as UpdateConfigParams)
    if (result != ""){
      Logger.error('ClashViewModel', `[ClashLoad] 内核加载返回错误: ${result}`)
      ClashViewModel.toast({message: result, duration: 3000 })
    } else {
      Logger.info('ClashViewModel', `[ClashLoad] 内核加载返回成功 profileId=${id}`)
    }
    EventHub.sendEvent(EventKey.FetchProxyGroup, null)
  }
  /** 防止看门狗/多路 Connection refused 叠加重启 */
  private restartVpnInFlight: boolean = false
  private recoverVpnInFlight: boolean = false
  private lastRestartVpnAt: number = 0
  private readonly restartVpnCooldownMs: number = 12000

  isRestartingVpn(): boolean {
    return this.restartVpnInFlight || this.recoverVpnInFlight
  }

  /** 全局启停 loading 深度计数：防止 start/stop 交接或并发恢复操作导致转圈闪烁或提前消失 */
  private vpnSwitchDepth: number = 0

  beginVpnSwitch(): void {
    this.vpnSwitchDepth += 1
    AppStorage.setOrCreate<boolean>('vpnSwitching', true)
  }

  endVpnSwitch(): void {
    this.vpnSwitchDepth = Math.max(0, this.vpnSwitchDepth - 1)
    AppStorage.setOrCreate<boolean>('vpnSwitching', this.vpnSwitchDepth > 0)
  }

  async ReStartVpn(force: boolean = false){
    if (!this.vpnStarted && !this.vpnDesired) {
      return
    }
    // 避免与用户手动启停或 ChangeCore 重叠；restoreCoreAfterRestart 在 ChangeCore 结束后才进入，不会误拦恢复路径
    if (this.changeCoreInFlight || this.startVpnInFlight || this.stopVpnInFlight) {
      Logger.warn('ClashViewModel', `ReStartVpn skipped: operation in flight (changeCore=${this.changeCoreInFlight}, start=${!!this.startVpnInFlight}, stop=${!!this.stopVpnInFlight})`)
      return
    }
    if (!this.vpnDesired || this.userStopRequested) {
      Logger.warn('ClashViewModel', 'ReStartVpn skipped: user already requested stop')
      return
    }
    if (!force && this.isAutoRecoveryPaused()) {
      Logger.warn('ClashViewModel', 'ReStartVpn skipped: auto recovery backoff or circuit breaker active')
      return
    }
    const now = Date.now()
    if (this.restartVpnInFlight) {
      Logger.warn('ClashViewModel', 'ReStartVpn skipped: already in flight')
      return
    }
    if (!force && now - this.lastRestartVpnAt < this.restartVpnCooldownMs) {
      Logger.warn('ClashViewModel', `ReStartVpn skipped: cooldown ${this.restartVpnCooldownMs}ms`)
      return
    }
    this.restartVpnInFlight = true
    this.lastRestartVpnAt = now
    this.beginVpnSwitch()
    try {
      // 先等套接字并加载配置，再拉 TUN。配置未就绪时 StartTUN 会读空指针崩溃。
      const loaded = await this.ensureConfigLoaded('ReStartVpn')
      if (!loaded) {
        Logger.error('ClashViewModel', 'ReStartVpn: 核心配置未加载，跳过 startClash')
        return
      }
      await this.loadVpnOptions()
      try {
        await this.socketProxy.stopClash()
      } catch (e) {
        Logger.warn('ClashViewModel', `ReStartVpn stopClash: ${(e as Error).message}`)
      }
      const restarted = await this.socketProxy.startClash()
      // 恢复过程中用户可能已经关闭；停止意图优先，不能把隧道重新标成开启
      if (!this.vpnDesired || this.userStopRequested || this.stopVpnInFlight) {
        Logger.warn('ClashViewModel', 'ReStartVpn aborted: stop requested during restart')
        try {
          await this.socketProxy.stopClash()
        } catch (e) {
          Logger.warn('ClashViewModel', `ReStartVpn abort stopClash: ${(e as Error).message}`)
        }
        this.vpnStarted = false
        this.vpnDesired = false
        this.proxyStartedTimer.reset()
        cardManager.pushCartProxyMode(false)
        EventHub.sendEvent(EventKey.StopedClash)
        EventHub.sendEvent(EventKey.StopedClashEntry)
        return
      }
      if (!restarted) {
        this.vpnStarted = false
        Logger.error('ClashViewModel', 'ReStartVpn: startClash 返回失败')
        this.proxyStartedTimer.reset()
        cardManager.pushCartProxyMode(false, 'VPN 恢复失败，请重试')
        EventHub.sendEvent(EventKey.StopedClash)
        EventHub.sendEvent(EventKey.StopedClashEntry)
      } else {
        this.vpnStarted = true
        this.vpnDesired = true
        cardManager.pushCartProxyMode(true)
        let runTime: number = 0
        try {
          runTime = Number(await this.getRuntime())
        } catch (e) {
          Logger.warn('ClashViewModel', `ReStartVpn getRuntime failed: ${(e as Error)?.message ?? String(e)}`)
        }
        this.startProxyTimer(Number.isFinite(runTime) ? runTime : 0)
        EventHub.sendEvent(EventKey.StartedClash)
        this.socketProxy.markCoreRecovered()
      }
    } finally {
      this.restartVpnInFlight = false
      this.endVpnSwitch()
    }
  }
  vpnStarted = false
  /** 用户是否希望隧道保持开启。进程被杀后 vpnStarted 可能被对账清掉，恢复时仍按该意图拉起 TUN */
  vpnDesired = false
  /** 用户已点关闭。关闭未确认前，对账和恢复路径不得把开启意图重新写回去。 */
  private userStopRequested = false
  /** 看门狗连续探测失败次数；核心重新可连后清零 */
  private coreProbeMisses: number = 0

  /** 等待 Go IPC 套接字可连接，避免 sock 文件残留时误判就绪 */
  private async waitForCoreSocket(retries: number = 10, intervalMs: number = 300): Promise<boolean> {
    for (let i = 0; i < retries; i++) {
      if (await this.socketProxy.isSocketReady()) {
        return true
      }
      await sleep(intervalMs)
    }
    return await this.socketProxy.isSocketReady()
  }

  /**
   * 确认内核已加载配置。VPN 进程重启后 currentConfig 为空，
   * 此时测速会立刻失败，启动 TUN 会崩溃。
   */
  async ensureConfigLoaded(caller: string): Promise<boolean> {
    const sockReady = await this.waitForCoreSocket()
    if (!sockReady) {
      Logger.error('ClashViewModel', `ensureConfigLoaded ${caller}: clash_go.sock 不可用`)
      return false
    }
    if (await this.vpnConfigIsLoad()) {
      return true
    }
    Logger.warn('ClashViewModel', `ensureConfigLoaded ${caller}: 配置未加载，开始重新加载`)
    const loaded = await this.loadConfig(false, caller)
    if (loaded) {
      EventHub.sendEvent(EventKey.FetchProxyGroup)
    }
    return loaded
  }

  /**
   * 等待应用窗口/数据库与内核配置初始化完成后再返回可用代理组。
   * 供主页/外屏开关使用，避免冷启动时异步事件尚未到达就误报“配置未导入/节点未加载”。
   */
  async waitForProxyGroups(caller: string): Promise<ProxyGroup[]> {
    for (let i = 0; i < 50 && !AppStorage.get<boolean>('awaitInit'); i++) {
      await new Promise<void>((resolve) => setTimeout(() => resolve(), 100))
    }
    const profiles = await this.getProfiles()
    if (profiles.length === 0) {
      Logger.warn('ClashViewModel', `waitForProxyGroups ${caller}: 数据库暂无配置`)
      return []
    }
    if (!(await this.ensureConfigLoaded(caller))) {
      Logger.warn('ClashViewModel', `waitForProxyGroups ${caller}: 内核配置未就绪`)
      return []
    }
    const mode = AppStorage.get<ClashConfig>('clashConfig')?.mode ?? ProxyMode.Rule
    return await this.getProxyGroups(mode)
  }

  /** 核心进程重建后：先补配置；若用户本来开着 VPN，再恢复隧道 */
  async restoreCoreAfterRestart(caller: string): Promise<void> {
    // 用户关闭尚未落地时，重建后的核心也不能把隧道重新标成开启
    if (this.userStopRequested) {
      if (await this.queryActualRunning()) {
        try {
          await this.socketProxy.stopClash()
        } catch (e) {
          Logger.warn('ClashViewModel', `restoreCoreAfterRestart ${caller}: 用户已关闭，补停失败 ${(e as Error)?.message ?? String(e)}`)
        }
      }
      this.vpnStarted = await this.queryActualRunning()
      if (!this.vpnStarted) {
        this.userStopRequested = false
        cardManager.pushCartProxyMode(false)
        EventHub.sendEvent(EventKey.StopedClash)
        EventHub.sendEvent(EventKey.StopedClashEntry)
      }
      return
    }
    // 进程被杀后 3s 对账可能已把 vpnStarted 刷成 false，但用户开启意图仍在 vpnDesired
    if (shouldRestoreTun(this.vpnDesired, this.vpnStarted)) {
      // 误判恢复时进程其实还活着，TUN 也可能仍在跑，避免无谓 stop/start
      if (await this.queryActualRunning()) {
        this.vpnStarted = true
        this.vpnDesired = true
        return
      }
      await this.ReStartVpn(true)
      return
    }
    const loaded = await this.ensureConfigLoaded(caller)
    if (!loaded) {
      Logger.error('ClashViewModel', `restoreCoreAfterRestart ${caller}: 核心配置未加载`)
    }
  }

  /**
   * 看门狗连续探测失败达到阈值后才确认死亡。
   * 返回 true 表示可以记离线并重建；单次失败只累加计数。
   */
  confirmCoreDeathAfterProbe(coreAlive: boolean): boolean {
    if (coreAlive) {
      this.coreProbeMisses = 0
      return false
    }
    this.coreProbeMisses++
    if (!shouldConfirmCoreDeath(this.coreProbeMisses)) {
      Logger.warn('ClashViewModel', `core probe miss ${this.coreProbeMisses}, wait before rebuild`)
      return false
    }
    return true
  }

  private async waitForCoreAlive(timeoutMs: number): Promise<boolean> {
    const deadline = Date.now() + timeoutMs
    while (Date.now() < deadline) {
      if (await this.socketProxy.isCoreAlive()) {
        return true
      }
      await sleep(100)
    }
    return await this.socketProxy.isCoreAlive()
  }

  private startVpnInFlight: Promise<boolean> | undefined = undefined
  private stopVpnInFlight: Promise<boolean> | undefined = undefined
  private syncStateInFlight: Promise<boolean> | undefined = undefined

  isVpnStarting(): boolean {
    return this.startVpnInFlight !== undefined
  }

  /**
   * 向 :vpn 扩展查询真实 TUN 运行状态：
   * - RPC 成功：以返回值为准
   * - :vpn 未启动/连接被拒（进程已死，TUN 必随 fd 关闭而消失）：返回 false
   * - 超时等不确定错误：保守沿用本地 vpnStarted，避免误把运行中的隧道刷成关闭
   */
  async queryActualRunning(): Promise<boolean> {
    if (!this.socketProxy.context) {
      return this.vpnStarted
    }
    try {
      return await this.socketProxy.queryVpnRunning()
    } catch (e) {
      const msg = (e as Error)?.message ?? String(e)
      if (msg.includes('VPN服务未启动') || msg.toLowerCase().includes('connection refused')) {
        return false
      }
      Logger.warn('ClashViewModel', `queryActualRunning uncertain err=${msg}, keep local vpnStarted=${this.vpnStarted}`)
      return this.vpnStarted
    }
  }

  /** 状态对账：以 :vpn 真实隧道状态同步 ClashViewModel.vpnStarted、卡片与 UI（并发去重、启停进行中不打扰） */
  async syncProxyState(caller: string): Promise<boolean> {
    if (this.syncStateInFlight) {
      return await this.syncStateInFlight
    }
    if (this.startVpnInFlight || this.stopVpnInFlight || this.changeCoreInFlight ||
      this.recoverVpnInFlight || this.restartVpnInFlight || this.socketProxy.isInCoreRestartGrace() ||
      !this.socketProxy.context) {
      return this.vpnStarted
    }
    const task = this.doSyncProxyState(caller)
    this.syncStateInFlight = task
    try {
      return await task
    } finally {
      if (this.syncStateInFlight === task) {
        this.syncStateInFlight = undefined
      }
    }
  }

  private async doSyncProxyState(caller: string): Promise<boolean> {
    let querySucceeded = false
    let running = this.vpnStarted
    try {
      running = await this.socketProxy.queryVpnRunning()
      querySucceeded = true
    } catch (e) {
      const msg = (e as Error)?.message ?? String(e)
      if (msg.includes('VPN服务未启动') || msg.toLowerCase().includes('connection refused')) {
        running = false
      } else {
        Logger.warn('ClashViewModel', `doSyncProxyState uncertain err=${msg}, keep local vpnStarted=${this.vpnStarted}`)
        return this.vpnStarted
      }
    }
    // 查询期间可能已发起新的启停，进行二次确认避免覆盖操作中的状态
    if (this.startVpnInFlight || this.stopVpnInFlight) {
      return this.vpnStarted
    }
    const prev = this.vpnStarted
    this.vpnStarted = running
    if (running) {
      // 关闭未确认时只同步开关真值，不能把用户关闭意图改回开启
      if (!this.userStopRequested) {
        this.vpnDesired = true
      }
    } else if (shouldClearVpnDesired(querySucceeded, running)) {
      // 仅在控制通道确认隧道已关闭时清意图；进程死亡或查询失败时保留，供恢复后拉起 TUN
      this.vpnDesired = false
      this.userStopRequested = false
    }
    if (prev !== running || running !== cardManager.getProxyEnabled()) {
      cardManager.pushCartProxyMode(running)
    }
    if (prev !== running) {
      Logger.info('ClashViewModel', `[StateSync] ${caller}: vpnStarted ${prev} -> ${running}`)
      if (running) {
        void this.getRuntime().then((rt: string | number | boolean | undefined) => {
          const ts = Number(rt)
          if (this.vpnStarted && Number.isFinite(ts)) {
            this.startProxyTimer(ts)
          }
        }).catch(() => {})
      } else {
        this.proxyStartedTimer.reset()
      }
      EventHub.sendEvent(running ? EventKey.StartedClash : EventKey.StopedClash)
      if (running) {
        EventHub.sendEvent(EventKey.checkIpInfo)
      }
    }
    return running
  }

  // 启动前要加载配置；并发调用合并为同一次启动，避免 UI 与卡片同时拉起两条 TUN
  async StartVpn(): Promise<boolean>{
    if (this.startVpnInFlight) {
      return await this.startVpnInFlight
    }
    this.beginVpnSwitch()
    try {
      // 若有停止/恢复/切核正在收尾，先等其结束再启动，避免 stopClash 与 startClash 交错
      if (this.stopVpnInFlight) {
        await this.stopVpnInFlight.catch(() => false)
      }
      await this.waitForRestartAndCoreIdle()
      if (this.startVpnInFlight) {
        return await this.startVpnInFlight
      }
      const task = this.doStartVpn()
      this.startVpnInFlight = task
      try {
        return await task
      } finally {
        if (this.startVpnInFlight === task) {
          this.startVpnInFlight = undefined
        }
      }
    } finally {
      this.endVpnSwitch()
    }
  }

  private async doStartVpn(): Promise<boolean>{
    this.userStopRequested = false
    // 幂等保护：隧道已在真实运行时直接同步卡片与 UI 返回成功，不销毁重建 TUN
    if (this.vpnStarted && await this.queryActualRunning()) {
      this.vpnStarted = true
      this.vpnDesired = true
      cardManager.pushCartProxyMode(true)
      EventHub.sendEvent(EventKey.StartedClash)
      return true
    }
    const loaded = await this.ensureConfigLoaded('StartVpn')
    if (!loaded) {
      this.vpnStarted = false
      Logger.error('ClashViewModel', 'StartVpn: 核心配置未加载，取消启动隧道')
      ClashViewModel.toast({ message: '核心配置未加载成功,请重新启动', duration: 3000 })
      cardManager.pushCartProxyMode(false, '核心配置未加载成功,请重新启动')
      EventHub.sendEvent(EventKey.StopedClash)
      EventHub.sendEvent(EventKey.StopedClashEntry)
      return false
    }
    try {
      // await 内层 setOptionStates 完成后再请求 startClash，保证 ParseConfig 读到最新 VPN 参数
      await this.loadVpnOptions()
    } catch (e) {
      this.vpnStarted = false
      Logger.error('ClashViewModel', `StartVpn: loadVpnOptions 失败 err=${(e as Error)?.message ?? String(e)}`)
      ClashViewModel.toast({ message: 'VPN 参数下发失败,请重试', duration: 3000 })
      cardManager.pushCartProxyMode(false, 'VPN 参数下发失败')
      EventHub.sendEvent(EventKey.StopedClash)
      EventHub.sendEvent(EventKey.StopedClashEntry)
      return false
    }

    let result = false
    try {
      result = await this.socketProxy.startClash()
      // 失败间隔 500ms 重试一次，避免无间隔连击叠加底层 3 次连接重试放大重试风暴
      if (!result) {
        await sleep(500)
        result = await this.socketProxy.startClash()
      }
    } catch (e) {
      Logger.error('ClashViewModel', `StartVpn: startClash RPC 异常 err=${(e as Error)?.message ?? String(e)}`)
      result = false
    }

    this.vpnStarted = result === true
    if (this.vpnStarted) {
      this.vpnDesired = true
    }
    if (!this.vpnStarted) {
      Logger.error('ClashViewModel', 'StartVpn: 隧道启动未获核心确认，回滚开关与卡片状态')
      this.proxyStartedTimer.reset()
      cardManager.pushCartProxyMode(false, 'VPN 启动失败，请重试')
      ClashViewModel.toast({ message: 'VPN 启动失败,请检查网络后重试', duration: 3000 })
      EventHub.sendEvent(EventKey.StopedClash)
      EventHub.sendEvent(EventKey.StopedClashEntry)
      return false
    }

    EventHub.sendEvent(EventKey.StartedClash)
    EventHub.sendEvent(EventKey.checkIpInfo)
    let runTime: number = 0
    try {
      runTime = await this.getRuntime()
    } catch (e) {
      Logger.warn('ClashViewModel', `StartVpn getRuntime failed: ${(e as Error)?.message ?? String(e)}`)
    }
    hilog.info(0x001, "EntryAbility", "StartVpn时间戳: " + runTime)
    // 统一走单例计时器入口（Timer.start 内部先清旧 interval），避免与广播侧双计时器并发刷新
    this.startProxyTimer(Number(runTime))
    cardManager.pushCartProxyMode(true)
    return true
  }

  /** 启动/重置代理运行时长单例计时器，同时驱动 UI ProxyDuration 与卡片时长 */
  startProxyTimer(startTime: number): void {
    cardManager.pushCartVpnServiceTime(PROXY_STARTED_DURATION_INIT_VALUE)
    this.proxyStartedTimer.start((time)=>{
      EventHub.sendEvent(EventKey.ProxyDuration, time)
      cardManager.pushCartVpnServiceTime(number2Time(time))
    }, startTime)
  }
  async loadVpnOptions(): Promise<void>{
    // 使用首选项持久化单个节点信息供卡片拉起服务
    let appConfig = AppStorage.get<AppConfig>("appConfig") || cardManager.getAppConfig()
    let clashConfig = AppStorage.get<ClashConfig>("clashConfig") || cardManager.getClashConfig()
    if (appConfig == null)
      return
    if (appConfig!.accessControl) {
      // 从数据库加载白名单
      const whiteApps = await accessControlRdb.getAppsByDomain('WHITE', 'name');
      // 提取出处于“选中”状态的包名
      let acceptList = whiteApps.filter(a => a.isSelected).map(a => a.package_name);
      // 补充强制放行的包名
      const protectedPackages = [
        this.context?.applicationInfo.name as string,
        'com.atomicservice.5765880207855877209'
      ];
      // 去重并加入保护列表
      protectedPackages.forEach(pkg => {
        if (pkg && !acceptList.includes(pkg)) {
          acceptList.push(pkg);
        }
      });
      // 从数据库加载黑名单
      const blackApps = await accessControlRdb.getAppsByDomain('BLACK', 'name');
      // 提取出处于“选中”状态的包名
      const rejectList = blackApps.filter(a => a.isSelected).map(a => a.package_name);
      Logger.info('ClashViewModel', `AccessControl 将加载 acceptList ${acceptList.length} 个，rejectList ${rejectList.length} 个`)
      const accessControl = {
        tunIp : clashConfig?.tun?.["tun-ip"],
        // Capture IPv6 at the VPN layer even when Mihomo DNS/outbound IPv6 remains disabled.
        ipv6: true,
        routeAddress: clashConfig?.["route-address"] ?? [],
        accessControl: { mode:appConfig?.accessControlMode ?? "", acceptList: acceptList, rejectList: rejectList } as AccessControl
      } as VpnRawOptions
      await this.socketProxy.setOptionStates(accessControl)
    } else {
      const accessControl = {
        tunIp : clashConfig?.tun?.["tun-ip"],
        // Capture IPv6 at the VPN layer even when Mihomo DNS/outbound IPv6 remains disabled.
        ipv6: true,
        routeAddress: clashConfig?.["route-address"] ?? [],
        accessControl: { mode:appConfig?.accessControlMode ?? "", acceptList: [], rejectList: [] } as AccessControl } as VpnRawOptions
      await this.socketProxy.setOptionStates(accessControl)
    }
    // 在日志控制台 过滤关键字 vpnConfig, 验证是否配置成功

  }

  async StopVpn(): Promise<boolean>{
    if (this.stopVpnInFlight) {
      return await this.stopVpnInFlight
    }
    this.beginVpnSwitch()
    try {
      const task = this.doStopVpn()
      this.stopVpnInFlight = task
      try {
        return await task
      } finally {
        if (this.stopVpnInFlight === task) {
          this.stopVpnInFlight = undefined
        }
      }
    } finally {
      this.endVpnSwitch()
    }
  }

  private async waitForRestartAndCoreIdle(timeoutMs: number = 12000): Promise<void> {
    const deadline = Date.now() + timeoutMs
    while (Date.now() < deadline &&
      (this.restartVpnInFlight || this.recoverVpnInFlight || this.changeCoreInFlight)) {
      await sleep(50)
    }
  }

  private async doStopVpn(): Promise<boolean>{
    // 先撤回本地开启意图，防止停止过程中 IPC 异常或进行中的恢复把隧道重新拉起
    this.vpnStarted = false
    this.vpnDesired = false
    this.userStopRequested = true
    // 若卡片/其他入口的启动仍在途，先等其落定（最长 12s 兜底）再下发 stopClash，防止 TUN 在停止后才拉起残留
    if (this.startVpnInFlight) {
      await Promise.race([
        this.startVpnInFlight.catch(() => false),
        sleep(12000)
      ])
    }
    await this.waitForRestartAndCoreIdle()
    let confirmed = false
    try {
      // 与 stopClash RPC 预算对齐：即使 :vpn 进程异常未回包，UI 开关也不会永久卡住
      const stopTask = this.socketProxy.stopClash()
      stopTask.catch(() => {})
      confirmed = await Promise.race([
        stopTask,
        new Promise<boolean>((resolve) => setTimeout(() => resolve(false), 25000))
      ])
      if (!confirmed) {
        Logger.warn('ClashViewModel', 'StopVpn stopClash 超时未确认，改为查询真实隧道状态')
      }
    } catch (e) {
      Logger.warn('ClashViewModel', `StopVpn stopClash 异常: ${(e as Error)?.message ?? String(e)}`)
    }
    if (!confirmed) {
      try {
        const retryStop = this.socketProxy.stopClash()
        retryStop.catch(() => {})
        confirmed = await Promise.race([
          retryStop,
          new Promise<boolean>((resolve) => setTimeout(() => resolve(false), 8000))
        ])
      } catch (e) {
        Logger.warn('ClashViewModel', `StopVpn 重试 stopClash 异常: ${(e as Error)?.message ?? String(e)}`)
      }
    }
    if (!confirmed) {
      const stillRunning = await this.queryActualRunning()
      if (stillRunning) {
        // 开关跟真实隧道走，但关闭意图保留，避免对账和恢复把用户关闭重新打开
        this.vpnStarted = true
        this.vpnDesired = false
        cardManager.pushCartProxyMode(true, 'VPN 关闭未确认，请重试')
        EventHub.sendEvent(EventKey.StartedClash)
        return false
      }
    }
    this.userStopRequested = false
    // 等 :vpn 侧 stopTun + vpnConnection.destroy 完成（或确认已停）后再查询出口 IP
    EventHub.sendEvent(EventKey.StopedClash)
    EventHub.sendEvent(EventKey.StopedClashEntry)
    EventHub.sendEvent(EventKey.checkIpInfo)
    cardManager.pushCartProxyMode(false)
    this.proxyStartedTimer.reset()
    return confirmed
  }

  async getRuntime(){
    return await this.socketProxy.getRuntime()
  }
  // 校验是否配置成功
  async vpnConfigIsLoad(){
    const flag = await this.socketProxy.vpnConfigIsLoad()
    Logger.info('ClashViewModel', `[ClashLoad] vpnConfigIsLoad clashCore=${AppStorage.get<AppConfig>("appConfig")?.clashCore} loaded=${flag}`)
    return flag
  }

  async initProfile() {
    let appConfig = AppStorage.get<AppConfig>("appConfig") || cardManager.getAppConfig()
    EventHub.sendEvent(EventKey.StartLog, appConfig?.enableLogger)
    const loaded = await this.loadConfig(false, 'initProfile')
    EventHub.sendEvent(EventKey.FetchProxyGroup)
    if (loaded) {
      Logger.info('ClashViewModel', "ClashViewModel.initProfile 初始化成功");
    } else {
      Logger.error('ClashViewModel', "ClashViewModel.initProfile 配置未加载成功");
    }
  }

  proxyGroups :ProxyGroup[] = []

  async loadConfig(patch: boolean = true, name?: string): Promise<boolean> {
    Logger.info('ClashViewModel', `ClashViewModel.loadConfig 调用方：${name} patch：${patch} 配置开始加载`)
    let appConfig = AppStorage.get<AppConfig>("appConfig") || cardManager.getAppConfig()
    let clashConfig = AppStorage.get<ClashConfig>("clashConfig") || cardManager.getClashConfig()
    const profileId = appConfig?.currentProfileId ?? ""
    const profile = await this.profileRepo.query(profileId)
    const home = await getHome(this.context)
    const profilePath = `${home}/profiles/${profileId}/config.yaml`
    let profileExists = false
    let profileSize = -1
    try {
      profileExists = await fs.access(profilePath)
      if (profileExists) {
        profileSize = (await fs.stat(profilePath)).size
      }
    } catch (e) {
      Logger.error('ClashViewModel', `[ClashLoad] 检查配置文件失败 path=${profilePath} err=${describeCaught(e as Error)}`)
    }
    Logger.info('ClashViewModel', `[ClashLoad] 开始 caller=${name} patch=${patch} clashCore=${appConfig?.clashCore} profileId=${profileId} profileName=${profile?.name} profileType=${profile?.type} path=${profilePath} exists=${profileExists} size=${profileSize}`)
    // 当前配置的本地文件尚未生成时（首次导入/刚切换订阅），先下载补齐再交给内核加载，
    // 避免内核 read_to_string 直接报 "读取配置失败: No such file or directory (os error 2)"。
    if (!profileExists && profile && profile.type === ProfileType.Url) {
      Logger.warn('ClashViewModel', `[ClashLoad] 当前配置本地文件缺失，尝试下载补齐 caller=${name} profileId=${profileId}`)
      try {
        await this.updateProfileConfig(profileId)
        profileExists = await fs.access(profilePath)
        if (profileExists) {
          profileSize = (await fs.stat(profilePath)).size
        }
      } catch (e) {
        Logger.error('ClashViewModel', `[ClashLoad] 补齐当前配置失败 caller=${name} err=${describeCaught(e as Error)}`)
      }
    }
    if (!profileExists) {
      Logger.error('ClashViewModel', `[ClashLoad] 当前配置本地文件不存在，跳过内核加载 caller=${name} profileId=${profileId} path=${profilePath}`)
      return false
    }
    // GEOIP / GEOSITE / ASN 规则依赖本地数据库；首次加载前补齐即可，避免每次 loadConfig 重复扫描。
    if (!this.geoInitDone) {
      try {
        await this.initGeoIp()
      } catch (e) {
        Logger.error('ClashViewModel', `[ClashLoad] 补齐内置 GEO 资源失败 caller=${name} err=${describeCaught(e as Error)}`)
      }
    }
    await this.logGeoFiles(home)
    try {
      await this.loadProfileAndConfig(profileId, clashConfig, {
        "is-patch": patch,
        "is-compatible": true,
        "override-dns": clashConfig?.overrideDns,
        "selected-map": profile?.getSelectedMap(),
        "test-url": normalizeDelayTestUrl(appConfig?.testUrl)
      } as ConfigExtendedParams)
      const loaded = await this.vpnConfigIsLoad()
      if (!loaded) {
        Logger.error('ClashViewModel', `ClashViewModel.loadConfig 调用方：${name} patch：${patch} 配置加载后内核仍未就绪`)
        Logger.error('ClashViewModel', `[ClashLoad] 内核仍未就绪 caller=${name} clashCore=${appConfig?.clashCore} profileId=${profileId} path=${profilePath} exists=${profileExists} size=${profileSize}`)
        return false
      }
      Logger.info('ClashViewModel', `ClashViewModel.loadConfig 调用方：${name} patch：${patch} 配置加载成功`)
      return true
    } catch (e) {
      Logger.error('ClashViewModel', 'ClashViewModel.loadConfig 配置加载失败：', e)
      Logger.error('ClashViewModel', `[ClashLoad] loadConfig 异常 caller=${name} err=${describeCaught(e as Error)}`)
      return false
    }
  }

  async initGeoIp(){
    this.geoInitDone = false
    const home = await getHome(this.context)
    const resourceDir = this.context?.resourceDir
    if (!resourceDir) {
      throw new Error('GEO 初始化失败：resourceDir 不可用')
    }
    Logger.info('ClashViewModel', `[ClashLoad] initGeoIp home=${home} resourceDir=${resourceDir}`)
    for (const name of Object.keys(geoFileNames)) {
      const fileName = geoFileName(name)
      const sourcePath = `${resourceDir}/${fileName}`
      const destinationPath = `${home}/${fileName}`
      let sourceSize = 0
      try {
        sourceSize = (await fs.stat(sourcePath)).size
      } catch (e) {
        throw new Error(`GEO 内置资源不可读 file=${fileName} err=${caughtDescription(e as Error)}`)
      }
      // 保留用户更新过的有效 GEO 文件；缺失或内容损坏时用内置资源恢复，
      // 避免 16KB 错误页/单分片残留导致 meow-rs 解析 MMDB 时 panic。
      let destinationExists = false
      try {
        destinationExists = await fs.access(destinationPath)
      } catch (e) {
        Logger.warn('ClashViewModel', `[ClashLoad] GEO 检查现有文件失败 file=${fileName} err=${caughtDescription(e as Error)}`)
      }
      if (destinationExists) {
        const invalidReason = await geoContentError(destinationPath, fileName)
        if (invalidReason.length === 0) {
          Logger.info('ClashViewModel', `[ClashLoad] GEO 保留现有文件 file=${fileName} bundledBytes=${sourceSize}`)
          continue
        }
        let destSize = -1
        try {
          destSize = (await fs.stat(destinationPath)).size
        } catch (_) {
        }
        Logger.warn('ClashViewModel', `[ClashLoad] GEO 现有文件损坏，使用内置资源恢复 file=${fileName} destBytes=${destSize} bundledBytes=${sourceSize} reason=${invalidReason}`)
        try {
          await fs.unlink(destinationPath)
        } catch (_) {
        }
      }
      await copyFileInChunks(sourcePath, destinationPath)
      Logger.info('ClashViewModel', `[ClashLoad] GEO 分块复制完成 file=${fileName} bytes=${sourceSize}`)
    }
    // 旧版本残留不再被 meow 使用，也避免新版再次复制同一份 GeoSite/ASN 数据。
    for (const name of ['geoip.metadb', 'GeoIP.dat', 'GeoSite.dat', 'ASN.mmdb', 'country.mmdb']) {
      try {
        await fs.unlink(`${home}/${name}`)
        Logger.info('ClashViewModel', `[ClashLoad] GEO 清理旧副本 file=${name}`)
      } catch (_) {
      }
    }
    this.geoInitDone = true
    this.resetCoreRecoveryBackoff()
    await this.logGeoFiles(home)
  }

  private async logGeoFiles(home: string): Promise<void> {
    const names: string[] = ["Country.mmdb", "geosite.dat", "GeoLite2-ASN.mmdb"]
    for (let i = 0; i < names.length; i++) {
      const name = names[i]
      const path = `${home}/${name}`
      try {
        if (await fs.access(path)) {
          const size = (await fs.stat(path)).size
          Logger.info('ClashViewModel', `[ClashLoad] geo ${name} exists size=${size} path=${path}`)
        } else {
          Logger.error('ClashViewModel', `[ClashLoad] geo ${name} missing path=${path}`)
        }
      } catch (e) {
        Logger.error('ClashViewModel', `[ClashLoad] geo ${name} 检查失败 path=${path} err=${describeCaught(e as Error)}`)
      }
    }
  }
}

function describeCaught(error: Error | string | null | undefined): string {
  if (error === null || error === undefined) {
    return "null"
  }
  if (typeof error === "string") {
    return error.length === 0 ? "<empty string>" : error
  }
  const message = error.message ?? ""
  const name = error.name ?? ""
  return `name=${name} message=${message.length === 0 ? "<empty>" : message} text=${String(error)}`
}
export default new ClashViewModel()
