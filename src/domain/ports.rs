use std::{io, time::Instant};

use super::models::{Caller, Host, WakeError};

/// Inbound port: transport-independent wake operation.
pub trait WakeService: Clone + Send + Sync + 'static {
    /// Authorizes `caller` to wake `alias` and attempts to send its packet.
    fn wake(&self, alias: &str, caller: Caller<'_>) -> Result<(), WakeError>;
}

/// Outbound port: a successful return means the packet was accepted by the sender.
pub trait PacketSender: Send + Sync + 'static {
    /// Sends `packet` to the LAN broadcast configured on `host`.
    fn send(&self, host: &Host, packet: &[u8; 102]) -> io::Result<()>;
}

pub trait Clock: Send + Sync + 'static {
    /// Returns a monotonic reading for comparing elapsed durations.
    fn now(&self) -> Instant;
}

#[derive(Clone, Copy)]
pub struct MonotonicClock;

impl Clock for MonotonicClock {
    /// Reads the operating system's monotonic clock.
    fn now(&self) -> Instant {
        Instant::now()
    }
}
