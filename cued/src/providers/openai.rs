use async_trait::async_trait;
use serde_json::{json, Value};

use super::{check_status, env_key, map_reqwest, secs, LlmProvider, ProviderError};
use crate::config::OpenAiConfig;

pub struct OpenAiProvider {
    cfg: OpenAiConfig,
    http: reqwest::Client,
}

impl OpenAiProvider {
    pub fn new(cfg: OpenAiConfig, http: reqwest::Client) -> Self {
        Self { cfg, http }
    }
}

#[async_trait]
impl LlmProvider for OpenAiProvider {
    async fn complete(&self, system: &str, user: &str) -> Result<String, ProviderError> {
        let url = format!("{}/chat/completions", self.cfg.base_url.trim_end_matches('/'));
        let mut req = self
            .http
            .post(url)
            .timeout(secs(self.cfg.timeout_secs))
            .json(&json!({
                "model": self.cfg.model,
                "temperature": 0.1,
                "max_tokens": self.cfg.max_tokens,
                "messages": [
                    {"role": "system", "content": system},
                    {"role": "user", "content": user},
                ],
            }));
        if let Some(var) = &self.cfg.api_key_env {
            req = req.bearer_auth(env_key(var)?);
        }
        let resp = req.send().await.map_err(|e| map_reqwest(e, self.cfg.timeout_secs))?;
        let body: Value = check_status(resp)
            .await?
            .json()
            .await
            .map_err(|e| map_reqwest(e, self.cfg.timeout_secs))?;
        body.pointer("/choices/0/message/content")
            .and_then(Value::as_str)
            .map(str::to_owned)
            .ok_or_else(|| ProviderError::Failed("response has no choices[0].message.content".into()))
    }
}
