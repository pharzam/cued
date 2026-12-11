use std::net::SocketAddr;

use cued::api::{router, AppState};
use cued::config;

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt().init();
    if let Err(e) = run().await {
        eprintln!("cued: {e}");
        std::process::exit(1);
    }
}

async fn run() -> Result<(), String> {
    let path = config::config_path()?;
    let cfg = config::load_or_create(&path).await?;

    let addr: SocketAddr = cfg.listen.parse().map_err(|e| format!("listen '{}': {e}", cfg.listen))?;
    if !addr.ip().is_loopback() {
        return Err(format!("listen '{addr}' is not a loopback address; cued only serves localhost"));
    }

    let listener = tokio::net::TcpListener::bind(addr).await.map_err(|e| format!("bind {addr}: {e}"))?;
    tracing::info!(%addr, config = %path.display(), active = %cfg.active_provider, "cued ready");

    axum::serve(listener, router(AppState::new(cfg, path)))
        .with_graceful_shutdown(async {
            let _ = tokio::signal::ctrl_c().await;
        })
        .await
        .map_err(|e| e.to_string())
}
