import { Logger } from 'proxy_core'
import { Context } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { formBindingData, formProvider } from '@kit.FormKit';
import { ClashConfig, IpInfo, Profile } from 'proxy_core';
import { AppConfig } from '../../entryability/AppState';

/** @description 切换代理参数 */
class changeProxyParams {
  profile: Profile | null;
  g: string;
  p: string;

  constructor(profile: Profile | null, g: string, p: string) {
    this.profile = profile;
    this.g = g;
    this.p = p;
  }
}

/**
 * @author: SummerKaze
 * @description: 卡片ID持久化管理
 */
class CardManager {
  private ctx?: Context
  private store?: preferences.Preferences
  private storeName: string = 'cardPreference'
  private formIdKey: string = 'formId'
  private selectedProxyNodeKey: string = 'selectedProxyNode'
  private appConfigKey: string = 'appConfig'
  private clashConfigKey: string = 'clashConfig'
  private proxyEnabledKey: string = 'proxyEnabled'
  private extensionCleanStopKey: string = 'extensionCleanStop'
  private loadingTimer: number | undefined = undefined
  private loadingActive: boolean = false
  /** 卡片 loading 应用侧最长 20s 自动复位，防止冷启动/RPC 超时导致永久转圈 */
  private readonly loadingTimeoutMs: number = 20000

  /** @description 安全读取偏好设置，避免卡片持久化异常影响主进程 */
  private safeGet<T>(key: string, defaultValue: preferences.ValueType): T {
    try {
      return (this.store?.getSync(key, defaultValue) as T | undefined) ?? (defaultValue as T)
    } catch (e) {
      Logger.warn('CardManageUtil', `[CardManager] 读取 ${key} 失败 ${(e as Error).message}`)
      return defaultValue as T
    }
  }

  /** @description 安全写入偏好设置 */
  private safePut(key: string, value: preferences.ValueType): void {
    try {
      this.store?.putSync(key, value)
    } catch (e) {
      Logger.warn('CardManageUtil', `[CardManager] 写入 ${key} 失败 ${(e as Error).message}`)
    }
  }

  /** @description 安全落盘偏好设置 */
  private safeFlush(): void {
    try {
      this.store?.flushSync()
    } catch (e) {
      Logger.warn('CardManageUtil', `[CardManager] 落盘失败 ${(e as Error).message}`)
    }
  }

  /** @description 初始化 */
  init(context: Context) {
    this.ctx = context
    try {
      this.store = preferences.getPreferencesSync(this.ctx, { name: this.storeName })
    } catch (e) {
      Logger.warn('CardManageUtil', `[CardManager] 初始化持久化失败 ${(e as Error).message}`)
      this.store = undefined
    }
  }

  /** @description 获取卡片ID列表 */
  getCardIdList() {
    if (this.store) {
      return this.safeGet<string[]>(this.formIdKey, [])
    }
    return []
  }

  /** @description 添加卡片ID */
  addCardId(formId: string) {
    if (this.store) {
      const list = this.getCardIdList()
      if (!list.includes(formId)) {
        list.push(formId)
        this.safePut(this.formIdKey, list)
        this.safeFlush()
      }
      // 注册时立即同步真实状态，避免新卡片使用默认的关闭/规则状态。
      this.pushCartProxyMode(this.getProxyEnabled())
    }
  }

  /** @description 删除卡片ID */
  delCardId(formId: string) {
    if (this.store) {
      const list = this.getCardIdList()
      const index = list.indexOf(formId)
      if (index > -1) {
        list.splice(index, 1)
        this.safePut(this.formIdKey, list)
        this.safeFlush()
      }
    }
  }

  /** @description 获取最近一次已确认的代理状态，供卡片生命周期和异常回滚使用 */
  getProxyEnabled(): boolean {
    return this.safeGet<boolean>(this.proxyEnabledKey, false)
  }

  /** VPN 扩展正常 onDestroy 时记下，供 UI 进程区分系统关闭与强杀。 */
  markExtensionStoppedCleanly(): void {
    this.safePut(this.extensionCleanStopKey, true)
    this.safeFlush()
  }

  /** 读取并清除正常退出标记；强杀不会写下该标记。 */
  consumeExtensionStoppedCleanly(): boolean {
    const stopped = this.safeGet<boolean>(this.extensionCleanStopKey, false)
    if (stopped) {
      this.safePut(this.extensionCleanStopKey, false)
      this.safeFlush()
    }
    return stopped
  }

  clearExtensionStoppedCleanly(): void {
    this.safePut(this.extensionCleanStopKey, false)
    this.safeFlush()
  }

  private clearLoadingTimer(): void {
    if (this.loadingTimer !== undefined) {
      clearTimeout(this.loadingTimer)
      this.loadingTimer = undefined
    }
    this.loadingActive = false
  }

  /**
   * createFormBindingData 不会带上 proxies。updateForm 读取到 null 时，
   * 系统会打印 “null jsValue not array”。这里固定传空数组，表示不订阅代理刷新。
   */
  private withEmptyProxies(data: formBindingData.FormBindingData): formBindingData.FormBindingData {
    data.proxies = []
    return data
  }

