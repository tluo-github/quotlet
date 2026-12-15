pub mod cloud;
pub mod gemini;
pub mod logs;
pub mod models;
pub mod throughput;

use crate::cloud::{
    clear_credentials, gemini_cache_path, home_dir, load_credentials, login_with_browser,
    save_credentials, send_email_otp, verify_email_otp, CloudClient, SyncTracker, AGENT_VERSION,
    DEFAULT_CLOUD_URL,
};
use crate::gemini::{buckets_to_limit_items, fetch_gemini_quota};
use crate::logs::{aggregate_daily_rows, local_day_string, scan_local_logs};
use crate::models::{
    AppPayload, CloudCredentials, DailyMessageSummary, GeminiAccountView, LimitItem, LocalSnapshot,
    ProjectRule, ProviderQuotaView, SharedOverview, SharedQuota, TodayStatsView, TokenCount,
};
use crate::throughput::compute_throughput;
use chrono::Utc;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;
use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, PhysicalPosition, State, WindowEvent};
use tauri_plugin_opener::OpenerExt;
use tokio::sync::Mutex;

struct CoreState {
    creds: Option<CloudCredentials>,
    sync_enabled: bool,
    local: LocalSnapshot,
    overview: SharedOverview,
    project_rules: Vec<ProjectRule>,
    last_updated: i64,
    last_sync_at: Option<i64>,
    last_error: Option<String>,
    tracker: SyncTracker,
}

impl Default for CoreState {
    fn default() -> Self {
        Self {
            creds: load_credentials(),
            sync_enabled: true,
            local: LocalSnapshot::default(),
            overview: SharedOverview::default(),
            project_rules: Vec::new(),
            last_updated: Utc::now().timestamp_millis(),
            last_sync_at: None,
            last_error: None,
            tracker: SyncTracker::default(),
        }
    }
}

#[derive(Clone)]
struct AppState {
    core: Arc<Mutex<CoreState>>,
    client: Arc<CloudClient>,
}

fn filter_expired_limits(limits: &[LimitItem], now_ms: i64, preserve_observed: bool) -> Vec<LimitItem> {
    limits
        .iter()
        .map(|l| {
            let expired = !preserve_observed && l.resets_at.map(|r| r <= now_ms).unwrap_or(false);
            if expired {
                LimitItem {
                    kind: l.kind.clone(),
                    title: l.title.clone(),
                    percent: 0.0,
                    severity: None,
                    resets_at: None,
                    scope: l.scope.clone(),
                }
            } else {
                l.clone()
            }
        })
        .collect()
}

fn newest_shared_quota<'a>(
    rows: &'a [SharedQuota],
    provider: &str,
    account: &str,
    local_observed_at: Option<i64>,
    self_device_id: Option<&str>,
) -> Option<&'a SharedQuota> {
    let best = rows
        .iter()
        .filter(|r| {
            r.provider == provider
                && r.account_key.as_deref().unwrap_or("default") == account
                && !r.limits.is_empty()
                && self_device_id.map(|id| r.device_id != id).unwrap_or(true)
        })
        .max_by_key(|r| r.fetched_at)?;
    if let Some(local_at) = local_observed_at {
        if best.fetched_at <= local_at {
            return None;
        }
    }
    Some(best)
}

fn compute_today_stats(local: &LocalSnapshot, now_ms: i64) -> TodayStatsView {
    let today_day = local_day_string(now_ms);
    let mut totals = TokenCount::default();
    let mut requests = 0_u64;
    let mut weighted_out = 0_u64;
    let mut weighted_dur = 0.0_f64;
    let mut peak_speed = 0.0_f64;
    let mut peak_at: Option<i64> = None;
    let mut by_model_map: HashMap<(String, String), DailyMessageSummary> = HashMap::new();

    for m in &local.messages {
        if local_day_string(m.ts) != today_day {
            continue;
        }
        totals.add_assign(&m.tokens);
        requests += 1;
        if m.is_final && m.tokens.output > 0 {
            if let Some(dur) = m.duration {
                if (0.2..=900.0).contains(&dur) {
                    weighted_out += m.tokens.output;
                    weighted_dur += dur;
                    let sp = m.tokens.output as f64 / dur;
                    if sp > peak_speed {
                        peak_speed = sp;
                        peak_at = Some(m.ts);
                    }
                }
            }
        }
        let key = (m.source.clone(), m.model.clone());
        let entry = by_model_map.entry(key).or_insert_with(|| DailyMessageSummary {
            day: today_day.clone(),
            project: String::new(),
            model: m.model.clone(),
            source: m.source.clone(),
            tokens: TokenCount::default(),
            requests: 0,
        });
        entry.tokens.add_assign(&m.tokens);
        entry.requests += 1;
    }

    let avg_speed = if weighted_dur > 0.0 {
        Some(((weighted_out as f64 / weighted_dur) * 10.0).round() / 10.0)
    } else {
        None
    };

    TodayStatsView {
        tokens: totals,
        requests,
        avg_speed,
        peak_speed: (peak_speed * 10.0).round() / 10.0,
        peak_at,
        by_model: by_model_map.into_values().collect(),
    }
}

