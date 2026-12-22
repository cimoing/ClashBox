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
    serde_yaml::to_string(&doc).map_err(|e| e.to_string())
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
