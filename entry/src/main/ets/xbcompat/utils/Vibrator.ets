/**
* 传感器：震动器的使用工具类
  *    前提条件：`module.json5中`声明权限使用`ohos.permission.VIBRATE`
  *    使用方法：
*      0. import { customSound } from "../../utils/SoundPoolUtil"
*      1. customSound.playAudioForSoundPool()
  *
  * @author Enlin
  */
import { vibrator } from '@kit.SensorServiceKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'


const componentName: string = 'VibratorUtil'
@ObservedV2
class VibratorUtil{

  /** 完整震动反馈开关（由应用层同步，true 时所有交互点均震动） */
  public fullVibrateEnabled: boolean = false

  /** 声音反馈回调（由应用层注入，震动触发时同步播放短时音频） */
  public soundTrigger: (() => void) | null = null

  /**
   * 当前设备是否可用传感器能力（暂时不用此方法）
   * @returns
   */
  public isAvailable(){
    // hilog.error(0x6100, componentName, `ERROR: #isAvailable#canIUse('SystemCapability.Sensors.MiscDevice') result is ${canIUse('SystemCapability.Sensors.MiscDevice')}`)
    return canIUse('SystemCapability.Sensors.MiscDevice')
  }

  /**
   * 触发预设震动：调整计时器时的振动效果 `haptic.clock.timer`
   */
  public vibratorTriggerOfHapticClockTimer(){

    // 查询是否支持预设`haptic.clock.timer`
    try {
      if (!vibrator.isSupportEffectSync(vibrator.EffectId.EFFECT_CLOCK_TIMER)) {
        hilog.info(0x6100, componentName,
          `#hapticClockTimerTrigger#isSupportEffectSync('${vibrator.EffectId.EFFECT_CLOCK_TIMER}')结果为false`)
        return
      }
      // 触发马达振动
      // ★ startVibration 返回 Promise, 必须补 .catch(): 若 reject(如权限缺失/设备不支持)
      // 且未处理会形成 unhandled promise rejection, ArkTS 控制台表现为 undefined is not callable
      // (无功能影响, 但每次卡片启动/关闭触发震动时必现)
      vibrator.startVibration(
        {
          type: 'preset',
          effectId: vibrator.EffectId.EFFECT_CLOCK_TIMER,
          count: 1,
          // intensity: 50
        },
        {
          // id: 0,
          usage: 'physicalFeedback'
        }
      ).catch((error: BusinessError) => {
        hilog.error(0x6100, componentName, `ERROR: #hapticClockTimerTrigger#startVibration() reject: code: ${error.code}, message: ${error.message}`)
      })
    } catch (error) {
      let e: BusinessError = error as BusinessError
      hilog.error(0x6100, componentName, `ERROR: #hapticClockTimerTrigger#startVibration(): code: ${e.code}, message: ${e.message}`)
    }
    // 声音反馈：随震动场景同步触发（由应用层注入回调并自行判断开关）
    this.soundTrigger?.()
  }

  /**
   * 完整震动反馈：仅在 fullVibrateEnabled 开启时触发，用于覆盖所有可点击/选择等交互点
   */
  public vibratorTriggerIfFullVibrate(){
    if (!this.fullVibrateEnabled) {
      return
    }
    this.vibratorTriggerOfHapticClockTimer()
  }

}


export const customVibrator = new VibratorUtil()