import { common } from '@kit.AbilityKit'

/**
 * 主 Ability 上下文持有者。
 * 供非 UI 工具类安全访问 Context / UIContext，替代已废弃的全局 getContext()。
 */
export class AppContext {
  private static abilityContext?: common.UIAbilityContext
  private static uiContext?: UIContext

  static setAbilityContext(context: common.UIAbilityContext): void {
    AppContext.abilityContext = context
  }

  static setUIContext(context: UIContext): void {
    AppContext.uiContext = context
  }

  static get(): common.UIAbilityContext {
    if (!AppContext.abilityContext) {
      throw new Error('AppContext 尚未初始化')
    }
    return AppContext.abilityContext
  }

  static tryGet(): common.UIAbilityContext | undefined {
    return AppContext.abilityContext
  }

  static tryGetUIContext(): UIContext | undefined {
    return AppContext.uiContext
  }
}
