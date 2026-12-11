use std::collections::BTreeMap;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use axum::routing::post;
use axum::{Json, Router};
use cued::api::{router, AppState};
use cued::config::{CliConfig, Config, OpenAiConfig, ProviderConfig, SplitConfig};
use http_body_util::BodyExt;
use serde_json::{json, Value};
use tower::ServiceExt;

const GOOD: &str = r#"{"definition":"Plain English with API.","follow_up_terms":["a","b","c","d"," "]}"#;

fn sh(script: &str, timeout_secs: u64) -> ProviderConfig {
    ProviderConfig::Cli(CliConfig {
        command: "sh".into(),
        args: vec!["-c".into(), script.into()],
        timeout_secs,
        cwd: None,
    })
}

fn state(providers: Vec<(&str, ProviderConfig)>, active: &str) -> (AppState, std::path::PathBuf) {
    let dir = std::env::temp_dir().join(format!("cue-test-{}-{}", std::process::id(), rand_id()));
    let path = dir.join("config.json");
    let cfg = Config {
        listen: "127.0.0.1:0".into(),
        active_provider: active.into(),
        providers: providers.into_iter().map(|(k, v)| (k.to_string(), v)).collect::<BTreeMap<_, _>>(),
    };
    (AppState::new(cfg, path.clone()), path)
}

fn rand_id() -> u128 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
}