fn build_payload(core: &CoreState) -> AppPayload {
    let now_ms = Utc::now().timestamp_millis();
    let self_id = core.creds.as_ref().and_then(|c| c.device_id.as_deref());

    // 1. Claude (primarily from Cloud / Mac snapshot)
    let claude = if let Some(s) = newest_shared_quota(&core.overview.usage, "claude", "default", None, self_id) {
        ProviderQuotaView {
            provider: "claude".to_string(),
            plan: s.plan.clone(),
            limits: filter_expired_limits(&s.limits, now_ms, false),
            observed_at: Some(s.fetched_at),
            shared_from: s.device_name.clone(),
        }
    } else {
        ProviderQuotaView {
            provider: "claude".to_string(),
            plan: None,
            limits: Vec::new(),
            observed_at: None,
            shared_from: None,
        }
    };

    // 2. Codex (local vs Cloud newest)
    let local_codex_at = core.local.codex_limits.as_ref().map(|c| c.observed_at);
    let codex = if let Some(s) = newest_shared_quota(&core.overview.usage, "codex", "default", local_codex_at, self_id) {
        ProviderQuotaView {
            provider: "codex".to_string(),
            plan: s.plan.clone(),
            limits: filter_expired_limits(&s.limits, now_ms, false),
            observed_at: Some(s.fetched_at),
            shared_from: s.device_name.clone(),
        }
    } else if let Some(c) = &core.local.codex_limits {
        ProviderQuotaView {
            provider: "codex".to_string(),
            plan: c.plan.clone(),
            limits: filter_expired_limits(&c.limits, now_ms, false),
            observed_at: Some(c.observed_at),
            shared_from: None,
        }
    } else {
        ProviderQuotaView {
            provider: "codex".to_string(),
            plan: None,
            limits: Vec::new(),
            observed_at: None,
            shared_from: None,
        }
    };

    // 3. Gemini multi-account (merge ALL local + ALL remote Mac/Windows Google accounts)
    let mut keys: HashSet<String> = HashSet::new();
    for acc in &core.local.gemini_quota.accounts {
        if let Some(a) = &acc.account {
            keys.insert(a.key.clone());
        }
    }
    if let Some(active) = &core.local.gemini_quota.active_key {
        keys.insert(active.clone());
    }
    for u in &core.overview.usage {
        if u.provider == "gemini" && !u.limits.is_empty() && self_id.map(|id| u.device_id != id).unwrap_or(true) {
            if let Some(k) = &u.account_key {
                if k != "default" {
                    keys.insert(k.clone());
                }
            }
        }
    }

    let mut gemini_accounts: Vec<GeminiAccountView> = Vec::new();
    for key in keys {
        let local_acc = core
            .local
            .gemini_quota
            .accounts
            .iter()
            .find(|a| a.account.as_ref().map(|x| x.key.as_str()) == Some(key.as_str()));
        let is_current = core.local.gemini_quota.active_key.as_deref() == Some(key.as_str());
        let shared = newest_shared_quota(
            &core.overview.usage,
            "gemini",
            &key,
            local_acc.map(|a| a.observed_at),
            self_id,
        );
        if let Some(s) = shared {
            let name = local_acc
                .and_then(|a| a.account.as_ref().map(|x| x.name.clone()))
                .or_else(|| s.account_name.clone())
                .unwrap_or_else(|| key.chars().take(8).collect());
            gemini_accounts.push(GeminiAccountView {
                id: key,
                name,
                plan: s.plan.clone(),
                observed_at: s.fetched_at,
                limits: filter_expired_limits(&s.limits, now_ms, !is_current),
                is_current,
                shared_from: Some(s.device_name.clone().unwrap_or_else(|| "Mac".to_string())),
            });
        } else if let Some(loc) = local_acc {
            if let Some(acc) = &loc.account {
                gemini_accounts.push(GeminiAccountView {
                    id: key,
                    name: acc.name.clone(),
                    plan: loc.plan.clone(),
                    observed_at: loc.observed_at,
                    limits: buckets_to_limit_items(&loc.buckets, now_ms, !is_current),
                    is_current,
                    shared_from: None,
                });
            }
        }
    }
    gemini_accounts.sort_by(|a, b| {
        b.is_current
            .cmp(&a.is_current)
            .then_with(|| b.observed_at.cmp(&a.observed_at))
            .then_with(|| a.name.cmp(&b.name))
    });

    // Fallback CLI or legacy default Gemini limits if no named accounts exist
    let gemini_fallback_limits = if gemini_accounts.is_empty() {
        if let Some(cli) = &core.local.gemini_quota.cli_limits {
            buckets_to_limit_items(&cli.buckets, now_ms, false)
        } else if let Some(s) = newest_shared_quota(&core.overview.usage, "gemini", "default", None, self_id) {
            filter_expired_limits(&s.limits, now_ms, false)
        } else {
            Vec::new()
        }
    } else {
        Vec::new()
    };

    let gemini_plan = gemini_accounts
        .first()
        .and_then(|a| a.plan.clone())
        .or_else(|| core.local.gemini_quota.cli_limits.as_ref().and_then(|c| c.plan.clone()));

    // 4. Throughput (local-only + combined multi-device)
    let remote_tp: Vec<_> = core
        .overview
        .throughput
        .iter()
        .filter(|t| self_id.map(|id| t.device_id != id).unwrap_or(true))
        .cloned()
        .collect();
    let throughput_local = compute_throughput(&core.local, now_ms, &[], 300);
    let throughput_combined = compute_throughput(&core.local, now_ms, &remote_tp, 300);

    // 5. Today & 30d daily summaries
    let today = compute_today_stats(&core.local, now_ms);
    let today_str = local_day_string(now_ms);
    let shared_today = if core.overview.devices.len() > 1 {
        core.overview
            .today
            .as_ref()
            .filter(|t| t.day == today_str)
            .cloned()
    } else {
        None
    };

    let has_mac = core.overview.devices.iter().any(|d| d.kind.as_deref() == Some("mac"));
    let has_windows = core.overview.devices.iter().any(|d| d.kind.as_deref() == Some("windows")) || true;

    AppPayload {
        now: now_ms,
        last_updated: core.last_updated,
        app_version: AGENT_VERSION.to_string(),
        claude,
        codex,
        gemini_plan,
        gemini_accounts,
        gemini_fallback_limits,
        today,
        shared_today,
        device_count: core.overview.devices.len().max(1),
        has_mac,
        has_windows,
        throughput_local,
        throughput_combined,
        sessions: core.local.sessions.iter().take(200).cloned().collect(),
        daily_rows: aggregate_daily_rows(&core.local.messages),
        project_rules: core.project_rules.clone(),
        cloud_user: core.creds.as_ref().and_then(|c| c.user.clone()),
        cloud_base_url: core
            .creds
            .as_ref()
            .map(|c| c.base_url.clone())
            .unwrap_or_else(|| DEFAULT_CLOUD_URL.to_string()),
        cloud_sync_enabled: core.sync_enabled,
        last_sync_at: core.last_sync_at,
        last_error: core.last_error.clone(),
    }
}

