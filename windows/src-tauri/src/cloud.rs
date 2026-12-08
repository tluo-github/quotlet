use crate::gemini::buckets_to_limit_items;
use crate::logs::local_day_string;
use crate::models::{
    CloudCredentials, CloudUser, LocalSnapshot, ProjectRule, SharedOverview, SharedThroughput,
};
use crate::throughput::{compute_throughput, wire_samples};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use chrono::Utc;
use rand::RngCore;
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

pub const DEFAULT_CLOUD_URL: &str = "https://app.quotlet.com";
pub const AGENT_VERSION: &str = env!("CARGO_PKG_VERSION");

pub fn app_data_dir() -> PathBuf {
    if let Some(dir) = dirs::data_local_dir() {
        return dir.join("Quotlet");
    }
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".quotlet")
}

pub fn credentials_path() -> PathBuf {
    app_data_dir().join("credentials.json")
}

pub fn gemini_cache_path() -> PathBuf {
    app_data_dir().join("gemini-usage.json")
}

pub fn load_credentials() -> Option<CloudCredentials> {
    let text = fs::read_to_string(credentials_path()).ok()?;
    let creds = serde_json::from_str::<CloudCredentials>(&text).ok()?;
    if creds.token.trim().is_empty() {
        None
    } else {
        Some(creds)
    }
}

pub fn save_credentials(creds: &CloudCredentials) -> Result<(), String> {
    let path = credentials_path();
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let json = serde_json::to_string_pretty(creds).map_err(|e| e.to_string())?;
    fs::write(&path, json).map_err(|e| e.to_string())
}

pub fn clear_credentials() {
    let _ = fs::remove_file(credentials_path());
}

pub fn device_name() -> String {
    hostname::get()
        .ok()
        .and_then(|s| s.into_string().ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "Windows".to_string())
}

pub fn machine_id() -> String {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        if let Ok(output) = std::process::Command::new("reg")
            .args(["query", r"HKLM\SOFTWARE\Microsoft\Cryptography", "/v", "MachineGuid"])
            .creation_flags(0x08000000)
            .output()
        {
            let text = String::from_utf8_lossy(&output.stdout);
            for line in text.lines() {
                if line.contains("MachineGuid") {
                    if let Some(val) = line.split_whitespace().last() {
                        let clean = val.trim().to_lowercase();
                        if clean.len() >= 8 && clean.len() <= 64 {
                            return format!("win:{clean}");
                        }
                    }
                }
            }
        }
    }
    let file = app_data_dir().join("machine-id");
    if let Ok(saved) = fs::read_to_string(&file) {
        let s = saved.trim().to_string();
        if s.len() >= 8 && s.len() <= 128 {
            return s;
        }
    }
    let generated = format!("win:{}", uuid::Uuid::new_v4());
    if let Some(parent) = file.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let _ = fs::write(&file, &generated);
    generated
}

fn random_b64url(len: usize) -> String {
    let mut bytes = vec![0u8; len];
    rand::thread_rng().fill_bytes(&mut bytes);
    URL_SAFE_NO_PAD.encode(bytes)
}

fn pkce_challenge(verifier: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(verifier.as_bytes());
    URL_SAFE_NO_PAD.encode(hasher.finalize())
}

fn parse_query_param(query: &str, key: &str) -> Option<String> {
    for pair in query.split('&') {
        let mut it = pair.splitn(2, '=');
        let k = it.next()?;
        let v = it.next().unwrap_or("");
        if k == key {
            return urlencoding::decode(v).ok().map(|s| s.into_owned());
        }
    }
    None
}

