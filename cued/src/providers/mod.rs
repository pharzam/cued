//! Pluggable LLM providers. Each returns raw model text. JSON extraction is done by the caller.

mod cli;
mod gemini;
mod openai;

use std::time::Duration;

use async_trait::async_trait;

use crate::config::ProviderConfig;

#[derive(Debug, thiserror::Error)]
pub enum ProviderError {
    #[error("provider timed out after {0}s")]
    Timeout(u64),
    #[error("cannot start '{0}': {1}")]
    Spawn(String, String),
    #[error("environment variable {0} is not set")]
    MissingKey(String),
    #[error("request failed: {0}")]
    Http(String),
    #[error("provider returned HTTP {0}: {1}")]
    Status(u16, String),
    #[error("provider failed: {0}")]
    Failed(String),
}

#[async_trait]
pub trait LlmProvider: Send + Sync {
    async fn complete(&self, system: &str, user: &str) -> Result<String, ProviderError>;
}

pub fn build(cfg: &ProviderConfig, http: &reqwest::Client) -> Box<dyn LlmProvider> {
    match cfg {
        ProviderConfig::Cli(c) => Box::new(cli::CliProvider::new(c.clone())),
        ProviderConfig::OpenaiCompat(c) => Box::new(openai::OpenAiProvider::new(c.clone(), http.clone())),
        ProviderConfig::Gemini(c) => Box::new(gemini::GeminiProvider::new(c.clone(), http.clone())),
        // The API layer turns a split provider into its parts first. This is only a guard.
        ProviderConfig::Split(_) => Box::new(NotCallable),
    }
}

struct NotCallable;

#[async_trait]
impl LlmProvider for NotCallable {
    async fn complete(&self, _: &str, _: &str) -> Result<String, ProviderError> {
        Err(ProviderError::Failed("a split provider cannot be called directly".into()))
    }
}

pub(crate) fn secs(n: u64) -> Duration {
    Duration::from_secs(n)
}

/// Read a key from the environment. Empty counts as missing.
pub(crate) fn env_key(name: &str) -> Result<String, ProviderError> {
    match std::env::var(name) {
        Ok(v) if !v.trim().is_empty() => Ok(v.trim().to_string()),
        _ => Err(ProviderError::MissingKey(name.to_string())),
    }
}

pub(crate) fn map_reqwest(e: reqwest::Error, timeout_secs: u64) -> ProviderError {
    if e.is_timeout() {
        ProviderError::Timeout(timeout_secs)
    } else {
        // `without_url` keeps request URLs out of error text.
        ProviderError::Http(e.without_url().to_string())
    }
}

pub(crate) async fn check_status(resp: reqwest::Response) -> Result<reqwest::Response, ProviderError> {
    let status = resp.status();
    if status.is_success() {
        return Ok(resp);
    }
    let body = resp.text().await.unwrap_or_default();
    let snippet: String = body.chars().take(300).collect();
    Err(ProviderError::Status(status.as_u16(), snippet))
}
