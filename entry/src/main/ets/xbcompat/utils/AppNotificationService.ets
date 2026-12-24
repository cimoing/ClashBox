import { abilityAccessCtrl, common, Context, Permissions, WantAgent, wantAgent } from '@kit.AbilityKit';
import { notificationManager } from '@kit.NotificationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

// 通知内容类型
interface TextNotificationContent {
  title: string;
  text: string;
  additionalText?: string;
};

interface ProgressNotificationContent {
  title: string;
  fileName: string;
  progressValue: number;
};

// WantAgent参数类型
export interface WantAgentParams {
  abilityName: string;
  parameters?: Record<string, Object>;
};

/**
 * 通用通知工具类
 */
export class Xb_NotificationUtils {
  private static readonly TAG: string = 'Xb_NotificationUtils';

  /** 缓存的WantAgent，用于通知更新时保持点击跳转能力 */
  private static cachedWantAgent: WantAgent | undefined;

  /**
   * 内部生成随机通知 ID 的方法
   */
  private static generateRandomId(): number {
    return Math.floor(Math.random() * 10000) + 1;
  }

  /**
   * 检查通知权限状态
   */
  static async checkNotificationPermission(context?: common.UIAbilityContext): Promise<boolean> {
    try {
      const result = await notificationManager.isNotificationEnabled()
      return result
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(0xFF00, Xb_NotificationUtils.TAG, `权限检查失败: code = ${err.code}, message = ${err.message}`);
      return false;
    }
  }

  /**
   * 请求通知权限
   */
  static async requestNotificationPermission(context: common.UIAbilityContext): Promise<number> {
    try {
      if (await Xb_NotificationUtils.checkNotificationPermission(context)) {
        return 1
      }
      try {
        await notificationManager.requestEnableNotification(context)
        return 1
      } catch (err) {
        if ((err as BusinessError).code === 1600004) {
          hilog.error(0xFF00, "Xb_NotificationUtils.requestNotificationPermission", '用户拒绝授权')
          return 0
        }
        return -1
      }
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(0xFF00, Xb_NotificationUtils.TAG, `权限请求失败: code = ${err.code}, message = ${err.message}`);
      return -1
    }
  }

