import { BORDER_RADIUS_20 } from "../../common/entity/Constants"
import TopBuilder from "./TopBuilder"
import { AppConfig, ClashCore, UIConfig, normalizeClashCore } from '../../entryability/AppState'
import {
  MAX_MEOW_WORKER_THREADS,
  MIN_MEOW_WORKER_THREADS,
  normalizeMeowWorkerThreads,
} from 'proxy_core'
import { Xb_ToastUtil } from '../../xbcompat/Index'
import { customAnimationUtil } from "../../common/utils/Animation"
import { PageMargin } from "../../common/breakpoint/BreakPoint"
import ClashViewModel from "../../entryability/ClashViewModel"
import { cardManager } from "../../common/utils/CardManageUtil"

@Component
struct Kernel {
  @Consume('NavSettingsPathStack') SettingsPageInfos: NavPathStack
  @Consume('icon_emphasize') icon_emphasize: ResourceColor
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig()
  @StorageLink ('currentHeightBreakpoint') heightBp: HeightBreakpoint = 0
  @StorageLink ('currentWidthBreakpoint') widthBp: WidthBreakpoint = 1
  @StorageLink('appConfig') appConfig: AppConfig = new AppConfig()
  @State switching: boolean = false
  @State workerInput: string = '4'

  aboutToAppear(): void {
    this.appConfig.clashCore = normalizeClashCore(this.appConfig.clashCore)
    this.appConfig.meowWorkerThreads = normalizeMeowWorkerThreads(this.appConfig.meowWorkerThreads)
    this.workerInput = this.appConfig.meowWorkerThreads.toString()
  }

  private saveWorkerThreads(): void {
    const input = this.workerInput.trim()
    const value = Number(input)
    if (input.length === 0 || !Number.isInteger(value) ||
      value < MIN_MEOW_WORKER_THREADS || value > MAX_MEOW_WORKER_THREADS) {
      Xb_ToastUtil.showToast({ message: $r('app.string.worker_threads_invalid'), duration: 2000 })
      this.workerInput = normalizeMeowWorkerThreads(this.appConfig.meowWorkerThreads).toString()
      return
    }
    this.appConfig.meowWorkerThreads = value
    AppStorage.setOrCreate('appConfig', this.appConfig)
    cardManager.setAppConfig(this.appConfig)
    this.workerInput = value.toString()
    Xb_ToastUtil.showToast({ message: $r('app.string.restart_vpn_tips'), duration: 2000 })
  }

  @Builder
  workerThreadsRow() {
    Column({ space: 12 }) {
      Column({ space: 4 }) {
        Text($r('app.string.worker_threads'))
          .fontWeight(FontWeight.Bold)
          .fontSize(16)
        Text($r('app.string.worker_threads_subtitle'))
          .fontColor($r('sys.color.font_secondary'))
          .fontSize(14)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      Row({ space: 12 }) {
        TextInput({ text: this.workerInput, placeholder: '1-16' })
          .type(InputType.Number)
          .maxLength(2)
          .layoutWeight(1)
          .height(40)
          .backgroundColor($r('app.color.background'))
          .onChange((value: string) => {
            this.workerInput = value
          })
          .onSubmit(() => {
            this.saveWorkerThreads()
          })
        Button($r('app.string.Save'))
          .height(40)
          .backgroundColor(this.icon_emphasize)
          .fontColor(Color.White)
          .onClick(() => {
            this.saveWorkerThreads()
          })
      }
      .width('100%')
    }
    .width('100%')
    .padding(12)
    .backgroundColor($r('app.color.container_background'))
    .borderRadius(BORDER_RADIUS_20)
  }

  private async selectCore(core: ClashCore): Promise<void> {
    const next = normalizeClashCore(core)
    if (this.switching || this.appConfig.clashCore === next) {
      return
    }
    this.switching = true
    this.appConfig.clashCore = next
    AppStorage.setOrCreate("appConfig", this.appConfig)
    cardManager.setAppConfig(this.appConfig)
    try {
      const started = await ClashViewModel.ChangeCore(next)
      if (started) {
        await ClashViewModel.loadConfig(true, 'Kernel-selectCore')
      }
    } finally {
      this.switching = false
    }
  }

  @Builder
  kernelRow(title: string, subtitle: ResourceStr, image: ResourceStr, core: ClashCore, group: string) {
    Flex({
      direction: FlexDirection.Row,
      justifyContent: FlexAlign.Center,
      alignItems: ItemAlign.Center
    }) {
      Image(image)
        .width(48)
        .height(48)
        .borderRadius(15)
        .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
      Column() {
        Text(title)
          .fontWeight(FontWeight.Bold)
          .fontSize(16)
        Text(subtitle)
          .fontWeight(FontWeight.Normal)
          .maxLines(2)
          .margin({ top: 2 })
          .fontSize(14)
      }
      .margin({ left: 12 })
      .constraintSize({maxWidth: '80%'})
      .alignItems(HorizontalAlign.Start)
      .justifyContent(FlexAlign.Center)
      .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
      Blank()
      Checkbox({ name: group, group: 'kernel' })
        .selectedColor(this.icon_emphasize)
        .select(normalizeClashCore(this.appConfig.clashCore) === core)
        .hitTestBehavior(HitTestMode.None)
    }
    .constraintSize({minHeight: 48, maxHeight: 72})
    .width('100%')
    .padding(12)
    .backgroundColor($r('app.color.container_background'))
    .borderRadius(BORDER_RADIUS_20)
    .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
    .onClick(() => {
      this.selectCore(core)
    })
  }

  build() {
    NavDestination() {
      TopBuilder({
        title: $r('app.string.kernel'),
        pathStack: this.SettingsPageInfos
      })
      Column({space:10}) {
        this.kernelRow('meow-rs', $r('app.string.meow_kernel'), $rawfile('kl.png'), ClashCore.MeowRs, 'kernel1')
        this.workerThreadsRow()
      }.alignItems(HorizontalAlign.Start)
      .padding({ left: PageMargin(this.widthBp, this.heightBp), right: PageMargin(this.widthBp, this.heightBp) })
    }
    .width('100%')
    .height('100%')
    .hideTitleBar(true)
    .backgroundColor($r('app.color.background'))
    .onBackPressed(() => {
      this.SettingsPageInfos.clear();
      return true;
    })
  }
}
export default Kernel