async fn perform_full_refresh(app: &AppHandle, state: &AppState) -> AppPayload {
    let home = home_dir();
    let now_ms = Utc::now().timestamp_millis();
    let mut local = tokio::task::spawn_blocking(move || scan_local_logs(&home, now_ms, 30))
        .await
        .unwrap_or_default();
    let gem_home = home_dir().join(".gemini");
    local.gemini_quota = fetch_gemini_quota(&gem_home, &gemini_cache_path(), true).await;

    let (creds, sync_enabled) = {
        let mut core = state.core.lock().await;
        core.local = local.clone();
        core.last_updated = Utc::now().timestamp_millis();
        (core.creds.clone(), core.sync_enabled)
    };

    if let (Some(mut creds), true) = (creds, sync_enabled) {
        // Ensure we know our own device_id + project rules
        if creds.device_id.is_none() {
            if let Ok((user, dev_id, rules)) = state.client.fetch_me(&creds).await {
                if let Some(u) = user {
                    creds.user = Some(u);
                }
                creds.device_id = dev_id;
                let _ = save_credentials(&creds);
                let mut core = state.core.lock().await;
                core.creds = Some(creds.clone());
                core.project_rules = rules;
            }
        }

        // Sync local data to Zhiliang Cloud
        let sync_res = {
            let mut core = state.core.lock().await;
            let mut tracker = std::mem::take(&mut core.tracker);
            drop(core);
            let res = state.client.sync_all(&creds, &local, &mut tracker).await;
            let mut core = state.core.lock().await;
            core.tracker = tracker;
            res
        };

        match sync_res {
            Ok(_) => {
                let day = local_day_string(Utc::now().timestamp_millis());
                let overview_res = state.client.fetch_overview(&creds, &day).await;
                let me_res = state.client.fetch_me(&creds).await;
                let mut core = state.core.lock().await;
                core.last_sync_at = Some(Utc::now().timestamp_millis());
                core.last_error = None;
                if let Ok(ov) = overview_res {
                    core.overview = ov;
                }
                if let Ok((user, dev_id, rules)) = me_res {
                    if let Some(c) = &mut core.creds {
                        if user.is_some() { c.user = user; }
                        if dev_id.is_some() { c.device_id = dev_id; }
                        let _ = save_credentials(c);
                    }
                    core.project_rules = rules;
                }
            }
            Err((401, _)) => {
                clear_credentials();
                let mut core = state.core.lock().await;
                core.creds = None;
                core.tracker.reset();
                core.last_error = Some("登录已失效，请重新登录 Zhiliang Cloud".to_string());
            }
            Err((_, msg)) => {
                let mut core = state.core.lock().await;
                core.last_error = Some(msg);
            }
        }
    }

    let payload = {
        let core = state.core.lock().await;
        build_payload(&core)
    };
    let _ = app.emit("zhiliang-state", &payload);
    payload
}

