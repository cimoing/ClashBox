import { common } from "@kit.AbilityKit";
import { hiAppEvent } from "@kit.PerformanceAnalysisKit";

@ObservedV2
export class CrashUtils{
    context: common.UIAbilityContext | undefined
    @Trace hasCrash: boolean = false;
    nav?: NavPathStack
    init(context: common.UIAbilityContext){
      this.context = context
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
            // 忽略空指针SIGSEGV（signo=11且address全0，如0x000000000000000000）
            let signal:object = appEventGroups[0].appEventInfos[0].params['exception']["signal"]
            if(signal && signal["signo"] == 11){
              let addr = signal["address"] as string
              // 去掉0x前缀后检查是否全0（匹配任意长度的空指针地址）
              if(addr.startsWith("0x") && /^0+$/.test(addr.substring(2))){
                return;
              }
            }
            this.hasCrash = true;
            this.toCrashPage()
            AppStorage.setOrCreate('crashEvent', appEventGroups)
          }
        })
      } catch (error) {
        console.error(`hiAppEvent.addWatcher failed: ${String((error as Error)?.message || String(error))}`)
      }
    }

  initPathStack(nav: NavPathStack){
    this.nav = nav
    this.toCrashPage()
  }
  private toCrashPage(){
      if(this.nav && this.hasCrash){
        this.nav.pushPath({name:"XbCrashPage"}, {launchMode:LaunchMode.MOVE_TO_TOP_SINGLETON})
      }
  }
}
export const crashUtils = new CrashUtils()