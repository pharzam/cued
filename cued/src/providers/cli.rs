use std::process::Stdio;

use async_trait::async_trait;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;
use tokio::time::timeout;

use super::{secs, LlmProvider, ProviderError};
use crate::config::CliConfig;

pub struct CliProvider {
    cfg: CliConfig,
}

impl CliProvider {
    pub fn new(cfg: CliConfig) -> Self {
        Self { cfg }
    }
}

#[async_trait]
impl LlmProvider for CliProvider {
    async fn complete(&self, system: &str, user: &str) -> Result<String, ProviderError> {
        let cwd = self.cfg.cwd.clone().unwrap_or_else(std::env::temp_dir);
        let mut child = Command::new(&self.cfg.command)
            .args(&self.cfg.args)
            .current_dir(cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            // If the timeout drops the future below, the child is killed.
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| ProviderError::Spawn(self.cfg.command.clone(), e.to_string()))?;

        // The prompt goes over stdin: not visible in `ps`, no arg size limit.
        let prompt = format!("{system}\n\n{user}\n");
        let mut stdin = child.stdin.take().expect("stdin is piped");
        let write = async move {
            // A child that exits early closes the pipe. That is not our error.
            let _ = stdin.write_all(prompt.as_bytes()).await;
            drop(stdin);
        };

        let run = async {
            let (_, out) = tokio::join!(write, child.wait_with_output());
            out
        };
        let out = timeout(secs(self.cfg.timeout_secs), run)
            .await
            .map_err(|_| ProviderError::Timeout(self.cfg.timeout_secs))?
            .map_err(|e| ProviderError::Failed(e.to_string()))?;

        // Logs can be on either stream. stdout first, then stderr.
        let mut text = String::from_utf8_lossy(&out.stdout).into_owned();
        text.push('\n');
        text.push_str(&String::from_utf8_lossy(&out.stderr));

        if !out.status.success() && !text.contains('{') {
            let tail: String = text.trim().chars().take(300).collect();
            return Err(ProviderError::Failed(format!("{} exited with {}: {tail}", self.cfg.command, out.status)));
        }
        Ok(text)
    }
}
