use serde::{Deserialize, Serialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct TokenCount {
    #[serde(default)]
    pub input: u64,
    #[serde(default)]
    pub output: u64,
    #[serde(default)]
    pub cache_read: u64,
    #[serde(default)]
    pub cache_write: u64,
}

impl TokenCount {
    pub fn total(&self) -> u64 {
        self.input + self.output + self.cache_read + self.cache_write
    }

    pub fn input_all(&self) -> u64 {
        self.input + self.cache_read + self.cache_write
    }

    pub fn add_assign(&mut self, other: &TokenCount) {
        self.input += other.input;
        self.output += other.output;
        self.cache_read += other.cache_read;
        self.cache_write += other.cache_write;
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LimitItem {
    pub kind: String,
    pub title: String,
    pub percent: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub severity: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GeminiAccount {
    pub key: String,
    pub name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct GeminiBucket {
    pub id: String,
    pub group_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group_description: Option<String>,
    pub display_name: String,
    pub window: String,
    pub remaining_fraction: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reset_time: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct GeminiLimits {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan: Option<String>,
    pub buckets: Vec<GeminiBucket>,
    pub observed_at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account: Option<GeminiAccount>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct GeminiQuotaRead {
    pub accounts: Vec<GeminiLimits>,
    pub active_key: Option<String>,
    pub cli_limits: Option<GeminiLimits>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CodexLimits {
    pub observed_at: i64,
    pub plan: Option<String>,
    pub limits: Vec<LimitItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MessageUsage {
    pub ts: i64,
    pub project: String,
    pub model: String,
    pub source: String, // "claude" | "codex" | "gemini"
    pub tokens: TokenCount,
    pub session_id: String,
    pub duration: Option<f64>,
    pub is_final: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionSummary {
    pub id: String,
    pub source: String,
    #[serde(default)]
    pub is_antigravity_cli: bool,
    pub project: String,
    pub title: Option<String>,
    pub model: Option<String>,
    pub started_at: i64,
    pub last_activity_at: i64,
    pub tokens: TokenCount,
    pub requests: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LiveActivity {
    pub id: String,
    pub source: String,
    pub model: String,
    pub phase: String, // "generating" | "tools" | "idle"
    pub since: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Default)]
pub struct LocalSnapshot {
    pub sessions: Vec<SessionSummary>,
    pub messages: Vec<MessageUsage>,
    pub activities: Vec<LiveActivity>,
    pub codex_limits: Option<CodexLimits>,
    pub gemini_quota: GeminiQuotaRead,
    pub has_claude: bool,
    pub has_codex: bool,
    pub has_gemini: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SharedQuota {
    pub device_id: String,
    pub device_name: Option<String>,
    pub provider: String,
    pub account_key: Option<String>,
    pub account_name: Option<String>,
    pub plan: Option<String>,
    pub fetched_at: i64,
    pub limits: Vec<LimitItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SharedToday {
    pub day: String,
    #[serde(default)]
    pub tokens_in: u64,
    #[serde(default)]
    pub tokens_out: u64,
    #[serde(default)]
    pub tokens_cache_read: u64,
    #[serde(default)]
    pub tokens_cache_write: u64,
    #[serde(default)]
    pub requests: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SharedDevice {
    pub id: String,
    pub kind: Option<String>,
    pub name: String,
    pub online: Option<bool>,
    pub gemini_account_key: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SharedThroughput {
    pub device_id: String,
    pub device_name: Option<String>,
    pub device_kind: Option<String>,
    pub updated_at: i64,
    pub total_speed: f64,
    #[serde(default)]
    pub generating: u32,
    #[serde(default)]
    pub tools: u32,
    #[serde(default)]
    pub by_source: HashMap<String, f64>,
    #[serde(default)]
    pub samples: Vec<[f64; 3]>,
}

impl SharedThroughput {
    pub fn display_name(&self) -> String {
        self.device_name.clone().unwrap_or_else(|| {
            if self.device_kind.as_deref() == Some("windows") {
                "Windows".to_string()
            } else {
                "Mac".to_string()
            }
        })
    }

    pub fn is_live(&self, now_ms: i64) -> bool {
        let age = now_ms - self.updated_at;
        (-15_000..=25_000).contains(&age)
    }

    pub fn source_speed(&self, src: &str) -> f64 {
        self.by_source.get(src).copied().unwrap_or(0.0)
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SharedOverview {
    #[serde(default)]
    pub usage: Vec<SharedQuota>,
    pub today: Option<SharedToday>,
    #[serde(default)]
    pub devices: Vec<SharedDevice>,
    #[serde(default)]
    pub throughput: Vec<SharedThroughput>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CloudUser {
    pub id: String,
    pub email: Option<String>,
    pub name: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CloudCredentials {
    pub token: String,
    pub base_url: String,
    pub user: Option<CloudUser>,
    pub device_id: Option<String>,
    pub device_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProjectRule {
    pub pattern: String,
    pub target: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProviderQuotaView {
    pub provider: String,
    pub plan: Option<String>,
    pub limits: Vec<LimitItem>,
    pub observed_at: Option<i64>,
    pub shared_from: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GeminiAccountView {
    pub id: String,
    pub name: String,
    pub plan: Option<String>,
    pub observed_at: i64,
    pub limits: Vec<LimitItem>,
    pub is_current: bool,
    pub shared_from: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SourceSpeedReading {
    pub source: String,
    pub detected: bool,
    pub speed: f64,
    pub generating: u32,
    pub tools: u32,
    pub has_recent: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ThroughputPoint {
    pub ts: i64,
    pub measured: f64,
    pub estimated: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteDeviceSpeed {
    pub device_id: String,
    pub device_name: String,
    pub speed: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ThroughputViewData {
    pub total_speed: f64,
    pub generating: u32,
    pub tools: u32,
    pub readings: Vec<SourceSpeedReading>,
    pub points_300s: Vec<ThroughputPoint>,
    pub remote_devices: Vec<RemoteDeviceSpeed>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DailyMessageSummary {
    pub day: String,
    pub project: String,
    pub model: String,
    pub source: String,
    pub tokens: TokenCount,
    pub requests: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TodayStatsView {
    pub tokens: TokenCount,
    pub requests: u64,
    pub avg_speed: Option<f64>,
    pub peak_speed: f64,
    pub peak_at: Option<i64>,
    pub by_model: Vec<DailyMessageSummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppPayload {
    pub now: i64,
    pub last_updated: i64,
    pub app_version: String,
    pub claude: ProviderQuotaView,
    pub codex: ProviderQuotaView,
    pub gemini_plan: Option<String>,
    pub gemini_accounts: Vec<GeminiAccountView>,
    pub gemini_fallback_limits: Vec<LimitItem>,
    pub today: TodayStatsView,
    pub shared_today: Option<SharedToday>,
    pub device_count: usize,
    pub has_mac: bool,
    pub has_windows: bool,
    pub throughput_local: ThroughputViewData,
    pub throughput_combined: ThroughputViewData,
    pub sessions: Vec<SessionSummary>,
    pub daily_rows: Vec<DailyMessageSummary>,
    pub project_rules: Vec<ProjectRule>,
    pub cloud_user: Option<CloudUser>,
    pub cloud_base_url: String,
    pub cloud_sync_enabled: bool,
    pub last_sync_at: Option<i64>,
    pub last_error: Option<String>,
}
