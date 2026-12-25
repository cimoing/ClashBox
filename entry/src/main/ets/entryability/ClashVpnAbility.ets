import { Logger } from 'proxy_core'
import {  VpnExtensionAbility } from '@kit.NetworkKit';
import { Want } from '@kit.AbilityKit';
import { SocketStubService } from 'proxy_core/src/main/ets/rpc/SocketStubService';
import { cardManager } from '../common/utils/CardManageUtil';

export default class ClashVpnAbility extends VpnExtensionAbility {

  clashStubService: SocketStubService | undefined
  constructor() {
    super();
  }
  async onCreate(want: Want) {
    try {
      let requestId = want.parameters?.["requestId"] as number
      Logger.info('ClashBox', "启用核心 meow-rs");
      this.clashStubService = new SocketStubService(this.context)
      await this.clashStubService.startService(requestId)
      Logger.info('ClashBox', "启用核心 meow-rs 成功");
    } catch (e) {
      Logger.error('ClashBox', `启用VPN失败 ${(e as Error)?.message ?? String(e)} ${(e as Error)?.stack ?? ''}`);
      // 启动失败后结束扩展，避免半启动实例占着 Ability，下一次 start 被系统直接拒绝
      try {
        await this.context.terminateSelf()
      } catch (terminateError) {
        Logger.error('ClashBox', `启用VPN失败后结束扩展失败 ${(terminateError as Error)?.message ?? String(terminateError)}`)
      }
    }
  }
  onDestroy(){
    Logger.info('ClashBox', `后台vpn服务(ClashVpnAbility) 退出`);
    const service = this.clashStubService
    // 仅当锁仍属于本实例时才把卡片刷成关闭；新进程已接管时旧 onDestroy 不能覆盖恢复后的开启态
    const stillOwner = service === undefined || service.isCurrentOwner()
    if (stillOwner) {
      try {
        cardManager.init(this.context)
        cardManager.pushCartProxyMode(false)
      } catch (e) {
        Logger.error('ClashBox', `同步卡片关闭状态失败 ${(e as Error)?.message ?? String(e)}`);
      }
    } else {
      Logger.warn('ClashBox', '后台vpn服务退出时锁已属于新进程，跳过卡片关闭同步')
    }
    // onCreate 可能尚未走到 lockVpn 就被系统停止，锁文件不存在时 unlinkSync 会抛异常导致进程崩溃。
    // destroy() 内部统一做 stopVpn 与 socket/锁文件清理，并对不存在的文件做了保护。
    if (service) {
      service.destroy().catch((e: Error) => {
        Logger.error('ClashBox', `后台vpn服务清理失败 ${e.message}`);
      });
    }
  }
};




