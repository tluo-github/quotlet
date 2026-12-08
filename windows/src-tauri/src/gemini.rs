use crate::models::{GeminiAccount, GeminiBucket, GeminiLimits, GeminiQuotaRead, LimitItem};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;

const APP_DATA_DIRS: &[&str] = &["antigravity", "antigravity-cli"];

#[derive(Debug, Clone)]
pub struct HubInfo {
    pub pid: u32,
    pub https_port: u16,
    pub csrf_token: String,
}

pub fn valid_reset_time(raw: Option<&str>) -> Option<i64> {
    let s = raw?.trim();
    if s.is_empty() {
        return None;
    }
    let dt = DateTime::parse_from_rfc3339(s).ok()?;
    let ms = dt.timestamp_millis();
    if ms > 0 {
        Some(ms)
    } else {
        None
    }
}

pub fn parse_account_from_user_status(root: &Value) -> Option<GeminiAccount> {
    let raw = root.get("userStatus")?.get("email")?.as_str()?;
    let email = raw.trim().to_lowercase();
    if email.is_empty() || email.chars().any(char::is_whitespace) {
        return None;
    }
    let mut parts = email.split('@');
    let local = parts.next()?;
    let domain = parts.next()?;
    if local.is_empty() || domain.is_empty() || parts.next().is_some() {
        return None;
    }
    let mut hasher = Sha256::new();
    hasher.update(email.as_bytes());
    let key = format!("{:x}", hasher.finalize());
    Some(GeminiAccount {
        key,
        name: local.to_string(),
    })
}

pub fn parse_plan_from_load_code_assist(root: &Value) -> Option<String> {
    let res = root.get("response")?;
    if let Some(paid) = res.get("paidTier") {
        let id = paid.get("id").and_then(Value::as_str).unwrap_or("").to_lowercase();
        let name = paid.get("name").and_then(Value::as_str).unwrap_or("");
        if id.contains("ultra") || name.to_lowercase().contains("ultra") {
            return Some("Ultra".to_string());
        }
        if id.contains("pro") || name.to_lowercase().contains("pro") {
            return Some("Pro".to_string());
        }
        if !name.is_empty() {
            return Some(name.to_string());
        }
    }
    if let Some(cur) = res.get("currentTier") {
        let id = cur.get("id").and_then(Value::as_str).unwrap_or("").to_lowercase();
        let name = cur.get("name").and_then(Value::as_str).unwrap_or("");
        if id.contains("free") {
            return Some("Free".to_string());
        }
        if id.contains("standard") {
            return Some("Standard".to_string());
        }
        if !name.is_empty() {
            return Some(name.to_string());
        }
    }
    None
}

pub fn parse_quota_buckets(root: &Value) -> Vec<GeminiBucket> {
    let Some(groups) = root.get("response").and_then(|r| r.get("groups")).and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for g in groups {
        let group_name = g.get("displayName").and_then(Value::as_str).unwrap_or("").to_string();
        let group_description = g
            .get("description")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let Some(list) = g.get("buckets").and_then(Value::as_array) else {
            continue;
        };
        for b in list {
            let Some(id) = b.get("bucketId").and_then(Value::as_str) else {
                continue;
            };
            let display_name = b.get("displayName").and_then(Value::as_str).unwrap_or(id).to_string();
            let window = b.get("window").and_then(Value::as_str).unwrap_or("weekly").to_string();
            let remaining_fraction = b.get("remainingFraction").and_then(Value::as_f64).unwrap_or(1.0);
            let reset_time = valid_reset_time(b.get("resetTime").and_then(Value::as_str));
            out.push(GeminiBucket {
                id: id.to_string(),
                group_name: group_name.clone(),
                group_description: group_description.clone(),
                display_name,
                window,
                remaining_fraction,
                reset_time,
            });
        }
    }
    out
}

