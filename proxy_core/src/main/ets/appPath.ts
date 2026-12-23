import { Context } from '@kit.AbilityKit';
import fs from '@ohos.file.fs';

const profilesDirectoryName = "/profiles";


/** 并发安全地确保目录存在：忽略并发创建时的 EEXIST，但目录仍不存在则抛出真实错误。 */
async function ensureDir(dir: string): Promise<void> {
  if (await fs.access(dir, fs.AccessModeType.EXIST)) {
    return
  }
  try {
    await fs.mkdir(dir)
  } catch (e) {
    if (!await fs.access(dir, fs.AccessModeType.EXIST)) {
      throw e as Error
    }
  }
}

export async function getHome(context: Context | undefined): Promise<string>{
  let home = context?.filesDir + "/ClashBox"
  await ensureDir(home)
  return home
}
export async function getProfilesPath(context: Context | undefined): Promise<string> {
  let dir = await getHome(context) + profilesDirectoryName
  await ensureDir(dir)
  return dir
}
export async function getProfilePath(context: Context | undefined, id: string) {
  return await getProfileDir(context, id) + `/config.yaml`
}
export async function getProfileDir(context: Context | undefined, id: string) {
  const directory = await getProfilesPath(context);
  // 兼容ClashMeta 核心的文件目录
  const target = directory + `/${id}`
  await ensureDir(target)
  return target
}
