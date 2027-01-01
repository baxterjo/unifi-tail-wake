# UniFi Tail Wake

A small Rust Wake-on-LAN relay for the UniFi Cloud Gateway Fiber. An authorized tailnet device sends an HTTPS request; the gateway sends the magic packet onto the target's directly attached LAN. The sleeping PC does not need Tailscale. There is no directed broadcast forwarding, static ARP entry, VLAN trunk to the caller, public Funnel, or gateway SSH dependency for everyday use.

```text
MacBook → Tailscale HTTPS :8443 → Serve → 127.0.0.1:8787 → UDP LAN broadcast
```

## Requirements

- GNU/Linux ARM64 UniFi OS with systemd, an executable `/data` mount, and a glibc/loader compatible with the release. The initial build uses a Debian Bookworm baseline. Check the binary on the gateway before making it a boot service; other architectures and firmware are not currently validated.
- A working Tailscale installation on the gateway with MagicDNS and tailnet HTTPS enabled. This project does not install Tailscale, advertise routes, or modify UniFi firewall rules. TCP 8443 must be unused on the gateway and in its Serve configuration.
- Administrative access for initial installation, upgrades outside a configured release channel, and recovery. `bash`, `systemctl`, the standard Linux account and networking tools, `curl`, `jq`, and GNU utilities are required; channel installs also require OpenSSL and GNU tar. `gh` is **only for the trusted admin machine**.
- WoL enabled and tested for each host and power state you want to use. The gateway must have an interface on each target subnet.

## Set up access

Apply the tailnet policy **before** exposing the endpoint. For example, merge the following into your existing policy, using the actual Tailscale IPs (not LAN IPs). Add corresponding IPv6 aliases if your clients use IPv6. A dedicated gateway tag is another option.

```json
{
  "hosts": {
    "wake-macbook": "100.64.10.20",
    "wake-gateway": "100.64.10.30"
  },
  "grants": [
    {
      "src": ["wake-macbook"],
      "dst": ["wake-gateway"],
      "ip": ["tcp:8443"]
    }
  ]
}
```

Grants and ACLs are additive: narrow any broader rule that already permits this port. Test both an approved and unapproved device. A port grant does not filter HTTP paths. Per-host `allowed_users` checks the Serve-provided `Tailscale-User-Login` value; tagged clients lack that user identity and cannot use such aliases. Without the list, every caller authorized to reach the port can wake that alias. Keep the backend on loopback; users/processes with local gateway access are already inside this trust boundary. Serve is private to the tailnet; don't turn on Funnel.

## Install

1. On a trusted admin machine, choose an explicit release. Download the GNU/Linux ARM64 archive and `SHA256SUMS`; verify the expected artifact's SHA-256 and its GitHub attestation before running any installer from it. Check the expected release repo, workflow, and source tag:

   ```sh
   version=v0.1.0 # use a version that has actually been published
   archive=tail-wake-$version-aarch64-unknown-linux-gnu.tar.gz
   gh release download "$version" --repo baxterjo/unifi-tail-wake \
     --pattern "$archive" --pattern SHA256SUMS
   gh attestation verify "$archive" --repo baxterjo/unifi-tail-wake \
     --signer-workflow baxterjo/unifi-tail-wake/.github/workflows/release.yml \
     --source-ref "refs/tags/$version"
   shasum -a 256 -c SHA256SUMS # on Linux, sha256sum -c SHA256SUMS also works
   ```

2. Transfer the verified files over a trusted administrative channel. Recheck the hash on the gateway before extraction (`sha256sum -c SHA256SUMS`). Run `tar -xzf "$archive"` with the verified archive name and enter the extracted directory without renaming it. Copy `examples/hosts.toml` and replace its sample with your hosts. Each alias has a unicast MAC, canonical LAN prefix, calculated broadcast address, optional UDP port (default 9), optional Linux interface name, and optional allowed users. For example, `192.168.4.0/24` uses `192.168.4.255`, not the broadcast of `192.168.1.0/24`. The gateway must have an up broadcast interface with the matching prefix. If more than one interface matches, specify the intended bridge. The Linux sender pins each datagram to that interface and doesn't need a raw socket.
3. On the gateway, run the installer as root. Set `version` to the verified version in your gateway shell. Use a pinned release unless you explicitly want channel updates on boot. Keep an off-device copy of your config and, for channel mode, the trusted public PEM.

   ```sh
   ./scripts/install --version "$version" --config /path/to/hosts.toml --confirm-tailnet-policy
   # Or opt in to the signed stable channel. Supply a separately trusted public key:
   ./scripts/install --channel stable --config /path/to/hosts.toml \
     --trust-key /path/to/channel-public.pem --confirm-tailnet-policy
   ```

