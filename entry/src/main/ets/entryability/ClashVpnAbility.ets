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
      Logger.error('ClashBox', `启用VPN失败 ${e.message} ${e.stack}`);
    }
  }
  onDestroy(){
    Logger.info('ClashBox', `后台vpn服务(ClashVpnAbility) 退出`);
    // VPN 扩展真正退出时同步持久化与卡片开关为关闭（同步写盘，避免进程随退导致卡片残留 true）
    try {
      cardManager.init(this.context)
      cardManager.pushCartProxyMode(false)
    } catch (e) {
      Logger.error('ClashBox', `同步卡片关闭状态失败 ${(e as Error)?.message ?? String(e)}`);
    }
    // onCreate 可能尚未走到 lockVpn 就被系统停止，锁文件不存在时 unlinkSync 会抛异常导致进程崩溃。
    // destroy() 内部统一做 stopVpn 与 socket/锁文件清理，并对不存在的文件做了保护。
    const service = this.clashStubService
    if (service) {
      service.destroy().catch((e: Error) => {
        Logger.error('ClashBox', `后台vpn服务清理失败 ${e.message}`);
      });
    }
  }
};




