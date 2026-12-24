import { YamlUtils } from "./YamlUtils";

export class YamlUtil {

  /**
   * 处理订阅配置 YAML：注入/删除自定义规则，并修正 TLS 指纹与 ALPN
   * @param yamlContent 原始 YAML 字符串
   * @param customRules 自定义注入的规则数组
   * @param deleteRules 需要删除的规则数组
   * @param fixTlsFingerprint 是否修正 TLS 指纹
   * @returns 处理后的 YAML 字符串
   */
  static processYaml(
    yamlContent: string,
    customRules: string[] = [],
    deleteRules: string[] = [],
    fixTlsFingerprint: boolean = true
  ): string {
    return YamlUtils.injectDnsFields(yamlContent, customRules, deleteRules, fixTlsFingerprint);
  }

}
