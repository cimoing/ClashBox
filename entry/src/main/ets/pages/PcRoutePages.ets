import Home from './HomePage'
import ProxyPage from './ProxyPage'
import ConfigurationPage from './ConfigurationPage'
import Settings from '../components/Settings/Settings'

@Builder
export function PcHomeBuilder(name: string, param: Object) {
  Home()
}

@Builder
export function PcProxyBuilder(name: string, param: Object) {
  ProxyPage()
}

@Builder
export function PcConfigurationBuilder(name: string, param: Object) {
  ConfigurationPage()
}

@Builder
export function PcSettingsBuilder(name: string, param: Object) {
  Settings()
}
