import { Logger } from 'proxy_core'
import { AbilityConstant, ConfigurationConstant, UIAbility, Want, Configuration, common } from '@kit.AbilityKit';
import { hiAppEvent, hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import ClashViewModel from './ClashViewModel';
import { AppConfig, AppState, ClashCore, normalizeClashCore } from './AppState';
import { EventHub, EventKey } from '../common/EventHub';
import { ClashConfig } from 'proxy_core';
import { deviceInfo } from '@kit.BasicServicesKit';
import { url } from '@kit.ArkTS';
import { cardManager } from '../common/utils/CardManageUtil';
import { rpc } from '@kit.IPCKit';
import { ProxyActionType } from '../widget/model/FormCardConstant';
import { systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import { UrlUtils } from '../common/utils/UrlUtils';
import { BundleInfo } from '../common/entity/Constants'
import { commonEventManager } from '@kit.BasicServicesKit';
import { AppContext } from '../common/utils/AppContext';
import { customVibrator } from '../common/utils/VibratorUtil';
import { StatusBarConfig, StatusBarIconResource,
  SmartAvoidance,
  Xb_AvoidanceManager,
  Xb_ColorUtils,
  Xb_Global, Xb_KVdbUtil,
  Xb_StatusBarUtils,
  Xb_ToastUtil,
  Xb_PreferenceUtil} from '../xbcompat/Index';
import BackupRestoreUtil from '../common/utils/BackupRestoreUtil';
import ConfigAutoUpdateService from '../common/utils/ConfigAutoUpdateService';
import BuildProfile from 'BuildProfile';
import { accessControlRdb } from '../common/datasources/AccessControlRdb';
import { recordCrashEvents } from '../common/utils/CrashLogUtil';


export default class EntryAbility extends UIAbility {
  private want?: Want
  private isChangeCore = false
  private windowMode: boolean = false
  private isFirstStart: boolean = true
  // 设备断点获取
  private uiContext?: UIContext;
  private onWindowSizeChange: (windowSize: window.Size) => void = (windowSize: window.Size) => {
    let widthBp: WidthBreakpoint = this.uiContext!.getWindowWidthBreakpoint();
    AppStorage.setOrCreate('currentWidthBreakpoint', widthBp);
    Xb_Global.WidthBp = widthBp
    Logger.info('EntryAbility', `断点测试 widthBp: ${widthBp}`)
  };
  /** @description ClashCore是否初始化过 */
  private clashCoreInitialized: boolean = false
  /** @description ClashCore是否初始化过 */
  private cardCoreInitialized: boolean = false
  /** @description 包名信息 */
  private bundleInfo: BundleInfo = new BundleInfo()
  /** @description 卡片延迟定时器 */
  private cardDelayTimer: number = -1
  /** @description 核心存活看门狗定时器，onDestroy 时必须清理，避免 Ability 重建后叠加多路重启 */
  private coreWatchdogTimer: number = -1
  /** 看门狗探测/恢复尚未结束时禁止下一轮重入，避免 1s 间隔叠加重启 */
  private coreWatchdogBusy: boolean = false
  private subscriber: commonEventManager.CommonEventSubscriber | null = null;
  private commonEventSubscribed: boolean = false;
  private destroyed: boolean = false;
  private windowLimits: window.WindowLimits = {
    minWidth: 1345,
    minHeight: 498,
    maxWidth: 5200,
    maxHeight: 1080
  }
  private subscribeInfo: commonEventManager.CommonEventSubscribeInfo = {
    events: ["VpnServiceTimeEvent"]
  };
  private avoidManager: Xb_AvoidanceManager | undefined = undefined;
  private avoidListener: (avoidance: SmartAvoidance) => void = (newAvoidance) => {
    AppStorage.setOrCreate('bottomRectHeight', newAvoidance.bottom);
    Xb_Global.BottomRectHeight = newAvoidance.bottom
    AppStorage.setOrCreate('topRectHeight', newAvoidance.top);
    Xb_Global.TopRectHeight = newAvoidance.top
    AppStorage.setOrCreate('LeftAvoidWidth', newAvoidance.left);
    AppStorage.setOrCreate('RightAvoidWidth', newAvoidance.right);
  }

  // 冷启动
  async onCreate(want: Want, launchParam: AbilityConstant.LaunchParam) {
    hilog.info(0x0000, 'EntryAbility', '%{public}s', 'Ability onCreate');
    this.destroyed = false
    // 赋值临时储存want
    this.want = want
    // 卡片Id持久化管理 并 监听卡片事件（需在首次 ChangeCore 前就位，恢复路径会读写卡片状态）
    cardManager.init(this.context)
    // 优先级最高-初始化内核；提前绑定 context 与 onConnectionRefused 回调，避免冷启动窗口内 IPC 拒绝无人处理
    AppContext.setAbilityContext(this.context)
    ClashViewModel.bindSocketContext(this.context)
    // EventHub 固定监听只注册一次（不再放进 commonEvent 回调或每次启动流程里重复注册）
    EventHub.on(EventKey.StopedClashEntry, () => {
      hilog.info(0x001, "EntryAbility", "StopedClashEntry")
      ClashViewModel.proxyStartedTimer.reset()
    })
    EventHub.on(EventKey.LoadClashConfig, (isPatch: boolean) => {
      ClashViewModel.loadConfig(isPatch, 'EntryAbility-EventKey.LoadClashConfig');
    });
    // 卡片监听提前到首次 ChangeCore 之前注册：避免卡片冷拉起 Ability 时 postCardAction 在 ChangeCore 等待期间无人接收导致转圈
    this.registerCardEvent()
    await ClashViewModel.ChangeCore(undefined, false)
    // 初始化KV数据库
    Xb_KVdbUtil.initKVManager(this.context, 'clash_box')
    // 备份恢复工具初始化
    BackupRestoreUtil.init(this.context)
    Xb_ColorUtils.init(this.context)
    // 初始化首选项
    try {
      await Xb_PreferenceUtil.init(this.context, 'clash_box_preference');
      hilog.info(0x0000, 'EntryAbility', 'Xb_PreferenceUtil initialized successfully.');
    } catch (error) {
      hilog.error(0x0000, 'EntryAbility', 'Xb_PreferenceUtil initialization failed.');
    }
    // 初始化访问控制数据库
    accessControlRdb.init(this.context)
    // 添加崩溃监听
    try {
      hiAppEvent.addWatcher({
        name: "watcher",
        // 订阅崩溃事件
        appEventFilters: [
          {
            domain: hiAppEvent.domain.OS,
            names: [hiAppEvent.event.APP_CRASH]
          }
        ],
        onReceive: (domain: string, appEventGroups: Array<hiAppEvent.AppEventGroup>) => {
          recordCrashEvents(this.context, appEventGroups)
          AppStorage.setOrCreate('crashEvent', appEventGroups)
          AppStorage.setOrCreate('crash', true)
        }
      })
    } catch (error) {
      Logger.error('EntryAbility', `崩溃事件监听注册失败，message：${error.message}`)
    }
    // 当前主题模式
    AppStorage.setOrCreate<ConfigurationConstant.ColorMode>('currentColorMode', this.context.config.colorMode)

    // 从want中获取传入的链接信息
    this.getSharedConfigUrl(want)

    // 订阅ClashVpnAbility中的事件 -> 将运行时间同步显示在 卡片
    commonEventManager.createSubscriber(this.subscribeInfo,
      (err: BusinessError, commonEventSubscriber: commonEventManager.CommonEventSubscriber) => {
        if (err) {
          Logger.error('EntryAbility', `Failed to create subscriber. Code is ${err.code}, message is ${err.message}`);
          return
        }
        // Ability 可能在 createSubscriber 异步返回前已销毁，避免订阅后无人退订
        if (this.destroyed) {
          return
        }
        Logger.info('EntryAbility', `Succeeded in creating subscriber.`);
        this.subscriber = commonEventSubscriber;
        try {
          commonEventManager.subscribe(this.subscriber,
            (err: BusinessError, data: commonEventManager.CommonEventData) => {
              if (err) {
                Logger.error('EntryAbility', `Failed to subscribe. Code is ${err.code}, message is ${err.message}`);
              } else {
                Logger.info('EntryAbility', `Succeeded in subscribing, data is ` + JSON.stringify(data));
                if (data.code === 0) {
                  const vpnServiceStartTime = Number(data.data)
                  if (Number.isFinite(vpnServiceStartTime)) {
                    // 复用 ViewModel 单例计时器，避免与 doStartVpn 的计时器并发发 ProxyDuration
                    ClashViewModel.startProxyTimer(vpnServiceStartTime)
                  }
                }
              }
            });
          this.commonEventSubscribed = true;
        } catch (error) {
          let err: BusinessError = error as BusinessError;
          Logger.error('EntryAbility', `Failed to subscribe. Code is ${err.code}, message is ${err.message}`);
        }
      });

  }

  // 实时监听系统系统配置更新状态
  onConfigurationUpdate(Config: Configuration): void {
  }

  // 热启动
  async onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam) {
    this.getShareData(want, true);

    // 从want中获取传入的链接信息
    this.getSharedConfigUrl(want);
  }

  async onWindowStageCreate(windowStage: window.WindowStage): Promise<void> {
    // Main window is created, set main page for this ability
    hilog.info(0x0000, 'EntryAbility', '%{public}s', 'Ability onWindowStageCreate');

    // 判断API版本是否满足要求
    const APIVersion = deviceInfo.sdkApiVersion
    Logger.info('EntryAbility', `APIversion 当前系统API版本：${APIVersion}`)
    if (APIVersion >= 20) {
      AppStorage.setOrCreate('EnableAPIVersion', true)
    } else {
      AppStorage.setOrCreate('EnableAPIVersion', false)
    }

    // 设置自动记忆最后关闭的窗口大小(仅2in1设备生效)
    try {
      await windowStage.setWindowRectAutoSave(true);
      hilog.info(0xFF00, "EntryAbility", 'Succeeded in setting window rect auto-save')
    } catch (exception) {
      hilog.error(0xFF00, "EntryAbility", 'Failed to set window rect auto-save. Cause code: %{public}s smessage: %{public}s', exception.code, exception.message)
    }

    const storage = new LocalStorage()
    storage.setOrCreate<BundleInfo>('bundleInfo', this.bundleInfo)

    windowStage.getMainWindow((err, mainWindow) => {
      if (err) return;
      try {
        const mainWindowId = mainWindow.getWindowProperties().id;
        AppStorage.setOrCreate('MainWindowId', mainWindowId) // 主窗口ID
      } catch (error) {
        Logger.error('EntryAbility', `主窗口ID获取失败, name: ${error.name} message: ${error.message}`)
      }
    })

    windowStage.loadContent('pages/Index', storage, async (err) => {
      if (err.code) {
        hilog.error(0x0000, 'EntryAbility', 'Failed to load the content. Cause: %{public}s', String((err as Error)?.message || String(err)));
        return;
      }
      // 初始化应用配置
      await AppState.init()

      // DEBUG 模式下保持屏幕常亮，避免调试时服务被挂起
      if (BuildProfile.DEBUG) {
        windowStage.getMainWindowSync().setWindowKeepScreenOn(true)
      }

      try {
        const data = await windowStage.getMainWindow()
        // 确保UI上下文被赋值
        this.uiContext = data.getUIContext()
        AppContext.setUIContext(this.uiContext)
        // 设置窗口背景色为透明
        try {
          data.setWindowBackgroundColor('#00000000');
        } catch (exception) {
          Logger.error('EntryAbility', `WindowBackgroundColor Failed to set the background color. Cause code: ${exception.code}, message: ${exception.message}`);
        };
        if (APIVersion >= 20) {
          try {
            // @SuppressWarnings syscap
            data.setWindowContainerColor('#00000000', '#FFF1F3F5')
          } catch (exception) {
            Logger.error('EntryAbility', `WindowBackgroundColor Failed to set the container color. code: ${exception.code}, message: ${exception.message}`);
          };
        }
        // 初始化通知工具
        Xb_ToastUtil.initContext(this.uiContext, data.getUIContext().getHostContext() as common.UIAbilityContext)
        // 初始化窗口避让属性
        this.intRectWindow(windowStage)
        // 初始化配置自动更新服务
        ConfigAutoUpdateService.initContext(this.context)

        // 设备断点获取
        let widthBp: WidthBreakpoint = this.uiContext.getWindowWidthBreakpoint()
        AppStorage.setOrCreate('currentWidthBreakpoint', widthBp)
        Xb_Global.WidthBp = widthBp
        data.on('windowSizeChange', this.onWindowSizeChange)

        // 核心初始化（与卡片/快捷方式触发的初始化互斥）
        await this.ensureCoreReady()

        // 卡片初始化过打开应用获取一次代理节点
        if (this.cardCoreInitialized) {
          ClashViewModel.loadConfig(true, '卡片初始化过打开应用获取一次代理节点')
        }

        // 获取分享的包名信息(初始)
        await this.getShareData(this.want!);

      } catch (err) {
        Logger.error('EntryAbility', `Failed to obtain the main window. Cause code: ${err.code}, message: ${err.message}`);
      }

      // 执行首次窗口检测
      // this.onWindowModeChange(windowStage, windowClass)

      // 初始化完成标记
      AppStorage.setOrCreate('awaitInit', true)
    });

    let deviceTypeInfo: string = deviceInfo.deviceType;
    if (deviceTypeInfo === '2in1') {
      AppStorage.setOrCreate('2in1', true)
    } else {
      AppStorage.setOrCreate('2in1', false)
    }

  }

  onWindowStageWillDestroy(windowStage: window.WindowStage): void {
    // Main window will destroy, release UI related resources
    // 销毁避让管理器并移除监听
    if (this.avoidManager) {
      this.avoidManager.offChangeListener(this.avoidListener);
      this.avoidManager.destroy();
      this.avoidManager = undefined;
    }
  }

  onWindowStageDestroy(): void {
    // Main window is destroyed, release UI related resources
    hilog.info(0x0000, 'EntryAbility', '%{public}s', 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    // Ability has brought to foreground
    AppStorage.setOrCreate('ForwardState', true)
    hilog.info(0x0000, 'EntryAbility', '%{public}s', 'Ability onForeground');
    // 回到前台立即对账一次真实隧道状态（覆盖系统在桌面/系统设置侧关闭或开启 VPN 导致的卡片与 UI 状态偏移）
    void ClashViewModel.syncProxyState('onForeground')

    // 应用切回前台时，触发一次配置更新检查
    // this.checkConfigAutoUpdate();
  }

  /** @description 检查配置自动更新（应用切回前台时调用） */
  private checkConfigAutoUpdate(): void {
    // 只有在核心已初始化的情况下才执行检查
    if (this.clashCoreInitialized) {
      ConfigAutoUpdateService.checkNow().then(() => {
        hilog.info(0xFF00, 'ConfigAutoUpdateService', '前台配置更新检查完成');
      }).catch((error: BusinessError) => {
        hilog.error(0xFF00, 'ConfigAutoUpdateService',
          `前台配置更新检查失败: ${error.message}`);
      });
    }
  }

  onBackground(): void {
    // Ability has back to background
    AppStorage.setOrCreate('ForwardState', false)
    hilog.info(0x0000, 'EntryAbility', '%{public}s', 'Ability onBackground');
    this.saveConfigThePreferences();
    Xb_PreferenceUtil.save().then(() => {
      hilog.debug(0xC020, 'EntryAbility',
        `#onBackground ConfigSort Xb_PreferenceUtil 首选项保存成功`)
    }).catch((err: BusinessError) => {
      hilog.error(0xC020, 'EntryAbility',
        `#onBackground ConfigSort Xb_PreferenceUtil 首选项保存失败，message：${err.message}`)
    })
  }

  onDestroy(): void {
    hilog.info(0x0000, 'EntryAbility', '%{public}s', 'Ability onDestroy');
    this.destroyed = true
    // 清理周期定时器，避免 Ability 重建后看门狗/卡片测速叠加
    if (this.coreWatchdogTimer !== -1) {
      clearInterval(this.coreWatchdogTimer)
      this.coreWatchdogTimer = -1
    }
    if (this.cardDelayTimer !== -1) {
      clearInterval(this.cardDelayTimer)
      this.cardDelayTimer = -1
    }
    // 对称退订 CommonEvent 与本 Ability 注册的 EventHub 监听，防止闭包持有 Ability 实例
    if (this.commonEventSubscribed && this.subscriber) {
      try {
        commonEventManager.unsubscribe(this.subscriber, (err: BusinessError) => {
          if (err) {
            hilog.warn(0x0000, 'EntryAbility', `commonEvent unsubscribe failed: ${err.message}`)
          }
        })
      } catch (e) {
        hilog.warn(0x0000, 'EntryAbility', `commonEvent unsubscribe threw: ${(e as Error).message}`)
      }
    }
    this.subscriber = null
    this.commonEventSubscribed = false
    EventHub.off(EventKey.StopedClashEntry)
    EventHub.off(EventKey.LoadClashConfig)
    // ViewModel 的 proxyStartedTimer 是单例计时器：VPN 仍在后台运行时保留以继续刷新卡片时长，未运行则复位
    if (!ClashViewModel.vpnStarted) {
      ClashViewModel.proxyStartedTimer.reset()
    }
    this.saveConfigThePreferences()
    // 移除卡片监听事件
    this.unRegisterCardEvent()
    // 不在 UI Ability 销毁时推送卡片开关：UI 关闭不代表 :vpn 隧道停止（若系统随后连带停 VPN，由 ClashVpnAbility.onDestroy 同步 false）
    // 停止配置自动更新服务
    this.stopConfigAutoUpdateService()
  }

  /** @description 停止配置自动更新服务 */
  private stopConfigAutoUpdateService(): void {
    ConfigAutoUpdateService.stop().then(() => {
      hilog.info(0xFF00, 'ConfigAutoUpdateService', '配置自动更新服务已停止');
    }).catch((error: BusinessError) => {
      hilog.error(0xFF00, 'ConfigAutoUpdateService',
        `配置自动更新服务停止失败: ${error.message}`);
    });
  }

  /** @description 获取分享的配置URL */
  private getSharedConfigUrl(want: Want) {
    const uri = want?.uri;
    if (uri) {
      try {
        const urlObject = url.URL.parseURL(want?.uri);
        hilog.info(0x0000, 'EntryAbility', 'AppLink - 接收的urlObject为：%{public}s', JSON.stringify(urlObject));
        let configUrl = urlObject.params.get('configUrl') || urlObject.params.get('url');
        const configName = urlObject.params.get('configName');

        // flag参数 -> 一般是 clash、shadowrocket 等，机场用于区分软件的
        const flag = urlObject.params.get('flag');
        if (flag) configUrl += `&flag=${flag}`;

        // 处理分享的配置链接
        AppStorage.setOrCreate('appLinkConfigUrl', configUrl);
        AppStorage.setOrCreate('appLinkConfigName', configName);
        hilog.info(0x0000, 'EntryAbility', 'AppLink - 接收的configUrl为：%{public}s', configUrl);
        hilog.info(0x0000, 'EntryAbility', 'AppLink - 接收的configName为：%{public}s', configName);
      } catch (error) {
        hilog.error(0x0000, 'EntryAbility', 'AppLink - 接收分享信息失败，message为：%{public}s', error.message);
      }

    }
  }

  /** @description 存储配置文件到首选项 */
  private saveConfigThePreferences() {
    const appConfig = AppStorage.get<AppConfig>("appConfig");
    const clashConfig = AppStorage.get<ClashConfig>("clashConfig");
    appConfig && cardManager.setAppConfig(appConfig);
    clashConfig && cardManager.setClashConfig(clashConfig);
  }

  /** @description 注册卡片监听事件 */
  private registerCardEvent() {
    try { // 卡片持久化ID
      this.callee.on('updateFormId', (indata: rpc.MessageSequence) => {
        // 获取formId
        const obj = JSON.parse(indata.readString()) as object
        const formId = obj['formId'] as string
        // 持久化卡片Id
        cardManager.addCardId(formId)
        // 立即按 :vpn 真实运行状态对账卡片，避免 addCardId 先推持久化旧值后无人纠正
        void ClashViewModel.syncProxyState('card-updateFormId')
        // 触发卡片更新事件
        return new Params()
      })

      // 卡片切换代理
      this.callee.on('cardChangeProxy', (indata: rpc.MessageSequence) => {
        let proxyActionType: ProxyActionType | undefined = undefined
        try {
          const obj = JSON.parse(indata.readString()) as object
          const action = obj['proxyActionType'] as ProxyActionType
          if (action === ProxyActionType.START || action === ProxyActionType.STOP) {
            proxyActionType = action
          }
        } catch (e) {
          hilog.error(0x0000, 'EntryAbility', `cardChangeProxy parse failed: ${(e as Error)?.message ?? String(e)}`)
        }
        if (proxyActionType === undefined) {
          cardManager.pushCartLoading(false)
          return new Params()
        }
        cardManager.pushCartLoading(true)
        hilog.info(0x0000, 'EntryAbility', 'cardChangeProxy');
        this.CardClashCoreEvent(proxyActionType).catch((error: Error) => {
          hilog.error(0x0000, 'EntryAbility', 'Card operation failed: %{public}s',
            error?.message ?? JSON.stringify(error));
          // 初始化、RPC 或启停失败都必须解除 loading，并恢复到真实运行状态。
          cardManager.pushCartProxyMode(ClashViewModel.vpnStarted, '操作失败，请重试')
        })

        return new Params()
      })

      // 刷新节点状态
      this.callee.on('refreshState', (indata: rpc.MessageSequence) => {
        clearInterval(this.cardDelayTimer)

        const proxyNodeInfo = cardManager.getSelectedProxyNode()
        this.refreshState(proxyNodeInfo?.p ?? '')

        return new Params()
      })
    } catch (e) {
      hilog.error(0x0000, 'EntryAbility', 'Failed to register card event. Cause: %{public}s', String((e as Error)?.message || String(e)));
    }
  }

  /** @description 取消注册卡片监听事件 */
  private unRegisterCardEvent() {
    try {
      this.callee.off('updateFormId')
      this.callee.off('cardChangeProxy')
      this.callee.off('refreshState')
    } catch (e) {
      hilog.error(0x0000, 'EntryAbility', 'Failed to unregister card event. Cause: %{public}s', String((e as Error)?.message || String(e)));
    }
  }

  /** @description 初始化Clash核心 */
  private async ClashCoreInit() {
    const appConfig = AppStorage.get<AppConfig>("appConfig") || cardManager.getAppConfig()
    const selectedCore = normalizeClashCore(appConfig?.clashCore)
    if (appConfig && appConfig.clashCore !== selectedCore) {
      appConfig.clashCore = selectedCore
      AppStorage.setOrCreate("appConfig", appConfig)
      cardManager.setAppConfig(appConfig)
    }
    // onCreate 已拉起 :vpn 并完成就绪校验；核心类型未变时直接复用，避免重复 stop/start。
    const coreReady = await ClashViewModel.ensureCoreRunning(selectedCore);
    if (!coreReady) {
      throw new Error('VPN 核心启动失败')
    }
    this.isChangeCore = true
    await ClashViewModel.initProfile();
    // LoadClashConfig 监听已移至 onCreate 固定注册一次并在 onDestroy 对称 off
    // 监测vpn服务是否被回收，并且重新启动。
    // 切网宽限期内跳过：网络切换会导致瞬时 RPC 失败，整段重启易触发 TUN/IPC 竞态崩溃。
    this.coreWatchdogTimer = setInterval(async () => {
      if (this.coreWatchdogBusy) {
        return
      }
      if (ClashViewModel.socketProxy.isInNetworkChangeGrace()) {
        return
      }
      if (ClashViewModel.isRestartingVpn() || ClashViewModel.isAutoRecoveryPaused()) {
        return
      }
      this.coreWatchdogBusy = true
      try {
        if (this.isChangeCore) {
          this.isChangeCore = false
        }
        const coreAlive = await ClashViewModel.socketProxy.isCoreAlive()
        if (coreAlive) {
          ClashViewModel.confirmCoreDeathAfterProbe(true)
          if (!ClashViewModel.socketProxy.active) {
            ClashViewModel.socketProxy.acknowledgeCoreAlive()
          }
          return
        }
        // 宽限期内单次失败继续等；连续失败达到阈值才结束宽限并恢复
        if (!ClashViewModel.confirmCoreDeathAfterProbe(false)) {
          return
        }
        if (ClashViewModel.socketProxy.isInCoreRestartGrace()) {
          ClashViewModel.socketProxy.endCoreRestartGrace()
        }
        ClashViewModel.socketProxy.active = true;
        const offlineCount = ClashViewModel.socketProxy.recordOffline();
        Xb_ToastUtil.showToast({
          message: `核心恢复中(${offlineCount})...`
        });
        const recoverCore = normalizeClashCore(AppStorage.get<AppConfig>("appConfig")?.clashCore)
        let result = await ClashViewModel.ChangeCore(recoverCore, true, true);
        if (result) {
          ClashViewModel.confirmCoreDeathAfterProbe(true)
          // 新进程 currentConfig 为空：无论 VPN 是否开启都要重新加载配置
          await ClashViewModel.restoreCoreAfterRestart('核心恢复');
        }
      } finally {
        this.coreWatchdogBusy = false
      }
    }, 1000);
    EventHub.sendEvent(EventKey.checkIpInfo);
    hilog.info(0x0000, 'EntryAbility', 'Succeeded in loading the content.');

    this.clashCoreInitialized = true

    // 自动更新检查不阻塞首屏：延迟到后台执行，避免订阅下载拖慢配置初始化。
    setTimeout(() => {
      void this.startConfigAutoUpdateService()
    }, 3000)
  }

  /** @description 启动配置自动更新服务 */
  private async startConfigAutoUpdateService(): Promise<void> {
    try {
      await ConfigAutoUpdateService.start();
    } catch (error) {
      hilog.error(0xFF00, 'ConfigAutoUpdateService',
        `配置自动更新服务启动失败 - ${JSON.stringify(error)}`);
    }
  }

  /** @description 卡片Clash核心触发事件 */
  private async CardClashCoreEvent(proxyActionType: ProxyActionType): Promise<void> {
    hilog.info(0x0000, 'EntryAbility', '%{public}s', 'CardClashCoreEvent');
    // 覆盖卡片触发的完整流程（含核心初始化、切节点等前置准备），让应用内按钮同步显示 loading
    ClashViewModel.beginVpnSwitch()
    try {
      if (proxyActionType === ProxyActionType.STOP) {
        // 停止路径无需先确保核心初始化完成，直接走 ViewModel/扩展串行停止队列
        await ClashViewModel.StopVpn()
        clearInterval(this.cardDelayTimer)
        this.cardDelayTimer = -1
        return
      }

      // START 分支
      // 若已有启动流程在途（例如应用内刚点击启动），直接并入该流程，不再并发跑 changeProxy/ensureCoreReady
      if (ClashViewModel.isVpnStarting()) {
        await ClashViewModel.StartVpn()
        return
      }
      // 若隧道已在真实运行，直接同步卡片与 UI 返回，避免重复销毁/重建 TUN
      if (await ClashViewModel.queryActualRunning()) {
        await ClashViewModel.syncProxyState('CardClashCoreEvent-already-running')
        return
      }
      // 后台初始化不依赖 UI；若由卡片完成核心初始化，打开应用时再刷新节点。
      if (!this.uiContext) {
        this.cardCoreInitialized = true
      }
      await this.ensureCoreReady();

      const proxyNodeInfo = cardManager.getSelectedProxyNode()
      hilog.info(0x0000, 'EntryAbility', '%{public}s', JSON.stringify(proxyNodeInfo))

      if (!proxyNodeInfo?.profile) {
        cardManager.pushCartProxyMode(false, '请先选中一个节点')
        return
      }
      // 之前未 await 的 changeProxy 会与 StartVpn 的 loadConfig/loadVpnOptions 并发竞争，这里必须 await
      if (proxyNodeInfo.g && proxyNodeInfo.p) {
        await ClashViewModel.changeProxy(proxyNodeInfo.profile, proxyNodeInfo.g, proxyNodeInfo.p)
      }
      const started = await ClashViewModel.StartVpn()
      if (!started) {
        cardManager.pushCartProxyMode(false, '启动失败，请重试')
      }
    } finally {
      ClashViewModel.endVpnSwitch()
      // 无论成功、失败还是提前 return，都保证下发一次带 loading:false 的真实状态，卡片绝不残留转圈
      cardManager.pushCartProxyMode(ClashViewModel.vpnStarted)
    }
  }

  /** @description 核心初始化互斥；卡片后台拉起时不依赖 WindowStage 或 Toast。 */
  private coreInitMutex: Promise<void> | undefined = undefined

  private async ensureCoreReady(): Promise<void> {
    if (this.clashCoreInitialized) {
      return
    }
    if (this.coreInitMutex) {
      await this.coreInitMutex
      return
    }
    this.coreInitMutex = (async () => {
      if (!this.clashCoreInitialized) {
        await ClashViewModel.init(this.context, this.uiContext?.getPromptAction())
        await this.ClashCoreInit()
        this.clashCoreInitialized = true
      }
    })()
    try {
      await this.coreInitMutex
    } finally {
      this.coreInitMutex = undefined
    }
  }

  async refreshState(proxyName: string) {
    // 刷新IP地址
    const remoteIp = await ClashViewModel.checkIpInfo()
    cardManager.pushCartProxyIpInfo(remoteIp);

    // 首次获取延迟
    const delay = await ClashViewModel.testDelay(proxyName)
    hilog.info(0x0000, 'EntryAbility', '延迟：%{public}d ms', delay)
    cardManager.pushCartDelay(delay)

    this.cardDelayTimer = setInterval(async () => {
      // 卡片主动刷新节点延迟
      const delay = await ClashViewModel.testDelay(proxyName)
      hilog.info(0x0000, 'EntryAbility', '延迟：%{public}d ms', delay)
      cardManager.pushCartDelay(delay)
    }, 800)
  }

  /**
   * @description 获取分享的包名信息
   * @param want want
   * @param launchMode true 热启动 false 冷启动
   * */
  private async getShareData(want: Want, launchMode: boolean = false) {
    try {
      // 获取共享数据
      const sharedData = await systemShare.getSharedData(want);
      hilog.info(0x0000, 'EntryAbility', '%{public}s', `getSharedData success: ${JSON.stringify(sharedData)}`);

      // 处理包名
      let records: systemShare.SharedRecord[] = sharedData.getRecords();
      records.forEach(async (record: systemShare.SharedRecord) => {
        switch (record.utd) {
          // 文本类型
          case utd.UniformDataType.TEXT:
            if (record.content) {
              const bundleName = UrlUtils.extractPackageName(record.content, this.uiContext?.getPromptAction()!)
              this.bundleInfo = new BundleInfo(bundleName, record.title ?? '', record.thumbnail)
            }
            break;
          // 超链接类型
          case utd.UniformDataType.HYPERLINK:
            if (record.content) {
              const bundleName = UrlUtils.extractPackageName(record.content, this.uiContext?.getPromptAction()!)
              this.bundleInfo = new BundleInfo(bundleName, record.title ?? '', record.thumbnail)
            }
            break;
          default:
            break;
        }
      })
      if (BundleInfo.isEmpty(this.bundleInfo)) {
        // 热启动 - 处理方式
        if (launchMode) {
          EventHub.sendEvent(EventKey.ShareBundle, this.bundleInfo)
        } else {
          // 冷启动 - 处理方式
          setTimeout(() => {
            EventHub.sendEvent(EventKey.ShareBundle, this.bundleInfo)
          })
        }
      }
    } catch (e) {
      hilog.error(0x0000, 'EntryAbility', 'getSharedData error: %{public}s', String((e as Error)?.message || String(e)));
    }
  }

  private async intRectWindow(windowStage: window.WindowStage) {
    // 获取应用主窗口
    let windowClass: window.Window
    try {
      windowClass = windowStage.getMainWindowSync();
    } catch (e) {
      hilog.error(0x0000, 'EntryAbility', 'getMainWindowSync failed: %{public}s', String((e as Error)?.message || String(e)))
      return
    }
    // 设置窗口全屏
    windowClass.setWindowLayoutFullScreen(true).then(() => {
      Logger.info('EntryAbility', 'Succeeded in setting the window layout to full-screen mode.');
    }).catch((err: BusinessError) => {
      Logger.error('EntryAbility', 'Failed to set the window layout to full-screen mode. Cause:' + String((err as Error)?.message || String(err)));
    });

    // 缓存window窗口对象
    AppStorage.setOrCreate('WindowClass', windowClass)
    Logger.info('EntryAbility', 'Succeeded in 保存窗口对象.');

    // 获取布局避让遮挡的区域
    this.avoidManager = new Xb_AvoidanceManager(windowClass, this.uiContext!);
    await this.avoidManager.init();
    // 注册监听器，当避让值变化时，更新UI状态
    this.avoidManager.onChangeListener(this.avoidListener);
    hilog.info(0x0000, 'EntryAbility Avoidance', 'Manager initialized and listener registered.');

    // 应用窗口初始高度和宽度
    try {
      let properties = windowClass.getWindowProperties()
      let rect = properties.windowRect
      let WindowHeight = this.uiContext?.px2vp(rect.height)
      let WindowWidth = this.uiContext?.px2vp(rect.width)
      hilog.info(0x0000, 'WindowLog', '窗口高度：%{public}d px 宽度：%{public}i px', rect.height, rect.width)
      AppStorage.setOrCreate('windowHeight', WindowHeight)
      AppStorage.setOrCreate('windowWidth', WindowWidth)
      // 监听窗口大小变化
      try {
        windowClass.on('windowSizeChange', async (data) => {
          // 动态监听设备窗口模式
          this.onWindowModeChange(windowStage, windowClass)
          Logger.info('EntryAbility', '#WindowChange Succeeded in enabling the listener for window size changes. Data: ' + JSON.stringify(data))
          WindowWidth = this.uiContext?.px2vp(data.width)!
          WindowHeight = this.uiContext?.px2vp(data.height)!
          AppStorage.setOrCreate('windowWidth', WindowWidth)
          AppStorage.setOrCreate('windowHeight', WindowHeight) // 980px 约等于 512vp
          // 动态监听高度断点
          this.onHeightBpChange(WindowHeight, WindowWidth)
        })
      } catch (exception) {
        Logger.error('EntryAbility', `#EntryAbility Failed to enable the listener for window size changes. Cause code: ${exception.code}, message: ${exception.message}`)
      }
    } catch (error) {
      Logger.error('EntryAbility', `#EntryAbility Failed to getWindowProperties. Cause code: ${error.code}, message: ${error.message}`)
    }
  }

  async onWindowModeChange(windowStage: window.WindowStage, windowClass: window.Window) {
    try {
      // 设置默认标题栏是否显示
      windowClass.setWindowDecorVisible(false)
      // 设置默认标题栏功能按钮是否显示
      windowClass.setWindowTitleButtonVisible(false, false, false)
      // 全屏时鼠标移动至顶部不显示标题栏和dock栏，平板自由多窗则是无法唤起状态栏
      windowClass.setTitleAndDockHoverShown(false, false).catch((err: Error) => {
        Logger.error('EntryAbility', `EntryAbility setTitleAndDockHoverShown 失败, message: ${err.message}`)
      })
      try {
        if (this.isFirstStart) {
          const systemLimits = windowClass.getWindowLimits()
          this.windowLimits.maxWidth = systemLimits.maxWidth
          this.windowLimits.maxHeight = systemLimits.maxHeight
          this.isFirstStart = false
        }
        Logger.info('EntryAbility', `WindowMode the window limits. FirstLimits: ${JSON.stringify(this.windowLimits)}`);
        let promise = windowClass.setWindowLimits(this.windowLimits, true);
        promise.then((data) => {
          Logger.info('EntryAbility', `WindowMode Succeeded in changing the window limits. limits: ${JSON.stringify(data)}`);
        }).catch((err: BusinessError) => {
          Logger.error('EntryAbility', `WindowMode Failed to change the window limits. Cause code: ${err.code}, message: ${err.message}`);
        });
      } catch (exception) {
        Logger.error('EntryAbility', `WindowMode Failed to change the window limits. Cause code: ${exception.code}, message: ${exception.message}`);
      }
      // 设置标题栏高度
      // windowClass.setWindowDecorHeight(50)
      hilog.info(0xFF00, "EntryAbility", 'WindowMode 当前为PC窗口模式')
      AppStorage.setOrCreate('WindowMode', true)
      this.windowMode = true
      Xb_Global.windowMode = true
    } catch (exception) {
      hilog.error(0xFF00, "EntryAbility",
        'WindowMode 当前为普通模式 Cause code: %{public}s smessage: %{public}s', exception.code, exception.message)
      AppStorage.setOrCreate('WindowMode', false)
      Xb_Global.windowMode = false
      this.windowMode = false
    }
  }

  onHeightBpChange(WindowHeight: number, WindowWidth: number) {
    let heightBp = 0
    const WindowAspectRatio = WindowHeight / WindowWidth // 重写高度断点
    if (WindowAspectRatio < 0.79) {
      heightBp = 0
      Logger.info('EntryAbility', `断点测试 heightBp: ${heightBp} 高宽比：${WindowAspectRatio}`)
    } else if (WindowAspectRatio >= 0.79 && WindowAspectRatio < 1.2) {
      heightBp = 1
      Logger.info('EntryAbility', `断点测试 heightBp: ${heightBp} 高宽比：${WindowAspectRatio}`)
    } else if (WindowAspectRatio >= 1.2) {
      heightBp = 2
      Logger.info('EntryAbility', `断点测试 heightBp: ${heightBp} 高宽比：${WindowAspectRatio}`)
    }
    AppStorage.setOrCreate('currentHeightBreakpoint', heightBp)
    Xb_Global.HeightBp = heightBp
  }
}

class Params implements rpc.Parcelable {
  marshalling(dataOut: rpc.MessageSequence): boolean {
    return true
  }

  unmarshalling(dataIn: rpc.MessageSequence): boolean {
    return true
  }
}

export function sleep(timeout: number): Promise<void> {
  return new Promise((resolve, reject) => {
    setTimeout(() => {
      resolve()
    }, timeout)
  })
}