import { Context, WantAgent, wantAgent } from "@kit.AbilityKit";
import { backgroundTaskManager } from "@kit.BackgroundTasksKit";
import { notificationManager } from "@kit.NotificationKit";
import { BusinessError } from "@kit.BasicServicesKit";
import { hilog } from "@kit.PerformanceAnalysisKit";
import { AppConfig } from "../../entryability/AppState";

/**
 * 长时后台下载服务
 * 负责维持数据传输长时任务，并刷新不含速率的进度通知
 */
export class BackgroundDownService {
  private notificationId?: number = undefined;
  private noticeTimer?: number;
  private hostContext?: Context;

  /**
   * 启动后台任务与通知
   */
  async start(context: Context): Promise<void> {
    if (this.notificationId) {
      hilog.info(0xFF00, "BackgroundDownService", "任务已在运行，无需重复启动");
      return;
    }

    const id = await this.startContinuousTask(context);
    if (id < 0) {
      hilog.error(0xFF00, "BackgroundDownService", "无法启动后台长时任务");
      return;
    }

    this.hostContext = context;
    this.notificationId = id;

    clearInterval(this.noticeTimer);
    await this.updateNotice();

    // 定期刷新进度，避免数据传输长时任务因超时被取消
    this.noticeTimer = setInterval(async () => {
      await this.updateNotice();
    }, 10000);

    hilog.info(0xFF00, "BackgroundDownService", "后台长时任务已启动");
  }

  /**
   * 停止后台任务
   */
  async stop(context: Context): Promise<void> {
    clearInterval(this.noticeTimer);
    this.noticeTimer = undefined;

    this.notificationId = undefined;
    this.hostContext = undefined;
    hilog.info(0xFF00, "BackgroundDownService", "准备停止后台任务");

    try {
      await backgroundTaskManager.stopBackgroundRunning(context);
      hilog.info(0xFF00, "BackgroundDownService", "后台任务停止成功");
    } catch (err) {
      hilog.error(
        0xFF00,
        "BackgroundDownService",
        `后台任务停止失败：${JSON.stringify(err)}`
      );
    }
  }

  /**
   * 定时刷新下载进度通知。文案不含速率，进度仍需更新以维持长时任务。
   */
  async updateNotice(): Promise<void> {
    try {
      const appConfig: AppConfig =
        AppStorage.get<AppConfig>("appConfig") ?? new AppConfig();
      const proxyName = appConfig.currentProxyName ?? "ClashBox";
      const message = this.readRunningText();

      hilog.info(
        0xFF00,
        "BackgroundDownService",
        `updateNotice -> ${message}`
      );

      if (this.notificationId) {
        this.updateProcess(this.notificationId, proxyName, message, 99.9);
      }
    } catch (err) {
      hilog.error(
        0xFF00,
        "BackgroundDownService",
        `updateNotice 异常: ${JSON.stringify(err)}`
      );
    }
  }

  private readRunningText(): string {
    try {
      const text = this.hostContext?.resourceManager.getStringSync($r("app.string.permanent_notice_running").id);
      if (text) {
        return text;
      }
    } catch (err) {
      hilog.error(
        0xFF00,
        "BackgroundDownService",
        `读取通知文案失败: ${JSON.stringify(err)}`
      );
    }
    return "代理运行中";
  }

  /**
   * 更新系统下载通知进度条
   */
  private updateProcess(id: number, title: string, message: string, progress: number): void {
    notificationManager
      .isSupportTemplate("downloadTemplate")
      .then((supported: boolean) => {
        if (!supported) {
          hilog.error(0xFF00, "BackgroundDownService", "设备不支持下载模板通知");
          return;
        }

        const template: notificationManager.NotificationTemplate = {
          name: "downloadTemplate",
          data: {
            title: message,
            fileName: "VPN隧道数据传输中,删除通知隧道失效",
            progressValue: progress,
          },
        };

        const request: notificationManager.NotificationRequest = {
          id,
          notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
          template,
          content: {
            notificationContentType:
            notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
            systemLiveView: {
              typeCode: 8,
              title,
              text: message,
            },
          },
        };

        notificationManager
          .publish(request)
          .then(() => {
            hilog.info(0xFF00, "BackgroundDownService", `通知更新成功 id=${id}`);
          })
          .catch((err: BusinessError) => {
            hilog.error(
              0xFF00,
              "BackgroundDownService",
              `通知发布失败: ${JSON.stringify(err)}`
            );
          });
      })
      .catch((err: BusinessError) => {
        hilog.error(
          0xFF00,
          "BackgroundDownService",
          `不支持模板通知: Code=${err.code}, Msg=${err.message}`
        );
      });
  }

  /**
   * 启动 HarmonyOS 后台长时任务
   */
  private async startContinuousTask(context: Context): Promise<number> {
    const wantAgentInfo: wantAgent.WantAgentInfo = {
      wants: [
        {
          bundleName: context.applicationInfo.name,
          abilityName: "EntryAbility",
        },
      ],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 0,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
    };

    try {
      const wantAgentObj: WantAgent = await wantAgent.getWantAgent(wantAgentInfo);
      const result = await backgroundTaskManager.startBackgroundRunning(
        context,
        ["dataTransfer"],
        wantAgentObj
      );
      hilog.info(
        0xFF00,
        "BackgroundDownService",
        `长时任务启动成功 notificationId=${result.notificationId}`
      );
      return result.notificationId;
    } catch (err) {
      hilog.error(
        0xFF00,
        "BackgroundDownService",
        `长时任务启动失败: Code=${err.code}, Msg=${err.message}`
      );
      return -1;
    }
  }
}

export default new BackgroundDownService();
