import { BreakpointState } from "../../common/breakpoint/breakpointsystem"
import { BIND_SHEET_TITLE_CONTAINER_HEIGHT, BORDER_RADIUS_20, CONTENT_END_OFFSET_150,
  TAB_CONTENT_TITLE_HEIGHT } from "../../common/entity/Constants"
import { AppConfig, UIConfig } from "../../entryability/AppState"
import { convertTime, timestampToDateTime } from "../../common/utils/TimeConvertUtil"
import { Nothing } from "../Common/Common"
import { MoreTop } from "./MoreTopBuilder"
import { curves, LengthMetrics } from "@kit.ArkUI"
import ClashViewModel from "../../entryability/ClashViewModel"
import { ConnectionInfo, Metadata } from "proxy_core"
import { customAnimationUtil } from "../../common/utils/Animation"
import { ConnectItemDataSource } from "../../common/datasources/ConnectData"
import { hilog } from "@kit.PerformanceAnalysisKit"
import { NeedClearMoreStack, PageMargin } from "../../common/breakpoint/BreakPoint"


export function  getRequestText(metadata: Metadata ) {
  let text = `${metadata.network}://`;
  const ips = [
    metadata.host,
    metadata.destinationIP,
  ].filter((ip: string) => ip && ip !== "");
  text += ips.join("/");
  text += `:${metadata.destinationPort}`;
  return text;
}
export function getSourceText( connection: ConnectionInfo) {
  const  metadata = connection.metadata;
  if (metadata.process != "") {
    return connection.start;
  }
  return `${connection.start}`;
}
export function  getTheSourceText( connection: ConnectionInfo) {
  const  metadata = connection.metadata;
  if (metadata.process != "") {
    return connection.start;
  }
  return `${metadata.process}`;
}

@Builder
export function ConnectBuilder(name: string, param: Object){
  Connect()
}

@Component
struct Connect {
  // page内顶部标题偏移量
  @Consume curYOffset: number
  // 是否进入二级界面
  @Consume isSecondary: boolean
  @State intervalId: number = 0
  @StorageLink('NavPathStack') pageInfos: NavPathStack = new NavPathStack()
  // 状态栏高度
  @StorageProp('topRectHeight') topRectHeight: number = 0
  // 宽度断点
  @StorageLink ('currentWidthBreakpoint') widthBp: WidthBreakpoint = 1
  // 高度断点
  @StorageLink ('currentHeightBreakpoint') heightBp: HeightBreakpoint = 0
  // 数据
  @State private connectListData: ConnectItemDataSource = new ConnectItemDataSource()
  /* 是否开启 `Index` 页面的前景模糊 */
  @Consume('isEnableIndexForegroundBlur') isEnableIndexForegroundBlur: boolean
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig()
  @StorageLink('appConfig') appConfig: AppConfig = new AppConfig()
  // 一级图标色，黑色
  @State icon_primary: ResourceColor = $r('sys.color.icon_primary')
  @Consume needSearch: boolean
  @Consume @Watch('ConnectList') isSearching: boolean
  @Consume @Watch('searchConnect') searchText: string

  async aboutToAppear(): Promise<void> {
    this.connectListData.empty()
    if (this.appConfig.enableConnect) {
      this.getConnections()
    } else {
      console.log("getConnections 未启用" )
    }
    this.restartPolling()
  }

  aboutToDisappear(): void {
    this.stopPolling()
    this.connectListData.empty()
  }

  private stopPolling(): void {
    if (this.intervalId !== 0) {
      clearInterval(this.intervalId)
      this.intervalId = 0
    }
  }

  /** 所有恢复轮询入口统一走这里：先 clear 再 set，杜绝多路 setInterval 并跑 */
  private restartPolling(): void {
    this.stopPolling()
    if (this.appConfig.enableConnect && !this.isSearching) {
      this.intervalId = setInterval(() => {
        this.getConnections()
      }, 9000)
    }
  }

  ConnectList() {
    if (this.isSearching) {
      // 暂停计时任务
      this.stopPolling()
    } else {
      // 如果不在搜索，还原请求列表并恢复计时任务
      this.connectListData.restoreData()
      this.restartPolling()
    }
  }

  // 请求搜索
  searchConnect(keyword: string) {
    keyword = this.searchText
    if (keyword !== '') {
      // 搜索
      this.connectListData.searchData(keyword)
    } else {
      // 空文本还原请求列表并恢复计时任务
      this.connectListData.restoreData()
      this.restartPolling()
    }
  }

  private fetchInFlight: boolean = false

  async getConnections() {
    if (this.fetchInFlight) {
      return
    }
    this.fetchInFlight = true
    try {
      const result = (await ClashViewModel.getConnections()) ?? []
      // 合并后去重（去掉全量 JSON.stringify 打印，避免每 9s 制造大字符串与日志洪峰）
      const merged = [...result, ...this.connectListData.getTotslData()]
      const uniqueMap = new Map<string, ConnectionInfo>()
      merged.forEach(item => {
        uniqueMap.set(`${item.id}${item.start}`, item)
      })

      // 转换为数组并按时间排序，且与内核一样最多保留 1000 条，淘汰内核已丢弃的旧记录
      const sorted = Array.from(uniqueMap.values()).sort((a, b) => {
        return new Date(b.start).getTime() - new Date(a.start).getTime()
      })
      const capped = sorted.length > 1000 ? sorted.slice(0, 1000) : sorted
      this.connectListData.pushData(capped)
    } catch (e) {
      console.warn(`getConnections failed: ${(e as Error)?.message ?? String(e)}`)
    } finally {
      this.fetchInFlight = false
    }
  }

