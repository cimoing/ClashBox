import { Logger } from './utils/Logger'

import  fs from  "@ohos.file.fs"
import { fileUri } from "@kit.CoreFileKit";

function logFileError(action: string, path: string, error: Error): void {
  Logger.warn('FileUtils', `[FileUtils] ${action} failed path=${path} err=${error.name}: ${error.message}`)
}

export async function readFileUri(uri: string, tempPath: string): Promise<Uint8Array | null> {
  try {
    fs.copy(uri, fileUri.getUriFromPath(tempPath))
  } catch (e) {
    logFileError('copy uri', tempPath, e as Error)
    return null
  }
  return await readFile(tempPath)
}

export async function readFile(filePath: string): Promise<Uint8Array | null> {
  let exists = false
  try {
    exists = await fs.access(filePath)
  } catch (e) {
    logFileError('access', filePath, e as Error)
    return null
  }
  if (!exists) {
    return null
  }
  let file: fs.File | undefined
  try {
    file = await fs.open(filePath, fs.OpenMode.READ_ONLY)
    const stats = await fs.stat(filePath)
    const bufSize = stats.size
    const buf = new ArrayBuffer(bufSize)
    if (bufSize > 0) {
      await fs.read(file.fd, buf, { offset: 0, length: bufSize })
    }
    return new Uint8Array(buf)
  } catch (e) {
    logFileError('read', filePath, e as Error)
    return null
  } finally {
    if (file) {
      try {
        await fs.close(file)
      } catch (e) {
        logFileError('close', filePath, e as Error)
      }
    }
  }
}

export async function readText(filePath: string): Promise<string> {
  let exists = false
  try {
    exists = await fs.access(filePath)
  } catch (e) {
    logFileError('access', filePath, e as Error)
    return ""
  }
  if (!exists) {
    return ""
  }
  try {
    return await fs.readText(filePath)
  } catch (e) {
    logFileError('readText', filePath, e as Error)
    return ""
  }
}

export function writeFile(filePath: string, data: Uint8Array | null): void {
  if (data == null || data.byteLength === 0) {
    return
  }
  let file: fs.File | undefined
  try {
    file = fs.openSync(filePath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC)
    fs.writeSync(file.fd, data.buffer)
    fs.fsyncSync(file.fd)
  } catch (e) {
    logFileError('write', filePath, e as Error)
  } finally {
    if (file) {
      try {
        fs.closeSync(file)
      } catch (e) {
        logFileError('close', filePath, e as Error)
      }
    }
  }
}

const COPY_CHUNK_SIZE = 1024 * 1024

/** 使用固定大小缓冲区复制文件，避免把整份 GEO 资源读入 ArkTS 堆。 */
export async function copyFileInChunks(sourcePath: string, destinationPath: string): Promise<void> {
  const temporaryPath = `${destinationPath}.tmp`
  let source: fs.File | undefined
  let destination: fs.File | undefined
  const buffer = new ArrayBuffer(COPY_CHUNK_SIZE)
  let offset = 0
  try {
    source = await fs.open(sourcePath, fs.OpenMode.READ_ONLY)
    destination = await fs.open(temporaryPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC)
    while (true) {
      const readLength = await fs.read(source.fd, buffer, { length: COPY_CHUNK_SIZE })
      if (readLength <= 0) {
        break
      }
      let written = 0
      // read() 的 offset 是相对当前文件指针；省略 offset 可连续读取下一块。
      // 写入同理，但短写时必须用本块内的 slice，不能把 written 当成文件偏移。
      while (written < readLength) {
        const chunk = buffer.slice(written, readLength)
        written += await fs.write(destination.fd, chunk)
      }
      offset += readLength
    }
    const sourceSize = (await fs.stat(sourcePath)).size
    if (offset !== sourceSize) {
      throw new Error(`GEO 分块复制不完整：${offset}/${sourceSize}`)
    }
    await fs.fsync(destination.fd)
    await fs.close(destination)
    destination = undefined
    fs.renameSync(temporaryPath, destinationPath)
  } catch (error) {
    if (destination) {
      try {
        await fs.close(destination)
      } catch (e) {
        logFileError('close destination', temporaryPath, e as Error)
      }
    }
    try {
      await fs.unlink(temporaryPath)
    } catch (_) {
    }
    throw error as Error
  } finally {
    if (source) {
      try {
        await fs.close(source)
      } catch (e) {
        logFileError('close source', sourcePath, e as Error)
      }
    }
  }
}

 /**
 * 解码 Unicode 转义字符串
 * 支持 \uXXXX 格式（包括代理对 \uD83D\uDE00 → emoji）
 */
export function decodeUnicodeEscape(str: string): string {
  return str.replace(/\\u([0-9a-fA-F]{4})/g, (_, hex) => {
    return String.fromCharCode(parseInt(hex, 16));
  });
}
