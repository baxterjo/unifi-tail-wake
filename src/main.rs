use std::{error::Error, net::SocketAddr, path::PathBuf};

use tail_wake::{
    config,
    domain::{ports::MonotonicClock, service::Service},
    inbound::http,
    outbound::udp::LanSender,
};

const LISTEN: &str = "127.0.0.1:8787";
const CONFIG: &str = "/data/tail-wake/hosts.toml";
const USAGE: &str = "Usage: tail-wake [--config PATH] [--check-config]\n       tail-wake --version";

/// Parses CLI options and starts the loopback service unless validating config.
#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    // Parse the command line before opening any gateway sockets.
    let mut args = std::env::args_os().skip(1);
    let mut path = None;
    let mut check = false;
    while let Some(argument) = args.next() {
        match argument.to_str() {
            Some("--version") if args.len() == 0 && path.is_none() && !check => {
                println!("tail-wake {}", env!("CARGO_PKG_VERSION"));
                return Ok(());
            }
            Some("--help" | "-h") => {
                println!("{USAGE}");
                return Ok(());
            }
            Some("--config") if path.is_none() => {
                path = Some(PathBuf::from(args.next().ok_or(USAGE)?));
            }
            Some("--check-config") if !check => check = true,
            _ => return Err(USAGE.into()),
        }
    }
    // Load and validate the complete configuration before serving.
    let path = path.unwrap_or_else(|| PathBuf::from(CONFIG));
    let hosts = config::load(&path)?;
    if check {
        println!("configuration valid ({} hosts)", hosts.len());
        return Ok(());
    }
    tracing_subscriber::fmt().with_ansi(false).init();
    let listener = tokio::net::TcpListener::bind(LISTEN.parse::<SocketAddr>()?).await?;
    tracing::info!(address = LISTEN, hosts = hosts.len(), "listening");
    axum::serve(
        listener,
        http::router(Service::new(hosts, LanSender, MonotonicClock)),
    )
    .with_graceful_shutdown(shutdown())
    .await?;
    Ok(())
}

/// Waits for SIGTERM or Ctrl-C to trigger graceful shutdown.
async fn shutdown() {
    use tokio::signal::unix::{SignalKind, signal};
    if let Ok(mut terminate) = signal(SignalKind::terminate()) {
        tokio::select! { _ = terminate.recv() => {}, _ = tokio::signal::ctrl_c() => {} }
    } else {
        let _ = tokio::signal::ctrl_c().await;
    }
}
