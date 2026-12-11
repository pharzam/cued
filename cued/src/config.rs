//! Config file model, default config, load and atomic save.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

pub const DEFAULT_LISTEN: &str = "127.0.0.1:47321";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Config {
    #[serde(default = "default_listen")]
    pub listen: String,
    pub active_provider: String,
    pub providers: BTreeMap<String, ProviderConfig>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ProviderConfig {
    /// Runs a local CLI. The prompt goes to stdin, the reply is read from stdout/stderr.
    Cli(CliConfig),
    /// Any server with `POST {base_url}/chat/completions`.
    OpenaiCompat(OpenAiConfig),
    /// Google Gemini `generateContent`.
    Gemini(GeminiConfig),
    /// Uses other providers for each part of the answer. The three parts run on their own.
    Split(SplitConfig),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SplitConfig {
    /// Short English definition (and follow-up terms). Runs in parallel with `translation`.
    pub definition: String,
    /// Longer English explanation, asked for with `"detail": true`.
    pub detail: String,
    /// Persian and Turkish translation of the term.
    pub translation: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CliConfig {
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default = "default_cli_timeout")]
    pub timeout_secs: u64,
    /// Working directory for the child. Default: the OS temp dir.
    #[serde(default)]
    pub cwd: Option<PathBuf>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OpenAiConfig {
    /// Example: `http://127.0.0.1:8080/v1`. `/chat/completions` is appended.
    pub base_url: String,
    pub model: String,
    /// NAME of an environment variable that holds the key. Never the key itself.
    #[serde(default)]
    pub api_key_env: Option<String>,
    #[serde(default = "default_max_tokens")]
    pub max_tokens: u32,
    #[serde(default = "default_http_timeout")]
    pub timeout_secs: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GeminiConfig {
    pub model: String,
    pub api_key_env: String,
    #[serde(default = "default_gemini_base")]
    pub base_url: String,
    #[serde(default = "default_max_tokens")]
    pub max_tokens: u32,
    #[serde(default = "default_http_timeout")]
    pub timeout_secs: u64,
}

fn default_listen() -> String {
    DEFAULT_LISTEN.into()
}
fn default_cli_timeout() -> u64 {
    45
}
fn default_http_timeout() -> u64 {
    20
}
fn default_max_tokens() -> u32 {
    400
}
fn default_gemini_base() -> String {
    "https://generativelanguage.googleapis.com/v1beta".into()
}

fn devin_cli(model: &str) -> ProviderConfig {
    ProviderConfig::Cli(CliConfig {
        command: "devin".into(),
        // `normal` auto-approves read-only tools only. In print mode nothing
        // else can be approved, so the run stays read-only.
        args: ["-p", "--model", model, "--permission-mode", "normal", "--respect-workspace-trust", "false"]
            .map(String::from)
            .to_vec(),
        timeout_secs: default_cli_timeout(),
        cwd: None,
    })
}

impl Default for Config {
    fn default() -> Self {
        let mut providers = BTreeMap::new();
        providers.insert(
            "default".into(),
            ProviderConfig::Split(SplitConfig {
                definition: "devin_flash".into(),
                detail: "devin_haiku".into(),
                translation: "devin_gemini".into(),
            }),
        );
        providers.insert("devin_flash".into(), devin_cli("swe-2-flash-medium"));
        providers.insert("devin_haiku".into(), devin_cli("claude-haiku-5-5-low"));
        providers.insert("devin_gemini".into(), devin_cli("gemini-3-7-flash-low"));
        // Apple's on-device model, through the `cue-apple` helper (see ../cue-apple).
        providers.insert(
            "apple_local".into(),
            ProviderConfig::Cli(CliConfig {
                command: "cue-apple".into(),
                args: vec![],
                timeout_secs: 20,
                cwd: None,
            }),
        );
        providers.insert(
            "local_or_openai".into(),
            ProviderConfig::OpenaiCompat(OpenAiConfig {
                base_url: "http://127.0.0.1:8080/v1".into(),
                model: "local-model".into(),
                api_key_env: None,
                max_tokens: default_max_tokens(),
                timeout_secs: default_http_timeout(),
            }),
        );
        providers.insert(
            "fast_cloud".into(),
            ProviderConfig::Gemini(GeminiConfig {
                model: "gemini-2.5-flash-lite".into(),
                api_key_env: "GEMINI_API_KEY".into(),
                base_url: default_gemini_base(),
                max_tokens: default_max_tokens(),
                timeout_secs: 15,
            }),
        );
        Config { listen: default_listen(), active_provider: "default".into(), providers }
    }
}

impl Config {
    pub fn validate(&self) -> Result<(), String> {
        if !self.providers.contains_key(&self.active_provider) {
            return Err(format!("active_provider '{}' is not in providers", self.active_provider));
        }
        for (name, p) in &self.providers {
            let ProviderConfig::Split(split) = p else { continue };
            for part in [&split.definition, &split.detail, &split.translation] {
                match self.providers.get(part) {
                    None => return Err(format!("split provider '{name}' uses unknown provider '{part}'")),
                    Some(ProviderConfig::Split(_)) => {
                        return Err(format!("split provider '{name}' cannot use another split provider '{part}'"))
                    }
                    Some(_) => {}
                }
            }
        }
        Ok(())
    }
}

/// `$CUE_CONFIG`, else `~/.config/cue/config.json`.
pub fn config_path() -> Result<PathBuf, String> {
    if let Some(p) = std::env::var_os("CUE_CONFIG") {
        return Ok(p.into());
    }
    let home = std::env::var_os("HOME").ok_or("HOME is not set")?;
    Ok(PathBuf::from(home).join(".config/cue/config.json"))
}

/// Load the config. If the file is missing, write the default and return it.
/// A file that exists but is invalid is an error: it is never overwritten.
pub async fn load_or_create(path: &Path) -> Result<Config, String> {
    match tokio::fs::read_to_string(path).await {
        Ok(text) => {
            let cfg: Config = serde_json::from_str(&text)
                .map_err(|e| format!("{}: invalid config: {e}", path.display()))?;
            cfg.validate().map_err(|e| format!("{}: {e}", path.display()))?;
            Ok(cfg)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            let cfg = Config::default();
            save(path, &cfg).await?;
            Ok(cfg)
        }
        Err(e) => Err(format!("{}: {e}", path.display())),
    }
}

/// Atomic save: write a temp file in the same directory, then rename.
pub async fn save(path: &Path, cfg: &Config) -> Result<(), String> {
    let dir = path.parent().ok_or("config path has no parent")?;
    tokio::fs::create_dir_all(dir).await.map_err(|e| format!("{}: {e}", dir.display()))?;
    let mut json = serde_json::to_string_pretty(cfg).map_err(|e| e.to_string())?;
    json.push('\n');
    let tmp = path.with_extension("json.tmp");
    tokio::fs::write(&tmp, json).await.map_err(|e| format!("{}: {e}", tmp.display()))?;
    tokio::fs::rename(&tmp, path).await.map_err(|e| format!("{}: {e}", path.display()))
}
