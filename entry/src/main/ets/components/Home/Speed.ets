import { CardTitle } from './CardTitleBuilder';
import { AppFlowingState } from '../../entryability/AppState';
import { HomeCardPadding, HomeCardProxyFontSize } from '../../common/breakpoint/BreakPoint';
import { getResourceString } from '../../common/utils/ResourceStringUtil';
import { number2Time } from '../../common/utils/TimeConvertUtil';


@Component
struct Speed {
  @StorageProp("appFlowingState") appFlowingState: AppFlowingState = new AppFlowingState()
  // 高度断点
  @StorageLink('currentHeightBreakpoint') heightBp: HeightBreakpoint = 0
  // 宽度断点
  @StorageLink('currentWidthBreakpoint') widthBp: WidthBreakpoint = 1
  @Consume @Watch('syncTimer') proxyEnabled: boolean
  // 是否位于首页 Tab（切到其他 Tab 时组件被缓存但不销毁，需停止定时器）
  @Consume @Watch('syncTimer') isHomePage: boolean
  // 前台判断变量
  @StorageProp('ForwardState') @Watch('syncTimer') isForward: boolean = true
  // 代理启动持续的时间
  @Consume proxyTime: number
  @State uploadSpeed: string = '0 B'
  @State downloadSpeed: string = '0 B'
  // 定时器ID，用于清除定时器
  private timerId: number = -1

  private readonly ZERO_SPEED: string = '0 B'

  private refreshSpeed(): void {
    if (!this.proxyEnabled) {
      this.uploadSpeed = this.ZERO_SPEED
      this.downloadSpeed = this.ZERO_SPEED
      return
    }
    const last = this.appFlowingState.traffics.getLast()
    this.uploadSpeed = last?.up?.toString() ?? this.ZERO_SPEED
    this.downloadSpeed = last?.down?.toString() ?? this.ZERO_SPEED
  }

  private stopTimer(): void {
    if (this.timerId !== -1) {
      clearInterval(this.timerId)
      this.timerId = -1
    }
  }

  /** 仅在代理开启、位于首页且应用位于前台时每秒刷新实时速率 */
  syncTimer(): void {
    this.refreshSpeed()
    if (this.proxyEnabled && this.isForward && this.isHomePage) {
      if (this.timerId === -1) {
        this.timerId = setInterval(() => {
          this.refreshSpeed()
        }, 1000)
      }
    } else {
      this.stopTimer()
    }
  }

  build() {
    Column() {
      CardTitle({
        title: $r('app.string.Speed'),
        subtitle: (getResourceString($r('app.string.px_sec_screen_use_time'), this) + number2Time(Number(this.proxyTime), true))
      })

      Column({ space: 12 }) {
        // 上行实时速率
        Row({ space: 6 }) {
          Text(this.uploadSpeed)
            .fontSize(HomeCardProxyFontSize(this.widthBp, this.heightBp))
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
          SymbolGlyph($r('sys.symbol.chevron_up'))
            .fontSize(HomeCardProxyFontSize(this.widthBp, this.heightBp) + 4)
            .fontColor([$r('sys.color.font_primary')])
        }
        .justifyContent(FlexAlign.Center)

        // 下行实时速率
        Row({ space: 6 }) {
          Text(this.downloadSpeed)
            .fontSize(HomeCardProxyFontSize(this.widthBp, this.heightBp))
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
          SymbolGlyph($r('sys.symbol.chevron_down'))
            .fontSize(HomeCardProxyFontSize(this.widthBp, this.heightBp) + 4)
            .fontColor([$r('sys.color.font_primary')])
        }
        .justifyContent(FlexAlign.Center)
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
    }
    .padding(HomeCardPadding(this.widthBp, this.heightBp))
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    .id('SpeedId')
  }

  aboutToAppear() {
    this.syncTimer()
  }

  aboutToDisappear() {
    this.stopTimer()
  }
}

export default Speed
