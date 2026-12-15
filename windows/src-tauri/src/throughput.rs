use crate::models::{
    LocalSnapshot, RemoteDeviceSpeed, SharedThroughput, SourceSpeedReading, ThroughputPoint,
    ThroughputViewData,
};
use std::collections::{HashMap, HashSet};

const SOURCES: &[&str] = &["claude", "codex", "gemini"];
const SPEED_WINDOW_MS: i64 = 20 * 60 * 1000;

struct Interval {
    start: i64,
    end: i64,
    speed: f64,
    source: String,
    model: String,
}

pub fn compute_throughput(
    snap: &LocalSnapshot,
    now_ms: i64,
    remote: &[SharedThroughput],
    window_seconds: i64,
) -> ThroughputViewData {
    let cutoff = now_ms - SPEED_WINDOW_MS;
    let mut detected: HashSet<String> = HashSet::new();
    if snap.has_claude { detected.insert("claude".to_string()); }
    if snap.has_codex { detected.insert("codex".to_string()); }
    if snap.has_gemini { detected.insert("gemini".to_string()); }

    let mut intervals = Vec::new();
    for m in snap.messages.iter().rev() {
        if m.ts < cutoff {
            break;
        }
        if m.ts > now_ms || !m.is_final || m.tokens.output == 0 {
            continue;
        }
        let Some(dur) = m.duration else { continue };
        if !dur.is_finite() || !(0.2..=900.0).contains(&dur) {
            continue;
        }
        detected.insert(m.source.clone());
        intervals.push(Interval {
            start: m.ts - (dur * 1000.0) as i64,
            end: m.ts,
            speed: m.tokens.output as f64 / dur,
            source: m.source.clone(),
            model: m.model.clone(),
        });
    }

    let fresh_activities: Vec<_> = snap
        .activities
        .iter()
        .filter(|a| {
            a.phase != "idle"
                && now_ms - a.updated_at >= 0
                && now_ms - a.updated_at < 120_000
                && now_ms - a.since < 900_000
        })
        .collect();
    for a in &fresh_activities {
        detected.insert(a.source.clone());
    }

    let live_remote: Vec<&SharedThroughput> = remote
        .iter()
        .filter(|r| r.is_live(now_ms) && (r.total_speed > 0.0 || r.generating > 0))
        .collect();
    for r in &live_remote {
        for &src in SOURCES {
            if r.source_speed(src) > 0.0 {
                detected.insert(src.to_string());
            }
        }
    }

    let estimate_for = |source: &str, model: &str, since: i64| -> f64 {
        let mut recent: Vec<&Interval> = intervals
            .iter()
            .filter(|iv| iv.source == source && iv.model == model && iv.end <= since)
            .collect();
        recent.sort_by(|a, b| b.end.cmp(&a.end));
        recent.truncate(5);
        let dur: f64 = recent.iter().map(|iv| (iv.end - iv.start) as f64 / 1000.0).sum();
        if dur <= 0.0 {
            return 0.0;
        }
        let weighted: f64 = recent
            .iter()
            .map(|iv| iv.speed * ((iv.end - iv.start) as f64 / 1000.0))
            .sum();
        weighted / dur
    };

    let local_gen = fresh_activities.iter().filter(|a| a.phase == "generating").count() as u32;
    let local_tools = fresh_activities.iter().filter(|a| a.phase == "tools").count() as u32;
    let remote_gen: u32 = live_remote.iter().map(|r| r.generating).sum();
    let remote_tools: u32 = live_remote.iter().map(|r| r.tools).sum();

    let latest_end = intervals
        .iter()
        .filter(|iv| (0..5000).contains(&(now_ms - iv.end)))
        .map(|iv| iv.end)
        .max();
    let display_time = if local_gen > 0 {
        now_ms
    } else {
        latest_end.unwrap_or(now_ms)
    };

    let mut readings = Vec::new();
    let mut total_speed = 0.0;
    for &src in SOURCES {
        let measured: f64 = intervals
            .iter()
            .filter(|iv| iv.source == src && iv.start < display_time && iv.end >= display_time)
            .map(|iv| iv.speed)
            .sum();
        let est: f64 = fresh_activities
            .iter()
            .filter(|a| a.source == src && a.phase == "generating")
            .map(|a| estimate_for(&a.source, &a.model, a.since))
            .sum();
        let rem: f64 = live_remote.iter().map(|r| r.source_speed(src)).sum();
        let val = ((measured + est + rem) * 10.0).round() / 10.0;
        total_speed += val;
        readings.push(SourceSpeedReading {
            source: src.to_string(),
            detected: detected.contains(src),
            speed: val,
            generating: fresh_activities.iter().filter(|a| a.source == src && a.phase == "generating").count() as u32,
            tools: fresh_activities.iter().filter(|a| a.source == src && a.phase == "tools").count() as u32,
            has_recent: measured > 0.0 || rem > 0.0,
        });
    }
    total_speed = (total_speed * 10.0).round() / 10.0;

    // 2-second bucketed curve over window_seconds (150 points for 300s)
    let count = window_seconds.max(2);
    let end_sec = (now_ms / 1000) - ((now_ms / 1000) % 2);
    let start_sec = end_sec - count;
    let mut points: Vec<ThroughputPoint> = Vec::new();
    let mut sec = start_sec;
    while sec <= end_sec {
        let b_end = sec * 1000;
        let b_start = b_end - 2000;
        let mut measured = 0.0;
        let mut estimated = 0.0;
        for iv in &intervals {
            let overlap = b_end.min(iv.end) - b_start.max(iv.start);
            if overlap > 0 {
                measured += iv.speed * (overlap as f64 / 2000.0);
            }
        }
        for act in &fresh_activities {
            if act.phase != "generating" {
                continue;
            }
            let est = estimate_for(&act.source, &act.model, act.since);
            if est <= 0.0 {
                continue;
            }
            let overlap = b_end.min(now_ms) - b_start.max(act.since);
            if overlap > 0 {
                estimated += est * (overlap as f64 / 2000.0);
            }
        }
        points.push(ThroughputPoint {
            ts: b_end,
            measured: (measured * 10.0).round() / 10.0,
            estimated: (estimated * 10.0).round() / 10.0,
        });
        sec += 2;
    }

    // Merge remote 2s bucket samples
    for dev in remote {
        if dev.samples.is_empty() {
            continue;
        }
        let mut by_bucket: HashMap<i64, (f64, f64)> = HashMap::new();
        for s in &dev.samples {
            let bucket_sec = ((s[0] / 1000.0).round() as i64) & !1;
            let cur = by_bucket.entry(bucket_sec * 1000).or_insert((0.0, 0.0));
            cur.0 = cur.0.max(s[1].max(0.0));
            cur.1 = cur.1.max(s[2].max(0.0));
        }
        for pt in &mut points {
            if let Some(&(m, e)) = by_bucket.get(&pt.ts) {
                pt.measured = ((pt.measured + m) * 10.0).round() / 10.0;
                pt.estimated = ((pt.estimated + e) * 10.0).round() / 10.0;
            }
        }
    }

    let remote_devices = live_remote
        .iter()
        .map(|r| RemoteDeviceSpeed {
            device_id: r.device_id.clone(),
            device_name: r.display_name(),
            speed: (r.total_speed * 10.0).round() / 10.0,
        })
        .collect();

    ThroughputViewData {
        total_speed,
        generating: local_gen + remote_gen,
        tools: local_tools + remote_tools,
        readings,
        points_300s: points,
        remote_devices,
    }
}

