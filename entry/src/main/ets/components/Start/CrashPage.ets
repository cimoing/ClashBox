import { hiAppEvent } from '@kit.PerformanceAnalysisKit';
import {  window } from '@kit.ArkUI';
import { bundleManager, common } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { systemShare } from '@kit.ShareKit'
import { uniformTypeDescriptor as utd } from '@kit.ArkData'
import { fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { customAnimationUtil } from '../../common/utils/Animation';
import { UIConfig } from '../../entryability/AppState';
import { AppContext } from '../../common/utils/AppContext';
import { Xb_HandleMail } from '../../xbcompat/Index';
import {
  crashExceptionMessage,
  crashExceptionName,
  crashStackText,
  crashTypeText,
  formatCrashEvent,
  storedCrashLogText
} from '../../common/utils/CrashLogUtil';

@Component
export struct CrashPage {
  eventGroup?: hiAppEvent.AppEventGroup = undefined
  eventInfoList: Array<hiAppEvent.AppEventInfo> = this.eventGroup?.appEventInfos ?? []
  /* 是否开启 `Index` 页面的前景模糊 */
  @Consume('isEnableIndexForegroundBlur') isEnableIndexForegroundBlur: boolean
  windowClass = window.getLastWindow(AppContext.get())
  @State topSafeHeight: number = 0;
  @State bottomSafeHeight: number = 0;

  aboutToAppear(): void {
    this.isEnableIndexForegroundBlur = true
    const crashData: Array<hiAppEvent.AppEventGroup> | undefined =
      AppStorage.get<Array<hiAppEvent.AppEventGroup>>('crashEvent')
    if (crashData && Array.isArray(crashData) && crashData.length > 0) {
      // eventGroup赋值为第一个数据
      this.eventGroup = crashData[0]
    }
  }

  build() {
    Column() {
      Swiper() {
        ForEach(this.eventGroup?.appEventInfos, (eventInfo: hiAppEvent.AppEventInfo) => {
          SwiperPage({
            eventInfo: eventInfo
          })
        })
      }
      .indicator(false)
      .loop(false)
    }.padding({top:AppStorage.get('topSafeHeight') as number,bottom:AppStorage.get('bottomSafeHeight') as number })
    .backgroundColor($r('app.color.app_start_window_background'))
  }
}

@Component
export struct SwiperPage {
  @Prop eventInfo: hiAppEvent.AppEventInfo
  //
  @State deviceType: string = ''
  @State marketName: string = ''
  @State displayVersion: string = ''
  @State osFullName: string = ''
  @State abiList: string = ''
  @State ODID: string = ''
  @State sdkApiVersion: string = ''
  //
  @State version: string = ''
  @State versionCode: string = ''
  @State releaseType: string = ''
  @State appProvisionType: string = ''
  @State show: boolean = false

  @State shareLogContent: string = ''
  /* 主题色 */
  @Consume('icon_emphasize') icon_emphasize: ResourceColor
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig()

  @Builder
  ShareButton(text: ResourceStr, isMail: boolean, onCheck: () => void ) {
    Button(text, { type: ButtonType.Capsule, stateEffect: true })
      .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
      .backgroundColor(this.icon_emphasize)
      .id(isMail ? '' : 'shareLog')
      .padding(4)
      .width(120)
      .onClick(() => {
        onCheck()
      })
  }

  build() {
    Stack(){
      List({space: 15}) {
        ListItem(){
          Column({space: 2}){
            Text($r('app.string.crash_title'))
              .fontSize(23)
              .fontWeight(FontWeight.Bold)
            Text($r('app.string.crash_subtitle'))
              .opacity(0.8)
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
          }.alignItems(HorizontalAlign.Start).padding({top: 10,left: 5,right: 5})
        }

        ListItem() {
          Row({space: 10}) {
            // 邮件反馈
            this.ShareButton($r('app.string.email_feedback'), true, () => {
              Xb_HandleMail('xfz347@gmail.com', '反馈', this.shareLogContent)
            })
            // 导出分享
            this.ShareButton($r('app.string.export_share'), false, () => {
              shareLog(this.shareLogContent)
            })
          }
        }

        ListItem(){
          Column({space:5}){
            Item({ type: '设备型号', message: this.marketName })
            Item({ type: '系统版本', message: this.displayVersion })
            Item({ type: '内部版本', message: this.osFullName })
            Item({ type: '应用版本', message: `${this.eventInfo.params['bundle_version'] ?? ''}` })
            Item({ type: '进程名', message: `${this.eventInfo.params['process_name'] ?? ''}` })
            Item({ type: '进程ID', message: `${this.eventInfo.params['pid'] ?? ''}` })
          }
        }.listItemStyles()

        ListItem(){
          Column({space: 5}){
            Item({ type: '崩溃类型', message: crashTypeText(this.eventInfo) })
            Item({ type: '错误名称', message: crashExceptionName(this.eventInfo) })
            Item({ type: '错误信息', message: crashExceptionMessage(this.eventInfo) })
          }
        }.listItemStyles()

        ListItem(){
          Column({space: 5}){
            Item({ type: '详细信息' })
            Item1({ message: crashStackText(this.eventInfo) })
          }
        }.listItemStyles()

        ListItem(){
          Column({space: 5}){
            Text($r('app.string.show_full_log'))
              .size({width:'100%'})
              .textAlign(TextAlign.Start)
              .visibility(this.show?Visibility.None:Visibility.Visible)
              .animation({duration: 300, curve: Curve.Ease})
            Text(this.fullLogText())
              .size({width:'100%'})
              .textAlign(TextAlign.Start)
              .copyOption(CopyOptions.LocalDevice)
              .visibility(this.show?Visibility.Visible:Visibility.None)
              .animation({duration: 300,curve: Curve.Ease})
          }
          .onClick(()=>{
              this.show = !this.show
          })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: this.show ? 1 : 0.95 })
        }.listItemStyles()

      }.clip(true)
      .borderRadius(20)
      .contentEndOffset(45)
      .scrollBar(BarState.Off)
      .size({width:'90%',height:'100%'})
    }.size({width:'100%',height:'100%'})
  }


  getDeviceInfo() {
    this.deviceType = deviceInfo.deviceType
    this.marketName = deviceInfo.marketName
    this.displayVersion = deviceInfo.displayVersion
    this.osFullName = deviceInfo.osFullName
    this.abiList = deviceInfo.abiList
    this.sdkApiVersion = deviceInfo.sdkApiVersion.toString()
    this.ODID = deviceInfo.ODID
  }

  getBundleInfo() {
    bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION).then((bundleInfo) => {
      this.version = bundleInfo.versionName
      this.versionCode = bundleInfo.versionCode.toString()
      bundleInfo.minCompatibleVersionCode
      bundleInfo.targetVersion
      this.releaseType = bundleInfo.appInfo.releaseType
      this.appProvisionType = bundleInfo.appInfo.appProvisionType // debug
    }).catch((error: BusinessError) => {
      console.error("get bundleInfo failed,error is " + error)
    })
  }

  fullLogText(): string {
    const stored: string = storedCrashLogText()
    if (stored.length > 0) {
      return stored
    }
    return formatCrashEvent(this.eventInfo, true)
  }

  getLogContent() {
    this.shareLogContent = `
    设备型号: ${this.marketName}(${this.deviceType})
    系统版本: ${this.displayVersion}
    内部版本: ${this.osFullName}
    应用版本: ${this.eventInfo.params['bundle_version'] ?? ''}

    ${this.fullLogText()}`
  }

  aboutToAppear(): void {
    this.getDeviceInfo()
    this.getBundleInfo()
    this.getLogContent()
  }
}

