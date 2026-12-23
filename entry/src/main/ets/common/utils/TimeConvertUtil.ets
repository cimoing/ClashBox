

import { AppContext } from './AppContext'

/** 读取本地化字符串，避免已废弃的全局 getContext() 与 getStringSync(Resource)。 */
function localizedString(resource: Resource, fallback: string): string {
  try {
    return AppContext.get().resourceManager.getStringSync(resource.id) || fallback
  } catch (_) {
    return fallback
  }
}

function toTimestamp(dateString: string): number {
  const timestampMs = new Date(dateString.split("Z")[0].slice(0, -3) + "Z").getTime();

  // 转换为秒级时间戳（如果需要）
  const timestampSec = Math.floor(timestampMs / 1000);
  return timestampMs
}

/**
 * 时间戳转化计算间隔工具
 * @param timeStamp 传入的时间戳
 */
export function convertTime(timeStamp: number | string): string {
 if(typeof timeStamp == "string")
    timeStamp = toTimestamp(timeStamp)
 if(timeStamp <= 0) {
   // 如果时间戳小于等于0
   return localizedString($r('app.string.now'), '刚刚')
 } else {
   const currentTimeStamp = new Date().getTime()
   // 将时间戳转化为秒
   const timeDifference = (currentTimeStamp - timeStamp) / 1000

   if (timeDifference < 60) {
     return localizedString($r('app.string.now'), '刚刚')
   } else if (timeDifference < 3600) {
     return `${Math.floor(timeDifference / 60)}${localizedString($r('app.string.minutes_ago'), '分钟前')}`
   } else if (timeDifference < 86400) {
     return `${Math.floor(timeDifference / 3600)}${localizedString($r('app.string.hours_ago'), '小时前')}`
   } else if (timeDifference < 604800) {
     return `${Math.floor(timeDifference / 86400)}${localizedString($r('app.string.days_ago'), '天前')}`
   } else if (timeDifference < 2592000) {
     return `${Math.floor(timeDifference / 604800)}${localizedString($r('app.string.weeks_ago'), '周前')}`
   }  else if (timeDifference < 31536000) {
     return `${Math.floor(timeDifference / 2592000)}${localizedString($r('app.string.months_ago'), '个月前')}`
   }else {
     return `${Math.floor(timeDifference / 3153600)}${localizedString($r('app.string.years_ago'), '年前')}`
   }
 }
}

/**
 * 时间戳转化日常时间工具 XXXX-XX-XX XX:XX:XX
 * @param timestamp 传入的时间戳
 */
export function timestampToDateTime(timestamp: number | string): string {
  if(typeof timestamp == "string")
    timestamp = toTimestamp(timestamp)
  const date = new Date(timestamp)
  const year = date.getFullYear()
  const month = (date.getMonth() + 1).toString().padStart(2, '0')
  const day = date.getDate().toString().padStart(2, '0')
  const hours = date.getHours().toString().padStart(2, '0')
  const minutes = date.getMinutes().toString().padStart(2, '0')
  const seconds = date.getSeconds().toString().padStart(2, '0')

  return `${year}-${month}-${day} ${hours}:${minutes}:${seconds}`
}

/**
 * 数字转换成时间格式
 * @param isTextStyle 是否为文本样式（XX小时XX分）(默认否)
 */
export function number2Time(number: number, isTextStyle: boolean = false) {
  const hours = Math.floor(number / 3600000)
  const minutes = Math.floor((number % 3600000) / 60000)
  const seconds = Math.floor((number % 60000) / 1000)

  if (isTextStyle) {
    return `${hours}小时${minutes}分${seconds}秒`
  } else {
    return `${hours.toString().padStart(2, '0')}:${minutes.toString().padStart(2, '0')}:${seconds.toString().padStart(2, '0')}`
  }
}