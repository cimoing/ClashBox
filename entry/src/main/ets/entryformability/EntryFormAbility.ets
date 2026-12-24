import { formBindingData, FormExtensionAbility, formInfo } from '@kit.FormKit';
import { Want } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { cardManager } from '../common/utils/CardManageUtil';
import { ClashConfig } from 'proxy_core';

export default class EntryFormAbility extends FormExtensionAbility {
  /** @description 卡片添加生命周期 */
  onAddForm(want: Want) {
    // Called to return a FormBindingData object.
    const formId = want.parameters![formInfo.FormParam.IDENTITY_KEY] as string;
    cardManager.init(this.context)
    // 首次渲染就恢复最后确认的开关状态和持久化的分流模式。
    const clashConfig = AppStorage.get<ClashConfig>('clashConfig') ?? cardManager.getClashConfig()
    const data = formBindingData.createFormBindingData({
      formId: formId,
      proxyEnabled: cardManager.getProxyEnabled(),
      mode: clashConfig?.mode ?? 'RULE'
    });
    // 与卡片刷新一致：proxies 必须是数组，否则系统会打印 null jsValue not array。
    data.proxies = []
    return data;
  }

  onCastToNormalForm(formId: string) {
    // Called when the form provider is notified that a temporary form is successfully
    // converted to a normal form.
  }

  onUpdateForm(formId: string) {
    // Called to notify the form provider to update a specified form.
  }

  onFormEvent(formId: string, message: string) {
    // Called when a specified message event defined by the form provider is triggered.
  }

  /** @description 卡片删除生命周期 */
  onRemoveForm(formId: string) {
    // Called to notify the form provider that a specified form has been destroyed.
    try {
      const store = preferences.getPreferencesSync(this.context, { name: 'cardPreference' })
      let list = store.getSync('formId', []) as string[]
      // 移除卡片ID
      list = list.filter(id => id !== formId)
      // 持久化存储
      store.putSync('formId', list)
      store.flushSync()
    } catch (e) {
      console.error(`onRemoveForm failed: ${String((e as Error)?.message || String(e))}`)
    }
  }

  onAcquireFormState(want: Want) {
    // Called to return a {@link FormState} object.
    return formInfo.FormState.READY;
  }
}