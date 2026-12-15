use crate::models::{
    CodexLimits, DailyMessageSummary, LimitItem, LiveActivity, LocalSnapshot, MessageUsage,
    SessionSummary, TokenCount,
};
use chrono::{DateTime, Local, TimeZone};
use serde_json::Value;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

pub fn local_day_string(ts_ms: i64) -> String {
    if let Some(dt) = Local.timestamp_millis_opt(ts_ms).single() {
        return dt.format("%Y-%m-%d").to_string();
    }
    chrono::Utc::now().format("%Y-%m-%d").to_string()
}

fn project_name_from_path(cwd: &str) -> String {
    let trimmed = cwd.trim().trim_end_matches(|c| c == '/' || c == '\\');
    if trimmed.is_empty() {
        return "?".to_string();
    }
    let name = trimmed
        .rsplit(|c| c == '/' || c == '\\')
        .next()
        .unwrap_or("?");
    name.chars().take(120).collect()
}

fn sanitize_id(raw: &str) -> String {
    raw.chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '_' || c == '-' { c } else { '-' })
        .take(64)
        .collect()
}

fn parse_ts(v: Option<&Value>) -> Option<i64> {
    let val = v?;
    if let Some(n) = val.as_i64() {
        return Some(if n > 1_000_000_000_000 { n } else { n * 1000 });
    }
    if let Some(f) = val.as_f64() {
        if f.is_finite() {
            return Some(if f > 1e12 { f as i64 } else { (f * 1000.0) as i64 });
        }
    }
    let s = val.as_str()?;
    DateTime::parse_from_rfc3339(s).ok().map(|dt| dt.timestamp_millis())
}

fn walk_files(dir: &Path, cutoff_ms: i64, depth: usize, pred: &dyn Fn(&str) -> bool, out: &mut Vec<(PathBuf, i64)>) {
    if depth > 6 || !dir.exists() {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(ft) = entry.file_type() else { continue };
        if ft.is_dir() {
            walk_files(&path, cutoff_ms, depth + 1, pred, out);
        } else if ft.is_file() {
            let name = entry.file_name().to_string_lossy().to_string();
            if pred(&name) {
                let mtime_ms = entry
                    .metadata()
                    .and_then(|m| m.modified())
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_millis() as i64)
                    .unwrap_or(0);
                if mtime_ms >= cutoff_ms {
                    out.push((path, mtime_ms));
                }
            }
        }
    }
}