async fn perform_fast_throughput_tick(app: &AppHandle, state: &AppState) -> AppPayload {
    let home = home_dir();
    let now_ms = Utc::now().timestamp_millis();
    let fast = tokio::task::spawn_blocking(move || scan_local_logs(&home, now_ms, 1))
        .await
        .unwrap_or_default();

    let (creds, sync_enabled) = {
        let mut core = state.core.lock().await;
        // Update live activities and merge recent 1-day messages for crisp tok/s
        core.local.activities = fast.activities.clone();
        if !fast.messages.is_empty() {
            let cutoff = now_ms - 86_400_000;
            core.local.messages.retain(|m| m.ts < cutoff);
            core.local.messages.extend(fast.messages.clone());
            core.local.messages.sort_by(|a, b| a.ts.cmp(&b.ts));
        }
        (core.creds.clone(), core.sync_enabled)
    };

    if let (Some(creds), true) = (creds, sync_enabled) {
        let mut tracker = {
            let mut core = state.core.lock().await;
            std::mem::take(&mut core.tracker)
        };
        let _ = state.client.sync_throughput(&creds, &fast, &mut tracker).await;
        let remote_tp = state.client.fetch_throughput(&creds).await.ok();
        let mut core = state.core.lock().await;
        core.tracker = tracker;
        if let Some(tp) = remote_tp {
            core.overview.throughput = tp;
        }
    }

    let payload = {
        let core = state.core.lock().await;
        build_payload(&core)
    };
    let _ = app.emit("zhiliang-state", &payload);
    payload
}

