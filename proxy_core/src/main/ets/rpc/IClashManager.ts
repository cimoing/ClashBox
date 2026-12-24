import { TunnelState, UpdateConfigParams } from "../models/ClashConfig";
import {
  LogInfo,
  OverrideSlot, Provider, ProviderType, ProxyGroup,
  ProxyMode,
  ProxySort, SubscriptionInfo} from "../models/Common";

export enum ClashRpcType{
  queryTrafficNow,
  queryTunnelState,
  queryTrafficTotal,
  queryProxyGroup,
  queryProviders,
  changeProxy,
  healthCheck,
  updateProvider,
  uploadProvider,
  queryConnections,
  closeConnection,
  clearConnections,
  load,
  startClash,
  stopClash,
  validConfig,
  reset,
  getCountryCode,
  updateGeoData,
  registerOnMessage,
  getRequestList,
  clearRequestList,
  setLogObserver,
  stopLogObserver,
  vpnOptions,
  setOptionState,
  GetVpnRunTime,
  VpnConfigInited,
  SetNetInterfaces,
  downloadConfig,
  SetSystemDns,
  healthCheckAll,
  healthCheckBatch,
  GetVersion,
  /** 查询 :vpn 扩展进程内真实 TUN 运行状态（走 ClashBox.sock，不下发内核 clash_go.sock） */
  queryVpnRunning
}

export interface AccessControl{
  mode: string // AcceptSelected or other
  acceptList: string[]
  rejectList: string[]
}
export interface VpnRawOptions{
  tunIp: string
  ipv6?: boolean
  routeAddress?: string[]
  accessControl: AccessControl
  /** 最大传输单元: VPN 层 VpnConfig.mtu, 缺省 1400 */
  mtu?: number
}

export interface HealthCheckBatchParams{
  "proxy-names": string[]
  timeout: number
  "test-url": string
}

export interface HealthCheckResult {
  name: string
  value: number
  error?: string
}


export interface IClashManager {

  queryProxyGroups(model: ProxyMode): Promise<ProxyGroup[]>;
  changeProxy(group: string, name: string): Promise<string>;

  queryProviders(): Promise<Provider[]>;
  updateProvider(provider: Provider): Promise<string>;

  healthCheck(group: string, timeout?: number, testUrl?: string): Promise<HealthCheckResult>;
  loadConfig(path: UpdateConfigParams): Promise<string>;
  setLogObserver(observer: (log: LogInfo) => void): Promise<() => void>;
}