/*
 * More列表页
 * 2024.12.04
 *
 */
import { BreakpointState } from '../common/breakpoint/breakpointsystem'
import { BIND_SHEET_CONTAINER_HEIGHT, BIND_SHEET_RADIUS,
  ConfigItemData,
  CONTENT_END_OFFSET_150, ListMoreData, moreData,
  TAB_CONTENT_TITLE_FONT_SIZE,
  TAB_CONTENT_TITLE_HEIGHT } from '../common/entity/Constants';
import { hilog } from '@kit.PerformanceAnalysisKit';
import Log, { LogDetails } from '../components/More/Log';
import Resources from '../components/More/Resources';
import RequestPage from '../components/More/Request';
import Connect from '../components/More/Connect';
import Overwrite from '../components/More/Overwrite/Overwrite';
import Diversion from '../components/More/Diversion';
import Settings from '../components/Settings/Settings';
import Basic from '../components/More/Overwrite/Basic';
import DNS from '../components/More/Overwrite/DNS';
import Network, { NetworkCompatible, NetworkRouterAddress } from '../components/More/Overwrite/Network';
import { skipRowList } from '../components/Common/Common';
import { AppConfig, UIConfig } from '../entryability/AppState';
import { ArrayConfigEditor } from '../components/More/Overwrite/EditArrayConfig';
import { customAnimationUtil } from '../common/utils/Animation';
import { ListItemMarginValue, MoreNavMode, NeedClearMoreStack, TabBarVertical } from '../common/breakpoint/BreakPoint';
import { AccessControl } from '../components/More/AccessControl/AccessControl';
import { EventKey, EventHub } from '../common/EventHub';

const componentName: string = 'MorePage'

@Entry
@Component
struct MorePage {

  /* 是否开启 `Index` 页面的前景模糊 */
  @Consume('isEnableIndexForegroundBlur') isEnableIndexForegroundBlur: boolean
  @Consume isSmallSquareScreen: boolean
  // 平板横屏判断变量
  @Consume istabletLandscape: boolean
  // 是否进入二级界面
  @Consume isSecondary: boolean
  // 列表是否滚动
  @Consume isRolling: boolean

  /* 当前设备`height`是否符合(320vp< height <= 500vp) */
  @StorageLink ('isLandscapePhone') isLandscapePhone: boolean = false
  // 窗口模式
  @StorageProp('WindowMode') windowMode: boolean = false
  // 设置页显示变量
  @State isShowSettings: boolean = false

  //一级图标色，黑色
  @State icon_primary: ResourceColor = $r('sys.color.icon_primary')
  // 主题色
  @Consume('icon_emphasize') icon_emphasize: ResourceColor

  // 高度断点
  @StorageLink ('currentHeightBreakpoint') heightBp: HeightBreakpoint = 0
  // 宽度断点
  @StorageLink ('currentWidthBreakpoint') widthBp: WidthBreakpoint = 1
  @Consume curOffsetRemain: number
  // 更多页一级页面顶部标题偏移量
  @Consume curYOffsetMore: number
  // PX外屏隐藏top和tab偏移
  @Consume heightTop: number

  // 更多页面栈
  @StorageLink('MoreNavPathStack') morePageInfos: NavPathStack = new NavPathStack()
  // 主页面栈
  @StorageLink('NavPathStack') pageInfos: NavPathStack = new NavPathStack()
  @StorageLink('appConfig') appConfig: AppConfig = new AppConfig()
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig()

  // 设置页面栈
  @Consume('NavSettingsPathStack') SettingsPageInfos: NavPathStack
  // 更多页列表数组
  @Consume moreList: moreData[]


  build() {
    Navigation(this.morePageInfos) {
      // md及以上宽度
      this.MoreContent()
    }
    .mode(MoreNavMode(this.widthBp, this.heightBp))
    .hideToolBar(true)
    .navBarWidth(330)
    .width('100%')
    .height('100%')
  }

