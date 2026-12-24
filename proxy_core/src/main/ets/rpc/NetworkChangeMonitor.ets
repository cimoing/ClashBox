import { Logger } from '../utils/Logger'
import { connection } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * 监听默认网络可用/丢失/属性变化，在切网时通知上层刷新 DNS、网卡与连接。
 * Wi-Fi ↔ 蜂窝切换会先 netLost 再 netAvailable，回调已做短防抖合并。
 */
export type NetworkChangeHandler = () => void | Promise<void>;

export class NetworkChangeMonitor {
  private netConnection: connection.NetConnection | undefined
  private debounceTimer: number | undefined
  private readonly debounceMs: number
  private handler: NetworkChangeHandler | undefined
  private registered: boolean = false

  constructor(debounceMs: number = 800) {
    this.debounceMs = debounceMs
  }

  start(handler: NetworkChangeHandler): void {
    this.handler = handler
    if (this.registered) {
      return
    }
    try {
      this.netConnection = connection.createNetConnection()
      this.netConnection.on('netAvailable', (_data: connection.NetHandle) => {
        Logger.info('NetMonitor', 'NetworkChangeMonitor netAvailable')
        this.schedule()
      })
      this.netConnection.on('netLost', (_data: connection.NetHandle) => {
        Logger.info('NetMonitor', 'NetworkChangeMonitor netLost')
        this.schedule()
      })
      this.netConnection.on('netConnectionPropertiesChange', (_data: connection.NetConnectionPropertyInfo) => {
        Logger.info('NetMonitor', 'NetworkChangeMonitor netConnectionPropertiesChange')
        this.schedule()
      })
      this.netConnection.register((error: BusinessError) => {
        if (error) {
          Logger.error('NetMonitor', `NetworkChangeMonitor register failed: ${error.code} ${error.message}`)
        }
      })
      this.registered = true
    } catch (e) {
      Logger.error('NetMonitor', `NetworkChangeMonitor start failed: ${(e as Error).message}`)
    }
  }

  stop(): void {
    if (this.debounceTimer !== undefined) {
      clearTimeout(this.debounceTimer)
      this.debounceTimer = undefined
    }
    this.handler = undefined
    if (!this.netConnection) {
      this.registered = false
      return
    }
    try {
      this.netConnection.unregister((error: BusinessError) => {
        if (error) {
          Logger.warn('NetMonitor', `NetworkChangeMonitor unregister failed: ${error.code} ${error.message}`)
        }
      })
    } catch (e) {
      Logger.warn('NetMonitor', `NetworkChangeMonitor stop failed: ${(e as Error).message}`)
    }
    this.netConnection = undefined
    this.registered = false
  }

  /** 读取当前默认网络的系统 DNS，失败返回空串 */
  static async readSystemDnsList(): Promise<string> {
    try {
      const netHandle = await connection.getDefaultNet()
      const props = await connection.getConnectionProperties(netHandle)
      const dnses = props?.dnses ?? []
      const list: string[] = []
      for (let i = 0; i < dnses.length; i++) {
        const addr = dnses[i]?.address
        if (addr && addr.length > 0 && !list.includes(addr)) {
          list.push(addr)
        }
      }
      return list.join(',')
    } catch (e) {
      Logger.warn('NetMonitor', `NetworkChangeMonitor readSystemDnsList failed: ${(e as Error).message}`)
      return ''
    }
  }

  private schedule(): void {
    if (this.debounceTimer !== undefined) {
      clearTimeout(this.debounceTimer)
    }
    this.debounceTimer = setTimeout(() => {
      this.debounceTimer = undefined
      const fn = this.handler
      if (!fn) {
        return
      }
      try {
        const ret = fn()
        if (ret && typeof (ret as Promise<void>).then === 'function') {
          (ret as Promise<void>).catch((err: Error) => {
            Logger.warn('NetMonitor', `NetworkChangeMonitor handler error: ${err.message}`)
          })
        }
      } catch (e) {
        Logger.warn('NetMonitor', `NetworkChangeMonitor handler threw: ${(e as Error).message}`)
      }
    }, this.debounceMs)
  }
}
