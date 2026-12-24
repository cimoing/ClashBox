import { promptAction } from "@kit.ArkUI"
import { AsyncCallback } from "@kit.BasicServicesKit"
import { BusinessError } from "@kit.BasicServicesKit";
import { common, Want } from "@kit.AbilityKit";

class ToastUtils {
  UIContext: UIContext | undefined
  context: common.UIAbilityContext | undefined

  initContext(UIContext: UIContext, context?: common.UIAbilityContext) {
    this.UIContext = UIContext
    this.context = context
  }

  showToast(options: promptAction.ShowToastOptions) {
    const msg = options.message
    if (!msg || (typeof msg === 'string' && msg.trim() === '')) {
      return
    }
    if (this.UIContext) {
      try {
        this.UIContext.getPromptAction().showToast(options)
      } catch (error) {
        console.error(`[ToastUtils] 发送通知失败 code: ${error.code} message: ${error.message}`)
      }
    } else {
      console.error('[ToastUtils] showToast UIContext未初始化')
      return
    }
  }

  px2vp(value: number) {
    if (this.UIContext) {
      return this.UIContext.px2vp(value)
    } else {
      console.error('[ToastUtils] px2vp UIContext未初始化')
      return value
    }
  }

  showDialog(options: promptAction.ShowDialogOptions, callback: AsyncCallback<promptAction.ShowDialogSuccessResponse, void>, key?: string) {
    try {
      this.UIContext?.getPromptAction().showDialog(options, callback)
    } catch (error) {
      let message = (error as BusinessError).message
      let code = (error as BusinessError).code
      console.error(`[ToastUtils] ${key} showDialog error code is ${code}, message is ${message}`)
    }
  }

  showAlertDialog(options: AlertDialogParamWithConfirm | AlertDialogParamWithButtons | AlertDialogParamWithOptions, key?: string) {
    try {
      if (!this.UIContext) {
        console.error(`[ToastUtils] #showAlertDialog ${key}: UIContext未初始化`)
        throw new Error('[ToastUtils] UIContext未初始化')
      }
      this.UIContext.showAlertDialog(options)
    } catch (error) {
      let message = (error as BusinessError).message
      let code = (error as BusinessError).code
      console.error(`[ToastUtils] ${key} showDialog error code is ${code}, message is ${message}`)
    }
  }

  restartApp(abilityName: string = 'EntryAbility') {
    if (this.context) {
      const applicationContext = this.context.getApplicationContext();
      const want: Want = {
        bundleName: this.context.applicationInfo.name, // 包名
        abilityName: abilityName     // 指定重启后拉起的Ability
      };
      try {
        applicationContext.restartApp(want); // 关键重启方法
      } catch (error) {
        console.error(`[ToastUtils] 重启失败: ${String((error as Error)?.message || String(error))}`);
      }
    } else {
      console.error('[ToastUtils] restartApp context未初始化')
    }
  }

  exitApp() {
    if (this.context) {
      const applicationContext = this.context.getApplicationContext();
      applicationContext.killAllProcesses().catch((err: BusinessError) => {
        console.error(`[ToastUtils] 应用进程关闭失败，name：${err.name} message: ${err.message}`)
      })
    } else {
      console.error('[ToastUtils] restartApp context未初始化')
    }
  }

}

export const Xb_ToastUtil = new ToastUtils()