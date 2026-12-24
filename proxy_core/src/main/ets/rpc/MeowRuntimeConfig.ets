import { Logger } from '../utils/Logger'
import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'

export const DEFAULT_MEOW_WORKER_THREADS: number = 4
export const MIN_MEOW_WORKER_THREADS: number = 1
export const MAX_MEOW_WORKER_THREADS: number = 16

interface StoredAppConfig {
  meowWorkerThreads?: number
}

export function normalizeMeowWorkerThreads(value: number | undefined): number {
  if (value === undefined || !Number.isInteger(value) ||
    value < MIN_MEOW_WORKER_THREADS || value > MAX_MEOW_WORKER_THREADS) {
    return DEFAULT_MEOW_WORKER_THREADS
  }
  return value
}

/** 读取 UI 同步到 cardPreference 的应用配置，供独立 VPN 扩展进程使用。 */
export function getMeowWorkerThreads(context: common.Context): number {
  try {
    const store = preferences.getPreferencesSync(context, { name: 'cardPreference' })
    const appConfig = store.getSync('appConfig', {}) as StoredAppConfig
    return normalizeMeowWorkerThreads(appConfig.meowWorkerThreads)
  } catch (error) {
    Logger.warn('MeowRuntime', `读取 meow worker 设置失败，使用默认值: ${(error as Error).message}`)
    return DEFAULT_MEOW_WORKER_THREADS
  }
}