async fn call(app: &Router, method: &str, uri: &str, body: Option<Value>, extra: &[(&str, &str)]) -> (StatusCode, Value) {
    let mut b = Request::builder().method(method).uri(uri).header("host", "127.0.0.1:47321");
    for (k, v) in extra {
        b = b.header(*k, *v);
    }
    let req = match body {
        Some(v) => b.header("content-type", "application/json").body(Body::from(v.to_string())).unwrap(),
        None => b.body(Body::empty()).unwrap(),
    };
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = resp.into_body().collect().await.unwrap().to_bytes();
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

#[tokio::test]
async fn health_and_config() {
    let (s, _) = state(vec![("p", sh("true", 5))], "p");
    let app = router(s);
    let (st, v) = call(&app, "GET", "/health", None, &[]).await;
    assert_eq!((st, v["status"].as_str()), (StatusCode::OK, Some("ok")));
    let (st, v) = call(&app, "GET", "/config", None, &[]).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(v["active_provider"], "p");
    assert_eq!(v["providers"]["p"]["type"], "cli");
}

#[tokio::test]
async fn explain_extracts_json_from_noisy_output_and_reads_stdin() {
    // Echo stdin check: the script fails unless the prompt arrives on stdin.
    let script = format!(
        "in=$(cat); case \"$in\" in *'<target_term>idempotent</target_term>'*) ;; *) exit 9;; esac; \
         echo 'log {{oops}}' >&2; echo '{{\"level\":\"info\"}}'; echo '```json'; echo '{GOOD}'; echo '```'"
    );
    let (s, _) = state(vec![("p", sh(&script, 5))], "p");
    let app = router(s);
    let (st, v) = call(&app, "POST", "/explain", Some(json!({"target_term":"idempotent","local_window":"x","source_app":"Xcode"})), &[]).await;
    assert_eq!(st, StatusCode::OK, "{v}");
    assert_eq!(v["provider_used"], "p");
    assert_eq!(v["definition"], "Plain English with API.");
    assert!(v.get("fa_translation").is_none(), "translations are not part of /explain");
    assert_eq!(v["follow_up_terms"], json!(["a", "b", "c"]));
}

#[tokio::test]
async fn explain_timeout_kills_and_returns_504() {
    let (s, _) = state(vec![("slow", sh("sleep 30", 1))], "slow");
    let app = router(s);
    let t = std::time::Instant::now();
    let (st, v) = call(&app, "POST", "/explain", Some(json!({"target_term":"x"})), &[]).await;
    assert_eq!(st, StatusCode::GATEWAY_TIMEOUT, "{v}");
    assert!(t.elapsed().as_secs() < 5);
}

#[tokio::test]
async fn explain_errors() {
    let (s, _) = state(vec![("bad", sh("echo no json here", 5)), ("missing", ProviderConfig::Cli(CliConfig { command: "/nonexistent/x".into(), args: vec![], timeout_secs: 5, cwd: None }))], "bad");
    let app = router(s);
    let (st, _) = call(&app, "POST", "/explain", Some(json!({"target_term":"  "})), &[]).await;
    assert_eq!(st, StatusCode::BAD_REQUEST);
    let (st, _) = call(&app, "POST", "/explain", Some(json!({"target_term":"x"})), &[]).await;
    assert_eq!(st, StatusCode::BAD_GATEWAY);
    let (st, _) = call(&app, "POST", "/explain", Some(json!({"target_term":"x","provider_override":"nope"})), &[]).await;
    assert_eq!(st, StatusCode::NOT_FOUND);
    let (st, _) = call(&app, "POST", "/explain", Some(json!({"target_term":"x","provider_override":"missing"})), &[]).await;
    assert_eq!(st, StatusCode::BAD_GATEWAY);
}

#[tokio::test]
async fn provider_switch_runtime_and_persist() {
    let (s, path) = state(vec![("a", sh("true", 5)), ("b", sh("true", 5))], "a");
    let app = router(s);
    let (st, _) = call(&app, "POST", "/config/provider", Some(json!({"provider":"zzz"})), &[]).await;
    assert_eq!(st, StatusCode::NOT_FOUND);

    let (st, _) = call(&app, "POST", "/config/provider", Some(json!({"provider":"b"})), &[]).await;
    assert_eq!(st, StatusCode::OK);
    assert!(!path.exists(), "runtime switch must not write the file");
    let (_, v) = call(&app, "GET", "/config", None, &[]).await;
    assert_eq!(v["active_provider"], "b");

    let (st, _) = call(&app, "POST", "/config/provider", Some(json!({"provider":"a","persist":true})), &[]).await;
    assert_eq!(st, StatusCode::OK);
    let on_disk: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(on_disk["active_provider"], "a");
}

#[tokio::test]
async fn browser_and_foreign_host_requests_are_refused() {
    let (s, _) = state(vec![("p", sh("true", 5))], "p");
    let app = router(s);
    let (st, _) = call(&app, "GET", "/health", None, &[("origin", "https://evil.example")]).await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    let req = Request::builder().uri("/health").header("host", "evil.example").body(Body::empty()).unwrap();
    assert_eq!(app.clone().oneshot(req).await.unwrap().status(), StatusCode::FORBIDDEN);
}

#[tokio::test]
async fn openai_compat_provider_against_mock_server() {
    async fn chat(Json(body): Json<Value>) -> Json<Value> {
        assert_eq!(body["temperature"], 0.1);
        assert_eq!(body["max_tokens"], 123);
        assert_eq!(body["messages"][0]["role"], "system");
        Json(json!({"choices":[{"message":{"content": format!("Sure! {GOOD} done")}}]}))
    }
    let mock = Router::new().route("/v1/chat/completions", post(chat));
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move { axum::serve(l, mock).await.unwrap() });

    let p = ProviderConfig::OpenaiCompat(OpenAiConfig {
        base_url: format!("http://127.0.0.1:{port}/v1"),
        model: "m".into(),
        api_key_env: None,
        max_tokens: 123,
        timeout_secs: 5,
    });
    let (s, _) = state(vec![("local_or_openai", p)], "local_or_openai");
    let (st, v) = call(&router(s), "POST", "/explain", Some(json!({"target_term":"x"})), &[]).await;
    assert_eq!(st, StatusCode::OK, "{v}");
    assert_eq!(v["provider_used"], "local_or_openai");
}

#[tokio::test]
async fn default_config_is_created_and_reloaded() {
    let dir = std::env::temp_dir().join(format!("cue-cfg-{}-{}", std::process::id(), rand_id()));
    let path = dir.join("nested/config.json");
    let a = cued::config::load_or_create(&path).await.unwrap();
    assert!(path.exists());
    let b = cued::config::load_or_create(&path).await.unwrap();
    assert_eq!(a.active_provider, b.active_provider);
    assert_eq!(a.active_provider, "default");
    assert_eq!(b.providers.len(), 7);
    // Invalid file is an error and is not overwritten.
    std::fs::write(&path, "{ broken").unwrap();
    assert!(cued::config::load_or_create(&path).await.is_err());
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "{ broken");
}

fn split(d: &str, det: &str, t: &str) -> ProviderConfig {
    ProviderConfig::Split(SplitConfig { definition: d.into(), detail: det.into(), translation: t.into() })
}

/// A provider that prints `json` only if the prompt it gets on stdin contains `needle`.
fn canned(needle: &str, json: &str) -> ProviderConfig {
    sh(&format!("in=$(cat); case \"$in\" in *'{needle}'*) echo '{json}';; *) echo wrong prompt >&2; exit 9;; esac"), 5)
}

