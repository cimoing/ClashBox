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

/**
 * 核心重建后是否拉起 TUN。
 * 系统回收和恢复路径里的 stop 都会走到扩展 onDestroy，不能据此当成用户关闭。
 * 用户在应用内关闭会清掉 vpnDesired；扩展仍存活且查询确认隧道关闭时也会清意图。
 */
export function shouldRestoreTun(vpnDesired: boolean, vpnStarted: boolean): boolean {
  return vpnDesired || vpnStarted
}

/** 控制通道与内核 IPC 都可连，才认为核心真正可服务启停与对账。 */
export function isCoreFullyAlive(goReady: boolean, boxReady: boolean): boolean {
  return goReady && boxReady
}

/** 连续探测失败达到阈值，才确认核心死亡并允许记离线、重建进程。 */
export function shouldConfirmCoreDeath(consecutiveProbeFailures: number, threshold: number = 3): boolean {
  return consecutiveProbeFailures >= threshold
}