  async getPackageIcon(connection: ConnectionInfo)  {
    return connection.metadata.process;
  }


  build() {
    NavDestination() {
      Stack() {
          MoreTop({
            title: $r('app.string.Connect'),
            icon1: this.appConfig.enableConnect ? $r('sys.symbol.clean_fill') : undefined,
            icon2: !this.appConfig.enableConnect ? $r('sys.symbol.checkmark_circle') : $r('sys.symbol.checkmark_circle_fill'),
            onClick1: () => {
              this.connectListData.clear()
              ClashViewModel.clearConnections()
            },
            onClick2: () => {
              this.getUIContext().animateTo({ duration: this.uiConfig.animationSpeed, curve: Curve.Linear }, () => {
                this.appConfig.enableConnect = !this.appConfig.enableConnect
                // this.needSearch = this.appConfig.enableConnect
                if (!this.appConfig.enableConnect) {
                  this.stopPolling()
                  this.connectListData.clear()
                } else {
                  this.getConnections()
                  this.restartPolling()
                }
              })
            }
          })

        Column() {
          Blank().height(TAB_CONTENT_TITLE_HEIGHT + (this.widthBp < 2 ? this.topRectHeight : 0) + 6)
          // 页面
          if (!this.appConfig.enableConnect) {
            Nothing({
              name: $r('app.string.Connect'),
              isNotEnabled: true
            })
          } else if (this.connectListData.totalCount() === 0) {
            Nothing({ name: $r('app.string.Connect') })
          } else {
            Scroll() {
              List({ space: 10 }) {
                LazyForEach(this.connectListData, (item: ConnectionInfo, index: number) => {
                  ListItem() {
                    Row() {
                      // 文本显示区
                      Column() {
                        Text(getRequestText(item.metadata))
                          .fontWeight(FontWeight.Bold)
                          .margin({ bottom: 2 })
                          .fontSize(17)
                        Flex({
                          alignContent: FlexAlign.Start,
                          direction: FlexDirection.Row,
                          wrap: FlexWrap.Wrap,
                          space: { main: LengthMetrics.vp(2), cross: LengthMetrics.vp(2) }
                        }) {
                          ForEach(item.chains, (c: string) => {
                            Text(c)
                              .smallText()
                          })
                          Text(getTheSourceText(item).toString())
                            .smallText()
                          Text('·')
                            .smallText()
                          Text(timestampToDateTime(getSourceText(item)))
                            .smallText()
                        }
                      }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)

                      Blank()
                      Button({ type: ButtonType.Circle, stateEffect: true }) {
                        SymbolGlyph($r('sys.symbol.nosign'))
                          .fontSize(24)
                          .fontColor([this.icon_primary])
                      }
                      .width(40)
                      .height(40)
                      .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
                      .backgroundColor($r('app.color.settings_container_background'))
                      .onClick(() => {
                        this.connectListData.notifyDataDelete(index)
                        ClashViewModel.closeConnection(item.id)
                      })
                    }
                    .width('100%')
                    .padding(12)
                    .justifyContent(FlexAlign.Center)
                    .width('100%')
                    .backgroundColor($r('app.color.container_background'))
                    .borderRadius(BORDER_RADIUS_20)
                  }.width('100%')
                  .transition(customAnimationUtil.isScaleTranFast(index, this.uiConfig))
                })
              }.width('100%')
              .height('100%')
              .cachedCount(5, true)
              .padding({ right: PageMargin(this.widthBp, this.heightBp), left: PageMargin(this.widthBp, this.heightBp) })
              .contentEndOffset(CONTENT_END_OFFSET_150)
              .chainAnimation(true)
              .nestedScroll({
                scrollForward: NestedScrollMode.PARENT_FIRST,
                scrollBackward: NestedScrollMode.SELF_FIRST
              })
            }
            .edgeEffect(this.uiConfig.isAnimation ? EdgeEffect.Spring : null)//,{alwaysEnabled:true})
            .onDidScroll((xOffset: number, yOffset: number): void => {
              // 累计计算当前父组件滚动在Y轴方向的偏移量
              if (this.uiConfig.isAnimation){
                this.curYOffset += yOffset
              }
              // console.debug("yOffset" + this.curYOffset);
            })
          }
        }
      }
      .width('100%')
      .height('100%')

    }
    .hideTitleBar(true)
    .backgroundColor($r('app.color.background'))
    .onShown(() => {
      // 初始化搜索按钮
      // this.needSearch = this.appConfig.enableConnect
      this.needSearch = false
    })
    .onWillHide(() => {
      this.needSearch = false
      this.isSearching = false
    })
    .onBackPressed(() => {
      if(this.isSearching) {
        this.isSearching = false
        this.searchText = ''
        return true
      }
      if (NeedClearMoreStack(this.widthBp, this.heightBp)) {
        this.pageInfos.clear()
        this.isSecondary = false
        return false
      } else {
      //  this.isSecondary = false
        return false
      }
    })
  }
}
export default Connect

@Extend(Text)
function smallText() {
  .textOverflow({ overflow: TextOverflow.Ellipsis })
  .fontWeight(FontWeight.Normal)
  .fontSize(15)
  .maxLines(1)
}