pub fn parse_claude_file(content: &str, fallback_id: &str, file_mtime_ms: i64) -> Option<(SessionSummary, Vec<MessageUsage>, Option<LiveActivity>)> {
    let mut session_id = fallback_id.to_string();
    let mut project = "?".to_string();
    let mut title: Option<String> = None;
    let mut model: Option<String> = None;
    let mut started_at: Option<i64> = None;
    let mut last_at: Option<i64> = None;
    let mut last_user_at: Option<i64> = None;
    let mut live_phase = "idle".to_string();
    let mut live_since: i64 = 0;
    let mut live_updated_at: i64 = 0;

    let mut by_msg_id: HashMap<String, MessageUsage> = HashMap::new();
    let mut raw_messages: Vec<MessageUsage> = Vec::new();

    for line in content.lines() {
        if !line.starts_with('{') {
            continue;
        }
        let Ok(obj) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let ts = parse_ts(obj.get("timestamp")).unwrap_or(file_mtime_ms);
        started_at = Some(started_at.map_or(ts, |a| a.min(ts)));
        last_at = Some(last_at.map_or(ts, |a| a.max(ts)));

        if let Some(sid) = obj.get("sessionId").and_then(Value::as_str).filter(|s| !s.is_empty()) {
            session_id = sid.to_string();
        }
        if project == "?" {
            if let Some(cwd) = obj.get("cwd").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                project = project_name_from_path(cwd);
            }
        }

        match obj.get("type").and_then(Value::as_str) {
            Some("user") => {
                last_user_at = Some(ts);
                live_phase = "generating".to_string();
                live_since = ts;
                live_updated_at = ts;
                if title.is_none() {
                    let content_val = obj.get("message").and_then(|m| m.get("content"));
                    let text = content_val.and_then(Value::as_str).or_else(|| {
                        content_val.and_then(Value::as_array).and_then(|arr| {
                            arr.iter()
                                .find(|x| x.get("type").and_then(Value::as_str) == Some("text"))
                                .and_then(|x| x.get("text").and_then(Value::as_str))
                        })
                    });
                    if let Some(t) = text.map(str::trim).filter(|s| !s.is_empty() && !s.starts_with('<')) {
                        title = Some(t.chars().take(120).collect());
                    }
                }
            }
            Some("assistant") => {
                let Some(m) = obj.get("message") else { continue };
                if let Some(mm) = m.get("model").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    model = Some(mm.to_string());
                }
                let has_tool = m
                    .get("content")
                    .and_then(Value::as_array)
                    .map(|arr| arr.iter().any(|x| x.get("type").and_then(Value::as_str) == Some("tool_use")))
                    .unwrap_or(false);
                let stop_reason = m.get("stop_reason").and_then(Value::as_str);
                live_phase = if has_tool {
                    "tools".to_string()
                } else if stop_reason.is_some() {
                    "idle".to_string()
                } else {
                    "generating".to_string()
                };
                live_updated_at = ts;

                let Some(usage) = m.get("usage") else { continue };
                let tokens = TokenCount {
                    input: usage.get("input_tokens").and_then(Value::as_u64).unwrap_or(0),
                    output: usage.get("output_tokens").and_then(Value::as_u64).unwrap_or(0),
                    cache_read: usage.get("cache_read_input_tokens").and_then(Value::as_u64).unwrap_or(0),
                    cache_write: usage.get("cache_creation_input_tokens").and_then(Value::as_u64).unwrap_or(0),
                };
                let duration = last_user_at.and_then(|u| {
                    let d = (ts - u) as f64 / 1000.0;
                    if (0.2..=900.0).contains(&d) { Some(d) } else { None }
                });
                let rec = MessageUsage {
                    ts,
                    project: project.clone(),
                    model: model.clone().unwrap_or_else(|| "claude".to_string()),
                    source: "claude".to_string(),
                    tokens,
                    session_id: sanitize_id(&session_id),
                    duration,
                    is_final: stop_reason.is_some(),
                };
                if let Some(mid) = m.get("id").and_then(Value::as_str) {
                    let replace = by_msg_id
                        .get(mid)
                        .map(|prev| rec.tokens.output >= prev.tokens.output)
                        .unwrap_or(true);
                    if replace {
                        by_msg_id.insert(mid.to_string(), rec);
                    }
                } else {
                    raw_messages.push(rec);
                }
            }
            _ => {}
        }
    }

    let mut messages: Vec<MessageUsage> = by_msg_id.into_values().collect();
    messages.extend(raw_messages);
    if messages.is_empty() && title.is_none() {
        return None;
    }
    let mut totals = TokenCount::default();
    for m in &messages {
        totals.add_assign(&m.tokens);
    }
    let safe_id = sanitize_id(&session_id);
    let session = SessionSummary {
        id: safe_id.clone(),
        source: "claude".to_string(),
        is_antigravity_cli: false,
        project,
        title,
        model: model.clone(),
        started_at: started_at.unwrap_or(file_mtime_ms),
        last_activity_at: last_at.unwrap_or(file_mtime_ms),
        tokens: totals,
        requests: messages.len() as u64,
    };
    let activity = if live_updated_at > 0 {
        Some(LiveActivity {
            id: safe_id,
            source: "claude".to_string(),
            model: model.unwrap_or_default(),
            phase: live_phase,
            since: if live_since > 0 { live_since } else { live_updated_at },
            updated_at: live_updated_at,
        })
    } else {
        None
    };
    Some((session, messages, activity))
}

pub fn parse_codex_rate_limits(rl: &Value, observed_at: i64) -> Option<CodexLimits> {
    let mut limits = Vec::new();
    let mut push_window = |w: Option<&Value>, kind: &str, title: &str| {
        let Some(obj) = w else { return };
        let Some(used) = obj.get("used_percent").and_then(Value::as_f64) else { return };
        let percent = (used.clamp(0.0, 100.0) * 10.0).round() / 10.0;
        let resets_at = parse_ts(obj.get("resets_at")).filter(|&t| t > 0);
        limits.push(LimitItem {
            kind: kind.to_string(),
            title: title.to_string(),
            percent,
            severity: None,
            resets_at,
            scope: None,
        });
    };
    push_window(rl.get("primary"), "session", "Codex · 5 hours");
    push_window(rl.get("secondary"), "weekly_all", "Codex · this week");
    if limits.is_empty() {
        return None;
    }
    let plan = rl.get("plan_type").and_then(Value::as_str).and_then(|s| {
        let t = s.trim();
        if t.is_empty() {
            None
        } else {
            let mut chars = t.chars();
            let first = chars.next()?.to_uppercase().to_string();
            Some(first + &chars.as_str().to_lowercase())
        }
    });
    Some(CodexLimits {
        observed_at,
        plan,
        limits,
    })
}