fn position_popover_near_tray(window: &tauri::WebviewWindow, click_x: f64, click_y: f64) {
    let Ok(win_size) = window.outer_size() else { return };
    let Ok(Some(monitor)) = window.current_monitor().or_else(|_| window.primary_monitor()) else {
        return;
    };
    let work = monitor.work_area();
    let margin = 10_i32;
    let w = win_size.width as i32;
    let h = win_size.height as i32;
    let min_x = work.position.x + margin;
    let max_x = work.position.x + work.size.width as i32 - w - margin;
    let min_y = work.position.y + margin;
    let max_y = work.position.y + work.size.height as i32 - h - margin;

    let x = ((click_x as i32) - w / 2).clamp(min_x, max_x.max(min_x));
    let y = if (click_y as i32) > work.position.y + (work.size.height as i32 / 2) {
        max_y.max(min_y)
    } else {
        min_y
    };
    let _ = window.set_position(PhysicalPosition::new(x, y));
}

#[tauri::command]
async fn get_state(state: State<'_, AppState>) -> Result<AppPayload, String> {
    let core = state.core.lock().await;
    Ok(build_payload(&core))
}

#[tauri::command]
async fn refresh_now(app: AppHandle, state: State<'_, AppState>) -> Result<AppPayload, String> {
    Ok(perform_full_refresh(&app, &state).await)
}

#[tauri::command]
async fn refresh_throughput(app: AppHandle, state: State<'_, AppState>) -> Result<AppPayload, String> {
    Ok(perform_fast_throughput_tick(&app, &state).await)
}

#[tauri::command]
async fn login_browser(app: AppHandle, state: State<'_, AppState>, base_url: Option<String>) -> Result<AppPayload, String> {
    let url = base_url.unwrap_or_else(|| DEFAULT_CLOUD_URL.to_string());
    let app_clone = app.clone();
    let creds = login_with_browser(&url, move |target| {
        app_clone
            .opener()
            .open_url(target, None::<&str>)
            .map_err(|e| format!("无法打开浏览器: {e}"))
    })
    .await?;
    {
        let mut core = state.core.lock().await;
        core.creds = Some(creds);
        core.tracker.reset();
        core.last_error = None;
    }
    Ok(perform_full_refresh(&app, &state).await)
}

#[tauri::command]
async fn send_otp(email: String, base_url: Option<String>) -> Result<(), String> {
    let url = base_url.unwrap_or_else(|| DEFAULT_CLOUD_URL.to_string());
    send_email_otp(&url, &email).await
}

#[tauri::command]
async fn verify_otp(app: AppHandle, state: State<'_, AppState>, email: String, code: String, base_url: Option<String>) -> Result<AppPayload, String> {
    let url = base_url.unwrap_or_else(|| DEFAULT_CLOUD_URL.to_string());
    let creds = verify_email_otp(&url, &email, &code).await?;
    {
        let mut core = state.core.lock().await;
        core.creds = Some(creds);
        core.tracker.reset();
        core.last_error = None;
    }
    Ok(perform_full_refresh(&app, &state).await)
}

#[tauri::command]
async fn logout_cloud(app: AppHandle, state: State<'_, AppState>) -> Result<AppPayload, String> {
    let old = {
        let mut core = state.core.lock().await;
        core.tracker.reset();
        core.overview = SharedOverview::default();
        core.project_rules.clear();
        core.last_sync_at = None;
        core.creds.take()
    };
    clear_credentials();
    if let Some(c) = old {
        state.client.logout(&c).await;
    }
    let core = state.core.lock().await;
    let payload = build_payload(&core);
    let _ = app.emit("zhiliang-state", &payload);
    Ok(payload)
}

#[tauri::command]
async fn set_cloud_sync(app: AppHandle, state: State<'_, AppState>, enabled: bool) -> Result<AppPayload, String> {
    {
        let mut core = state.core.lock().await;
        core.sync_enabled = enabled;
        core.tracker.reset();
    }
    Ok(perform_full_refresh(&app, &state).await)
}

#[tauri::command]
async fn open_external(app: AppHandle, url: String) -> Result<(), String> {
    app.opener()
        .open_url(url, None::<&str>)
        .map_err(|e| e.to_string())
}