const DEF: &str = r#"{"definition":"Plain English.","follow_up_terms":["PUT","Idempotent","a","b","c"]}"#;
const DETAIL: &str = r#"{"definition":"A longer explanation with more words.","follow_up_terms":["retry"]}"#;
const TRANS: &str = r#"{"translation":"ترجمه با kqueue"}"#;

fn split_state() -> Router {
    let (s, _) = state(
        vec![
            ("default", split("d", "h", "t")),
            ("d", canned("1-2 short sentences", DEF)),
            ("h", canned("3-5 short sentences", DETAIL)),
            ("t", canned("into Persian", TRANS)),
        ],
        "default",
    );
    router(s)
}

#[tokio::test]
async fn split_uses_each_part_with_its_own_prompt() {
    let app = split_state();
    let (st, v) = call(&app, "POST", "/explain", Some(json!({"target_term":"idempotent","local_window":"x"})), &[]).await;
    assert_eq!(st, StatusCode::OK, "{v}");
    assert_eq!(v["provider_used"], "default");
    assert_eq!(v["definition"], "Plain English.");
    assert_eq!(v["follow_up_terms"], json!(["PUT", "a", "b"]), "target term dropped, capped at 3");
    assert!(v.get("fa_translation").is_none());

    let (st, v) = call(&app, "POST", "/explain", Some(json!({"target_term":"idempotent","detail":true})), &[]).await;
    assert_eq!(st, StatusCode::OK, "{v}");
    assert_eq!(v["definition"], "A longer explanation with more words.");

    let (st, v) = call(&app, "POST", "/translate", Some(json!({"text":"It waits for events.","lang":"fa","target_term":"kqueue"})), &[]).await;
    assert_eq!(st, StatusCode::OK, "{v}");
    assert_eq!((v["lang"].as_str(), v["translation"].as_str(), v["provider_used"].as_str()), (Some("fa"), Some("ترجمه با kqueue"), Some("default")));
}

#[tokio::test]
async fn translate_asks_for_the_right_language_and_validates() {
    let (s, _) = state(vec![("p", canned("into Turkish", r#"{"translation":"çeviri"}"#))], "p");
    let app = router(s);
    let (st, v) = call(&app, "POST", "/translate", Some(json!({"text":"Hello","lang":"tr"})), &[]).await;
    assert_eq!((st, v["translation"].as_str()), (StatusCode::OK, Some("çeviri")));
    // Persian prompt does not match this provider's needle: the provider fails
    let (st, _) = call(&app, "POST", "/translate", Some(json!({"text":"Hello","lang":"fa"})), &[]).await;
    assert_eq!(st, StatusCode::BAD_GATEWAY);
    let (st, _) = call(&app, "POST", "/translate", Some(json!({"text":"  ","lang":"fa"})), &[]).await;
    assert_eq!(st, StatusCode::BAD_REQUEST);
    let (st, _) = call(&app, "POST", "/translate", Some(json!({"text":"x","lang":"de"})), &[]).await;
    assert!(st.is_client_error());
    let long = "x".repeat(4001);
    let (st, _) = call(&app, "POST", "/translate", Some(json!({"text":long,"lang":"fa"})), &[]).await;
    assert_eq!(st, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn split_failure_names_the_part() {
    let (s, _) = state(
        vec![("default", split("d", "d", "t")), ("d", canned("1-2 short sentences", DEF)), ("t", sh("cat >/dev/null; exit 3", 5))],
        "default",
    );
    let app = router(s);
    let (st, _) = call(&app, "POST", "/explain", Some(json!({"target_term":"x"})), &[]).await;
    assert_eq!(st, StatusCode::OK, "a broken translation part must not affect /explain");
    let (st, v) = call(&app, "POST", "/translate", Some(json!({"text":"x","lang":"fa"})), &[]).await;
    assert_eq!(st, StatusCode::BAD_GATEWAY);
    assert!(v["error"].as_str().unwrap().starts_with("translation:"), "{v}");
}

#[test]
fn config_validation_checks_split_parts() {
    let mut c = Config::default();
    assert!(c.validate().is_ok());
    c.providers.insert("default".into(), split("devin_flash", "devin_haiku", "nope"));
    assert!(c.validate().unwrap_err().contains("unknown provider 'nope'"));
    c.providers.insert("default".into(), split("devin_flash", "default", "devin_gemini"));
    assert!(c.validate().unwrap_err().contains("another split"));
}
