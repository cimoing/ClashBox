import { common } from '@kit.AbilityKit';
import fs from '@ohos.file.fs';

const profilesDirectoryName = "/profiles";

async function pathExists(dir: string): Promise<boolean> {
  try {
    return await fs.access(dir, fs.AccessModeType.EXIST)
  } catch (e) {
    return false
  }
}

/** 并发安全地确保目录存在：忽略并发创建时的 EEXIST，但目录仍不存在则抛出真实错误。 */
async function ensureDir(dir: string): Promise<void> {
  if (await pathExists(dir)) {
    return
  }
  try {
    await fs.mkdir(dir)
  } catch (e) {
    if (!await pathExists(dir)) {
      throw e as Error
    }
  }
}

export async function getHome(context: common.Context | undefined): Promise<string> {
  let home = context?.filesDir + "/ClashBox"
  await ensureDir(home)
  return home
}

export async function getProfilesPath(context: common.Context | undefined): Promise<string> {
  let dir = await getHome(context) + profilesDirectoryName
  await ensureDir(dir)
  return dir
}

export async function getProfilePath(context: common.Context | undefined, id: string) {
  return await getProfileDir(context, id) + `/config.yaml`
}

export async function getProfileDir(context: common.Context | undefined, id: string) {
  const directory = await getProfilesPath(context);
  // 兼容ClashMeta 核心的文件目录
  const target = directory + `/${id}`
  await ensureDir(target)
  return target
}
