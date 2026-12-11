use async_trait::async_trait;
use serde_json::{json, Value};

use super::{check_status, env_key, map_reqwest, secs, LlmProvider, ProviderError};
use crate::config::GeminiConfig;

pub struct GeminiProvider {
    cfg: GeminiConfig,
    http: reqwest::Client,
}

impl GeminiProvider {
    pub fn new(cfg: GeminiConfig, http: reqwest::Client) -> Self {
        Self { cfg, http }
    }
}

#[async_trait]
impl LlmProvider for GeminiProvider {
    async fn complete(&self, system: &str, user: &str) -> Result<String, ProviderError> {
        let key = env_key(&self.cfg.api_key_env)?;
        let url = format!(
            "{}/models/{}:generateContent",
            self.cfg.base_url.trim_end_matches('/'),
            self.cfg.model
        );
        let resp = self
            .http
            .post(url)
            // Header, not query string: the key stays out of URLs and logs.
            .header("x-goog-api-key", key)
            .timeout(secs(self.cfg.timeout_secs))
            .json(&json!({
                "system_instruction": {"parts": [{"text": system}]},
                "contents": [{"role": "user", "parts": [{"text": user}]}],
                "generationConfig": {
                    "temperature": 0.1,
                    "maxOutputTokens": self.cfg.max_tokens,
                    "responseMimeType": "application/json",
                },
            }))
            .send()
            .await
            .map_err(|e| map_reqwest(e, self.cfg.timeout_secs))?;
        let body: Value = check_status(resp)
            .await?
            .json()
            .await
            .map_err(|e| map_reqwest(e, self.cfg.timeout_secs))?;
        let parts = body
            .pointer("/candidates/0/content/parts")
            .and_then(Value::as_array)
            .ok_or_else(|| ProviderError::Failed("response has no candidates[0].content.parts".into()))?;
        let text: String = parts.iter().filter_map(|p| p["text"].as_str()).collect();
        if text.is_empty() {
            return Err(ProviderError::Failed("response text is empty".into()));
        }
        Ok(text)
    }
}
