use std::{
    collections::{HashMap, HashSet},
    net::Ipv4Addr,
    path::Path,
};

use ipnet::Ipv4Net;
use serde::Deserialize;

use crate::domain::models::{Host, valid_alias};

const MAX_CONFIG_BYTES: u64 = 1024 * 1024;
const DEFAULT_WAKE_PORT: u16 = 9;
const DEFAULT_SERVE_PORT: u16 = 8443;
pub const BACKEND_PORT: u16 = 8787;

#[derive(Debug, thiserror::Error)]
pub enum ConfigError {
    #[error("could not read configuration: {0}")]
    Io(#[from] std::io::Error),
    #[error("invalid TOML or unexpected configuration fields")]
    Syntax,
    #[error("invalid configuration: {0}")]
    Invalid(String),
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ConfigFile {
    #[serde(default = "default_serve_port")]
    serve_port: u16,
    hosts: Vec<HostConfig>,
}

pub struct Config {
    pub serve_port: u16,
    pub hosts: HashMap<String, Host>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HostConfig {
    alias: String,
    mac: String,
    subnet: Ipv4Net,
    broadcast: Ipv4Addr,
    #[serde(default = "default_port")]
    port: u16,
    interface: Option<String>,
    allowed_users: Option<Vec<String>>,
}

/// Supplies the default wake port to Serde's field-default callback.
const fn default_port() -> u16 {
    DEFAULT_WAKE_PORT
}

/// Supplies the default HTTPS frontend port when it is omitted.
const fn default_serve_port() -> u16 {
    DEFAULT_SERVE_PORT
}

/// Parses `input` as six colon-delimited hexadecimal bytes for a unicast MAC.
fn mac_bytes(input: &str) -> Option<[u8; 6]> {
    let mut result = [0; 6];
    let mut parts = input.split(':');
    for part in &mut result {
        let text = parts.next()?;
        if text.len() != 2 || !text.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            return None;
        }
        *part = u8::from_str_radix(text, 16).ok()?;
    }
    (parts.next().is_none() && result != [0; 6] && result[0] & 1 == 0).then_some(result)
}

/// Reads the bounded TOML file at `path` and validates every host.
pub fn load(path: &Path) -> Result<Config, ConfigError> {
    use std::io::Read;
    let mut buffer = String::new();
    std::fs::File::open(path)?
        .take(MAX_CONFIG_BYTES + 1)
        .read_to_string(&mut buffer)?;
    parse(&buffer)
}

/// Validates the TOML in `input` and indexes hosts by their unique aliases.
pub fn parse(input: &str) -> Result<Config, ConfigError> {
    // Reject oversized or empty configurations before validating entries.
    if input.len() as u64 > MAX_CONFIG_BYTES {
        return Err(ConfigError::Invalid("configuration exceeds 1 MiB".into()));
    }
    let config: ConfigFile = toml::from_str(input).map_err(|_| ConfigError::Syntax)?;
    if config.serve_port == 0 || config.serve_port == BACKEND_PORT {
        return Err(ConfigError::Invalid(format!(
            "serve_port must be a valid TCP port other than {BACKEND_PORT}"
        )));
    }
    if config.hosts.is_empty() {
        return Err(ConfigError::Invalid("no hosts configured".into()));
    }
    // Validate each address and policy before building the index.
    let mut hosts = HashMap::new();
    for host in config.hosts {
        if !valid_alias(&host.alias) {
            return Err(ConfigError::Invalid("invalid host alias".into()));
        }
        let invalid = |why| ConfigError::Invalid(format!("{}: {why}", host.alias));
        let mac = mac_bytes(&host.mac).ok_or_else(|| invalid("invalid unicast MAC"))?;
        if !(1..=30).contains(&host.subnet.prefix_len())
            || host.subnet.addr() != host.subnet.network()
            || host.broadcast != host.subnet.broadcast()
            || host.broadcast.is_multicast()
            || host.broadcast.is_loopback()
            || host.broadcast.octets()[0] == 0
            || host.broadcast.octets()[0] >= 240
            || host.port == 0
        {
            return Err(invalid("invalid LAN subnet, broadcast or port"));
        }
        // Restrict interface names and explicit user allowlists.
        if host
            .interface
            // Borrow the interface string without cloning it.
            .as_deref()
            // Apply the name rules only when explicitly configured.
            .is_some_and(|interface| {
                interface.is_empty()
                    || interface.len() > 15
                    || !interface
                        // Inspect the bytes to exclude non-ASCII characters.
                        .bytes()
                        // Accept only letters, digits and common interface punctuation.
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
            })
        {
            return Err(invalid("invalid interface name"));
        }
        if host.allowed_users.as_ref().is_some_and(|users| {
            users.is_empty()
                || users.iter().any(|user| {
                    user.is_empty()
                        || user.len() > 254
                        || !user.bytes().all(|b| b.is_ascii_graphic())
                })
                || users.iter().collect::<HashSet<_>>().len() != users.len()
        }) {
            return Err(invalid("invalid or duplicate allowed user"));
        }
        let alias = host.alias.clone();
        let value = Host {
            alias: host.alias,
            mac,
            subnet: host.subnet,
            broadcast: host.broadcast,
            port: host.port,
            interface: host.interface,
            allowed_users: host.allowed_users.map(|users| users.into_iter().collect()),
        };
        if hosts.insert(alias.clone(), value).is_some() {
            return Err(ConfigError::Invalid(format!("duplicate alias: {alias}")));
        }
    }
    Ok(Config {
        serve_port: config.serve_port,
        hosts,
    })
}
