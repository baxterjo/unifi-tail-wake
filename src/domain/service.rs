use std::{
    collections::{HashMap, VecDeque},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use super::{
    models::{Caller, Host, WakeError},
    ports::{Clock, PacketSender, WakeService},
};

const COOLDOWN: Duration = Duration::from_secs(30);
const WINDOW: Duration = Duration::from_secs(60);
const MAX_PER_WINDOW: usize = 10;

#[derive(Default)]
struct Limits {
    global: VecDeque<Instant>,
    aliases: HashMap<String, Instant>,
}

impl Limits {
    /// Reserves a send for `alias` at `now` or returns the required wait.
    fn reserve(&mut self, now: Instant, alias: &str) -> Result<(), WakeError> {
        // Expire old sends before checking both active limits.
        while self
            .global
            .front()
            .is_some_and(|entry| now.duration_since(*entry) >= WINDOW)
        {
            self.global.pop_front();
        }
        let global = if self.global.len() >= MAX_PER_WINDOW {
            WINDOW - now.duration_since(self.global[0])
        } else {
            Duration::ZERO
        };
        let host = self.aliases.get(alias).map_or(Duration::ZERO, |time| {
            COOLDOWN.saturating_sub(now.duration_since(*time))
        });
        let wait = global.max(host);
        if !wait.is_zero() {
            return Err(WakeError::Limited(wait));
        }
        self.global.push_back(now);
        self.aliases.insert(alias.to_owned(), now);
        Ok(())
    }
}

struct Inner<S, C> {
    hosts: HashMap<String, Host>,
    sender: S,
    clock: C,
    limits: Mutex<Limits>,
}

pub struct Service<S, C>(Arc<Inner<S, C>>);

impl<S, C> Clone for Service<S, C> {
    /// Shares the host index and limits with another handle.
    fn clone(&self) -> Self {
        Self(Arc::clone(&self.0))
    }
}

impl<S, C> Service<S, C> {
    /// Creates the service with validated `hosts`, a `sender`, and a monotonic `clock`.
    pub fn new(hosts: HashMap<String, Host>, sender: S, clock: C) -> Self {
        Self(Arc::new(Inner {
            hosts,
            sender,
            clock,
            limits: Mutex::default(),
        }))
    }
}

impl<S: PacketSender, C: Clock> WakeService for Service<S, C> {
    /// Checks `caller` and both limits before sending the packet for `alias`.
    fn wake(&self, alias: &str, caller: Caller<'_>) -> Result<(), WakeError> {
        // Look up the host and enforce its caller policy.
        let host = self.0.hosts.get(alias).ok_or(WakeError::UnknownHost)?;
        if let Some(users) = &host.allowed_users
            && !matches!(caller, Caller::User(user) if users.contains(user))
        {
            return Err(WakeError::Forbidden);
        }
        // Reserve atomically, then release the lock before sending.
        {
            let mut limits = self.0.limits.lock().map_err(|_| {
                WakeError::Delivery(std::io::Error::other("rate limiter unavailable"))
            })?;
            limits.reserve(self.0.clock.now(), alias)?;
        }
        self.0
            .sender
            .send(host, &host.magic_packet())
            .map_err(WakeError::Delivery)
    }
}