pub fn parse_codex_file(
    content: &str,
    fallback_id: &str,
    file_mtime_ms: i64,
) -> Option<(Option<SessionSummary>, Vec<MessageUsage>, Option<CodexLimits>, Option<LiveActivity>)> {
    let mut session_id = fallback_id.to_string();
    let mut project = "?".to_string();
    let mut title: Option<String> = None;
    let mut model: Option<String> = None;
    let mut started_at: Option<i64> = None;
    let mut last_at: Option<i64> = None;
    let mut turn_start: Option<i64> = None;
    let mut last_total_out: u64 = 0;
    let mut live_phase = "idle".to_string();
    let mut live_since: i64 = 0;
    let mut live_updated_at: i64 = 0;
    let mut codex_limits: Option<CodexLimits> = None;
    let mut messages: Vec<MessageUsage> = Vec::new();

    for line in content.lines() {
        if !line.starts_with('{') {
            continue;
        }
        let Ok(obj) = serde_json::from_str::<Value>(line) else { continue };
        let ts = parse_ts(obj.get("timestamp")).unwrap_or(file_mtime_ms);
        started_at = Some(started_at.map_or(ts, |a| a.min(ts)));
        last_at = Some(last_at.map_or(ts, |a| a.max(ts)));

        let Some(p) = obj.get("payload") else { continue };
        match obj.get("type").and_then(Value::as_str) {
            Some("session_meta") => {
                if let Some(id) = p.get("id").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    session_id = id.to_string();
                }
                if let Some(cwd) = p.get("cwd").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    project = project_name_from_path(cwd);
                }
            }
            Some("turn_context") => {
                if let Some(m) = p.get("model").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    model = Some(m.to_string());
                }
                if project == "?" {
                    if let Some(cwd) = p.get("cwd").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                        project = project_name_from_path(cwd);
                    }
                }
            }
            Some("event_msg") => match p.get("type").and_then(Value::as_str) {
                Some("task_started") => {
                    turn_start = Some(ts);
                    live_phase = "generating".to_string();
                    live_since = ts;
                    live_updated_at = ts;
                }
                Some("task_complete" | "turn_aborted") => {
                    live_phase = "idle".to_string();
                    live_updated_at = ts;
                }
                Some("user_message") => {
                    if title.is_none() {
                        if let Some(msg) = p.get("message").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()) {
                            title = Some(msg.chars().take(120).collect());
                        }
                    }
                }
                Some("token_count") => {
                    if let Some(rl) = p.get("rate_limits") {
                        if let Some(parsed) = parse_codex_rate_limits(rl, ts) {
                            codex_limits = Some(parsed);
                        }
                    }
                    let info = p.get("info");
                    let total_out = info
                        .and_then(|i| i.get("total_token_usage"))
                        .and_then(|u| u.get("output_tokens"))
                        .and_then(Value::as_u64)
                        .unwrap_or(0);
                    let last = info.and_then(|i| i.get("last_token_usage"));
                    let last_out = last.and_then(|u| u.get("output_tokens")).and_then(Value::as_u64).unwrap_or(0);
                    if total_out > last_total_out || (last_total_out == 0 && last_out > 0) {
                        let out_delta = if total_out > last_total_out {
                            total_out - last_total_out
                        } else {
                            last_out
                        };
                        last_total_out = last_total_out.max(total_out);
                        let input = last.and_then(|u| u.get("input_tokens")).and_then(Value::as_u64).unwrap_or(0);
                        let cache_read = last.and_then(|u| u.get("cached_input_tokens")).and_then(Value::as_u64).unwrap_or(0);
                        let duration = turn_start.and_then(|u| {
                            let d = (ts - u) as f64 / 1000.0;
                            if (0.2..=900.0).contains(&d) { Some(d) } else { None }
                        });
                        let safe_id = sanitize_id(&format!("codex-{session_id}"));
                        messages.push(MessageUsage {
                            ts,
                            project: project.clone(),
                            model: model.clone().unwrap_or_else(|| "codex".to_string()),
                            source: "codex".to_string(),
                            tokens: TokenCount {
                                input: input.saturating_sub(cache_read),
                                output: out_delta,
                                cache_read,
                                cache_write: 0,
                            },
                            session_id: safe_id,
                            duration,
                            is_final: true,
                        });
                        turn_start = None;
                        live_updated_at = ts;
                    }
                }
                _ => {}
            },
            Some("response_item") => {
                if p.get("type").and_then(Value::as_str) == Some("function_call") {
                    live_phase = "tools".to_string();
                    live_updated_at = ts;
                }
            }
            _ => {}
        }
    }

    if messages.is_empty() && codex_limits.is_none() {
        return None;
    }
    let safe_id = sanitize_id(&format!("codex-{session_id}"));
    let session = if messages.is_empty() {
        None
    } else {
        let mut totals = TokenCount::default();
        for m in &messages {
            totals.add_assign(&m.tokens);
        }
        Some(SessionSummary {
            id: safe_id.clone(),
            source: "codex".to_string(),
            is_antigravity_cli: false,
            project,
            title,
            model: model.clone(),
            started_at: started_at.unwrap_or(file_mtime_ms),
            last_activity_at: last_at.unwrap_or(file_mtime_ms),
            tokens: totals,
            requests: messages.len() as u64,
        })
    };
    let activity = if live_updated_at > 0 {
        Some(LiveActivity {
            id: safe_id,
            source: "codex".to_string(),
            model: model.unwrap_or_default(),
            phase: live_phase,
            since: if live_since > 0 { live_since } else { live_updated_at },
            updated_at: live_updated_at,
        })
    } else {
        None
    };
    Some((session, messages, codex_limits, activity))
}

