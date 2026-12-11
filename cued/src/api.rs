//! HTTP surface of `cued`.

use std::path::PathBuf;
use std::sync::Arc;

use axum::extract::{Request, State};
use axum::http::{header, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::RwLock;

use crate::config::{self, Config, ProviderConfig};
use crate::extract::first_json_object;
use crate::prompt::{self, DefinitionOutput, ExplainRequest, ExplainResponse, ModelOutput, TranslationOutput};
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
    /// Put the name of the failed part in front of the message.
    fn in_part(self, part: &str) -> Self {
        Self(self.0, format!("{part}: {}", self.1))
    }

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

/// What to run for one request, copied out of the config so no lock is held while we wait.
enum Plan {
    Single(ProviderConfig),
    Split { definition: ProviderConfig, detail: ProviderConfig, translation: ProviderConfig },
}

/// Run one provider and read the first JSON object of shape `T` from its output.
async fn call<T: DeserializeOwned>(
    http: &reqwest::Client,
    cfg: &ProviderConfig,
    system: &str,
    user: &str,
    part: &str,
) -> Result<T, ApiError> {
    let raw = providers::build(cfg, http)
        .complete(system, user)
        .await
        .map_err(|e| ApiError::from(e).in_part(part))?;
    first_json_object::<T>(&raw).ok_or_else(|| {
        tracing::warn!(part, "no valid JSON object in provider output");
        ApiError(StatusCode::BAD_GATEWAY, format!("{part}: provider output has no valid JSON object"))
    })
}

async fn explain(State(s): State<AppState>, Json(req): Json<ExplainRequest>) -> Result<Json<ExplainResponse>, ApiError> {
    let term = req.target_term.trim().to_string();
    if term.is_empty() {
        return Err(ApiError::bad("target_term is empty"));
    }
    if term.chars().count() > prompt::MAX_TERM_CHARS {
        return Err(ApiError::bad(format!("target_term is longer than {} characters", prompt::MAX_TERM_CHARS)));
    }

    let (name, plan) = {
        let cfg = s.config.read().await;
        let name = req.provider_override.clone().unwrap_or_else(|| cfg.active_provider.clone());
        let unknown = || ApiError(StatusCode::NOT_FOUND, format!("unknown provider '{name}'"));
        let plan = match cfg.providers.get(&name).ok_or_else(unknown)? {
            ProviderConfig::Split(sp) => {
                let get = |n: &String| {
                    cfg.providers.get(n).cloned().ok_or_else(|| {
                        ApiError(StatusCode::INTERNAL_SERVER_ERROR, format!("split provider uses unknown provider '{n}'"))
                    })
                };
                Plan::Split { definition: get(&sp.definition)?, detail: get(&sp.detail)?, translation: get(&sp.translation)? }
            }
            other => Plan::Single(other.clone()),
        };
        (name, plan)
    };

    let user = prompt::user_prompt(&req);
    let bad_output = || ApiError(StatusCode::BAD_GATEWAY, "provider returned an empty answer".to_string());

    let response = match (plan, req.detail) {
        (Plan::Single(p), false) => {
            let m: ModelOutput = call(&s.http, &p, prompt::SYSTEM_PROMPT, &user, &name).await?;
            ExplainResponse::full(&name, &term, m)
        }
        (Plan::Single(p), true) | (Plan::Split { detail: p, .. }, true) => {
            let d: DefinitionOutput = call(&s.http, &p, prompt::DETAIL_PROMPT, &user, "detail").await?;
            ExplainResponse::detail(&name, &term, d)
        }
        (Plan::Split { definition, translation, .. }, false) => {
            // The two parts do not depend on each other: run them together.
            let (d, t) = tokio::join!(
                call::<DefinitionOutput>(&s.http, &definition, prompt::DEFINITION_PROMPT, &user, "definition"),
                call::<TranslationOutput>(&s.http, &translation, prompt::TRANSLATION_PROMPT, &user, "translation"),
            );
            ExplainResponse::from_parts(&name, &term, d?, t?)
        }
    };
    response.map(Json).ok_or_else(bad_output)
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
