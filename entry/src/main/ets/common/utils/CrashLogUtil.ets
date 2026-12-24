import { common } from '@kit.AbilityKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { hiAppEvent, hilog } from '@kit.PerformanceAnalysisKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { JSON, util } from '@kit.ArkTS'

const CRASH_LOG_DOMAIN: number = 0xC0A5
const CRASH_LOG_TAG: string = 'CrashLog'
const HILOG_CHUNK_SIZE: number = 800
const MAX_EXTERNAL_LOG_BYTES: number = 512 * 1024
const CRASH_LOG_DIR_NAME: string = 'crash'
const CRASH_LOG_FILE_NAME: string = 'last_crash.log'

interface CrashSignal {
  signo?: number
  code?: number
  address?: string
}

interface CrashFrame {
  file?: string
  symbol?: string
  buildId?: string
  pc?: string
  offset?: number
  packageName?: string
  line?: number
  column?: number
}

interface CrashThread {
  thread_name?: string
  tid?: number
  frames?: Array<CrashFrame>
}

interface CrashException {
  name?: string
  message?: string
  stack?: string
  thread_name?: string
  signal?: CrashSignal
  tid?: number
  frames?: Array<CrashFrame>
}

interface CrashMemory {
  rss?: number
  sys_avail_mem?: number
  sys_free_mem?: number
  sys_total_mem?: number
  rss_kb?: number
  vss_kb?: number
  vm_heap_kb?: number
}

interface CrashEventParams {
  time?: number
  crash_type?: string
  foreground?: boolean
  release_type?: string
  cpu_abi?: string
  bundle_version?: string
  bundle_name?: string
  pid?: number
  uid?: number
  uuid?: string
  exception?: CrashException
  hilog?: Array<string>
  process_life_time?: number
  memory?: CrashMemory
  threads?: Array<CrashThread>
  external_log?: Array<string>
  log_over_limit?: boolean
  process_name?: string
}

function paramsOf(eventInfo: hiAppEvent.AppEventInfo): CrashEventParams {
  return eventInfo.params as CrashEventParams
}

function textOf(value: string | number | boolean | undefined | null): string {
  if (value === undefined || value === null) {
    return ''
  }
  return `${value}`
}

function formatTime(timeMs: number | undefined): string {
  if (timeMs === undefined || timeMs <= 0) {
    return ''
  }
  try {
    return new Date(timeMs).toISOString()
  } catch (error) {
    return `${timeMs}`
  }
}

function formatFrame(frame: CrashFrame, index: number): string {
  const symbol: string = frame.symbol ?? ''
  const file: string = frame.file ?? ''
  const packageName: string = frame.packageName ?? ''
  const pc: string = frame.pc ?? ''
  const buildId: string = frame.buildId ?? ''
  let location: string = file
  if (packageName.length > 0) {
    location = location.length > 0 ? `${packageName}/${file}` : packageName
  }
  if (frame.line !== undefined) {
    location = `${location}:${frame.line}`
    if (frame.column !== undefined) {
      location = `${location}:${frame.column}`
    }
  }
  let line: string = `#${index}`
  if (symbol.length > 0) {
    line = `${line} ${symbol}`
  }
  if (location.length > 0) {
    line = `${line} (${location})`
  }
  if (pc.length > 0) {
    line = `${line} pc=${pc}`
  }
  if (frame.offset !== undefined) {
    line = `${line}+${frame.offset}`
  }
  if (buildId.length > 0) {
    line = `${line} buildId=${buildId}`
  }
  return line
}

function formatFrames(frames: Array<CrashFrame> | undefined): string {
  if (frames === undefined || frames.length === 0) {
    return ''
  }
  let text: string = ''
  for (let i = 0; i < frames.length; i++) {
    if (i > 0) {
      text = `${text}\n`
    }
    text = `${text}${formatFrame(frames[i], i)}`
  }
  return text
}

