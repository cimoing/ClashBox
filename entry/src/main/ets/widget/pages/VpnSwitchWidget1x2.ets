import ActionUtils from '../utils/ActionUtils'
import { ProxyActionType } from '../model/FormCardConstant'

const localStorage = new LocalStorage()

/**
 * @description VPN 开关卡片（1x2）
 * 仅展示圆形电源按钮 + 分流模式文本，点击切换开启/关闭
 */
@Entry(localStorage)
@Component
struct VpnSwitchWidget1x2 {
  /** @description 卡片宽度 */
  readonly fullWidthPercent: string = '100%';
  /** @description 卡片高度 */
  readonly fullHeightPercent: string = '100%';
  /** @description 卡片ID */
  @Watch('updateFormId') @LocalStorageProp('formId') formId: string = ''
  /** @description 开关状态 */
  @LocalStorageProp('proxyEnabled') proxyEnabled: boolean = false
  /** @description 主题色 */
  @LocalStorageProp('themeColor') themeColor: ResourceColor = $r('sys.color.icon_emphasize')
  @LocalStorageProp('loading') loading: boolean = false
  /** @description 分流模式：RULE/GLOBAL/DIRECT */
  @LocalStorageProp('mode') mode: string = 'RULE'

  updateFormId() {
    ActionUtils.updateCardIdAction(this, this.formId)
  }

  /** 分流模式文本 */
  private modeText(): Resource {
    switch (this.mode) {
      case 'GLOBAL':
        return $r('app.string.vpn_card_mode_global')
      case 'DIRECT':
        return $r('app.string.vpn_card_mode_direct')
      default:
        return $r('app.string.vpn_card_mode_rule')
    }
  }

  build() {
    Row({ space: 10 }) {
      // 圆形电源按钮
      Stack() {
        if (this.loading) {
          LoadingProgress()
            .width(26)
            .aspectRatio(1)
            .color(Color.White)
        } else {
          SymbolGlyph($r('sys.symbol.power'))
            .fontColor([Color.White])
            .fontSize(20)
            .symbolEffect(new ReplaceSymbolEffect(EffectScope.WHOLE), true)
        }
      }
      .width(44)
      .aspectRatio(1)
      .borderRadius(22)
      .backgroundColor(this.loading ? $r('sys.color.ohos_id_color_tertiary') :
      (this.proxyEnabled ? this.themeColor : $r('sys.color.ohos_id_color_tertiary')))
      .shadow(this.proxyEnabled ? { radius: 10, color: this.themeColor, offsetY: 4 } :
      { radius: 0, color: Color.Transparent, offsetY: 0 })

      // 分流模式文本
      Text(this.modeText())
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .padding(10)
    .width(this.fullWidthPercent)
    .height(this.fullHeightPercent)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.switchVpn()
    })
  }

  private switchVpn() {
    if (this.loading) {
      // 卡片沙箱不支持 setTimeout，由应用侧 CardManager 超时定时器与操作完成回调自动清除 loading。
      // 转圈期间再次点击仅清除本地转圈展示，不重复发送启停消息（若后台操作完成仍会以真实状态推送覆盖）。
      this.loading = false
      return
    }
    ActionUtils.SwitchProxyAction(this, this.proxyEnabled ? ProxyActionType.STOP : ProxyActionType.START,
      this.formId)
    this.loading = true
  }
}