4. Check `systemctl status tail-wake.service` and `tailscale serve status`. The main unit starts the unprivileged listener and reconciles its private Serve mapping on TCP 8443. It refuses to overwrite unrelated mappings. No manual `tailscale serve` command is needed after a successful install.

## Wake a host

Use the gateway hostname reported by `tailscale serve status` and a configured alias:

```sh
curl --fail-with-body --max-time 5 -X POST -H 'X-Wake: 1' \
  'https://ucg-fiber.example.ts.net:8443/v1/wake/cachyos'
```

Send no body or query parameters. `X-Wake: 1` is a browser request safeguard, not a password. `200 {"status":"sent","alias":"cachyos"}` means the gateway kernel accepted the datagram, **not** that the PC woke. `403` means the alias's user check failed; `429` means wait for `Retry-After`; `503` means the LAN send failed (check the interface and subnet). `/healthz` returns only HTTP 204 and never sends a packet.

## Maintenance and Troubleshooting

Run `/data/tail-wake/bootstrap/ops status` as root to see the active version, policy, listener and Serve state. The same helper's `check` subcommand detects drift without waking a host; pass `--route 192.168.1.255` to verify the example broadcast route. Use `journalctl -u tail-wake.service -u tail-wake-repair.service -b` for startup or repair failures.

- **Update:** A pin never follows a channel. For a manual upgrade, unpack the new verified release and run its `./scripts/update --version vX.Y.Z`. Channel mode checks the authenticated stable manifest once at boot, accepts only a newer approved release, and keeps the last known-good release if the network or verification fails. Updates do not replace the bootstrap. Treat a new bootstrap as a separately reviewed maintenance action.
- **Rollback:** `rollback` restores the previous installed release without network access and pins it so the next boot does not immediately reactivate the failed version. Check the host configuration before switching versions; keep an off-device backup. After investigating a failed candidate, use `ops update --channel stable --clear-failed` to opt back in and retry it.
- **Remove:** `uninstall` stops the service, removes its units and identity, and removes only the recorded Serve mapping. It retains `/data` by default (including config); remove the dedicated tailnet grant separately. It leaves Tailscale and other services alone.
- **After a UniFi upgrade:** Verify the service, Serve mapping, and an authorized wake after reboot. The small recovery unit can restore the main unit from `/data` if it survives. If firmware removes both units, nothing starts automatically: regain trusted admin access, restore Tailscale separately if needed, verify the saved bundle/config, and run `repair` from the bootstrap. If `/data` disappeared, reinstall from verified artifacts and your backup. Do not assume `/etc` or `/data` preservation on every firmware release.
- **Wake doesn't arrive:** Check whether the target already wakes from a same-LAN magic packet. Verify the configured network and selected bridge on the gateway. Capture on that bridge or on the awake target and filter `udp dst port 9 and dst host 192.168.1.255` (adjust for the target). A correct packet has a 102-byte payload and Ethernet broadcast destination. Don't loosen firewall rules or expose the endpoint publicly to debug it.

## Authoring and releases

The hexagonal layout follows [the `3-simple-service` example](https://github.com/howtocodeit/hexarch/tree/3-simple-service): domain models, service and ports in `src/domain`, Axum inbound adapter in `src/inbound`, Linux UDP adapter in `src/outbound`, and composition in `src/main.rs`. Tests substitute a recording sender and fake clock; no test needs to send a LAN broadcast.

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

CI builds and packages on Linux ARM64 using the pinned Bookworm Rust image in `.github/workflows/ci.yml`, then tests the packaged installer in a separate Docker job. For a local build on a machine with ARM64 Docker support, run the same job commands or use `cargo build --release --locked --target aarch64-unknown-linux-gnu` with a GNU ARM64 toolchain and a compatible glibc sysroot. `ci/package` expects the Linux ARM64 executable and GNU tar.

For releases, configure a GitHub `release` environment with appropriate reviewers and tag restrictions, plus a `TAIL_WAKE_CHANNEL_SIGNING_KEY` secret containing a private PEM supported by `openssl dgst -sha256` (e.g. RSA). Keep the key off the gateway; distribute its public PEM to administrators through a separate trusted channel. Protect `v*` tags, bump the crate and lockfile together, then create a reviewed `vX.Y.Z` tag. The gated release job publishes the same archive the Docker job tested, a checksum, GitHub provenance, and the signed stable manifest. The gateway verifies that manifest and the archive hash without `gh`. There is no promise of an automatic upgrade when the signing key, firmware, ABI or installation contract changes.

See [PLAN.md](PLAN.md) for the design, constraints, and on-device acceptance checks. The Docker test does not replace supervised verification on the gateway.
