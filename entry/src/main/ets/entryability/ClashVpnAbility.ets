import {  VpnExtensionAbility } from '@kit.NetworkKit';
import { Want } from '@kit.AbilityKit';
import { SocketStubService } from 'proxy_core';
import fs from  "@ohos.file.fs"
import { writeFile } from 'proxy_core/src/main/ets/fileUtils';
import util from '@ohos.util';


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
  async lockVpn(local: number){
    let lockPath = this.context.filesDir + '/vpn_ipc.lock';
    let encoder = new util.TextEncoder()
    writeFile(lockPath, encoder.encodeInto(local + ""))
  }
  onDestroy(){
    console.info("ClashBox", `后台vpn服务(ClashVpnAbility) 退出`);
    this.clashStubService?.stopVpn();
    let lockPath = this.context.filesDir + '/vpn_ipc.lock';
    fs.unlinkSync(lockPath)
  }
};




