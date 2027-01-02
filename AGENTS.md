# Agent guide

Keep operator setup and maintenance in `README.md` and implementation notes here.
Do not commit automatically; keep requested commits reviewable and buildable.

## Requirements

- Target: GNU/Linux ARM64 (`aarch64-unknown-linux-gnu`) on UniFi Cloud Gateway Fiber. Build against the Debian Bookworm release image; verify the loader and glibc compatibility on-device. Other firmware and architectures are not validated.
- Gateway: systemd, writable and executable `/data`, Bash, GNU coreutils and tar, Linux user/network tools, `curl`, and `jq`. Channel mode also needs OpenSSL and a trusted public PEM, which the download bootstrap embeds by default. The installer preflights the platform and tools.
- Tailscale is an external prerequisite: MagicDNS, HTTPS, and an unused TCP Serve port (`serve_port`, default `8443`). Do not install or change Tailscale itself, advertise subnet routes, alter UniFi firewall rules, or use Funnel.
- Development: use `rust-toolchain.toml` and `Cargo.lock`. Docker tests require Linux ARM64 support; the real-systemd suite also needs cgroup v2 and privileged Docker on a trusted development machine or disposable CI runner.

## Implementation boundaries

- Follow the [hexagonal service example](https://github.com/howtocodeit/hexarch/tree/3-simple-service). Keep models, ports and wake rules in `src/domain`, HTTP in `src/inbound`, Linux UDP in `src/outbound`, and composition in `src/main.rs`.
- Serve proxies configured HTTPS `serve_port` to HTTP `127.0.0.1:8787`. Gateway helpers read the validated `--print-serve-port` value rather than parsing TOML independently. Accept only `POST /v1/wake/{alias}` with `X-Wake: 1`, an empty body, and no query. `/healthz` has no side effects. A successful send is not confirmation that a host woke.
- The allowlist supplies all packet destinations. Never accept a MAC, address, interface, or command from a request. Pin the 102-byte UDP broadcast to the selected directly attached LAN using the Linux adapter; no raw socket, privileged port bind, or routing workaround is needed.
- Tailnet grants are additive and limit the port, not individual aliases. `allowed_users` gates an alias using the Serve-injected `Tailscale-User-Login`; tagged callers lack that user identity. Keep the listener loopback-only and preserve the per-alias cooldown and global rate limit.
- `install.sh` from `main` is self-contained. It verifies a signed stable download and delegates to the bundle, or accepts a verified local bundle. `manage.sh` sources the same verification helpers and handles lifecycle operations from `/data/tail-wake/manage.sh`.
- The lifecycle follows [tailscale-unifi](https://github.com/SierraSoftworks/tailscale-unifi): copy the recovery service and timer as regular files in `/etc/systemd/system`, wait for `/data` and any scheduled UniFi restore, and call `manage.sh on-boot`. The maintenance service, not a second independent boot entry, starts the application. Its timer checks again after boot and daily; start failures retry after five minutes.
- `tail-wake.service` runs Rust unprivileged and sends tracing output to journald. The startup helper rejects any other frontend targeting the wake backend, then supplies a protected config snapshot. `manage.sh repair` restarts when the live snapshot differs from `hosts.toml`.
- Keep release-channel updates separate from the durable management code; pinned installs must stay offline during maintenance.
- Preserve pinning, authenticated channel manifests, rollback and manual recovery. Do not assume that UniFi firmware preserves `/etc` or `/data`, or that the repair unit can recover itself when erased. Do not overwrite unrelated units, accounts, or Serve mappings.

## Build and test

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

- `tests/wake.rs` uses a fake clock and recording sender for config, policy, exact packet bytes, subnet selection, and rate limits. It never sends to a real LAN.
- `.github/workflows/ci.yml` builds and packages on Linux ARM64. Locally, use its versioned Rust image or `cargo build --release --locked --target aarch64-unknown-linux-gnu` with a compatible GNU toolchain and sysroot. `ci/package` expects a runnable ARM64 Linux executable and GNU tar.
- `scripts/tests/integration` tests signed bootstrap downloads and the offline installer with mocked systemd and Tailscale. It covers pre-install verification failures, startup failure, rollback, and teardown. Run it through the ARM64 `docker-install` CI job or `ci/Dockerfile.install`.
- Run `ci/e2e` to build both releases, or `ci/e2e path/to/release.tar.gz` to reuse a built release. It boots real systemd, exercises the actual HTTP listener and UDP payload, upgrades on reboot, removes units to simulate firmware loss, tests both recovery paths, and verifies rollback and uninstall. The disposable container has an isolated network, no published ports, and no host bind mounts. Tailscale is stubbed; this does not test a live tailnet, real firmware, or a sleeping NIC.
- For gateway lifecycle changes, exercise the installer suite and real-systemd suite before relying on a supervised hardware test. Do not use a live gateway for automated tests.

## Releases

Protect `v*` tags, configure reviewers for the GitHub `release` environment, and supply `TAIL_WAKE_CHANNEL_SIGNING_KEY` as its private PEM secret.
Keep the private key off the gateway. Keep the public PEM in `keys/channel-public.pem`, the bootstrap, and the README fingerprint in sync. Bootstrap must not replace an enrolled key.
Bump `Cargo.toml` and `Cargo.lock` together and create a reviewed `vX.Y.Z` tag.
The release job publishes the CI-tested archive with GitHub provenance, plus `SHA256SUMS` and a signed stable manifest.
Use `gh` on the admin computer for provenance verification; the gateway uses OpenSSL and the trusted PEM to verify stable downloads without `gh`.

Keep the packaged `README.md`, `examples/hosts.toml`, and helper CLI examples aligned.
`AGENTS.md` is maintained in the source repository, not shipped in the gateway bundle.
