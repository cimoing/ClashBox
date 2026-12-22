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

function core() {
  return currentKind === NativeCoreKind.MeowRs ? meow : flclash
}

export function initClash(path: string, version: string): void {
  core().initClash(path, version)
}

export function startIpc(path: string): void {
  core().startIpc(path)
}

export function startTun(fd: number, callback: (id: number, fd: number) => void): number {
  return core().startTun(fd, callback)
}

export function getVpnOptions(): string {
  return core().getVpnOptions()
}

export function setFdMap(fd: number): void {
  core().setFdMap(fd)
}

export function stopTun(): void {
  core().stopTun()
}

export function forceGc(): void {
  core().forceGc()
}

export function startListener(): void {
  core().startListener()
}

export function stopListener(): void {
  core().stopListener()
}

export function updateDns(dnsList: string): void {
  core().updateDns(dnsList)
}

export function closeConnections(): string {
  return core().closeConnections()
}

export function closeConnection(connectionId: string): string {
  return core().closeConnection(connectionId)
}

export function getProxies(): string {
  return core().getProxies()
}

export function getTraffic(): string {
  return core().getTraffic()
}

export function getTotalTraffic(): string {
  return core().getTotalTraffic()
}

export function startLog(callback: (message: string, value: string) => void): string {
  return core().startLog(callback)
}

export function getExternalProviders(): string {
  return core().getExternalProviders()
}

export function asyncTestDelay(paramsString: string): Promise<string> {
  return core().asyncTestDelay(paramsString)
}

export function updateConfig(paramsString: string): Promise<string> {
  return core().updateConfig(paramsString)
}

export function changeProxy(params: string): Promise<string> {
  return core().changeProxy(params)
}

export function updateExternalProvider(name: string): Promise<string> {
  return core().updateExternalProvider(name)
}

export function getCountryCode(ip: string): Promise<string> {
  return core().getCountryCode(ip)
}

export function updateGeoData(type: string, name: string): Promise<string> {
  return core().updateGeoData(type, name)
}

export function sideLoadExternalProvider(name: string, data: Uint8Array): Promise<string> {
  return core().sideLoadExternalProvider(name, data)
}

export function getConnections(): Promise<string> {
  return core().getConnections()
}

export function validateConfig(paramsString: string): Promise<string> {
  return core().validateConfig(paramsString)
}

export function registerMessage(callback: (message: string, value: string) => void): void {
  core().registerMessage(callback)
}

export function getRequestList(): string {
  return core().getRequestList()
}

export function clearRequestList(): string {
  return core().clearRequestList()
}
