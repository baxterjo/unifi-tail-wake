use ipnet::Ipv4Net;
use std::{collections::HashSet, net::Ipv4Addr, time::Duration};

#[derive(Debug, Clone)]
pub struct Host {
    pub alias: String,
    pub mac: [u8; 6],
    pub subnet: Ipv4Net,
    pub broadcast: Ipv4Addr,
    pub port: u16,
    pub interface: Option<String>,
    pub allowed_users: Option<HashSet<String>>,
}

impl Host {
    /// Builds the magic packet for this host's configured MAC address.
    pub fn magic_packet(&self) -> [u8; 102] {
        let mut packet = [0xff; 102];
        for copy in packet[6..].chunks_exact_mut(6) {
            copy.copy_from_slice(&self.mac);
        }
        packet
    }
}

/// Checks that `alias` matches the literal lowercase URL segment grammar.
pub fn valid_alias(alias: &str) -> bool {
    (1..=48).contains(&alias.len())
        && alias.as_bytes()[0].is_ascii_lowercase()
        && alias
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        && !alias.ends_with('-')
}

#[derive(Clone, Copy, Debug)]
pub enum Caller<'a> {
    User(&'a str),
    Unidentified,
}

#[derive(Debug, thiserror::Error)]
pub enum WakeError {
    #[error("unknown host")]
    UnknownHost,
    #[error("not allowed to wake this host")]
    Forbidden,
    #[error("cooldown or rate limit in effect")]
    Limited(Duration),
    #[error("wake datagram was not sent")]
    Delivery(#[source] std::io::Error),
}