  /** @description 推送代理状态到所有卡片，并持久化供冷启动恢复 */
  pushCartProxyMode(proxyEnabled: boolean, tips: string = '') {
    // 所有状态推送均会下发 loading:false，同步清理 loading 兜底定时器
    this.clearLoadingTimer()
    this.safePut(this.proxyEnabledKey, proxyEnabled)
    this.safeFlush()
    // 后台冷启动时 AppStorage 可能尚未初始化，必须回退到持久化配置。
    const clashConfig = AppStorage.get<ClashConfig>('clashConfig') ?? this.getClashConfig()
    const mode = clashConfig?.mode ?? 'RULE'
    // 创建推送数据
    const data = this.withEmptyProxies(formBindingData.createFormBindingData({
      proxyEnabled: proxyEnabled,
      loading: false,
      tips: tips,
      mode: mode,
    }))
    this.getCardIdList().forEach(formId => {
      // 推送到卡片
      formProvider.updateForm(formId, data)
    })
  }

  /** @description 推送分流模式变化到所有卡片 */
  pushCartProxyModeChange(mode: string) {
    const data = this.withEmptyProxies(formBindingData.createFormBindingData({
      mode: mode,
    }))
    this.getCardIdList().forEach(formId => {
      formProvider.updateForm(formId, data)
    })
  }
  
  /** @description 推送loading状态到所有卡片（带 20s 自动超时兜底，避免卡死转圈） */
  pushCartLoading(loading: boolean) {
    this.clearLoadingTimer()
    this.loadingActive = loading
    if (loading) {
      this.loadingTimer = setTimeout(() => {
        this.loadingTimer = undefined
        this.loadingActive = false
        Logger.warn('CardManageUtil', '[CardManager] card loading timeout, restoring confirmed proxyEnabled')
        this.pushCartProxyMode(this.getProxyEnabled())
      }, this.loadingTimeoutMs)
    }
    // 创建推送数据
    const data = this.withEmptyProxies(formBindingData.createFormBindingData({
      loading: loading,
    }))
    this.getCardIdList().forEach(formId => {
      // 推送到卡片
      formProvider.updateForm(formId, data)
    })
  }

  /** @description 推送IP地址到所有卡片 */
  pushCartProxyIpInfo(remoteIp: IpInfo) {
    // 创建推送数据
    const data = this.withEmptyProxies(formBindingData.createFormBindingData({
      remoteIp: remoteIp
    }))
    this.getCardIdList().forEach(formId => {
      // 推送到卡片
      formProvider.updateForm(formId, data)
    })
  }

  /** @description 推送当前节点名称到所有卡片 */
  pushCartCurrentProxyName(currentProxyName: string) {
    const data = this.withEmptyProxies(formBindingData.createFormBindingData({
      currentProxyName: currentProxyName
    }))
    this.getCardIdList().forEach(formId => {
      // 推送到卡片
      formProvider.updateForm(formId, data)
    })
  }

  /** @description 推送VPN服务运行时间到所有卡片 */
  pushCartVpnServiceTime(proxyStartingDuration: string) {
    const data = this.withEmptyProxies(formBindingData.createFormBindingData({
      proxyStartingDuration: proxyStartingDuration
    }))

    this.getCardIdList().forEach(formId => {
      // 推送到卡片
      formProvider.updateForm(formId, data)
    })
  }

  /** @description 推送主题色到所有卡片 */
  pushCartThemeColor(themeColor: ResourceColor) {
    const data = this.withEmptyProxies(formBindingData.createFormBindingData({
      themeColor: themeColor
    }))

    this.getCardIdList().forEach(formId => {
      // 推送到卡片
      formProvider.updateForm(formId, data)
    })
  }

  /** @description 推送延迟 */
  pushCartDelay(delay: number) {
    const data = this.withEmptyProxies(formBindingData.createFormBindingData({
      delay: delay
    }))
    this.getCardIdList().forEach(formId => {
      // 推送到卡片
      formProvider.updateForm(formId, data)
    })
  }

  /** @description 获取选中的代理节点信息 */
  getSelectedProxyNode() {
    if (this.store) {
      return this.safeGet<changeProxyParams>(this.selectedProxyNodeKey, new changeProxyParams(null, '', ''))
    }
    return null
  }

  /** @description 存储选中的代理节点信息 */
  setSelectedProxyNode(profile: Profile, g: string, p: string) {
    if (this.store) {
      const newInfo = new changeProxyParams(profile, g, p)
      this.safePut(this.selectedProxyNodeKey, newInfo)
      this.safeFlush()
    }
  }

  // 适配层 -> 适配 appConfig 和 clashConfig 持久化的问题
  /** @description 获取App配置 */
  getAppConfig() {
    if (this.store) {
      return this.safeGet<AppConfig>(this.appConfigKey, new AppConfig())
    }
    return null
  }

  /** @description 存储App配置 */
  setAppConfig(appConfig: AppConfig) {
    if (this.store) {
      let newConfig = new AppConfig()
      newConfig = appConfig
      this.safePut(this.appConfigKey, newConfig)
      this.safeFlush()
    }
  }

  /** @description 获取Clash配置 */
  getClashConfig() {
    if (this.store) {
      return this.safeGet<ClashConfig>(this.clashConfigKey, new ClashConfig())
    }
    return null
  }

  /** @description 存储Clash配置 */
  setClashConfig(clashConfig: ClashConfig) {
    if (this.store) {
      let newConfig = new ClashConfig()
      newConfig = clashConfig
      this.safePut(this.clashConfigKey, newConfig)
      this.safeFlush()
      this.pushCartProxyModeChange(newConfig.mode ?? 'RULE')
    }
  }
}

export const cardManager = new CardManager()