# UniFi Tail Wake

Wake a sleeping PC from anywhere on your Tailscale network.
Tail Wake runs on a UniFi Cloud Gateway Fiber and sends the magic packet directly onto the PC’s LAN.
The PC doesn’t need Tailscale, and you don’t need to expose an Internet port or keep gateway SSH enabled for everyday use.

```mermaid
flowchart LR
    Client[Authorized tailnet device] -->|HTTPS POST /v1/wake/alias| Serve[Tailscale Serve on the gateway]
    Serve -->|Loopback HTTP| Wake[Tail Wake checks the request and allowlist]
    Wake -->|LAN broadcast: Wake-on-LAN packet| PC[Target PC]
```

## Before you install

- Enable Wake-on-LAN on each target PC and test it from the same LAN first.
- Set up Tailscale on the gateway with MagicDNS and HTTPS enabled. Choose a free TCP port for Tail Wake; the default is `8443`.
- Make sure the gateway has an interface on each target subnet and you have admin access for setup.

## Set up Tailscale access

Tag only the UCG Fiber as `tag:wake-gateway`; keep your iPhone and MacBook signed in as your regular Tailscale user.
This policy allows broad access to user-owned tailnet devices, including new ones.
Only iOS and macOS devices signed in as your account can reach the tagged gateway, and only on Tail Wake’s HTTPS port.
No per-device IP list is needed.

In **Access controls**, add the `tagOwners` entry below and save it without changing the grants yet.
In **Machines → Cloud Gateway Fiber → Edit tags**, apply `tag:wake-gateway` to the gateway only.

Get your login from a user-owned client, then merge the rest of this example into your policy:

```sh
tailscale status --json | jq -r '.User[(.Self.UserID | tostring)].LoginName'
```

```json
{
  "tagOwners": {"tag:wake-gateway": []},
  "postures": {
    "posture:wake-apple": {
      "assertions": ["node:os IN ['ios', 'macos']"]
    }
  },
  "grants": [
    {
      "src": ["autogroup:member", "tag:wake-gateway"],
      "dst": ["autogroup:member"],
      "ip": ["*"]
    },
    {
      "src": ["YOUR-TAILSCALE-LOGIN"],
      "srcPosture": ["posture:wake-apple"],
      "dst": ["tag:wake-gateway"],
      "ip": ["tcp:9443"]
    }
  ]
}
```

Replace `YOUR-TAILSCALE-LOGIN` and use the same port here as `serve_port` in `hosts.toml`.
Remove the old allow-all rule and any other grant or legacy ACL that gives wider access to the gateway. Rules are additive.
Verify `/healthz` returns `204` from your MacBook and is unreachable from an unapproved device.
Don’t enable Funnel for the wake endpoint.

## Install on the gateway

Copy [`examples/hosts.toml`](examples/hosts.toml) to `/root/hosts.toml` and set each host’s alias, MAC, subnet, and broadcast address
(e.g. `192.168.4.255` for `192.168.4.0/24`).
Set `serve_port` before any `[[hosts]]` section if you need a port other than `8443`; match it in your tailnet grant.
Leave `allowed_users` unset to allow any approved tailnet caller, or list the Tailscale logins allowed to wake that host.
Tagged callers don’t have a user identity.

### Download and follow stable

Run as root in Bash on the gateway:

```bash
set -o pipefail
curl -q -fsS --proto '=https' https://raw.githubusercontent.com/baxterjo/unifi-tail-wake/main/install.sh |
  bash -s -- --confirm-tailnet-policy
```