  @Builder
  MoreContent() {
    Stack() {
      // 顶部导航栏
      Row() {
        Text($r('app.string.More'))
          .fontSize(this.curYOffsetMore < 0 ? TAB_CONTENT_TITLE_FONT_SIZE - this.curYOffsetMore / 100 : TAB_CONTENT_TITLE_FONT_SIZE)
          .fontWeight(FontWeight.Bold)
          .textAlign(TextAlign.Start)
      }
      .width('100%')
      .zIndex(1)
      .height(this.curYOffsetMore < 0 ? TAB_CONTENT_TITLE_HEIGHT - this.curYOffsetMore : TAB_CONTENT_TITLE_HEIGHT)
      .position({x: 0, y: this.isRolling && this.isSmallSquareScreen ? this.heightTop : 0})
      .backgroundColor($r('app.color.background'))
      .transition(customAnimationUtil.isSlide(0, this.uiConfig))
      .padding({ left: 9, right: 9 })

      Scroll() {
        List({ space: 10 }) {
          // ListItem() {
          //   Text(`当前stack类型：${MoreNavMode(this.widthBp, this.heightBp)}`)
          // }
          ForEach(this.moreList, (item: moreData, index: number) => {
            ListItem() {
              skipRowList({
                icons: item.icons,
                name: item.name,
                title: item.title,
                subtitle: item.subtitle,
                isPrimaryIcons: true
              })
            }.margin({ left: ListItemMarginValue(this.widthBp, this.heightBp), right: ListItemMarginValue(this.widthBp, this.heightBp) })
            .onClick(() => {
              this.handleCheck(index)
            })
            .transition(customAnimationUtil.isScaleTran(index, this.uiConfig))
          })
          // 设置行
          ListItem() {
            skipRowList({
              icons: $r('sys.symbol.gearshape'),
              title: $r('app.string.Settings'),
              isPrimaryIcons: true
            })
          }.margin({ left: ListItemMarginValue(this.widthBp, this.heightBp), right: ListItemMarginValue(this.widthBp, this.heightBp) })
          .onClick(() => {
            this.isShowSettings = true
            this.isEnableIndexForegroundBlur = true
          })
          .transition(customAnimationUtil.isScaleTran(6, this.uiConfig))
          // 设置页半模态窗口
          .bindSheet($$this.isShowSettings, this.SettingsSheet(), {
            detents: [BIND_SHEET_CONTAINER_HEIGHT, SheetSize.LARGE],
            dragBar: false,
            backgroundColor: $r('app.color.background'),
            keyboardAvoidMode: SheetKeyboardAvoidMode.RESIZE_ONLY,
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            preferType: SheetType.CENTER,
            radius: BIND_SHEET_RADIUS,
            onWillDismiss: () => {
              this.isShowSettings = false
              this.isEnableIndexForegroundBlur = false
              this.SettingsPageInfos.clear()
            },
            onWillSpringBackWhenDismiss: () => {} // 注册回调，防止反向回弹
          })

          /*  ListItem() {
              Button("appCrash 测试按钮，请勿点击").onClick(()=>{
                // 在按钮点击函数中构造一个crash场景，触发应用崩溃事件
                let result: object = JSON.parse("");
              })
            }*/

        }
        .width('100%')
        .height('100%')
        .edgeEffect(EdgeEffect.Spring)
        .borderRadius(18)
        .alignListItem(ListItemAlign.Center)
        .contentEndOffset(this.isLandscapePhone ? 10 : CONTENT_END_OFFSET_150)
        .chainAnimation(true)
        .nestedScroll({
          scrollForward: NestedScrollMode.PARENT_FIRST,
          scrollBackward: NestedScrollMode.SELF_FIRST
        })
        .onScrollStart(() => {
          hilog.info(0xFF00, "MorePagetestTag", "#onScrollStart 是否二级页面: %{public}s", this.isSecondary)
        })
      }
      .padding({top: (this.isRolling && this.isSmallSquareScreen) ? this.heightTop : TAB_CONTENT_TITLE_HEIGHT})
      .height('100%')
      .edgeEffect(this.uiConfig.isAnimation ? EdgeEffect.Spring: null)
      .onScrollFrameBegin((offset: number) => {
        this.curOffsetRemain  += offset
        if (offset > 0) {
          this.isRolling = true
        } else if (offset < 0){
          this.isRolling = false
          this.curOffsetRemain = 0
        }
        // console.info("offsetRemain:" + offset + '/' +this.curOffsetRemain);
        return { offsetRemain: offset }
      })
      .onDidScroll((xOffset: number, yOffset: number, scrollState: ScrollState): void => {
        // 累计计算当前父组件滚动在Y轴方向的偏移量
        if (this.uiConfig.isAnimation){
          this.curYOffsetMore += yOffset
        }
        // console.debug("yOffset" + this.curYOffsetMore);
      })
    }.height('100%').width('100%')
  }

  aboutToAppear() {
  }

  aboutToDisappear() {
    EventHub.off(EventKey.AddAPP)
  }

  handleCheck(index: number) {
    // 列表行点击处理
    let itemData = this.moreList[index]
    hilog.isLoggable(0xFF00, "MoretestTag", hilog.LogLevel.INFO);
    if (this.widthBp < 2) {
      // 手机及以下界面推送主页面栈
      this.pageInfos.pushPathByName(itemData.name, null, true)
    } else {
      this.morePageInfos.replacePathByName(itemData.name, null, true)
    }
    console.log(`点击跳转，pageInfos：${this.pageInfos.size()}，morePageInfos：${this.morePageInfos.size()}`)
  }

  // 通过@Builder构建设置模态展示界面
  @Builder
  SettingsSheet() {
    Column() {
      Settings()
    }
    .width('100%')
    .height('100%')
  }

}

export default MorePage


