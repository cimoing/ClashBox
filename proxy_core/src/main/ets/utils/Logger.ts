import { hilog } from '@kit.PerformanceAnalysisKit'
import { BusinessError } from '@kit.BasicServicesKit'

export enum LoggerLevel {
  DEBUG = 3,
  INFO = 4,
  WARN = 5,
  ERROR = 6
}

type LogArg = string | number | boolean | Object | null | undefined

/**
 * 统一应用日志器（entry 与 proxy_core 共用）
 * - 固定 domain 0xC0A5（与 CrashLog 一致，在 hilog 输出中显示为 A0C0A5，可通过 hdc shell hilog | grep A0C0A5 过滤）
 * - tag 长度限制在 HarmonyOS 上限 31 字符内
 * - 默认级别：INFO 及以上（正式与日常运行默认关闭 DEBUG）；可通过 Logger.setLevel(LoggerLevel.DEBUG) 开启调试日志
 * - 统一通过 '%{public}s' 输出完整字符串，避免正式包打印成 <private>
 * - 自动脱敏常见 URL query token / JSON 密码字段 / 超长路径 token，并截断超长内容避免超出 hilog 单行上限
 */
export class Logger {
  private static readonly DOMAIN: number = 0xC0A5
  private static readonly DEFAULT_TAG: string = 'ClashBox'
  private static readonly MAX_TAG_LEN: number = 31
  // hilog 单行上限约 3072 字节，1000 字符即使全为中文（3 字节）也不会被系统截断
  private static readonly MAX_MSG_CHARS: number = 1000
  private static readonly MAX_ARG_CHARS: number = 600
  private static minLevel: LoggerLevel = LoggerLevel.INFO

  static setLevel(level: LoggerLevel): void {
    Logger.minLevel = level
  }

  static getLevel(): LoggerLevel {
    return Logger.minLevel
  }

  static isLevelEnabled(level: LoggerLevel): boolean {
    return level >= Logger.minLevel
  }

  static debug(tag: string, message: string, ...args: LogArg[]): void {
    if (Logger.minLevel <= LoggerLevel.DEBUG) {
      hilog.debug(Logger.DOMAIN, Logger.normalizeTag(tag), '%{public}s', Logger.buildMessage(message, args))
    }
  }

  static info(tag: string, message: string, ...args: LogArg[]): void {
    if (Logger.minLevel <= LoggerLevel.INFO) {
      hilog.info(Logger.DOMAIN, Logger.normalizeTag(tag), '%{public}s', Logger.buildMessage(message, args))
    }
  }

  static warn(tag: string, message: string, ...args: LogArg[]): void {
    if (Logger.minLevel <= LoggerLevel.WARN) {
      hilog.warn(Logger.DOMAIN, Logger.normalizeTag(tag), '%{public}s', Logger.buildMessage(message, args))
    }
  }

  static error(tag: string, message: string, ...args: LogArg[]): void {
    if (Logger.minLevel <= LoggerLevel.ERROR) {
      hilog.error(Logger.DOMAIN, Logger.normalizeTag(tag), '%{public}s', Logger.buildMessage(message, args))
    }
  }

  /** 对任意文本做敏感信息脱敏（供需要打印 URL / 配置片段的调用方单独使用） */
  static sanitize(text: string): string {
    let result: string = text
    // URL query 中的密钥参数
    result = result.replace(/([?&](?:token|key|password|passwd|pass|secret|auth|authorization|apikey|api_key|uuid|access_token)=)[^&#\s"'}\]]+/gi, '$1***')
    // JSON 中的密码/密钥字段
    result = result.replace(/("(?:password|passwd|uuid|token|secret|private-key|client-secret)"\s*:\s*")[^"]*(")/gi, '$1***$2')
    // YAML / 键值对中的密码字段
    result = result.replace(/(^|[\s,{])(password|passwd|uuid|token|secret|client-secret)(\s*[:=]\s*)[^\s,}\n]+/gim, '$1$2$3***')
    // URL 路径中的长随机串（常见于订阅链接 token 段，>=16 位）
    result = result.replace(/(https?:\/\/[^\s/?#]+(?:\/[A-Za-z0-9._~-]+)*\/)?[A-Za-z0-9_-]{16,}(?=[/?#\s]|$)/g,
      (match: string, prefix?: string) => {
        const prefixPart: string = prefix ?? ''
        if (prefixPart.startsWith('http')) {
          return prefixPart + '***'
        }
        return match.startsWith('http') ? match.replace(/^([^/]+:\/\/[^/]+\/)(.*)$/, '$1***') : match
      })
    return result
  }

  private static normalizeTag(tag: string): string {
    const cleaned: string = (tag ?? '').trim()
    if (cleaned.length === 0) {
      return Logger.DEFAULT_TAG
    }
    return cleaned.length > Logger.MAX_TAG_LEN ? cleaned.substring(0, Logger.MAX_TAG_LEN) : cleaned
  }

  private static formatArg(arg: LogArg): string {
    if (arg === null || arg === undefined) {
      return String(arg)
    }
    if (typeof arg === 'string') {
      return arg.length > Logger.MAX_ARG_CHARS ? arg.substring(0, Logger.MAX_ARG_CHARS) + '...' : arg
    }
    if (typeof arg === 'number' || typeof arg === 'boolean') {
      return String(arg)
    }
    if (arg instanceof Error) {
      const err = arg as BusinessError
      const codePart: string = err.code !== undefined ? ` (code=${err.code})` : ''
      const msg: string = err.message || String(err)
      return `${err.name || 'Error'}: ${msg}${codePart}`
    }
    try {
      const json: string = JSON.stringify(arg)
      if (!json) {
        return String(arg)
      }
      return json.length > Logger.MAX_ARG_CHARS ? json.substring(0, Logger.MAX_ARG_CHARS) + '...' : json
    } catch (_e) {
      return String(arg)
    }
  }

  private static buildMessage(message: string, args: LogArg[]): string {
    let combined: string = message ?? ''
    for (let i = 0; i < args.length; i++) {
      const needSpace: boolean = combined.length > 0 && !/[ \t:=：(（[【/]$/.test(combined)
      combined += (needSpace ? ' ' : '') + Logger.formatArg(args[i])
    }
    combined = Logger.sanitize(combined)
    if (combined.length > Logger.MAX_MSG_CHARS) {
      combined = combined.substring(0, Logger.MAX_MSG_CHARS) + '... [truncated]'
    }
    return combined
  }
}
