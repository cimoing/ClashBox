import { BORDER_RADIUS_20 } from "../../common/entity/Constants"
import TopBuilder from "./TopBuilder"
import { AppConfig, ClashCore, UIConfig } from '../../entryability/AppState'
import { customAnimationUtil } from "../../common/utils/Animation"
import { PageMargin } from "../../common/breakpoint/BreakPoint"

@Component
struct Kernel {
  @Consume('NavSettingsPathStack') SettingsPageInfos: NavPathStack
  @Consume('icon_emphasize') icon_emphasize: ResourceColor
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig()
  @StorageLink ('currentHeightBreakpoint') heightBp: HeightBreakpoint = 0
  @StorageLink ('currentWidthBreakpoint') widthBp: WidthBreakpoint = 1
  @StorageLink('appConfig') appConfig: AppConfig = new AppConfig()

  aboutToAppear(): void {
    this.appConfig.clashCore = ClashCore.mihomo
  }

  build() {
    NavDestination() {
      TopBuilder({
        title: $r('app.string.kernel'),
        pathStack: this.SettingsPageInfos
      })
      Column({space:10}) {
        Column({space:8}){
          Flex({
            direction: FlexDirection.Row,
            justifyContent: FlexAlign.Center,
            alignItems: ItemAlign.Center
          }) {
            Image($rawfile('mihomo.png'))
              .width(48)
              .height(48)
              .borderRadius(15)
              .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
              .transition(customAnimationUtil.isScaleTranIcon(10,this.uiConfig))
            Column() {
              Text('mihomo')
                .fontWeight(FontWeight.Bold)
                .fontSize(16)
              Text($r('app.string.new_kernel'))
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
            Checkbox({ name: 'kernel0', group: 'mihomo' })
              .selectedColor(this.icon_emphasize)
              .select(true)
              .hitTestBehavior(HitTestMode.None)
          }
          .constraintSize({minHeight: 48, maxHeight: 72})
          .width('100%')
        }.padding(12)
        .width('100%')
        .backgroundColor($r('app.color.container_background'))
        .borderRadius(BORDER_RADIUS_20)
        .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))

        Text($r('app.string.switch_core_prompt'))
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
