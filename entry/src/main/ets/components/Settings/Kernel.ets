import { BORDER_RADIUS_20 } from "../../common/entity/Constants"
import TopBuilder from "./TopBuilder"
import { AppConfig, ClashCore, UIConfig, clashCoreLabel, normalizeClashCore } from '../../entryability/AppState'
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

  aboutToAppear(): void {
    this.appConfig.clashCore = normalizeClashCore(this.appConfig.clashCore)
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
        this.kernelRow('mihomo', $r('app.string.new_kernel'), $rawfile('mihomo.png'), ClashCore.mihomo, 'kernel0')
        this.kernelRow('meow-rs', $r('app.string.meow_kernel'), $rawfile('kl.png'), ClashCore.MeowRs, 'kernel1')

        Text($r('app.string.switch_core_prompt', clashCoreLabel(this.appConfig.clashCore)))
          .fontWeight(FontWeight.Normal)
          .fontSize(15)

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