pub fn parse_gemini_transcript(
    content: &str,
    conv_id: &str,
    file_mtime_ms: i64,
    is_cli: bool,
) -> Option<(SessionSummary, Vec<MessageUsage>, Option<LiveActivity>)> {
    let mut project = "?".to_string();
    let mut title: Option<String> = None;
    let mut model: Option<String> = None;
    let mut started_at: Option<i64> = None;
    let mut last_at: Option<i64> = None;
    let mut last_step_at: Option<i64> = None;
    let mut live_phase = "idle".to_string();
    let mut live_since: i64 = 0;
    let mut live_updated_at: i64 = 0;
    let mut messages: Vec<MessageUsage> = Vec::new();
    let safe_id = sanitize_id(&format!("gemini-{conv_id}"));

    for line in content.lines() {
        if !line.starts_with('{') {
            continue;
        }
        let Ok(obj) = serde_json::from_str::<Value>(line) else { continue };
        let ts = parse_ts(obj.get("timestamp").or_else(|| obj.get("ts")).or_else(|| obj.get("createdAt")))
            .unwrap_or(file_mtime_ms);
        started_at = Some(started_at.map_or(ts, |a| a.min(ts)));
        last_at = Some(last_at.map_or(ts, |a| a.max(ts)));

        if project == "?" {
            if let Some(cwd) = obj.get("cwd").or_else(|| obj.get("workspace")).and_then(Value::as_str).filter(|s| !s.is_empty()) {
                project = project_name_from_path(cwd);
            }
        }
        if let Some(m) = obj
            .get("model")
            .or_else(|| obj.get("modelName"))
            .or_else(|| obj.get("metadata").and_then(|md| md.get("model")))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            model = Some(m.to_string());
        }

        let role = obj.get("role").or_else(|| obj.get("type")).and_then(Value::as_str).unwrap_or("");
        if role == "user" || obj.get("userInput").is_some() {
            last_step_at = Some(ts);
            live_phase = "generating".to_string();
            live_since = ts;
            live_updated_at = ts;
            if title.is_none() {
                if let Some(t) = obj.get("content").or_else(|| obj.get("text")).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()) {
                    title = Some(t.chars().take(120).collect());
                }
            }
            continue;
        }

        let Some(usage) = obj.get("usage").or_else(|| obj.get("usageMetadata")).or_else(|| obj.get("tokenUsage")) else {
            continue;
        };
        let input = usage
            .get("inputTokens")
            .or_else(|| usage.get("promptTokenCount"))
            .or_else(|| usage.get("input_tokens"))
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let output = usage
            .get("outputTokens")
            .or_else(|| usage.get("candidatesTokenCount"))
            .or_else(|| usage.get("output_tokens"))
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let cache_read = usage
            .get("cacheReadTokens")
            .or_else(|| usage.get("cachedContentTokenCount"))
            .or_else(|| usage.get("cache_read_input_tokens"))
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let cache_write = usage
            .get("cacheWriteTokens")
            .or_else(|| usage.get("cache_creation_input_tokens"))
            .and_then(Value::as_u64)
            .unwrap_or(0);

        if input + output + cache_read + cache_write > 0 {
            let duration = last_step_at.and_then(|u| {
                let d = (ts - u) as f64 / 1000.0;
                if (0.2..=900.0).contains(&d) { Some(d) } else { None }
            });
            messages.push(MessageUsage {
                ts,
                project: project.clone(),
                model: model.clone().unwrap_or_else(|| "gemini".to_string()),
                source: "gemini".to_string(),
                tokens: TokenCount { input, output, cache_read, cache_write },
                session_id: safe_id.clone(),
                duration,
                is_final: true,
            });
            last_step_at = None;
            live_phase = "idle".to_string();
            live_updated_at = ts;
        }
    }

    if messages.is_empty() {
        return None;
    }
    let mut totals = TokenCount::default();
    for m in &messages {
        totals.add_assign(&m.tokens);
    }
    let session = SessionSummary {
        id: safe_id.clone(),
        source: "gemini".to_string(),
        is_antigravity_cli: is_cli,
        project,
        title,
        model: model.clone(),
        started_at: started_at.unwrap_or(file_mtime_ms),
        last_activity_at: last_at.unwrap_or(file_mtime_ms),
        tokens: totals,
        requests: messages.len() as u64,
    };
    let activity = if live_updated_at > 0 {
        Some(LiveActivity {
            id: safe_id,
            source: "gemini".to_string(),
            model: model.unwrap_or_default(),
            phase: live_phase,
            since: if live_since > 0 { live_since } else { live_updated_at },
            updated_at: live_updated_at,
        })
    } else {
        None
    };
    Some((session, messages, activity))
}