The [bootstrap from `main`](https://github.com/baxterjo/unifi-tail-wake/blob/main/install.sh) uses the maintainer’s embedded public key to verify the stable manifest and archive.
It reuses any existing Tail Wake config and enrolled key.

To inspect or verify the bootstrap first, save the script and compare it with a trusted checkout or maintainer-supplied SHA-256 digest.
Then run `bash install.sh --download --confirm-tailnet-policy`.
Use `--config FILE` for a different config path or `--trust-key PUBLIC.pem` to supply your own trusted copy of the signing key.
The maintainer’s [public key](https://github.com/baxterjo/unifi-tail-wake/blob/main/keys/channel-public.pem) has DER SHA-256 fingerprint `7bcbefdfcf5aa03e2a13b6207dfe5c3f6bd51322498d1742f9e57ff8c453f3d7`.

### Manual fallback (including pinned installs)

1. On your admin computer, download a published ARM64 release and verify its provenance and checksum.

   ```sh
   version=v0.1.0 # replace with a published version
   archive=tail-wake-$version-aarch64-unknown-linux-gnu.tar.gz
   gh release download "$version" --repo baxterjo/unifi-tail-wake \
     --pattern "$archive" --pattern SHA256SUMS
   gh attestation verify "$archive" --repo baxterjo/unifi-tail-wake \
     --signer-workflow baxterjo/unifi-tail-wake/.github/workflows/release.yml \
     --source-ref "refs/tags/$version"
   shasum -a 256 -c SHA256SUMS # or sha256sum -c SHA256SUMS on Linux
   ```

2. Transfer the archive and checksum to the gateway, recheck with `sha256sum -c SHA256SUMS`, and unpack it.
   Enter the extracted directory without renaming it, set `version` to the verified tag, and run as root:

   ```sh
   # Pin the verified version; maintenance stays offline.
   ./install.sh --version "$version" --config /root/hosts.toml --confirm-tailnet-policy

   # Or enroll the separately verified key for stable updates.
   ./install.sh --channel stable --config /root/hosts.toml \
     --trust-key /root/channel-public.pem --confirm-tailnet-policy
   ```

   From a source checkout, you can pass `--bundle /path/to/verified-release` to the same `install.sh` instead.

After either install, check `systemctl status tail-wake.service` and `tailscale serve status`.
The service sets up the private Serve endpoint automatically.

## Wake a host

Use the HTTPS hostname and port from `tailscale serve status` and the host alias from your config:

```sh
curl --fail-with-body --max-time 5 -X POST -H 'X-Wake: 1' \
  'https://ucg-fiber.example.ts.net:9443/v1/wake/cachyos'
```

`sent` means the gateway accepted the packet for sending, not that the PC woke.
On `429`, wait for `Retry-After` before trying again.
See [openapi.yaml](openapi.yaml) for the full API contract.

## Maintenance and troubleshooting

Run `/data/tail-wake/manage.sh status` or `/data/tail-wake/manage.sh check` as root to inspect the service without waking a host.
Recovery runs on boot and on a daily timer; only channel installs check for updates.
After editing host settings in `/data/tail-wake/hosts.toml`, run `/data/tail-wake/manage.sh repair` to apply them immediately.
To change an installed Serve port, uninstall without `--purge`, update `serve_port` and your tailnet grant, then reinstall using the retained config.
For startup failures, check `journalctl -b -u tail-wake.service -u tail-wake-repair.service`.
If the service sends a packet but the PC stays asleep, recheck same-LAN wake and the host’s configured MAC and subnet.

- **Update a pinned install:** Unpack the new verified release and run its `./manage.sh update --version vX.Y.Z`.
- **Roll back or remove:** Run `/data/tail-wake/manage.sh rollback` or `/data/tail-wake/manage.sh uninstall`. Uninstall retains config by default; remove the tailnet grant separately.
- **After a UniFi update:** Test an authorized wake. If automatic repair fails but `/data` survived, restore Tailscale if needed and run `/data/tail-wake/manage.sh repair` from a trusted admin session. If `/data` is gone, reinstall from your verified archive and config backup.

Implementation and test instructions are in [AGENTS.md](https://github.com/baxterjo/unifi-tail-wake/blob/main/AGENTS.md) in the source repository.
