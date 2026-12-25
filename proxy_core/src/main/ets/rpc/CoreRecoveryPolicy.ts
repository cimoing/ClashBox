/**
 * 核心恢复决策：不依赖 ohos API，便于本地单测覆盖锁归属、TUN 恢复意图和对账清意图。
 */

/** 新进程已写入 owner/lock 后，旧实例不得再清理运行时文件。owner 优先于 lock。 */
export function isRuntimeOwner(ownerId: string, lockId: string, requestId: string): boolean {
  if (ownerId.length > 0) {
    return ownerId === requestId
  }
  if (lockId.length > 0) {
    return lockId === requestId
  }
  return true
}

/**
 * 仅在 ClashBox.sock 查询成功且隧道确认关闭时，才清掉用户开启意图。
 * 进程已死或查询失败时保留意图，供核心恢复后重新拉起 TUN。
 */
export function shouldClearVpnDesired(querySucceeded: boolean, tunnelRunning: boolean): boolean {
  return querySucceeded && !tunnelRunning
}

/** 扩展 onDestroy 正常退出视为用户/系统关闭 VPN，恢复核心后不再自动拉起 TUN。 */
export function shouldRestoreTun(vpnDesired: boolean, vpnStarted: boolean, cleanStop: boolean): boolean {
  if (cleanStop) {
    return false
  }
  return vpnDesired || vpnStarted
}

/** 控制通道与内核 IPC 都可连，才认为核心真正可服务启停与对账。 */
export function isCoreFullyAlive(goReady: boolean, boxReady: boolean): boolean {
  return goReady && boxReady
}
