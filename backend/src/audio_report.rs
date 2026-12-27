//! Per-version health of headphones mode, built from `audio_session` events.
//!
//! The app sends one event per session (`Roam/AudioPlayer/AudioSessionMetrics.swift`).

use std::{
    cmp::Reverse,
    collections::{BTreeMap, HashMap, HashSet},
};

use serde::Serialize;
use sqlx::FromRow;

pub const AUDIO_SESSION_EVENT: &str = "audio_session";

/// Sessions stopped sooner than this without audio say nothing about whether it works.
const NO_AUDIO_AFTER_MS: i64 = 5_000;
const SHORTFALL_MS: i64 = 20;

#[derive(Debug, Clone, FromRow)]
pub struct AudioSessionRow {
    pub device_id: String,
    pub release_version: Option<String>,
    pub properties_json: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, PartialEq)]
pub struct AudioVersionReport {
    pub release_version: String,
    /// Everyone who opened this version, whether or not they used headphones mode.
    pub active_users: i64,
    pub users: i64,
    pub sessions: i64,
    pub listened_hours: f64,
    /// Sessions with audio and none of the problems below.
    pub healthy: i64,
    /// Ended or ran past five seconds without any audio.
    pub no_audio: i64,
    pub failed: i64,
    /// At least 5% of the five-second windows had audible gaps or concealment.
    pub choppy: i64,
    /// At least 10 s and 10% of the session played nothing.
    pub silent: i64,
    /// The TV leads by more than 20 ms because the sync delay did not fit.
    pub out_of_sync: i64,
    pub fell_back: i64,
    /// The app went away mid-session, by a quit, a kill or a crash.
    pub app_exited: i64,
    /// Sessions that used the large audio callbacks of a locked iPhone, and
    /// how many of those were choppy during them.
    pub locked: i64,
    pub locked_choppy: i64,
    pub median_first_audio_ms: Option<i64>,
    pub median_latency_ms: Option<i64>,
    pub p90_latency_ms: Option<i64>,
    pub median_offset_ms: Option<i64>,
    pub gap_ms_per_minute: Option<f64>,
    pub transports: BTreeMap<String, i64>,
    pub errors: BTreeMap<String, i64>,
}

struct Properties(HashMap<String, serde_json::Value>);

impl Properties {
    fn text(&self, key: &str) -> Option<&str> {
        self.0.get(key)?.as_str().filter(|v| !v.is_empty())
    }

    fn number(&self, key: &str) -> Option<i64> {
        self.text(key)?.parse().ok()
    }

    fn count(&self, key: &str) -> i64 {
        self.number(key).unwrap_or(0).max(0)
    }
}

#[derive(Default)]
struct Samples {
    users: HashSet<String>,
    listened_ms: i64,
    gap_ms: i64,
    first_audio: Vec<i64>,
    latency: Vec<i64>,
    offset: Vec<i64>,
}

/// `rows` come newest first, so a session sent twice counts once, as it last stood.
pub fn summarize(
    rows: Vec<AudioSessionRow>,
    active_users: &HashMap<String, i64>,
    release_version: Option<&str>,
    transport: Option<&str>,
    include_dev: bool,
) -> Vec<AudioVersionReport> {
    let mut seen = HashSet::new();
    let mut versions: HashMap<String, (AudioVersionReport, Samples)> = HashMap::new();

    for row in rows {
        let Some(props) = row
            .properties_json
            .as_deref()
            .and_then(|json| serde_json::from_str(json).ok())
            .map(Properties)
        else {
            continue;
        };
        if let Some(session) = props.text("session")
            && !seen.insert((row.device_id.clone(), session.to_string()))
        {
            continue;
        }
        if !include_dev && props.text("debug").is_some() {
            continue;
        }
        let used = props.text("transport").unwrap_or("none");
        if transport.is_some_and(|wanted| wanted != used) {
            continue;
        }
        let version = props
            .text("app_version")
            .or(row.release_version.as_deref())
            .unwrap_or("unknown")
            .to_string();
        if release_version.is_some_and(|wanted| wanted != version) {
            continue;
        }

        let (report, samples) = versions.entry(version).or_default();
        add_session(report, samples, &props);
        *report.transports.entry(used.to_string()).or_default() += 1;
        samples.users.insert(row.device_id);
    }

    let mut reports: Vec<_> = versions
        .into_iter()
        .map(|(version, (mut report, mut samples))| {
            report.active_users = active_users.get(&version).copied().unwrap_or(0);
            report.users = samples.users.len() as i64;
            report.listened_hours = samples.listened_ms as f64 / 3_600_000.0;
            report.median_first_audio_ms = percentile(&mut samples.first_audio, 50);
            report.median_latency_ms = percentile(&mut samples.latency, 50);
            report.p90_latency_ms = percentile(&mut samples.latency, 90);
            report.median_offset_ms = percentile(&mut samples.offset, 50);
            report.gap_ms_per_minute = (samples.listened_ms > 0)
                .then(|| samples.gap_ms as f64 * 60_000.0 / samples.listened_ms as f64);
            report.release_version = version;
            report
        })
        .collect();
    reports.sort_by_key(|r| Reverse(version_key(&r.release_version)));
    reports
}

