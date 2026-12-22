//! Profile YAML patching for ClashBox load requests.

use serde::Deserialize;
use serde_json::Value;
use serde_yaml::Value as Yaml;
use std::collections::HashMap;

#[derive(Debug, Deserialize)]
pub struct LoadRequest {
    #[serde(rename = "profile-id")]
    pub profile_id: String,
    #[serde(default)]
    pub config: Value,
    #[serde(default)]
    pub params: LoadParams,
}

#[derive(Debug, Default, Deserialize)]
pub struct LoadParams {
    #[serde(rename = "selected-map", default)]
    pub selected_map: HashMap<String, String>,
    #[serde(rename = "override-dns", default)]
    pub override_dns: bool,
    #[serde(rename = "test-url")]
    pub test_url: Option<String>,
}

pub fn patch_yaml(yaml: &str, req: &LoadRequest) -> Result<String, String> {
    let mut doc: Yaml = serde_yaml::from_str(yaml).map_err(|e| format!("配置 YAML 无效: {e}"))?;
    let Yaml::Mapping(map) = &mut doc else {
        return Err("配置根节点必须是映射".to_string());
    };
    if let Some(mode) = req.config.get("mode").and_then(Value::as_str) {
        map.insert(Yaml::String("mode".into()), Yaml::String(mode.to_ascii_lowercase()));
    }
    if let Some(ipv6) = req.config.get("ipv6").and_then(Value::as_bool) {
        map.insert(Yaml::String("ipv6".into()), Yaml::Bool(ipv6));
    }
    if let Some(level) = req.config.get("log-level").and_then(Value::as_str) {
        map.insert(
            Yaml::String("log-level".into()),
            Yaml::String(level.to_string()),
        );
    }
    if req.params.override_dns {
        if let Some(dns) = req.config.get("dns") {
            let dns_yaml = serde_yaml::to_value(dns).map_err(|e| e.to_string())?;
            map.insert(Yaml::String("dns".into()), dns_yaml);
        }
    }
    drop_blank_fake_ip_ranges(map);
    serde_yaml::to_string(&doc).map_err(|e| e.to_string())
}

/// mihomo treats an empty `fake-ip-range6` as unset. ClashBox's DNS form
/// stores that default as `""`, and meow-rs rejects the empty string as an
/// invalid IPv6 CIDR (`invalid IP address syntax`). Drop blank ranges so
/// fake-ip mode can load and the kernel keeps its own default pool.
pub fn sanitize_dns_yaml(yaml: &str) -> Result<String, String> {
    let mut doc: Yaml = serde_yaml::from_str(yaml).map_err(|e| e.to_string())?;
    if let Yaml::Mapping(map) = &mut doc {
        drop_blank_fake_ip_ranges(map);
    }
    serde_yaml::to_string(&doc).map_err(|e| e.to_string())
}

fn drop_blank_fake_ip_ranges(map: &mut serde_yaml::Mapping) {
    let dns_key = Yaml::String("dns".into());
    let Some(Yaml::Mapping(dns)) = map.get_mut(&dns_key) else {
        return;
    };
    drop_blank_fake_ip_range_fields(dns);
}

fn drop_blank_fake_ip_range_fields(dns: &mut serde_yaml::Mapping) {
    for key in ["fake-ip-range", "fake-ip-range6"] {
        let yaml_key = Yaml::String(key.into());
        let blank = match dns.get(&yaml_key) {
            Some(Yaml::String(value)) => value.trim().is_empty(),
            Some(Yaml::Null) => true,
            _ => false,
        };
        if blank {
            dns.remove(&yaml_key);
            crate::hilog::info(&format!("drop blank dns.{key}"));
        }
    }
}

/// Drop listener binds. ClashBox feeds TUN packets in process, so a profile
/// `mixed-port` must not occupy a local port inside the VPN extension.
pub fn prepare_runtime_yaml(yaml: &str) -> Result<String, String> {
    let mut doc: Yaml = serde_yaml::from_str(yaml).map_err(|e| e.to_string())?;
    if let Yaml::Mapping(map) = &mut doc {
        for key in [
            "port",
            "socks-port",
            "mixed-port",
            "redir-port",
            "tproxy-port",
            "listeners",
            "external-controller",
        ] {
            map.remove(Yaml::String(key.into()));
        }
        let dns_key = Yaml::String("dns".into());
        let mut dns = match map.remove(&dns_key) {
            Some(Yaml::Mapping(dns)) => dns,
            _ => serde_yaml::Mapping::new(),
        };
        dns.insert(Yaml::String("enable".into()), Yaml::Bool(true));
        dns.entry(Yaml::String("listen".into()))
            .or_insert(Yaml::String(String::new()));
        drop_blank_fake_ip_range_fields(&mut dns);
        if !dns.contains_key(Yaml::String("nameserver".into())) {
            dns.insert(
                Yaml::String("nameserver".into()),
                Yaml::Sequence(vec![
                    Yaml::String("223.5.5.5".into()),
                    Yaml::String("119.29.29.29".into()),
                ]),
            );
        }
        map.insert(dns_key, Yaml::Mapping(dns));
    }
    serde_yaml::to_string(&doc).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blank_fake_ip_range6_is_dropped() {
        let yaml = "dns:\n  enable: true\n  enhanced-mode: fake-ip\n  fake-ip-range: 198.18.0.1/16\n  fake-ip-range6: \"\"\n";
        let sanitized = sanitize_dns_yaml(yaml).unwrap();
        assert!(!sanitized.contains("fake-ip-range6"));
        assert!(sanitized.contains("198.18.0.1/16"));
    }

    #[test]
    fn valid_fake_ip_range6_is_kept() {
        let yaml = "dns:\n  fake-ip-range6: fdfe:dcba:9876::1/64\n";
        let sanitized = sanitize_dns_yaml(yaml).unwrap();
        assert!(sanitized.contains("fdfe:dcba:9876::1/64"));
    }

    #[test]
    fn runtime_prepare_drops_blank_range6() {
        let yaml = "mixed-port: 7890\ndns:\n  enhanced-mode: fake-ip\n  fake-ip-range6: \"\"\n";
        let prepared = prepare_runtime_yaml(yaml).unwrap();
        assert!(!prepared.contains("fake-ip-range6"));
        assert!(!prepared.contains("mixed-port"));
    }
}
