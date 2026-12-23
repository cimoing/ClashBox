import * as meow from 'libmeow.so';

export function initClash(path: string, version: string, workerThreads: number): void {
  meow.initClash(path, version, workerThreads)
}

export function startIpc(path: string): void {
  meow.startIpc(path)
}

export function startTun(fd: number, callback: (id: number, fd: number) => void): number {
  return meow.startTun(fd, callback)
}

export function getVpnOptions(): string {
  return meow.getVpnOptions()
}

export function setFdMap(fd: number): void {
  meow.setFdMap(fd)
}

export function stopTun(): void {
  meow.stopTun()
}

export function forceGc(): void {
  meow.forceGc()
}

export function startListener(): void {
  meow.startListener()
}

export function stopListener(): void {
  meow.stopListener()
}

export function updateDns(dnsList: string): void {
  meow.updateDns(dnsList)
}

export function closeConnections(): string {
  return meow.closeConnections()
}

export function closeConnection(connectionId: string): string {
  return meow.closeConnection(connectionId)
}

export function getProxies(): string {
  return meow.getProxies()
}

export function getTraffic(): string {
  return meow.getTraffic()
}

export function getTotalTraffic(): string {
  return meow.getTotalTraffic()
}

export function startLog(callback: (message: string, value: string) => void): string {
  return meow.startLog(callback)
}

export function getExternalProviders(): string {
  return meow.getExternalProviders()
}

export function asyncTestDelay(paramsString: string): Promise<string> {
  return meow.asyncTestDelay(paramsString)
}

export function updateConfig(paramsString: string): Promise<string> {
  return meow.updateConfig(paramsString)
}

export function changeProxy(params: string): Promise<string> {
  return meow.changeProxy(params)
}

export function updateExternalProvider(name: string): Promise<string> {
  return meow.updateExternalProvider(name)
}

export function getCountryCode(ip: string): Promise<string> {
  return meow.getCountryCode(ip)
}

export function updateGeoData(type: string, name: string): Promise<string> {
  return meow.updateGeoData(type, name)
}

export function sideLoadExternalProvider(name: string, data: Uint8Array): Promise<string> {
  return meow.sideLoadExternalProvider(name, data)
}

export function getConnections(): Promise<string> {
  return meow.getConnections()
}

export function validateConfig(paramsString: string): Promise<string> {
  return meow.validateConfig(paramsString)
}

export function registerMessage(callback: (message: string, value: string) => void): void {
  meow.registerMessage(callback)
}

export function getRequestList(): string {
  return meow.getRequestList()
}

export function clearRequestList(): string {
  return meow.clearRequestList()
}