  /**
   * 创建WantAgent
   */
  private static async createWantAgent(
    context: Context,
    params: WantAgentParams
  ): Promise<WantAgent> {
    try {
      const wantAgentInfo: wantAgent.WantAgentInfo = {
        wants: [{
          bundleName: context.applicationInfo.name,
          abilityName: params.abilityName,
          parameters: params.parameters || undefined
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      return await wantAgent.getWantAgent(wantAgentInfo);
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(0xFF00, Xb_NotificationUtils.TAG, `创建WantAgent失败: code = ${err.code}, message = ${err.message}`);
      throw err as Error;
    }
  }

  /**
   * 发布文本通知
   * @returns 返回实际发布成功通知的 ID
   */
  static async publishTextNotification(
    context: common.UIAbilityContext,
    content: TextNotificationContent,
    slotType?: notificationManager.SlotType,
    wantParams?: WantAgentParams,
    id?: number // 可选
  ): Promise<number> {
    try {
      const enabled = await Xb_NotificationUtils.requestNotificationPermission(context)
      if (enabled !== 1) {
        throw new Error(`无通知权限: ${enabled}`);
      }

      // 如果没传 ID，自动生成一个
      const finalId: number = id !== undefined ? id : Xb_NotificationUtils.generateRandomId();

      let wantAgentObj: WantAgent | undefined = Xb_NotificationUtils.cachedWantAgent;
      if (wantParams) {
        wantAgentObj = await Xb_NotificationUtils.createWantAgent(context, wantParams);
        Xb_NotificationUtils.cachedWantAgent = wantAgentObj;
      }

      const request: notificationManager.NotificationRequest = {
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: content.title,
            text: content.text,
            additionalText: content.additionalText || ''
          }
        },
        id: finalId,
        wantAgent: wantAgentObj,
        notificationSlotType: slotType
      };

      await notificationManager.publish(request);
      hilog.info(0xFF00, Xb_NotificationUtils.TAG, `文本通知发布成功 ID: ${finalId}`);
      return finalId; // 返回最终生效的 ID
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(0xFF00, Xb_NotificationUtils.TAG, `文本通知发布失败: code = ${err.code}, message = ${err.message}`);
      throw err as Error;
    }
  }

  /**
   * 发布进度通知
   * @returns 返回实际发布成功通知的 ID
   */
  static async publishProgressNotification(
    context: common.UIAbilityContext,
    content: ProgressNotificationContent,
    slotType?: notificationManager.SlotType,
    wantParams?: WantAgentParams,
    id?: number // 可选
  ): Promise<number> {
    try {
      const enabled = await Xb_NotificationUtils.requestNotificationPermission(context)
      if (enabled !== 1) {
        throw new Error(`无通知权限: ${enabled}`);
      }

      const finalId: number = id !== undefined ? id : Xb_NotificationUtils.generateRandomId();

      const isSupported = await notificationManager.isSupportTemplate('downloadTemplate');
      if (!isSupported) {
        hilog.warn(0xFF00, Xb_NotificationUtils.TAG, '设备不支持进度条模板，使用文本通知替代');
        // 降级时把算好的 finalId 传过去
        return await Xb_NotificationUtils.publishTextNotification(context, {
          title: content.title,
          text: `${content.fileName} (${content.progressValue}%)`
        }, undefined, wantParams, finalId);
      }

      let wantAgentObj: WantAgent | undefined = Xb_NotificationUtils.cachedWantAgent;
      if (wantParams) {
        wantAgentObj = await Xb_NotificationUtils.createWantAgent(context, wantParams);
      }

      const template: notificationManager.NotificationTemplate = {
        name: 'downloadTemplate',
        data: {
          title: content.title,
          fileName: content.fileName,
          progressValue: Math.min(100, Math.max(0, content.progressValue))
        }
      };

      const request: notificationManager.NotificationRequest = {
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
          systemLiveView: {
            typeCode: 8,
            title: content.title,
            text: content.fileName
          }
        },
        id: finalId,
        wantAgent: wantAgentObj,
        notificationSlotType: slotType,
        template: template
      };

      await notificationManager.publish(request);
      hilog.info(0xFF00, Xb_NotificationUtils.TAG, `进度通知发布成功 ID: ${finalId}`);
      return finalId;
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(0xFF00, Xb_NotificationUtils.TAG, `进度通知发布失败: code = ${err.code}, message = ${err.message}`);
      throw err as Error;
    }
  }

