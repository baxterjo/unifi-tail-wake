use std::{error::Error, net::Ipv4Addr, path::PathBuf};

use clap::Parser;
use tail_wake::{
    config,
    domain::{ports::MonotonicClock, service::Service},
    inbound::http,
    outbound::udp::LanSender,
};

const CONFIG: &str = "/data/tail-wake/hosts.toml";

#[derive(Parser)]
#[command(
    name = "tail-wake",
    version,
    about = "Serve private Wake-on-LAN requests"
)]
struct Cli {
    /// Read host definitions from this TOML file.
    #[arg(long, default_value = CONFIG, value_name = "PATH")]
    config: PathBuf,

    /// Validate the config and exit without opening a listener.
    #[arg(long, conflicts_with = "print_serve_port")]
    check_config: bool,

    /// Print the configured Tailscale Serve HTTPS port and exit.
    #[arg(long)]
    print_serve_port: bool,
}

/// Parses CLI options and starts the loopback service unless validating config.
#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    // Parse arguments and validate the config before opening sockets.
    let cli = Cli::parse();
    let config = config::load(&cli.config)?;
    if cli.check_config {
        println!("configuration valid ({} hosts)", config.hosts.len());
        return Ok(());
    }
    if cli.print_serve_port {
        println!("{}", config.serve_port);
        return Ok(());
    }
    tracing_subscriber::fmt().with_ansi(false).init();
    let listener =
        tokio::net::TcpListener::bind((Ipv4Addr::LOCALHOST, config::BACKEND_PORT)).await?;
    tracing::info!(address = %listener.local_addr()?, serve_port = config.serve_port, hosts = config.hosts.len(), "listening");
    axum::serve(
        listener,
        http::router(Service::new(config.hosts, LanSender, MonotonicClock)),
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