/// 启动本地 127.0.0.1 回环回调并打开默认浏览器登录 Quotlet Cloud（PKCE）。
pub async fn login_with_browser<F>(base_url: &str, open_url: F) -> Result<CloudCredentials, String>
where
    F: FnOnce(&str) -> Result<(), String>,
{
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .map_err(|e| format!("无法监听本机回调端口: {e}"))?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();
    let verifier = random_b64url(32);
    let challenge = pkce_challenge(&verifier);
    let state = random_b64url(16);
    let redirect_uri = format!("http://127.0.0.1:{port}/callback");
    let login_url = format!(
        "{}/login?client=windows&state={}&code_challenge={}&redirect_uri={}",
        base_url.trim_end_matches('/'),
        urlencoding::encode(&state),
        urlencoding::encode(&challenge),
        urlencoding::encode(&redirect_uri)
    );
    open_url(&login_url)?;

    let code = tokio::time::timeout(Duration::from_secs(300), async {
        loop {
            let (mut stream, _) = listener.accept().await.map_err(|e| e.to_string())?;
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).await.unwrap_or(0);
            let req = String::from_utf8_lossy(&buf[..n]);
            let first_line = req.lines().next().unwrap_or("");
            let path = first_line.split_whitespace().nth(1).unwrap_or("/");
            if !path.starts_with("/callback") {
                let _ = stream.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n").await;
                continue;
            }
            let query = path.splitn(2, '?').nth(1).unwrap_or("");
            let got_code = parse_query_param(query, "code");
            let got_state = parse_query_param(query, "state");
            if let (Some(c), Some(s)) = (got_code, got_state) {
                if s == state && !c.is_empty() {
                    let html = "<!doctype html><meta charset='utf-8'><body style='font-family:system-ui;padding:48px;text-align:center'><h2>Quotlet 登录成功</h2><p>你可以关闭此页面并回到 Quotlet 托盘面板。</p></body>";
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        html.len(),
                        html
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                    return Ok::<String, String>(c);
                }
            }
            let _ = stream
                .write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nContent-Length: 13\r\n\r\nInvalid state")
                .await;
        }
    })
    .await
    .map_err(|_| "浏览器登录超时，请重试".to_string())??;

    let dev_name = device_name();
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .map_err(|e| e.to_string())?;
    let resp = client
        .post(format!("{}/api/auth/exchange", base_url.trim_end_matches('/')))
        .json(&json!({
            "code": code,
            "code_verifier": verifier,
            "device": { "name": dev_name, "machine_id": machine_id() }
        }))
        .send()
        .await
        .map_err(|e| format!("换取凭据失败: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("登录换取失败 (HTTP {})", resp.status().as_u16()));
    }
    #[derive(Deserialize)]
    struct ExchangeResp {
        token: String,
        user: Option<CloudUser>,
    }
    let ex: ExchangeResp = resp.json().await.map_err(|e| e.to_string())?;
    let creds = CloudCredentials {
        token: ex.token,
        base_url: base_url.to_string(),
        user: ex.user,
        device_id: None,
        device_name: dev_name,
    };
    save_credentials(&creds)?;
    Ok(creds)
}

pub async fn send_email_otp(base_url: &str, email: &str) -> Result<(), String> {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .map_err(|e| e.to_string())?;
    let resp = client
        .post(format!("{}/api/auth/email/send", base_url.trim_end_matches('/')))
        .json(&json!({ "email": email.trim(), "lang": "zh" }))
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let body = resp.json::<Value>().await.ok();
        let msg = body
            .as_ref()
            .and_then(|v| v.get("message").or_else(|| v.get("error")).and_then(Value::as_str))
            .unwrap_or("发送验证码失败");
        return Err(msg.to_string());
    }
    Ok(())
}

pub async fn verify_email_otp(base_url: &str, email: &str, code: &str) -> Result<CloudCredentials, String> {
    let dev_name = device_name();
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .map_err(|e| e.to_string())?;
    let resp = client
        .post(format!("{}/api/auth/email/verify", base_url.trim_end_matches('/')))
        .json(&json!({
            "email": email.trim(),
            "code": code.trim(),
            "client": "windows",
            "lang": "zh",
            "device": { "name": dev_name, "machine_id": machine_id() }
        }))
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let body = resp.json::<Value>().await.ok();
        let msg = body
            .as_ref()
            .and_then(|v| v.get("message").or_else(|| v.get("error")).and_then(Value::as_str))
            .unwrap_or("验证码校验失败");
        return Err(msg.to_string());
    }
    #[derive(Deserialize)]
    struct VerifyResp {
        token: String,
        user: Option<CloudUser>,
    }
    let v: VerifyResp = resp.json().await.map_err(|e| e.to_string())?;
    let creds = CloudCredentials {
        token: v.token,
        base_url: base_url.to_string(),
        user: v.user,
        device_id: None,
        device_name: dev_name,
    };
    save_credentials(&creds)?;
    Ok(creds)
}

#[derive(Default)]
pub struct SyncTracker {
    sent_usage: HashMap<String, String>,
    sent_sessions: HashMap<String, String>,
    sent_daily: Option<HashMap<String, String>>,
    sent_hb_sig: Option<String>,
    last_request_at: i64,
    last_tp_push_at: i64,
    last_tp_active: bool,
    supports_gemini_accounts: bool,
    supports_throughput: bool,
}