pub fn wire_samples(tp: &ThroughputViewData) -> Vec<[f64; 3]> {
    tp.points_300s
        .iter()
        .filter(|p| p.measured + p.estimated > 0.05)
        .map(|p| [p.ts as f64, p.measured, p.estimated])
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{MessageUsage, TokenCount};

    #[test]
    fn combines_local_and_remote_live_speed_and_curve() {
        let now = 1_796_640_000_000_i64;
        let snap = LocalSnapshot {
            messages: vec![MessageUsage {
                ts: now - 1000,
                project: "zhiliang".to_string(),
                model: "claude-opus-5-5".to_string(),
                source: "claude".to_string(),
                tokens: TokenCount { output: 400, ..Default::default() },
                session_id: "s1".to_string(),
                duration: Some(4.0),
                is_final: true,
            }],
            has_claude: true,
            ..Default::default()
        };
        let mut by_source = HashMap::new();
        by_source.insert("gemini".to_string(), 160.0);
        let remote = vec![SharedThroughput {
            device_id: "mac-1".to_string(),
            device_name: Some("MacBook Pro".to_string()),
            device_kind: Some("mac".to_string()),
            updated_at: now - 2000,
            total_speed: 160.0,
            generating: 1,
            tools: 0,
            by_source,
            samples: vec![[(now - 2000) as f64, 120.0, 40.0]],
        }];

        let combined = compute_throughput(&snap, now, &remote, 20);
        assert_eq!(combined.total_speed, 260.0);
        assert_eq!(combined.generating, 1);
        assert_eq!(combined.remote_devices.len(), 1);
        assert!(combined.points_300s.iter().any(|p| p.measured >= 220.0 && p.estimated >= 40.0));
    }
}