  /**
   * 更新文本通知 (带降级重发机制)
   */
  static async updateTextNotification(
    id: number,
    newContent: TextNotificationContent,
    slotType?: notificationManager.SlotType,
    context?: common.UIAbilityContext
  ): Promise<number> {
    try {
      const updateRequest: notificationManager.NotificationRequest = {
        id: id,
        updateOnly: true,
        isAlertOnce: true,
        tapDismissed: false,
        notificationSlotType: slotType,
        wantAgent: Xb_NotificationUtils.cachedWantAgent,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: newContent.title,
            text: newContent.text,
            additionalText: newContent.additionalText || ''
          }
        }
      };
      await notificationManager.publish(updateRequest);
      hilog.info(0xFF00, Xb_NotificationUtils.TAG, `文本通知更新成功 ID: ${id}`);
      return id;
    } catch (updateError) {
      const err = updateError as BusinessError;

      if (err.code == 1600009) {
        hilog.warn(0xFF00, Xb_NotificationUtils.TAG, `文本通知更新失败(ID: ${id})，通知频率过高`);
        return id
      }
      hilog.warn(0xFF00, Xb_NotificationUtils.TAG, `文本通知更新失败(ID: ${id})，准备降级重发: code = ${err.code}`);

      if (!context) {
        hilog.error(0xFF00, Xb_NotificationUtils.TAG, '降级重发失败: 缺少 context 参数');
        return -1;
      }

      try {
        // 降级发布时，不传 id 参数，让 publish 内部自动生成
        const finalId: number = await Xb_NotificationUtils.publishTextNotification(context, newContent, slotType);
        hilog.info(0xFF00, Xb_NotificationUtils.TAG, `文本通知降级重发成功，新 ID: ${finalId}`);
        return finalId;
      } catch (publishError) {
        const pubErr = publishError as BusinessError;
        hilog.error(0xFF00, Xb_NotificationUtils.TAG, `文本通知降级重发也彻底失败: code = ${pubErr.code}`);
        return -1;
      }
    }
  }

  /**
   * 更新进度通知 (带降级重发机制)
   */
  static async updateProgressNotification(
    id: number,
    newContent: ProgressNotificationContent,
    slotType?: notificationManager.SlotType,
    context?: common.UIAbilityContext
  ): Promise<number> {
    try {
      const isSupported = await notificationManager.isSupportTemplate('downloadTemplate');
      if (!isSupported) {
        return await Xb_NotificationUtils.updateTextNotification(id, {
          title: newContent.title,
          text: `${newContent.fileName} (${newContent.progressValue}%)`
        }, slotType, context);
      }

      const updateRequest: notificationManager.NotificationRequest = {
        id: id,
        updateOnly: true,
        isAlertOnce: true,
        tapDismissed: false,
        notificationSlotType: slotType,
        template: {
          name: 'downloadTemplate',
          data: {
            title: newContent.title,
            fileName: newContent.fileName,
            progressValue: Math.min(100, Math.max(0, newContent.progressValue))
          }
        },
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
          systemLiveView: {
            typeCode: 8,
            title: newContent.title,
            text: newContent.fileName
          }
        },
      };
      await notificationManager.publish(updateRequest);
      hilog.info(0xFF00, Xb_NotificationUtils.TAG, `进度通知更新成功 ID: ${id}`);
      return id;
    } catch (updateError) {
      const err = updateError as BusinessError;

      if (err.code == 1600009) {
        hilog.warn(0xFF00, Xb_NotificationUtils.TAG, `进度通知更新失败(ID: ${id})，通知频率过高`);
        return id
      }
      hilog.warn(0xFF00, Xb_NotificationUtils.TAG, `进度通知更新失败(ID: ${id})，准备降级重发: code = ${err.code}`);

      if (!context) {
        return -1;
      }

      try {
        // 降级发布时，不传 id 参数
        const finalId: number = await Xb_NotificationUtils.publishProgressNotification(context, newContent, slotType);
        hilog.info(0xFF00, Xb_NotificationUtils.TAG, `进度通知降级重发成功，新 ID: ${finalId}`);
        return finalId;
      } catch (publishError) {
        const pubErr = publishError as BusinessError;
        hilog.error(0xFF00, Xb_NotificationUtils.TAG, `进度通知降级重发也彻底失败: code = ${pubErr.code}`);
        return -1;
      }
    }
  }

  /**
   * 取消通知
   */
  static async cancelNotification(id: number): Promise<void> {
    try {
      await notificationManager.cancel(id);
      hilog.info(0xFF00, Xb_NotificationUtils.TAG, `通知已取消 ID: ${id}`);
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(0xFF00, Xb_NotificationUtils.TAG, `取消通知 ${id} 失败: code = ${err.code}, message = ${err.message}`);
    }
  }

  /**
   * 取消所有通知
   */
  static async cancelAllNotifications(): Promise<void> {
    try {
      await notificationManager.cancelAll();
      Xb_NotificationUtils.cachedWantAgent = undefined;
      hilog.info(0xFF00, Xb_NotificationUtils.TAG, '所有通知已取消');
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(0xFF00, Xb_NotificationUtils.TAG, `取消所有通知失败: code = ${err.code}, message = ${err.message}`);
    }
  }

}