impl SyncTracker {
    pub fn reset(&mut self) {
        *self = Self::default();
    }
}

pub struct CloudClient {
    http: reqwest::Client,
}

impl CloudClient {
    pub fn new() -> Self {
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(15))
            .build()
            .expect("reqwest client");
        Self { http }
    }

    async fn req(&self, creds: &CloudCredentials, method: reqwest::Method, path: &str, body: Option<Value>) -> Result<Value, (u16, String)> {
        let url = format!("{}{}", creds.base_url.trim_end_matches('/'), path);
        let mut builder = self.http.request(method, url).bearer_auth(&creds.token);
        if let Some(b) = body {
            builder = builder.json(&b);
        }
        let resp = builder.send().await.map_err(|e| (0, e.to_string()))?;
        let status = resp.status().as_u16();
        if !(200..300).contains(&status) {
            return Err((status, format!("HTTP {status}")));
        }
        resp.json::<Value>().await.map_err(|e| (status, e.to_string()))
    }

    pub async fn fetch_me(&self, creds: &CloudCredentials) -> Result<(Option<CloudUser>, Option<String>, Vec<ProjectRule>), (u16, String)> {
        let v = self.req(creds, reqwest::Method::GET, "/api/me", None).await?;
        let user = v.get("user").and_then(|u| serde_json::from_value::<CloudUser>(u.clone()).ok());
        let dev_id = v.get("device").and_then(|d| d.get("id")).and_then(Value::as_str).map(String::from);
        let rules = v
            .get("project_rules")
            .and_then(|r| serde_json::from_value::<Vec<ProjectRule>>(r.clone()).ok())
            .unwrap_or_default();
        Ok((user, dev_id, rules))
    }

    pub async fn fetch_overview(&self, creds: &CloudCredentials, day: &str) -> Result<SharedOverview, (u16, String)> {
        let v = self
            .req(creds, reqwest::Method::GET, &format!("/api/overview?day={day}"), None)
            .await?;
        serde_json::from_value::<SharedOverview>(v).map_err(|e| (200, e.to_string()))
    }

    pub async fn fetch_throughput(&self, creds: &CloudCredentials) -> Result<Vec<SharedThroughput>, (u16, String)> {
        let v = self.req(creds, reqwest::Method::GET, "/api/throughput", None).await?;
        let list = v
            .get("throughput")
            .and_then(|t| serde_json::from_value::<Vec<SharedThroughput>>(t.clone()).ok())
            .unwrap_or_default();
        Ok(list)
    }

    pub async fn sync_all(&self, creds: &CloudCredentials, snap: &LocalSnapshot, tracker: &mut SyncTracker) -> Result<bool, (u16, String)> {
        let now_ms = Utc::now().timestamp_millis();
        let mut sent = false;

        // 1. Heartbeat
        let mut seen = HashSet::new();
        let mut projects = Vec::new();
        for s in &snap.sessions {
            let p = s.project.trim();
            if !p.is_empty() && p != "?" && !p.contains('/') && !p.contains('\\') && seen.insert(p.to_string()) {
                projects.push(p.to_string());
                if projects.len() >= 200 {
                    break;
                }
            }
        }
        let hb = json!({
            "app_version": AGENT_VERSION,
            "device_name": creds.device_name,
            "machine_id": machine_id(),
            "gemini_account_key": snap.gemini_quota.active_key,
            "projects": projects,
        });
        let hb_sig = hb.to_string();
        if tracker.sent_hb_sig.as_deref() != Some(hb_sig.as_str()) || now_ms - tracker.last_request_at >= 115_000 {
            let res = self.req(creds, reqwest::Method::POST, "/api/ingest/heartbeat", Some(hb)).await?;
            tracker.supports_gemini_accounts = res.get("gemini_accounts").and_then(Value::as_bool).unwrap_or(false);
            tracker.supports_throughput = res.get("throughput").and_then(Value::as_bool).unwrap_or(false);
            tracker.sent_hb_sig = Some(hb_sig);
            tracker.last_request_at = now_ms;
            sent = true;
        }

        // 2. Codex quota
        if let Some(c) = &snap.codex_limits {
            if !c.limits.is_empty() {
                let payload = json!({
                    "provider": "codex",
                    "plan": c.plan,
                    "limits": c.limits,
                    "fetched_at": c.observed_at,
                });
                let sig = format!("{}:{}:{}", c.plan.as_deref().unwrap_or(""), serde_json::to_string(&c.limits).unwrap_or_default(), c.observed_at / 900_000);
                if tracker.sent_usage.get("codex").map(String::as_str) != Some(sig.as_str()) {
                    self.req(creds, reqwest::Method::PUT, "/api/ingest/usage", Some(payload)).await?;
                    tracker.sent_usage.insert("codex".to_string(), sig);
                    tracker.last_request_at = now_ms;
                    sent = true;
                }
            }
        }

        // 3. Gemini multi-account quotas
        let mut gem_list = Vec::new();
        if tracker.supports_gemini_accounts && !snap.gemini_quota.accounts.is_empty() {
            gem_list.extend(snap.gemini_quota.accounts.iter().cloned());
        }
        if let Some(cli) = &snap.gemini_quota.cli_limits {
            if !gem_list.iter().any(|g| g.account.is_none()) {
                gem_list.push(cli.clone());
            }
        }
        for g in gem_list {
            let limits = buckets_to_limit_items(&g.buckets, g.observed_at, false);
            if limits.is_empty() {
                continue;
            }
            let mut payload = json!({
                "provider": "gemini",
                "limits": limits,
                "fetched_at": g.observed_at,
            });
            if let Some(plan) = &g.plan {
                payload["plan"] = json!(plan);
            }
            let key = if tracker.supports_gemini_accounts {
                if let Some(acc) = &g.account {
                    payload["account_key"] = json!(acc.key);
                    payload["account_name"] = json!(acc.name);
                    format!("gemini:{}", acc.key)
                } else {
                    "gemini:default".to_string()
                }
            } else {
                "gemini:default".to_string()
            };
            let sig = format!("{}:{}:{}", g.plan.as_deref().unwrap_or(""), serde_json::to_string(&limits).unwrap_or_default(), g.observed_at / 900_000);
            if tracker.sent_usage.get(&key).map(String::as_str) != Some(sig.as_str()) {
                self.req(creds, reqwest::Method::PUT, "/api/ingest/usage", Some(payload)).await?;
                tracker.sent_usage.insert(key, sig);
                tracker.last_request_at = now_ms;
                sent = true;
            }
        }

        // 4. Sessions (delta)
        let mut changed = Vec::new();
        for s in &snap.sessions {
            let active = now_ms - s.last_activity_at < 180_000;
            let mut p = json!({
                "id": s.id,
                "source": s.source,
                "project": s.project,
                "model": s.model,
                "status": if active { "running" } else { "done" },
                "status_at": if active { now_ms } else { s.last_activity_at },
                "started_at": s.started_at,
                "last_activity_at": s.last_activity_at,
                "tokens_in": s.tokens.input,
                "tokens_out": s.tokens.output,
                "tokens_cache_read": s.tokens.cache_read,
                "tokens_cache_write": s.tokens.cache_write,
                "requests": s.requests,
            });
            if s.source == "gemini" && s.is_antigravity_cli {
                p["is_antigravity_cli"] = json!(true);
            }
            if let Some(t) = &s.title {
                p["title"] = json!(t);
            }
            let mut sig_obj = p.clone();
            sig_obj["status_at"] = json!(0);
            let sig = sig_obj.to_string();
            if tracker.sent_sessions.get(&s.id).map(String::as_str) != Some(sig.as_str()) {
                changed.push((s.id.clone(), sig, p));
            }
        }
        for chunk in changed.chunks(100) {
            let batch: Vec<Value> = chunk.iter().map(|(_, _, p)| p.clone()).collect();
            self.req(creds, reqwest::Method::POST, "/api/ingest/sessions", Some(json!({ "sessions": batch }))).await?;
            for (id, sig, _) in chunk {
                tracker.sent_sessions.insert(id.clone(), sig.clone());
            }
            tracker.last_request_at = now_ms;
            sent = true;
        }

        // 5. Daily tokens (by day + project + model + source + session_id)
        let mut by_key: HashMap<String, (String, Value)> = HashMap::new();
        for m in &snap.messages {
            let day = local_day_string(m.ts);
            let k = format!("{day}|{}|{}|{}|{}", m.project, m.model, m.source, m.session_id);
            let entry = by_key.entry(k).or_insert_with(|| {
                (
                    String::new(),
                    json!({
                        "day": day,
                        "source": m.source,
                        "session_id": m.session_id,
                        "project": m.project,
                        "model": m.model,
                        "tokens_in": 0_u64,
                        "tokens_out": 0_u64,
                        "tokens_cache_read": 0_u64,
                        "tokens_cache_write": 0_u64,
                        "requests": 0_u64,
                    }),
                )
            });
            entry.1["tokens_in"] = json!(entry.1["tokens_in"].as_u64().unwrap_or(0) + m.tokens.input);
            entry.1["tokens_out"] = json!(entry.1["tokens_out"].as_u64().unwrap_or(0) + m.tokens.output);
            entry.1["tokens_cache_read"] = json!(entry.1["tokens_cache_read"].as_u64().unwrap_or(0) + m.tokens.cache_read);
            entry.1["tokens_cache_write"] = json!(entry.1["tokens_cache_write"].as_u64().unwrap_or(0) + m.tokens.cache_write);
            entry.1["requests"] = json!(entry.1["requests"].as_u64().unwrap_or(0) + 1);
        }
        for (sig, row) in by_key.values_mut() {
            *sig = format!(
                "{}|{}|{}|{}|{}",
                row["tokens_in"], row["tokens_out"], row["tokens_cache_read"], row["tokens_cache_write"], row["requests"]
            );
        }
        let full = tracker.sent_daily.is_none();
        let changed_daily: Vec<(String, String, Value)> = by_key
            .into_iter()
            .filter(|(k, (sig, _))| {
                full || tracker.sent_daily.as_ref().and_then(|m| m.get(k)).map(String::as_str) != Some(sig.as_str())
            })
            .map(|(k, (sig, v))| (k, sig, v))
            .collect();
        if full || !changed_daily.is_empty() {
            let mut first = true;
            if changed_daily.is_empty() {
                self.req(creds, reqwest::Method::PUT, "/api/ingest/daily", Some(json!({ "full": true, "rows": [] }))).await?;
            } else {
                for chunk in changed_daily.chunks(1000) {
                    let rows: Vec<Value> = chunk.iter().map(|(_, _, v)| v.clone()).collect();
                    self.req(creds, reqwest::Method::PUT, "/api/ingest/daily", Some(json!({ "full": full && first, "rows": rows }))).await?;
                    first = false;
                }
            }
            let mut next = if full { HashMap::new() } else { tracker.sent_daily.clone().unwrap_or_default() };
            for (k, sig, _) in changed_daily {
                next.insert(k, sig);
            }
            tracker.sent_daily = Some(next);
            tracker.last_request_at = now_ms;
            sent = true;
        }

        // 6. Live throughput
        if self.sync_throughput(creds, snap, tracker).await? {
            sent = true;
        }
        Ok(sent)
    }

    pub async fn sync_throughput(&self, creds: &CloudCredentials, snap: &LocalSnapshot, tracker: &mut SyncTracker) -> Result<bool, (u16, String)> {
        if !tracker.supports_throughput {
            return Ok(false);
        }
        let now_ms = Utc::now().timestamp_millis();
        let tp = compute_throughput(snap, now_ms, &[], 300);
        let active = tp.total_speed > 0.0 || tp.generating > 0 || tp.tools > 0;
        if !active && !tracker.last_tp_active {
            return Ok(false);
        }
        if active && now_ms - tracker.last_tp_push_at < 3500 {
            return Ok(false);
        }
        let mut by_source = serde_json::Map::new();
        for r in &tp.readings {
            if r.speed > 0.0 {
                by_source.insert(r.source.clone(), json!(r.speed));
            }
        }
        let payload = json!({
            "updated_at": now_ms,
            "total_speed": tp.total_speed,
            "generating": tp.generating,
            "tools": tp.tools,
            "by_source": by_source,
            "samples": wire_samples(&tp),
        });
        self.req(creds, reqwest::Method::PUT, "/api/ingest/throughput", Some(payload)).await?;
        tracker.last_tp_push_at = now_ms;
        tracker.last_tp_active = active;
        tracker.last_request_at = now_ms;
        Ok(true)
    }

    pub async fn logout(&self, creds: &CloudCredentials) {
        let _ = self.req(creds, reqwest::Method::POST, "/api/auth/logout", None).await;
    }
}

#[allow(dead_code)]
pub fn home_dir() -> PathBuf {
    dirs::home_dir().unwrap_or_else(|| PathBuf::from("."))
}

#[allow(dead_code)]
pub fn gemini_home(home: &Path) -> PathBuf {
    home.join(".gemini")
}