@Component
export struct Item {
  @Prop type: string
  @Prop message: string

  build() {
    Row() {
      Text(`${this.type}: `)
      Text(this.message).opacity(0.8)
        .layoutWeight(1).copyOption(CopyOptions.LocalDevice)
    }
  }
}

@Component
export struct Item1 {
  @Prop message: string

  build() {
    Row() {
      Text(this.message)
        .layoutWeight(1)
        .fontColor(Color.Red)
        .copyOption(CopyOptions.LocalDevice)
    }
  }
}

@Extend(ListItem)
function listItemStyles() {
  .borderRadius(20)
  .padding({ right: 15, left: 15, top: 10, bottom: 10 })
  .backgroundColor($r('app.color.FavoriteProxyDivider'))
}


/**
 * 导出分享日志
 */
function shareLog(content: string) {
  try {
    // 详细崩溃日志可能超过分享 IPC 上限，改为写文件后按 URI 分享
    const appContext = AppContext.get()
    const filePath = appContext.filesDir + '/crash/share_crash_log.txt'
    const crashDir = appContext.filesDir + '/crash'
    if (!fs.accessSync(crashDir, fs.AccessModeType.EXIST)) {
      fs.mkdirSync(crashDir)
    }
    const file = fs.openSync(filePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
    fs.writeSync(file.fd, content)
    fs.closeSync(file.fd)
    const uri = fileUri.getUriFromPath(filePath)
    const utdTypeId = utd.getUniformDataTypeByFilenameExtension('.txt', utd.UniformDataType.FILE)
    const shareData = new systemShare.SharedData({
      utd: utdTypeId,
      title: '崩溃日志',
      uri: uri,
      description: '崩溃日志'
    })
    const shareController = new systemShare.ShareController(shareData)
    shareController.show(appContext, {
      anchor: 'shareLog',
      previewMode: systemShare.SharePreviewMode.DETAIL,
      selectionMode: systemShare.SelectionMode.SINGLE,
    })
    shareController.on('dismiss', () => {
    })
  } catch {
    try {
      AppContext.tryGetUIContext()?.getPromptAction().showToast({ message: '当前设备不支持分享' })
    } catch (e) {
      console.error(`showToast failed: ${String((e as Error)?.message || String(e))}`)
    }
  }
}