function formatThreads(threads: Array<CrashThread> | undefined): string {
  if (threads === undefined || threads.length === 0) {
    return ''
  }
  let text: string = ''
  for (let i = 0; i < threads.length; i++) {
    const thread: CrashThread = threads[i]
    if (i > 0) {
      text = `${text}\n`
    }
    text = `${text}线程 ${textOf(thread.thread_name)} tid=${textOf(thread.tid)}\n${formatFrames(thread.frames)}`
  }
  return text
}

function formatMemory(memory: CrashMemory | undefined): string {
  if (memory === undefined) {
    return ''
  }
  return `rss=${textOf(memory.rss ?? memory.rss_kb)} avail=${textOf(memory.sys_avail_mem)} free=${textOf(memory.sys_free_mem)} total=${textOf(memory.sys_total_mem)} vss=${textOf(memory.vss_kb)} heap=${textOf(memory.vm_heap_kb)}`
}

function readFileLimited(path: string): string {
  let file: fs.File | undefined = undefined
  try {
    if (!fs.accessSync(path, fs.AccessModeType.EXIST)) {
      return `故障日志不存在: ${path}`
    }
    const stats: fs.Stat = fs.statSync(path)
    const fileSize: number = stats.size
    const readSize: number = fileSize > MAX_EXTERNAL_LOG_BYTES ? MAX_EXTERNAL_LOG_BYTES : fileSize
    file = fs.openSync(path, fs.OpenMode.READ_ONLY)
    const buffer: ArrayBuffer = new ArrayBuffer(readSize)
    fs.readSync(file.fd, buffer, { offset: 0, length: readSize })
    const decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { ignoreBOM: true })
    let text: string = decoder.decodeToString(new Uint8Array(buffer))
    if (fileSize > MAX_EXTERNAL_LOG_BYTES) {
      text = `${text}\n[故障日志已截断，原始大小 ${fileSize} 字节]`
    }
    return text
  } catch (error) {
    const err = error as Error
    return `读取故障日志失败: ${path} ${err.message ?? ''}`
  } finally {
    if (file !== undefined) {
      try {
        fs.closeSync(file)
      } catch (error) {
        hilog.warn(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '%{public}s', `关闭故障日志失败: ${path}`)
      }
    }
  }
}

function readExternalLogs(paths: Array<string> | undefined): string {
  if (paths === undefined || paths.length === 0) {
    return ''
  }
  let text: string = ''
  for (let i = 0; i < paths.length; i++) {
    if (i > 0) {
      text = `${text}\n`
    }
    text = `${text}----- ${paths[i]} -----\n${readFileLimited(paths[i])}`
  }
  return text
}

function deleteExternalLogs(paths: Array<string> | undefined): void {
  if (paths === undefined) {
    return
  }
  for (let i = 0; i < paths.length; i++) {
    const path: string = paths[i]
    try {
      if (fs.accessSync(path, fs.AccessModeType.EXIST)) {
        fs.unlinkSync(path)
      }
    } catch (error) {
      const err = error as Error
      hilog.warn(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '%{public}s', `删除故障日志失败: ${path} ${err.message ?? ''}`)
    }
  }
}

function ensureCrashDir(context: common.Context): string {
  const dir: string = `${context.filesDir}/${CRASH_LOG_DIR_NAME}`
  try {
    if (!fs.accessSync(dir, fs.AccessModeType.EXIST)) {
      fs.mkdirSync(dir)
    }
  } catch (error) {
    hilog.warn(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '%{public}s', `创建故障目录失败: ${(error as Error).message}`)
    throw error as Error
  }
  return dir
}