pub fn scan_local_logs(home: &Path, now_ms: i64, days: i64) -> LocalSnapshot {
    let cutoff_ms = now_ms - days * 86_400_000;
    let mut snap = LocalSnapshot::default();

    // 1. Claude Code
    let claude_root = home.join(".claude").join("projects");
    snap.has_claude = claude_root.exists();
    let mut claude_files = Vec::new();
    walk_files(&claude_root, cutoff_ms, 0, &|n| n.ends_with(".jsonl"), &mut claude_files);
    for (p, mtime) in claude_files {
        if let Ok(text) = fs::read_to_string(&p) {
            let fallback = p.file_stem().and_then(|s| s.to_str()).unwrap_or("claude");
            if let Some((sess, msgs, act)) = parse_claude_file(&text, fallback, mtime) {
                snap.sessions.push(sess);
                snap.messages.extend(msgs);
                if let Some(a) = act { snap.activities.push(a); }
            }
        }
    }

    // 2. Codex
    let codex_root = home.join(".codex").join("sessions");
    snap.has_codex = codex_root.exists();
    let mut codex_files = Vec::new();
    walk_files(&codex_root, cutoff_ms, 0, &|n| n.ends_with(".jsonl"), &mut codex_files);
    for (p, mtime) in codex_files {
        if let Ok(text) = fs::read_to_string(&p) {
            let fallback = p.file_stem().and_then(|s| s.to_str()).unwrap_or("codex");
            if let Some((sess, msgs, limits, act)) = parse_codex_file(&text, fallback, mtime) {
                if let Some(s) = sess { snap.sessions.push(s); }
                snap.messages.extend(msgs);
                if let Some(a) = act { snap.activities.push(a); }
                if let Some(l) = limits {
                    let newer = snap.codex_limits.as_ref().map(|prev| l.observed_at > prev.observed_at).unwrap_or(true);
                    if newer { snap.codex_limits = Some(l); }
                }
            }
        }
    }

    // 3. Antigravity IDE + CLI
    for dir_name in ["antigravity", "antigravity-cli"] {
        let brain = home.join(".gemini").join(dir_name).join("brain");
        if brain.exists() {
            snap.has_gemini = true;
        }
        let mut gem_files = Vec::new();
        walk_files(&brain, cutoff_ms, 0, &|n| n == "transcript.jsonl", &mut gem_files);
        for (p, mtime) in gem_files {
            if let Ok(text) = fs::read_to_string(&p) {
                let conv_id = p
                    .strip_prefix(&brain)
                    .ok()
                    .and_then(|rel| rel.components().next())
                    .map(|c| c.as_os_str().to_string_lossy().to_string())
                    .unwrap_or_else(|| "conv".to_string());
                if let Some((sess, msgs, act)) = parse_gemini_transcript(&text, &conv_id, mtime, dir_name == "antigravity-cli") {
                    snap.sessions.push(sess);
                    snap.messages.extend(msgs);
                    if let Some(a) = act { snap.activities.push(a); }
                }
            }
        }
    }

    snap.sessions.sort_by(|a, b| b.last_activity_at.cmp(&a.last_activity_at));
    snap.messages.sort_by(|a, b| a.ts.cmp(&b.ts));
    snap
}

