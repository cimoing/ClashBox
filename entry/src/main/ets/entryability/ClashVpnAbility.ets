import {  VpnExtensionAbility } from '@kit.NetworkKit';
import { Want } from '@kit.AbilityKit';
import { SocketStubService } from 'proxy_core/src/main/ets/rpc/SocketStubService';

export default class ClashVpnAbility extends VpnExtensionAbility {

  clashStubService: SocketStubService | undefined
  constructor() {
    super();
  }
  async onCreate(want: Want) {
    try {
      let requestId = want.parameters?.["requestId"] as number
      console.info("ClashBox", "启用核心 meow-rs");
      this.clashStubService = new SocketStubService(this.context)
      await this.clashStubService.startService(requestId)
      console.info("ClashBox", "启用核心 meow-rs 成功");
    } catch (e) {
      console.error("ClashBox", `启用VPN失败 ${e.message} ${e.stack}`);
    }
  }
  onDestroy(){
    console.info("ClashBox", `后台vpn服务(ClashVpnAbility) 退出`);
    // onCreate 可能尚未走到 lockVpn 就被系统停止，锁文件不存在时 unlinkSync 会抛异常导致进程崩溃。
    // destroy() 内部统一做 stopVpn 与 socket/锁文件清理，并对不存在的文件做了保护。
    const service = this.clashStubService
    if (service) {
      service.destroy().catch((e: Error) => {
        console.error("ClashBox", `后台vpn服务清理失败 ${e.message}`);
      });
    }
  }
};