function writeCrashFile(context: common.Context, content: string): string {
  const dir: string = ensureCrashDir(context)
  const filePath: string = `${dir}/${CRASH_LOG_FILE_NAME}`
  let file: fs.File | undefined = undefined
  try {
    file = fs.openSync(filePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
    fs.writeSync(file.fd, content)
    fs.fsyncSync(file.fd)
  } catch (error) {
    hilog.error(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '%{public}s', `写入故障日志失败: ${(error as Error).message}`)
    throw error as Error
  } finally {
    if (file) {
      try {
        fs.closeSync(file)
      } catch (e) {
        hilog.warn(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '%{public}s', `关闭故障日志失败: ${(e as Error).message}`)
      }
    }
  }
  return filePath
}

function logChunked(content: string): void {
  if (content.length === 0) {
    hilog.error(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '%{public}s', '(empty)')
    return
  }
  let offset: number = 0
  let part: number = 1
  const total: number = Math.ceil(content.length / HILOG_CHUNK_SIZE)
  while (offset < content.length) {
    const chunk: string = content.substring(offset, offset + HILOG_CHUNK_SIZE)
    hilog.error(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '[%{public}d/%{public}d] %{public}s', part, total, chunk)
    offset += HILOG_CHUNK_SIZE
    part += 1
  }
}

export function crashTypeText(eventInfo: hiAppEvent.AppEventInfo): string {
  return textOf(paramsOf(eventInfo).crash_type)
}

export function crashExceptionName(eventInfo: hiAppEvent.AppEventInfo): string {
  const exception: CrashException | undefined = paramsOf(eventInfo).exception
  if (exception === undefined) {
    return ''
  }
  if (exception.name !== undefined && exception.name.length > 0) {
    return exception.name
  }
  const signal: CrashSignal | undefined = exception.signal
  if (signal !== undefined) {
    return `signal ${textOf(signal.signo)}`
  }
  return textOf(paramsOf(eventInfo).crash_type)
}

export function crashExceptionMessage(eventInfo: hiAppEvent.AppEventInfo): string {
  const exception: CrashException | undefined = paramsOf(eventInfo).exception
  if (exception === undefined) {
    return ''
  }
  return textOf(exception.message)
}

export function crashStackText(eventInfo: hiAppEvent.AppEventInfo): string {
  const params: CrashEventParams = paramsOf(eventInfo)
  const exception: CrashException | undefined = params.exception
  if (exception !== undefined && exception.stack !== undefined && exception.stack.length > 0) {
    return exception.stack
  }
  const frameText: string = formatFrames(exception?.frames)
  if (frameText.length > 0) {
    return frameText
  }
  const threadText: string = formatThreads(params.threads)
  if (threadText.length > 0) {
    return threadText
  }
  return ''
}

export function formatCrashEvent(eventInfo: hiAppEvent.AppEventInfo, includeExternalLog: boolean): string {
  const params: CrashEventParams = paramsOf(eventInfo)
  const exception: CrashException | undefined = params.exception
  const signal: CrashSignal | undefined = exception?.signal
  const hilogLines: Array<string> | undefined = params.hilog
  let hilogText: string = ''
  if (hilogLines !== undefined) {
    for (let i = 0; i < hilogLines.length; i++) {
      if (i > 0) {
        hilogText = `${hilogText}\n`
      }
      hilogText = `${hilogText}${hilogLines[i]}`
    }
  }

  let report: string = ''
  report += `崩溃时间: ${formatTime(params.time)} (${textOf(params.time)})\n`
  report += `崩溃类型: ${textOf(params.crash_type)}\n`
  report += `应用包名: ${textOf(params.bundle_name)}\n`
  report += `应用版本: ${textOf(params.bundle_version)}\n`
  report += `版本类型: ${textOf(params.release_type)}\n`
  report += `进程名: ${textOf(params.process_name)}\n`
  report += `进程ID: ${textOf(params.pid)}\n`
  report += `用户ID: ${textOf(params.uid)}\n`
  report += `前台运行: ${textOf(params.foreground)}\n`
  report += `进程存活: ${textOf(params.process_life_time)} 秒\n`
  report += `故障特征: ${textOf(params.uuid)}\n`
  report += `CPU ABI: ${textOf(params.cpu_abi)}\n`
  report += `错误名称: ${crashExceptionName(eventInfo)}\n`
  report += `错误信息: ${crashExceptionMessage(eventInfo)}\n`
  report += `异常线程: ${textOf(exception?.thread_name)} tid=${textOf(exception?.tid)}\n`
  if (signal !== undefined) {
    report += `信号: signo=${textOf(signal.signo)} code=${textOf(signal.code)} address=${textOf(signal.address)}\n`
  }
  const memoryText: string = formatMemory(params.memory)
  if (memoryText.length > 0) {
    report += `内存信息: ${memoryText}\n`
  }
  report += `日志超限: ${textOf(params.log_over_limit)}\n`
  report += `调用栈:\n${crashStackText(eventInfo)}\n`
  const threadText: string = formatThreads(params.threads)
  if (threadText.length > 0 && params.crash_type === 'NativeCrash') {
    report += `全线程调用栈:\n${threadText}\n`
  }
  if (hilogText.length > 0) {
    report += `崩溃前 hilog:\n${hilogText}\n`
  }
  if (includeExternalLog) {
    const externalText: string = readExternalLogs(params.external_log)
    if (externalText.length > 0) {
      report += `完整故障日志:\n${externalText}\n`
    }
  } else if (params.external_log !== undefined && params.external_log.length > 0) {
    report += `故障日志路径: ${params.external_log.join(', ')}\n`
  }
  try {
    report += `原始事件: ${JSON.stringify(eventInfo.params)}\n`
  } catch (error) {
    report += '原始事件: 序列化失败\n'
  }
  return report
}

export function recordCrashEvents(context: common.Context, groups: Array<hiAppEvent.AppEventGroup>): void {
  try {
    let report: string = ''
    report += '===== ClashBox 崩溃详情 =====\n'
    report += `记录时间: ${new Date().toISOString()}\n`
    report += `设备型号: ${deviceInfo.marketName} (${deviceInfo.deviceType})\n`
    report += `系统版本: ${deviceInfo.displayVersion}\n`
    report += `内部版本: ${deviceInfo.osFullName}\n`
    report += `SDK: ${deviceInfo.sdkApiVersion}\n`

    const externalPaths: Array<string> = []
    let eventCount: number = 0
    for (let g = 0; g < groups.length; g++) {
      const infos: Array<hiAppEvent.AppEventInfo> = groups[g].appEventInfos
      for (let i = 0; i < infos.length; i++) {
        eventCount += 1
        report += `\n----- 崩溃事件 ${eventCount} -----\n`
        report += formatCrashEvent(infos[i], true)
        const paths: Array<string> | undefined = paramsOf(infos[i]).external_log
        if (paths !== undefined) {
          for (let p = 0; p < paths.length; p++) {
            externalPaths.push(paths[p])
          }
        }
      }
    }

    let savedPath: string = ''
    try {
      savedPath = writeCrashFile(context, report)
      report += `\n崩溃详情已保存: ${savedPath}\n`
    } catch (error) {
      const err = error as Error
      hilog.error(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '%{public}s', `保存崩溃详情失败: ${err.message ?? ''}`)
    }

    AppStorage.setOrCreate('crashLogText', report)
    hilog.error(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '%{public}s', '===== APP_CRASH begin =====')
    logChunked(report)
    hilog.error(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '%{public}s', '===== APP_CRASH end =====')

    if (savedPath.length > 0) {
      deleteExternalLogs(externalPaths)
    }
  } catch (error) {
    const err = error as Error
    hilog.error(CRASH_LOG_DOMAIN, CRASH_LOG_TAG, '%{public}s',
      `记录崩溃详情失败: ${err.message ?? ''} ${err.stack ?? ''}`)
  }
}

export function storedCrashLogText(): string {
  const stored: string | undefined = AppStorage.get<string>('crashLogText')
  if (stored !== undefined && stored.length > 0) {
    return stored
  }
  return ''
}
