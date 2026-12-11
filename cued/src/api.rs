//! HTTP surface of `cued`.

use std::path::PathBuf;
use std::sync::Arc;

use axum::extract::{Request, State};
use axum::http::{header, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::RwLock;

use crate::config::{self, Config};
use crate::extract::first_json_object;
use crate::prompt::{self, ExplainRequest, ExplainResponse, ModelOutput};
use crate::providers::{self, ProviderError};

#[derive(Clone)]
pub struct AppState {
    pub config: Arc<RwLock<Config>>,
    pub config_path: PathBuf,
    pub http: reqwest::Client,
}

impl AppState {
    pub fn new(config: Config, config_path: PathBuf) -> Self {
        let http = reqwest::Client::builder()
            .connect_timeout(std::time::Duration::from_secs(5))
            .build()
            .expect("http client");
        Self { config: Arc::new(RwLock::new(config)), config_path, http }
    }
}

pub fn router(state: AppState) -> Router {
    Router::new()
        .route("/health", get(health))
        .route("/config", get(get_config))
        .route("/config/provider", post(set_provider))
        .route("/explain", post(explain))
        .layer(middleware::from_fn(guard))
        .with_state(state)
}

// ---------- errors ----------

pub struct ApiError(StatusCode, String);

impl ApiError {
    fn bad(msg: impl Into<String>) -> Self {
        Self(StatusCode::BAD_REQUEST, msg.into())
    }
}

impl From<ProviderError> for ApiError {
    fn from(e: ProviderError) -> Self {
        let status = match e {
            ProviderError::Timeout(_) => StatusCode::GATEWAY_TIMEOUT,
            ProviderError::MissingKey(_) => StatusCode::SERVICE_UNAVAILABLE,
            _ => StatusCode::BAD_GATEWAY,
        };
        Self(status, e.to_string())
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(json!({ "error": self.1 }))).into_response()
    }
}

// ---------- guard ----------

/// `cued` listens on loopback, but a web page can still reach loopback.
/// Block that: a browser always sends `Origin` on cross-origin requests,
/// and DNS rebinding changes the `Host` header.
async fn guard(req: Request, next: Next) -> Response {
    if req.headers().contains_key(header::ORIGIN) {
        return ApiError(StatusCode::FORBIDDEN, "browser requests are not allowed".into()).into_response();
    }
    let host_ok = req
        .headers()
        .get(header::HOST)
        .and_then(|h| h.to_str().ok())
        .is_some_and(host_allowed);
    if !host_ok {
        return ApiError(StatusCode::FORBIDDEN, "host not allowed".into()).into_response();
    }
    next.run(req).await
}

fn host_allowed(host: &str) -> bool {
    let name = if host.starts_with('[') {
        host.split_once(']').map_or(host, |(h, _)| &host[..=h.len()])
    } else {
        host.split(':').next().unwrap_or(host)
    };
    matches!(name, "127.0.0.1" | "localhost" | "[::1]")
}

// ---------- handlers ----------

async fn health() -> Json<Value> {
    Json(json!({ "status": "ok", "version": env!("CARGO_PKG_VERSION") }))
}

async fn get_config(State(s): State<AppState>) -> Json<Config> {
    Json(s.config.read().await.clone())
}

#[derive(Deserialize)]
struct SetProvider {
    provider: String,
    #[serde(default)]
    persist: bool,
}

async fn set_provider(State(s): State<AppState>, Json(body): Json<SetProvider>) -> Result<Json<Value>, ApiError> {
    let mut cfg = s.config.write().await;
    if !cfg.providers.contains_key(&body.provider) {
        return Err(ApiError(StatusCode::NOT_FOUND, format!("unknown provider '{}'", body.provider)));
    }
    let previous = std::mem::replace(&mut cfg.active_provider, body.provider.clone());
    if body.persist {
        // Keep memory and disk equal: if the save fails, undo the switch.
        if let Err(e) = config::save(&s.config_path, &cfg).await {
            cfg.active_provider = previous;
            return Err(ApiError(StatusCode::INTERNAL_SERVER_ERROR, e));
        }
    }
    Ok(Json(json!({ "active_provider": body.provider, "persisted": body.persist })))
}

async fn explain(State(s): State<AppState>, Json(req): Json<ExplainRequest>) -> Result<Json<ExplainResponse>, ApiError> {
    let term = req.target_term.trim();
    if term.is_empty() {
        return Err(ApiError::bad("target_term is empty"));
    }
    if term.chars().count() > prompt::MAX_TERM_CHARS {
        return Err(ApiError::bad(format!("target_term is longer than {} characters", prompt::MAX_TERM_CHARS)));
    }

    // Copy what we need, then release the lock before any network or process wait.
    let (name, provider_cfg) = {
        let cfg = s.config.read().await;
        let name = req.provider_override.clone().unwrap_or_else(|| cfg.active_provider.clone());
        let Some(p) = cfg.providers.get(&name) else {
            return Err(ApiError(StatusCode::NOT_FOUND, format!("unknown provider '{name}'")));
        };
        (name, p.clone())
    };

    let provider = providers::build(&provider_cfg, &s.http);
    let raw = provider.complete(prompt::SYSTEM_PROMPT, &prompt::user_prompt(&req)).await?;

    first_json_object::<ModelOutput>(&raw)
        .and_then(|m| ExplainResponse::from_model(&name, m))
        .map(Json)
        .ok_or_else(|| {
            tracing::warn!(provider = %name, "no valid JSON object in provider output");
            ApiError(StatusCode::BAD_GATEWAY, "provider output has no valid JSON object".into())
        })
}

#[cfg(test)]
mod tests {
    use super::host_allowed;

    #[test]
    fn hosts() {
        for ok in ["127.0.0.1:47321", "localhost:1", "localhost", "[::1]:47321", "[::1]"] {
            assert!(host_allowed(ok), "{ok}");
        }
        for bad in ["evil.com", "127.0.0.1.evil.com:80", "192.168.1.5:47321", "", "[::2]:1"] {
            assert!(!host_allowed(bad), "{bad}");
        }
    }
}