pub fn aggregate_daily_rows(messages: &[MessageUsage]) -> Vec<DailyMessageSummary> {
    let mut map: HashMap<(String, String, String, String), DailyMessageSummary> = HashMap::new();
    for m in messages {
        let day = local_day_string(m.ts);
        let key = (day.clone(), m.project.clone(), m.model.clone(), m.source.clone());
        let entry = map.entry(key).or_insert_with(|| DailyMessageSummary {
            day,
            project: m.project.clone(),
            model: m.model.clone(),
            source: m.source.clone(),
            tokens: TokenCount::default(),
            requests: 0,
        });
        entry.tokens.add_assign(&m.tokens);
        entry.requests += 1;
    }
    let mut rows: Vec<DailyMessageSummary> = map.into_values().collect();
    rows.sort_by(|a, b| a.day.cmp(&b.day).then_with(|| b.tokens.total().cmp(&a.tokens.total())));
    rows
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_claude_codex_and_gemini_windows_paths() {
        let base = DateTime::parse_from_rfc3339("2026-12-07T10:00:00Z").unwrap().timestamp_millis();
        let claude = concat!(
            r#"{"timestamp":"2026-12-07T09:59:55Z","sessionId":"s1","cwd":"C:\\Code\\zhiliang","type":"user","message":{"content":"Build Windows app"}}"#, "\n",
            r#"{"timestamp":"2026-12-07T09:59:59Z","sessionId":"s1","cwd":"C:\\Code\\zhiliang","type":"assistant","message":{"id":"m1","model":"claude-opus-5-5","stop_reason":"end_turn","usage":{"input_tokens":100,"output_tokens":400,"cache_read_input_tokens":1000}}}"#
        );
        let (sess, msgs, _) = parse_claude_file(claude, "fb", base).unwrap();
        assert_eq!(sess.project, "zhiliang");
        assert_eq!(msgs.len(), 1);
        assert_eq!(msgs[0].duration, Some(4.0));

        let codex = concat!(
            r#"{"timestamp":"2026-12-07T09:59:50Z","type":"session_meta","payload":{"id":"cx1","cwd":"D:\\dev\\demo"}}"#, "\n",
            r#"{"timestamp":"2026-12-07T09:59:50Z","type":"turn_context","payload":{"model":"gpt-6.2-sol"}}"#, "\n",
            r#"{"timestamp":"2026-12-07T09:59:54Z","type":"event_msg","payload":{"type":"task_started"}}"#, "\n",
            r#"{"timestamp":"2026-12-07T09:59:59Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"plan_type":"plus","primary":{"used_percent":15.5}},"info":{"total_token_usage":{"output_tokens":500},"last_token_usage":{"input_tokens":200,"cached_input_tokens":50,"output_tokens":500}}}}"#
        );
        let (cx_sess, cx_msgs, cx_lim, _) = parse_codex_file(codex, "fb", base).unwrap();
        assert_eq!(cx_sess.unwrap().project, "demo");
        assert_eq!(cx_msgs.len(), 1);
        assert_eq!(cx_lim.unwrap().limits[0].percent, 15.5);

        let gem = concat!(
            r#"{"timestamp":"2026-12-07T09:59:56Z","cwd":"C:\\Code\\zhiliang","role":"user","content":"Check"}"#, "\n",
            r#"{"timestamp":"2026-12-07T09:59:58Z","model":"gemini-4-neon-high","usage":{"inputTokens":80,"outputTokens":200,"cacheReadTokens":300}}"#
        );
        let (g_sess, g_msgs, _) = parse_gemini_transcript(gem, "c1", base, false).unwrap();
        assert_eq!(g_sess.project, "zhiliang");
        assert_eq!(g_msgs[0].tokens.output, 200);
    }
}
