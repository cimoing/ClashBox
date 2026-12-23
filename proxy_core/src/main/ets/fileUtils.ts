
import  fs from  "@ohos.file.fs"
import { fileUri } from "@kit.CoreFileKit";

export async  function readFileUri(uri: string, tempPath: string): Promise<Uint8Array | null> {
  fs.copy(uri, fileUri.getUriFromPath(tempPath))
  return await readFile(tempPath)
}

export async function readFile(filePath: string): Promise<Uint8Array | null> {
  if(!await fs.access(filePath))
    return null;
  const file = await fs.open(filePath)
  const stats = await fs.stat(filePath)
  let bufSize = stats.size;
  let buf = new ArrayBuffer(bufSize);
  await fs.read(file.fd, buf, { offset: 0, length: bufSize });
  await fs.close(file);
  return new Uint8Array(buf);
}
export async function readText(filePath: string): Promise<string>{
  if(!await fs.access(filePath))
    return "";
  return await fs.readText(filePath)
}
export function writeFile(filePath: string, data: Uint8Array | null) {
  if(data != null && data.byteLength > 0){
    const file = fs.openSync(filePath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC)
    try {
      fs.writeSync(file.fd, data.buffer);
      fs.fsyncSync(file.fd)
    } finally {
      fs.closeSync(file);
    }
  }
}

const COPY_CHUNK_SIZE = 1024 * 1024

/** 使用固定大小缓冲区复制文件，避免把整份 GEO 资源读入 ArkTS 堆。 */
export async function copyFileInChunks(sourcePath: string, destinationPath: string): Promise<void> {
  const source = await fs.open(sourcePath, fs.OpenMode.READ_ONLY)
  const temporaryPath = `${destinationPath}.tmp`
  let destination: fs.File | undefined
  const buffer = new ArrayBuffer(COPY_CHUNK_SIZE)
  let offset = 0
  try {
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
      await fs.close(destination)
    }
    try {
      await fs.unlink(temporaryPath)
    } catch (_) {
    }
    throw error
  } finally {
    await fs.close(source)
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
