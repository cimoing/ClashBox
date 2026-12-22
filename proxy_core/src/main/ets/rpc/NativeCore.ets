import * as flclash from 'libflclash.so';
import * as meow from 'libmeow.so';

export enum NativeCoreKind {
  Mihomo = 0,
  MeowRs = 3
}

let currentKind: NativeCoreKind = NativeCoreKind.Mihomo

export function setNativeCore(kind: number | undefined): void {
  currentKind = kind === NativeCoreKind.MeowRs ? NativeCoreKind.MeowRs : NativeCoreKind.Mihomo
}

export function nativeCoreName(): string {
  return currentKind === NativeCoreKind.MeowRs ? 'meow-rs' : 'mihomo'
}

function useMeow(): boolean {
  return currentKind === NativeCoreKind.MeowRs
}

export function initClash(path: string, version: string): void {
  if (useMeow()) {
    meow.initClash(path, version)
  } else {
    flclash.initClash(path, version)
  }
}

export function startIpc(path: string): void {
  if (useMeow()) {
    meow.startIpc(path)
  } else {
    flclash.startIpc(path)
  }
}

export function startTun(fd: number, callback: (id: number, fd: number) => void): number {
  if (useMeow()) {
    return meow.startTun(fd, callback)
  }
  return flclash.startTun(fd, callback)
}

export function getVpnOptions(): string {
  if (useMeow()) {
    return meow.getVpnOptions()
  }
  return flclash.getVpnOptions()
}

export function setFdMap(fd: number): void {
  if (useMeow()) {
    meow.setFdMap(fd)
  } else {
    flclash.setFdMap(fd)
  }
}

export function stopTun(): void {
  if (useMeow()) {
    meow.stopTun()
  } else {
    flclash.stopTun()
  }
}

export function forceGc(): void {
  if (useMeow()) {
    meow.forceGc()
  } else {
    flclash.forceGc()
  }
}

export function startListener(): void {
  if (useMeow()) {
    meow.startListener()
  } else {
    flclash.startListener()
  }
}

export function stopListener(): void {
  if (useMeow()) {
    meow.stopListener()
  } else {
    flclash.stopListener()
  }
}

export function updateDns(dnsList: string): void {
  if (useMeow()) {
    meow.updateDns(dnsList)
  } else {
    flclash.updateDns(dnsList)
  }
}

export function closeConnections(): string {
  if (useMeow()) {
    return meow.closeConnections()
  }
  return flclash.closeConnections()
}

export function closeConnection(connectionId: string): string {
  if (useMeow()) {
    return meow.closeConnection(connectionId)
  }
  return flclash.closeConnection(connectionId)
}

export function getProxies(): string {
  if (useMeow()) {
    return meow.getProxies()
  }
  return flclash.getProxies()
}

export function getTraffic(): string {
  if (useMeow()) {
    return meow.getTraffic()
  }
  return flclash.getTraffic()
}

export function getTotalTraffic(): string {
  if (useMeow()) {
    return meow.getTotalTraffic()
  }
  return flclash.getTotalTraffic()
}

export function startLog(callback: (message: string, value: string) => void): string {
  if (useMeow()) {
    return meow.startLog(callback)
  }
  return flclash.startLog(callback)
}

export function getExternalProviders(): string {
  if (useMeow()) {
    return meow.getExternalProviders()
  }
  return flclash.getExternalProviders()
}

export function asyncTestDelay(paramsString: string): Promise<string> {
  if (useMeow()) {
    return meow.asyncTestDelay(paramsString)
  }
  return flclash.asyncTestDelay(paramsString)
}

export function updateConfig(paramsString: string): Promise<string> {
  if (useMeow()) {
    return meow.updateConfig(paramsString)
  }
  return flclash.updateConfig(paramsString)
}

export function changeProxy(params: string): Promise<string> {
  if (useMeow()) {
    return meow.changeProxy(params)
  }
  return flclash.changeProxy(params)
}

export function updateExternalProvider(name: string): Promise<string> {
  if (useMeow()) {
    return meow.updateExternalProvider(name)
  }
  return flclash.updateExternalProvider(name)
}

export function getCountryCode(ip: string): Promise<string> {
  if (useMeow()) {
    return meow.getCountryCode(ip)
  }
  return flclash.getCountryCode(ip)
}

export function updateGeoData(type: string, name: string): Promise<string> {
  if (useMeow()) {
    return meow.updateGeoData(type, name)
  }
  return flclash.updateGeoData(type, name)
}

export function sideLoadExternalProvider(name: string, data: Uint8Array): Promise<string> {
  if (useMeow()) {
    return meow.sideLoadExternalProvider(name, data)
  }
  return flclash.sideLoadExternalProvider(name, data)
}

export function getConnections(): Promise<string> {
  if (useMeow()) {
    return meow.getConnections()
  }
  return flclash.getConnections()
}

export function validateConfig(paramsString: string): Promise<string> {
  if (useMeow()) {
    return meow.validateConfig(paramsString)
  }
  return flclash.validateConfig(paramsString)
}

export function registerMessage(callback: (message: string, value: string) => void): void {
  if (useMeow()) {
    meow.registerMessage(callback)
  } else {
    flclash.registerMessage(callback)
  }
}

export function getRequestList(): string {
  if (useMeow()) {
    return meow.getRequestList()
  }
  return flclash.getRequestList()
}

export function clearRequestList(): string {
  if (useMeow()) {
    return meow.clearRequestList()
  }
  return flclash.clearRequestList()
}