fn add_session(report: &mut AudioVersionReport, samples: &mut Samples, props: &Properties) {
    let duration = props.count("duration_ms");
    let silent_ms = props.count("silent_ms");
    let windows = props.count("windows");
    let first_audio = props.number("first_audio_ms");
    let outcome = props.text("outcome").unwrap_or("unknown");

    let failed = outcome == "failed";
    let no_audio = first_audio.is_none() && (failed || duration >= NO_AUDIO_AFTER_MS);
    let choppy = windows > 0 && props.count("choppy_windows") * 20 >= windows;
    let silent = silent_ms >= 10_000 && silent_ms * 10 >= duration;
    let out_of_sync = props.count("sync_shortfall_ms") > SHORTFALL_MS;
    let locked_windows = props.count("large_callback_windows");
    let locked_choppy = props.count("large_callback_choppy_windows") * 20 >= locked_windows;

    report.sessions += 1;
    report.no_audio += i64::from(no_audio);
    report.failed += i64::from(failed);
    report.choppy += i64::from(choppy);
    report.silent += i64::from(silent);
    report.out_of_sync += i64::from(out_of_sync);
    report.healthy +=
        i64::from(first_audio.is_some() && !failed && !choppy && !silent && !out_of_sync);
    report.fell_back += i64::from(props.text("fallback").is_some());
    report.app_exited += i64::from(outcome == "app_exited");
    report.locked += i64::from(locked_windows > 0);
    report.locked_choppy += i64::from(locked_windows > 0 && locked_choppy);
    if let Some(error) = props.text("error").filter(|_| failed) {
        *report.errors.entry(error.to_string()).or_default() += 1;
    }

    samples.listened_ms += props.count("listened_ms");
    samples.gap_ms += props.count("gap_ms");
    samples.first_audio.extend(first_audio);
    if first_audio.is_some() {
        samples.latency.extend(props.number("latency_ms"));
        samples.offset.extend(props.number("offset_ms"));
    }
}

fn percentile(values: &mut [i64], percent: usize) -> Option<i64> {
    values.sort_unstable();
    values
        .get((values.len().max(1) - 1) * percent / 100)
        .copied()
}

fn version_key(version: &str) -> Vec<u32> {
    version
        .split('.')
        .map(|part| part.parse().unwrap_or(0))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(device: &str, props: serde_json::Value) -> AudioSessionRow {
        AudioSessionRow {
            device_id: device.to_string(),
            release_version: Some("9.9".to_string()),
            properties_json: Some(props.to_string()),
        }
    }

    fn good(session: &str) -> serde_json::Value {
        serde_json::json!({
            "session": session, "app_version": "1.72", "transport": "mobile-sas",
            "outcome": "stopped", "first_audio_ms": "800", "duration_ms": "60000",
            "listened_ms": "60000", "windows": "12", "choppy_windows": "0",
            "latency_ms": "40", "offset_ms": "0", "gap_ms": "0"
        })
    }

    fn with(mut base: serde_json::Value, changes: &[(&str, &str)]) -> serde_json::Value {
        for (key, value) in changes {
            base[*key] = serde_json::json!(value);
        }
        base
    }

    #[test]
    fn sorts_sessions_into_problems_per_version() {
        let mut failed = with(
            good("f"),
            &[
                ("outcome", "failed"),
                ("error", "MobileSASError.noAudio"),
                ("listened_ms", "0"),
                ("windows", "0"),
            ],
        );
        failed.as_object_mut().unwrap().remove("first_audio_ms");
        let mut quick = with(
            failed.clone(),
            &[
                ("session", "q"),
                ("outcome", "stopped"),
                ("duration_ms", "900"),
            ],
        );
        quick.as_object_mut().unwrap().remove("error");
        let rows = vec![
            row("a", good("1")),
            row(
                "a",
                with(
                    good("2"),
                    &[
                        ("choppy_windows", "6"),
                        ("gap_ms", "3000"),
                        ("large_callback_windows", "6"),
                        ("large_callback_choppy_windows", "6"),
                    ],
                ),
            ),
            row(
                "b",
                with(good("3"), &[("silent_ms", "20000"), ("latency_ms", "200")]),
            ),
            row("b", with(good("4"), &[("sync_shortfall_ms", "90")])),
            row("c", failed),
            row("c", quick),
            row("d", with(good("5"), &[("app_version", "1.9")])),
            row("d", with(good("6"), &[("debug", "1")])),
        ];
        let active = HashMap::from([("1.72".to_string(), 10)]);
        let reports = summarize(rows, &active, None, None, false);

        assert_eq!(
            reports
                .iter()
                .map(|r| r.release_version.as_str())
                .collect::<Vec<_>>(),
            ["1.72", "1.9"]
        );
        let r = &reports[0];
        assert_eq!((r.active_users, r.users, r.sessions), (10, 3, 6));
        assert_eq!((r.healthy, r.no_audio, r.failed), (1, 1, 1));
        assert_eq!((r.choppy, r.silent, r.out_of_sync), (1, 1, 1));
        assert_eq!((r.locked, r.locked_choppy), (1, 1));
        assert_eq!(r.errors["MobileSASError.noAudio"], 1);
        assert_eq!(r.median_latency_ms, Some(40));
        assert_eq!(r.gap_ms_per_minute, Some(750.0));
    }

    #[test]
    fn a_resent_session_counts_once_as_it_last_stood() {
        let rows = vec![
            row("a", good("1")),
            row("a", with(good("1"), &[("outcome", "app_exited")])),
        ];
        let reports = summarize(rows, &HashMap::new(), None, None, false);
        assert_eq!((reports[0].sessions, reports[0].app_exited), (1, 0));
    }

    #[test]
    fn filters_and_bad_rows() {
        let rows = vec![
            row("a", good("1")),
            AudioSessionRow {
                device_id: "x".to_string(),
                release_version: None,
                properties_json: Some("[]".to_string()),
            },
        ];
        let none = HashMap::new();
        assert!(summarize(rows.clone(), &none, Some("1.71"), None, false).is_empty());
        assert!(summarize(rows.clone(), &none, None, Some("datagram"), false).is_empty());
        assert_eq!(
            summarize(rows, &none, Some("1.72"), Some("mobile-sas"), false).len(),
            1
        );
    }
}
