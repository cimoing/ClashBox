import { Logger } from './utils/Logger'
import { Context } from '@kit.AbilityKit';
import fs from '@ohos.file.fs';
const profilesDirectoryName = "/profiles";


export async function getHome(context: Context | undefined): Promise<string>{
  let home = context?.filesDir + "/ClashBox"
  try {
    if (!await fs.access(home, fs.AccessModeType.EXIST)){
      await fs.mkdir(home)
    }
  } catch (e) {
    Logger.error('AppPath', `getHome mkdir failed: ${home}, err=${String(e)}`)
    throw e as Error
  }
  return home
}
export async function getProfilesPath(context: Context | undefined): Promise<string> {
  let dir = await getHome(context) + profilesDirectoryName
  try {
    if(!await fs.access(dir, fs.AccessModeType.EXIST)){
      await fs.mkdir(dir)
    }
  } catch (e) {
    Logger.error('AppPath', `getProfilesPath mkdir failed: ${dir}, err=${String(e)}`)
    throw e as Error
  }
  return dir
}
export async function getProfilePath(context: Context | undefined, id: string) {
  return await getProfileDir(context, id) + `/config.yaml`
}
export async function getProfileDir(context: Context | undefined, id: string) {
  const directory = await getProfilesPath(context);
  // 兼容ClashMeta 核心的文件目录
  try {
    if(!await fs.access(directory + `/${id}`, fs.AccessModeType.EXIST)){
      await fs.mkdir(directory + `/${id}`)
    }
  } catch (e) {
    Logger.error('AppPath', `getProfileDir mkdir failed: ${directory}/${id}, err=${String(e)}`)
    throw e as Error
  }
  return directory + `/${id}`
}