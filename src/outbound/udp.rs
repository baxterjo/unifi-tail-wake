use std::{
    io,
    net::{Ipv4Addr, SocketAddrV4, UdpSocket},
    time::Duration,
};

use nix::{ifaddrs::getifaddrs, net::if_::InterfaceFlags};

use crate::domain::{models::Host, ports::PacketSender};

#[derive(Clone, Copy)]
pub struct LanSender;

/// Finds the single active broadcast interface matching `host`'s LAN prefix.
fn connected_interface(host: &Host) -> io::Result<(String, Ipv4Addr)> {
    // Keep only active interfaces carrying the configured subnet.
    let mut candidates = Vec::new();
    for interface in getifaddrs().map_err(io::Error::from)? {
        if !interface
            .flags
            .contains(InterfaceFlags::IFF_UP | InterfaceFlags::IFF_BROADCAST)
            || host
                .interface
                .as_ref()
                .is_some_and(|name| *name != interface.interface_name)
        {
            continue;
        }
        let (Some(address), Some(mask)) = (interface.address, interface.netmask) else {
            continue;
        };
        let (Some(ipv4), Some(netmask)) = (address.as_sockaddr_in(), mask.as_sockaddr_in()) else {
            continue;
        };
        if netmask.ip() == host.subnet.netmask() && host.subnet.contains(&ipv4.ip()) {
            candidates.push((interface.interface_name, ipv4.ip()));
        }
    }
    candidates.sort_unstable();
    // Several addresses on one interface are fine; two interfaces for the same subnet are not.
    candidates.dedup_by(|right, left| right.0 == left.0);
    if candidates.len() != 1 {
        return Err(io::Error::new(
            io::ErrorKind::AddrNotAvailable,
            "expected one up broadcast interface with the configured LAN prefix",
        ));
    }
    Ok(candidates.remove(0))
}

impl PacketSender for LanSender {
    /// Sends `packet` through the directly attached LAN for `host`.
    fn send(&self, host: &Host, packet: &[u8; 102]) -> io::Result<()> {
        // Open a normal UDP socket on the chosen interface.
        let (interface, source) = connected_interface(host)?;
        let socket = UdpSocket::bind((source, 0))?;
        socket.set_broadcast(true)?;
        socket.set_write_timeout(Some(Duration::from_secs(1)))?;
        let count = send(
            &socket,
            &interface,
            source,
            SocketAddrV4::new(host.broadcast, host.port),
            packet,
        )?;
        if count != packet.len() {
            return Err(io::Error::new(io::ErrorKind::WriteZero, "short UDP send"));
        }
        Ok(())
    }
}

/// Sends `packet` through `socket` using `interface` and `source` for `destination`.
#[cfg(target_os = "linux")]
fn send(
    socket: &UdpSocket,
    interface: &str,
    source: Ipv4Addr,
    destination: SocketAddrV4,
    packet: &[u8],
) -> io::Result<usize> {
    use nix::{
        libc,
        net::if_::if_nametoindex,
        sys::socket::{ControlMessage, MsgFlags, SockaddrIn, sendmsg},
    };
    use std::os::fd::AsRawFd;

    // A source address alone does not select an outgoing interface on Linux.
    // IP_PKTINFO pins this datagram to the directly attached LAN, without a raw socket.
    let index = if_nametoindex(interface).map_err(io::Error::from)?;
    let index = i32::try_from(index).map_err(io::Error::other)?;
    let info = libc::in_pktinfo {
        ipi_ifindex: index,
        ipi_spec_dst: libc::in_addr {
            s_addr: u32::from_ne_bytes(source.octets()),
        },
        ipi_addr: libc::in_addr { s_addr: 0 },
    };
    sendmsg(
        socket.as_raw_fd(),
        &[io::IoSlice::new(packet)],
        &[ControlMessage::Ipv4PacketInfo(&info)],
        MsgFlags::empty(),
        Some(&SockaddrIn::from(destination)),
    )
    .map_err(io::Error::from)
}

/// Rejects real UDP sends on platforms without the Linux interface selection adapter.
#[cfg(not(target_os = "linux"))]
fn send(_: &UdpSocket, _: &str, _: Ipv4Addr, _: SocketAddrV4, _: &[u8]) -> io::Result<usize> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "live wake sending requires Linux",
    ))
}
