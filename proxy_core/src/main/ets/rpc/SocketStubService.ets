import { Logger } from '../utils/Logger'
import { socket } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { CommonVpnService } from './CommonVpnService';
import { MeowVpnService } from './MeowVpnService';
import { startIpc } from './NativeCore';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { writeFile } from '../fileUtils';


export class SocketStubService {
  server: socket.LocalSocketServer = socket.constructLocalSocketServerInstance();
  clientPool: Map<number, socket.LocalSocketConnection>
  vpnService: CommonVpnService
  constructor( context: common.Context) {
    this.clientPool = new Map()
    this.vpnService = new MeowVpnService(context)
  }

  async startService(requestId: number){
    try {
      // 必须在创建 IPC 前完成 native/runtime 初始化，否则 worker 配置可能在 runtime 创建后才传入。
      await this.vpnService.init()
      const socketPath = this.vpnService.context.filesDir + '/ClashBox.sock'
      const goPath = this.vpnService.context.filesDir + '/clash_go.sock'
      // 清理上次进程残留的 socket 文件(强杀/异常退出时 onDestroy 未执行)，
      // 避免 startIpc bind 失败或 UI 侧误判就绪后连接被拒(connection refused)
      for (let path of [socketPath, goPath]) {
        await this.removeIfExists(path)
      }
      startIpc(goPath)
      await this.server.listen({ address: socketPath})
      this.server.on('connect', (client: socket.LocalSocketConnection) => {
          this.clientPool.set(client.clientId, client);
          client.on("message", (value: socket.LocalSocketMessageInfo) => {
            this.vpnService.onRemoteMessageRequest(client, value).catch((e: Error) => {
              Logger.error('SocketStub', `SocketStubService onRemoteMessageRequest failed: ${e?.message ?? String(e)}`)
            })
          })
          client.on('close', () => {
            client.off("message")
            client.off("close")
            this.vpnService.onClientClosed(client.clientId)
            this.clientPool.delete(client.clientId);
          });
      })
      await this.lockVpn(requestId)
    } catch (e) {
      Logger.error('SocketStub', "socket failure", e.message)
      // 启动失败也清理残留文件, 避免下一次 startService 同样被旧文件阻塞
      await this.removeIfExists(this.vpnService.context.filesDir + '/ClashBox.sock')
      await this.removeIfExists(this.vpnService.context.filesDir + '/clash_go.sock')
    }
  }
  async lockVpn(local: number) {
    let lockPath = this.vpnService.context.filesDir + '/vpn_ipc.lock';
    let encoder = new util.TextEncoder()
    writeFile(lockPath, encoder.encodeInto(local + ""))
  }
  startVpn(){
    this.vpnService.startVpn()
  }
  stopVpn(){
    this.vpnService.stopVpn()
  }
  /**
   * 删除单个文件，文件不存在或 access/unlink 之间被其他路径删除时只告警，
   * 避免 onDestroy 清理阶段因 ENOENT 抛出未捕获异常导致 :vpn 进程崩溃。
   */
  private async removeIfExists(path: string): Promise<void> {
    try {
      if (await fileIo.access(path)) {
        await fileIo.unlink(path)
        Logger.info('SocketStub', "SocketStubService 清理残留文件: " + path)
      }
    } catch (e) {
      Logger.warn('SocketStub', `SocketStubService 清理残留文件失败: ${path} ${(e as Error).message}`)
    }
  }
  /** onDestroy 不 await 异步清理，进程可能先被回收；同步删除保证锁文件与 socket 在回调返回前清理完毕。 */
  private removeIfExistsSync(path: string): void {
    try {
      if (fileIo.accessSync(path, fileIo.AccessModeType.EXIST)) {
        fileIo.unlinkSync(path)
        Logger.info('SocketStub', "SocketStubService 清理残留文件: " + path)
      }
    } catch (e) {
      Logger.warn('SocketStub', `SocketStubService 清理残留文件失败: ${path} ${(e as Error).message}`)
    }
  }
  async destroy(){
    try {
      this.clientPool.forEach((client) => {
        this.vpnService.onClientClosed(client.clientId)
        try {
          client.off("message")
        } catch (_) {}
        try {
          client.off("close")
        } catch (_) {}
        setTimeout(() => {
          client.close().catch(() => {})
        }, 50)
      })
      this.clientPool.clear()
      try {
        this.server.off('connect')
      } catch (e) {
        Logger.warn('SocketStub', `SocketStubService destroy off connect failed: ${(e as Error).message}`)
      }
      try {
        this.vpnService.stopVpn()
      } catch (e) {
        Logger.warn('SocketStub', `SocketStubService destroy stopVpn failed: ${(e as Error).message}`)
      }
      const socketPath = this.vpnService.context.filesDir + '/ClashBox.sock'
      const goPath = this.vpnService.context.filesDir + '/clash_go.sock'
      const lockPath = this.vpnService.context.filesDir + '/vpn_ipc.lock'
      for (let path of [socketPath, goPath, lockPath]) {
        this.removeIfExistsSync(path)
      }
    } catch (e) {
      Logger.error('SocketStub', `SocketStubService destroy failed: ${(e as Error).message}`)
    }
  }
}
function sleepTime(timeout = 100): Promise<void>{
  return new Promise((resolve)=>{
    setTimeout(resolve, timeout)
  })
}