pub fn parse_cli_quota_buckets(root: &Value) -> Vec<GeminiBucket> {
    let data_obj = root
        .get("command")
        .and_then(|c| c.get("data"))
        .or_else(|| root.get("data"))
        .unwrap_or(root);
    let Some(groups) = data_obj.get("groups").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for g in groups {
        let group_name = g
            .get("name")
            .or_else(|| g.get("displayName"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let group_description = g
            .get("description")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let Some(list) = g.get("buckets").and_then(Value::as_array) else {
            continue;
        };
        for b in list {
            let Some(id) = b.get("id").or_else(|| b.get("bucketId")).and_then(Value::as_str) else {
                continue;
            };
            let display_name = b
                .get("name")
                .or_else(|| b.get("displayName"))
                .and_then(Value::as_str)
                .unwrap_or(id)
                .to_string();
            let window = b.get("window").and_then(Value::as_str).unwrap_or("weekly").to_string();
            let remaining_fraction = b
                .get("remaining_fraction")
                .or_else(|| b.get("remainingFraction"))
                .and_then(Value::as_f64)
                .unwrap_or(1.0);
            let reset_raw = b.get("reset_time").or_else(|| b.get("resetTime")).and_then(Value::as_str);
            out.push(GeminiBucket {
                id: id.to_string(),
                group_name: group_name.clone(),
                group_description: group_description.clone(),
                display_name,
                window,
                remaining_fraction,
                reset_time: valid_reset_time(reset_raw),
            });
        }
    }
    out
}

fn is_primary_gemini(b: &GeminiBucket) -> bool {
    if b.group_name.eq_ignore_ascii_case("gemini models") {
        return true;
    }
    matches!(b.id.as_str(), "gemini-5h" | "gemini-weekly" | "gemini-daily")
}

fn scope_name(b: &GeminiBucket) -> String {
    let lower = b.group_name.to_lowercase();
    if b.id.starts_with("3p-") || (lower.contains("claude") && lower.contains("gpt")) {
        return "Claude / GPT".to_string();
    }
    if !b.group_name.is_empty() {
        let trimmed = b.group_name.trim();
        if trimmed.len() >= 7 && trimmed[trimmed.len() - 7..].eq_ignore_ascii_case(" models") {
            return trimmed[..trimmed.len() - 7].trim().to_string();
        }
        return trimmed.to_string();
    }
    if b.id.contains("argon") {
        return "Gemini 4 Argon".to_string();
    }
    b.display_name.clone()
}

fn group_order(b: &GeminiBucket) -> u8 {
    if is_primary_gemini(b) {
        0
    } else if b.id.starts_with("gemini-") || b.group_name.to_lowercase().starts_with("gemini") {
        1
    } else if b.id.starts_with("3p-") || b.group_name.to_lowercase().contains("claude") {
        2
    } else {
        3
    }
}

fn window_order(w: &str) -> u8 {
    match w.trim().to_lowercase().as_str() {
        "5h" => 0,
        "daily" => 1,
        "weekly" => 2,
        _ => 3,
    }
}

pub fn buckets_to_limit_items(buckets: &[GeminiBucket], now_ms: i64, preserve_observed: bool) -> Vec<LimitItem> {
    let mut ordered = buckets.to_vec();
    ordered.sort_by(|a, b| {
        group_order(a)
            .cmp(&group_order(b))
            .then_with(|| window_order(&a.window).cmp(&window_order(&b.window)))
            .then_with(|| a.id.cmp(&b.id))
    });
    ordered
        .into_iter()
        .map(|b| {
            let raw_used = ((1.0 - b.remaining_fraction) * 100.0).clamp(0.0, 100.0);
            let percent = (raw_used * 10.0).round() / 10.0;
            let expired = !preserve_observed && b.reset_time.map(|r| r <= now_ms).unwrap_or(false);
            let win = b.window.trim().to_lowercase();
            let primary = is_primary_gemini(&b);
            let scope = if primary { None } else { Some(scope_name(&b)) };
            let kind = match win.as_str() {
                "5h" => if primary { "session" } else { "session_scoped" }.to_string(),
                "daily" => if primary { "daily_all" } else { "daily_scoped" }.to_string(),
                "weekly" => if primary { "weekly_all" } else { "weekly_scoped" }.to_string(),
                other => if primary { format!("window_{other}") } else { "window_scoped".to_string() },
            };
            let prefix = scope.as_deref().unwrap_or("Gemini");
            let title = match win.as_str() {
                "5h" => format!("{prefix} · 5 hours"),
                "daily" => format!("{prefix} · daily"),
                "weekly" => format!("{prefix} · this week"),
                _ => format!("{prefix} · {}", b.display_name),
            };
            LimitItem {
                kind,
                title,
                percent: if expired { 0.0 } else { percent },
                severity: None,
                resets_at: if expired { None } else { b.reset_time },
                scope,
            }
        })
        .collect()
}

pub fn merge_cached_account(next: GeminiLimits, previous: &[GeminiLimits]) -> Vec<GeminiLimits> {
    let key = next.account.as_ref().map(|a| a.key.as_str());
    if let Some(existing) = previous
        .iter()
        .find(|p| p.account.as_ref().map(|a| a.key.as_str()) == key)
    {
        if existing.observed_at > next.observed_at {
            return previous.to_vec();
        }
    }
    if key.is_none() && previous.iter().any(|p| p.account.is_some()) {
        return previous.to_vec();
    }
    let mut out = vec![next];
    for p in previous {
        if let Some(acc) = &p.account {
            if Some(acc.key.as_str()) != key {
                out.push(p.clone());
            }
        }
    }
    out.sort_by(|a, b| b.observed_at.cmp(&a.observed_at));
    out
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct GeminiCacheFile {
    #[serde(default)]
    accounts: Vec<GeminiLimits>,
    cli_limits: Option<GeminiLimits>,
}

pub fn load_cache(cache_file: &Path) -> (Vec<GeminiLimits>, Option<GeminiLimits>) {
    let Ok(text) = fs::read_to_string(cache_file) else {
        return (Vec::new(), None);
    };
    let Ok(parsed) = serde_json::from_str::<GeminiCacheFile>(&text) else {
        return (Vec::new(), None);
    };
    (parsed.accounts, parsed.cli_limits)
}

pub fn save_cache(cache_file: &Path, accounts: &[GeminiLimits], cli_limits: &Option<GeminiLimits>) {
    if let Some(parent) = cache_file.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let payload = GeminiCacheFile {
        accounts: accounts.to_vec(),
        cli_limits: cli_limits.clone(),
    };
    if let Ok(json) = serde_json::to_string_pretty(&payload) {
        let _ = fs::write(cache_file, json);
    }
}

pub fn discover_hubs(gemini_home: &Path) -> Vec<HubInfo> {
    let mut files: Vec<(std::time::SystemTime, PathBuf)> = Vec::new();
    for dir_name in APP_DATA_DIRS {
        let daemon = gemini_home.join(dir_name).join("daemon");
        let Ok(entries) = fs::read_dir(daemon) else {
            continue;
        };
        for entry in entries.flatten() {
            let p = entry.path();
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with("hub_") && name.ends_with(".json") {
                let mtime = entry
                    .metadata()
                    .and_then(|m| m.modified())
                    .unwrap_or(std::time::UNIX_EPOCH);
                files.push((mtime, p));
            }
        }
    }
    files.sort_by(|a, b| b.0.cmp(&a.0));
    let mut hubs = Vec::new();
    for (_, path) in files.into_iter().take(6) {
        let Ok(text) = fs::read_to_string(&path) else {
            continue;
        };
        let Ok(v) = serde_json::from_str::<Value>(&text) else {
            continue;
        };
        let Some(pid) = v.get("pid").and_then(Value::as_u64) else { continue };
        let Some(https_port) = v.get("httpsPort").and_then(Value::as_u64) else { continue };
        let Some(csrf_token) = v.get("csrfToken").and_then(Value::as_str) else { continue };
        if https_port > 0 && https_port <= 65535 {
            hubs.push(HubInfo {
                pid: pid as u32,
                https_port: https_port as u16,
                csrf_token: csrf_token.to_string(),
            });
        }
    }
    hubs
}

async fn call_hub_rpc(client: &reqwest::Client, hub: &HubInfo, method: &str) -> Option<Value> {
    let url = format!(
        "https://127.0.0.1:{}/exa.language_server_pb.LanguageServerService/{}",
        hub.https_port, method
    );
    let resp = client
        .post(url)
        .header("Content-Type", "application/json")
        .header("x-codeium-csrf-token", &hub.csrf_token)
        .body("{}")
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    resp.json::<Value>().await.ok()
}

async fn fetch_cli_quota_buckets() -> Vec<GeminiBucket> {
    #[cfg(target_os = "windows")]
    let candidates = ["agy.cmd", "agy.exe", "agy"];
    #[cfg(not(target_os = "windows"))]
    let candidates = ["agy"];

    for bin in candidates {
        let mut cmd = tokio::process::Command::new(bin);
        cmd.args(["usage", "--json"]);
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000); // CREATE_NO_WINDOW
        }
        let Ok(Ok(output)) = tokio::time::timeout(Duration::from_secs(10), cmd.output()).await else {
            continue;
        };
        if output.status.success() && !output.stdout.is_empty() {
            if let Ok(v) = serde_json::from_slice::<Value>(&output.stdout) {
                let buckets = parse_cli_quota_buckets(&v);
                if !buckets.is_empty() {
                    return buckets;
                }
            }
        }
    }
    Vec::new()
}

pub async fn fetch_gemini_quota(gemini_home: &Path, cache_file: &Path, allow_cli: bool) -> GeminiQuotaRead {
    let (cached_accounts, cached_cli) = load_cache(cache_file);
    let now_ms = Utc::now().timestamp_millis();

    let Ok(client) = reqwest::Client::builder()
        .danger_accept_invalid_certs(true)
        .timeout(Duration::from_secs(3))
        .no_proxy()
        .build()
    else {
        return GeminiQuotaRead {
            accounts: cached_accounts,
            active_key: None,
            cli_limits: cached_cli,
        };
    };

    for hub in discover_hubs(gemini_home) {
        let Some(before_root) = call_hub_rpc(&client, &hub, "GetUserStatus").await else {
            continue;
        };
        let before = parse_account_from_user_status(&before_root);
        let (quota_root, tier_root) = tokio::join!(
            call_hub_rpc(&client, &hub, "RetrieveUserQuotaSummary"),
            call_hub_rpc(&client, &hub, "GetLoadCodeAssist"),
        );
        let after = call_hub_rpc(&client, &hub, "GetUserStatus")
            .await
            .and_then(|v| parse_account_from_user_status(&v));

        if before == after {
            let buckets = quota_root
                .as_ref()
                .map(parse_quota_buckets)
                .unwrap_or_default();
            if !buckets.is_empty() {
                let plan = tier_root.as_ref().and_then(parse_plan_from_load_code_assist);
                let current = GeminiLimits {
                    plan,
                    buckets,
                    observed_at: now_ms,
                    account: after.clone(),
                };
                let accounts = merge_cached_account(current, &cached_accounts);
                save_cache(cache_file, &accounts, &cached_cli);
                return GeminiQuotaRead {
                    accounts,
                    active_key: after.map(|a| a.key),
                    cli_limits: cached_cli,
                };
            }
        }
    }

    let mut cli_limits = cached_cli;
    if allow_cli {
        let cli_buckets = fetch_cli_quota_buckets().await;
        if !cli_buckets.is_empty() {
            cli_limits = Some(GeminiLimits {
                plan: None,
                buckets: cli_buckets,
                observed_at: now_ms,
                account: None,
            });
            save_cache(cache_file, &cached_accounts, &cli_limits);
        }
    }

    GeminiQuotaRead {
        accounts: cached_accounts,
        active_key: None,
        cli_limits,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parses_gemini_account_plan_and_buckets() {
        let acc = parse_account_from_user_status(&json!({"userStatus": {"email": " Win.Pro@Gmail.COM "}})).unwrap();
        assert_eq!(acc.name, "win.pro");
        assert_eq!(acc.key.len(), 64);

        let plan = parse_plan_from_load_code_assist(&json!({
            "response": {"paidTier": {"id": "g1-pro-tier", "name": "Google AI Pro"}}
        }));
        assert_eq!(plan.as_deref(), Some("Pro"));

        let buckets = parse_quota_buckets(&json!({
            "response": {
                "groups": [
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [{"bucketId": "3p-5h", "displayName": "5h", "window": "5h", "remainingFraction": 0.4, "resetTime": "2026-12-07T14:00:00Z"}]
                    },
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {"bucketId": "gemini-weekly", "displayName": "Weekly", "window": "weekly", "remainingFraction": 0.739, "resetTime": "2026-12-13T10:00:00Z"},
                            {"bucketId": "gemini-5h", "displayName": "5h", "window": "5h", "remainingFraction": 0.004, "resetTime": "2026-12-07T12:00:00Z"}
                        ]
                    }
                ]
            }
        }));
        let now = DateTime::parse_from_rfc3339("2026-12-07T10:00:00Z").unwrap().timestamp_millis();
        let items = buckets_to_limit_items(&buckets, now, false);
        assert_eq!(items.len(), 3);
        assert_eq!(items[0].kind, "session");
        assert_eq!(items[0].percent, 99.6);
        assert_eq!(items[1].kind, "weekly_all");
        assert_eq!(items[1].percent, 26.1);
        assert_eq!(items[2].scope.as_deref(), Some("Claude / GPT"));
    }

    #[test]
    fn parses_agy_cli_json_and_filters_epoch_reset() {
        let buckets = parse_cli_quota_buckets(&json!({
            "command": {"data": {"groups": [{
                "name": "Gemini Models",
                "buckets": [{"id": "gemini-5h", "name": "5h", "window": "5h", "remaining_fraction": 0.85, "reset_time": "1970-01-01T00:00:00Z"}]
            }]}}
        }));
        assert_eq!(buckets.len(), 1);
        assert_eq!(buckets[0].reset_time, None);
    }
}