#[tauri::command]
fn quit_app(app: AppHandle) {
    app.exit(0);
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let app_state = AppState {
        core: Arc::new(Mutex::new(CoreState::default())),
        client: Arc::new(CloudClient::new()),
    };

    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_autostart::init(
            tauri_plugin_autostart::MacosLauncher::LaunchAgent,
            Some(vec!["--autostart"]),
        ))
        .manage(app_state.clone())
        .invoke_handler(tauri::generate_handler![
            get_state,
            refresh_now,
            refresh_throughput,
            login_browser,
            send_otp,
            verify_otp,
            logout_cloud,
            set_cloud_sync,
            open_external,
            quit_app,
        ])
        .setup(move |app| {
            let show_i = MenuItem::with_id(app, "show", "打开知量 (Zhiliang)", true, None::<&str>)?;
            let refresh_i = MenuItem::with_id(app, "refresh", "立即刷新", true, None::<&str>)?;
            let web_i = MenuItem::with_id(app, "web", "打开网页版 (app.quotlet.com)", true, None::<&str>)?;
            let quit_i = MenuItem::with_id(app, "quit", "退出", true, None::<&str>)?;
            let menu = Menu::with_items(app, &[&show_i, &refresh_i, &web_i, &quit_i])?;

            let state_for_menu = app_state.clone();
            let mut tray_builder = TrayIconBuilder::with_id("zhiliang-tray")
                .menu(&menu)
                .show_menu_on_left_click(false)
                .tooltip("Zhiliang")
                .on_menu_event(move |app, event| match event.id.as_ref() {
                    "show" => {
                        if let Some(w) = app.get_webview_window("main") {
                            let _ = w.show();
                            let _ = w.set_focus();
                        }
                    }
                    "refresh" => {
                        let ah = app.clone();
                        let st = state_for_menu.clone();
                        tauri::async_runtime::spawn(async move {
                            let _ = perform_full_refresh(&ah, &st).await;
                        });
                    }
                    "web" => {
                        let _ = app.opener().open_url(DEFAULT_CLOUD_URL, None::<&str>);
                    }
                    "quit" => app.exit(0),
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| {
                    if let TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        position,
                        ..
                    } = event
                    {
                        let app = tray.app_handle();
                        if let Some(window) = app.get_webview_window("main") {
                            if window.is_visible().unwrap_or(false) {
                                let _ = window.hide();
                            } else {
                                position_popover_near_tray(&window, position.x, position.y);
                                let _ = window.show();
                                let _ = window.set_focus();
                            }
                        }
                    }
                });

            if let Some(icon) = app.default_window_icon() {
                tray_builder = tray_builder.icon(icon.clone());
            }
            let _tray = tray_builder.build(app)?;

            // 点击面板外部自动收起（类似 macOS 菜单栏浮窗）
            if let Some(window) = app.get_webview_window("main") {
                let win_clone = window.clone();
                window.on_window_event(move |ev| {
                    if let WindowEvent::Focused(false) = ev {
                        let _ = win_clone.hide();
                    }
                });
                // 首次手动启动（非开机自启）时展示主面板，便于立刻登录与查看
                let is_autostart = std::env::args().any(|a| a == "--autostart");
                if !is_autostart {
                    if let Ok(Some(mon)) = window.primary_monitor() {
                        let work = mon.work_area();
                        let rx = (work.position.x + work.size.width as i32) as f64 - 170.0;
                        let ry = (work.position.y + work.size.height as i32) as f64 - 20.0;
                        position_popover_near_tray(&window, rx, ry);
                    }
                    let _ = window.show();
                    let _ = window.set_focus();
                }
            }

            // 后台定时同步：启动即全量刷新，此后每 45 秒全量同步 + 每 4 秒快扫实时吞吐
            let ah = app.handle().clone();
            let st = app_state.clone();
            tauri::async_runtime::spawn(async move {
                let _ = perform_full_refresh(&ah, &st).await;
                let mut tick_count: u64 = 0;
                let mut ticker = tokio::time::interval(Duration::from_secs(4));
                loop {
                    ticker.tick().await;
                    tick_count += 1;
                    if tick_count % 11 == 0 {
                        let _ = perform_full_refresh(&ah, &st).await;
                    } else {
                        let _ = perform_fast_throughput_tick(&ah, &st).await;
                    }
                }
            });

            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running Zhiliang for Windows");
}
