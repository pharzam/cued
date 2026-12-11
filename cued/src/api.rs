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
use crate::prompt::{
    self, DefinitionOutput, ExplainRequest, ExplainResponse, Lang, TranslateRequest, TranslateResponse, TranslationOutput,
};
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
        .route("/translate", post(translate))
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

/// The provider to run for each kind of work. A plain provider does all of it.
struct Plan {
    definition: ProviderConfig,
    detail: ProviderConfig,
    translation: ProviderConfig,
}

/// Copy what we need out of the config, so no lock is held while we wait.
async fn plan_for(s: &AppState, override_name: Option<&String>) -> Result<(String, Plan), ApiError> {
    let cfg = s.config.read().await;
    let name = override_name.cloned().unwrap_or_else(|| cfg.active_provider.clone());
    let get = |n: &String| {
        cfg.providers
            .get(n)
            .cloned()
            .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, format!("unknown provider '{n}'")))
    };
    let plan = match get(&name)? {
        ProviderConfig::Split(sp) => {
            Plan { definition: get(&sp.definition)?, detail: get(&sp.detail)?, translation: get(&sp.translation)? }
        }
        p => Plan { definition: p.clone(), detail: p.clone(), translation: p },
    };
    Ok((name, plan))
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
    let (name, plan) = plan_for(&s, req.provider_override.as_ref()).await?;

    let user = prompt::user_prompt(&req);
    let (cfg, system, part) = if req.detail {
        (&plan.detail, prompt::DETAIL_PROMPT, "detail")
    } else {
        (&plan.definition, prompt::DEFINITION_PROMPT, "definition")
    };
    let out: DefinitionOutput = call(&s.http, cfg, system, &user, part).await?;
    ExplainResponse::new(&name, &term, out)
        .map(Json)
        .ok_or_else(|| ApiError(StatusCode::BAD_GATEWAY, "provider returned an empty answer".to_string()))
}

/// Translate a text (the description in the tooltip) into Persian or Turkish.
async fn translate(State(s): State<AppState>, Json(req): Json<TranslateRequest>) -> Result<Json<TranslateResponse>, ApiError> {
    let text = req.text.trim();
    if text.is_empty() {
        return Err(ApiError::bad("text is empty"));
    }
    if text.chars().count() > prompt::MAX_TRANSLATE_CHARS {
        return Err(ApiError::bad(format!("text is longer than {} characters", prompt::MAX_TRANSLATE_CHARS)));
    }
    let (name, plan) = plan_for(&s, req.provider_override.as_ref()).await?;

    let system = prompt::translate_prompt(req.lang.name());
    let out: TranslationOutput = call(&s.http, &plan.translation, &system, &prompt::translate_user_prompt(&req), "translation").await?;
    let translation = out.translation.trim().to_string();
    if translation.is_empty() {
        return Err(ApiError(StatusCode::BAD_GATEWAY, "provider returned an empty answer".to_string()));
    }
    Ok(Json(TranslateResponse {
        provider_used: name,
        lang: match req.lang {
            Lang::Fa => "fa",
            Lang::Tr => "tr",
        },
        translation,
    }))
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
