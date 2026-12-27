use std::collections::{BTreeMap, HashMap};

use anyhow::Context;
use chrono::{Duration as ChronoDuration, NaiveDate};
use serde::{Deserialize, Serialize};
use sqlx::{FromRow, QueryBuilder, Sqlite, types::Json};

use crate::{
    activity::utc_day_string,
    audio_report::{AUDIO_SESSION_EVENT, AudioSessionRow},
    crash_records::{ParsedCrash, snowflake_ms},
    crash_rules::CrashFacts,
    database::{CrashRecordFilter, CrashReview, DatabaseClient, DeviceInfo, User, UserUpdate},
    discord::{DiscordAuthor, DiscordMessage, MessageAttachment},
    utils::i64_to_string_optional,
};

macro_rules! user_select_cols {
    () => {
        "device_id, thread_id, apns_token, device_info_json AS device_info, \
         ai_disabled, first_seen_at_ms, last_seen_at_ms, release_version, \
         build_version, os_platform, os_version, user_locale, developer_unlocked, \
         unlocked_at_ms, unlocked_by, messages_synced_at_ms, history_exhausted, \
         log_collection_enabled"
    };
}

macro_rules! crash_review_select_cols {
    () => {
        "review_key, thread_id, device_id, latest_report_id, latest_crash_message_id, \
         latest_crash_at_ms, app_version, installed_version, device_type, os_version, \
         exception_type, signal, termination_code, reviewed_at_ms, reviewed_by, \
         reviewed_message_id, matched_rule_id, review_note"
    };
}

#[derive(Debug, Clone)]
pub struct UserActivityBatchItem {
    pub device_id: String,
    pub device_info: Option<DeviceInfo>,
    pub activity_day: String,
    pub first_seen_at_ms: i64,
    pub last_seen_at_ms: i64,
    pub request_count: i64,
}

#[derive(Debug, Clone, Default)]
pub struct UserListFilter {
    pub query: Option<String>,
    pub release_version: Option<String>,
    pub os_platform: Option<String>,
    pub has_thread: Option<bool>,
    pub developer_unlocked: Option<bool>,
    pub active_since_ms: Option<i64>,
    pub before_last_seen_ms: Option<i64>,
    pub before_device_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, FromRow)]
pub struct UserVersionHistoryEntry {
    pub id: i64,
    pub device_id: String,
    pub release_version: Option<String>,
    pub build_version: Option<String>,
    pub os_platform: Option<String>,
    pub os_version: Option<String>,
    pub user_locale: Option<String>,
    pub seen_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, FromRow)]
pub struct UserDailyActivity {
    pub device_id: String,
    pub activity_day: String,
    pub release_version: Option<String>,
    pub build_version: Option<String>,
    pub os_platform: Option<String>,
    pub os_version: Option<String>,
    pub first_seen_at_ms: i64,
    pub last_seen_at_ms: i64,
    pub request_count: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct VersionBreakdownRow {
    pub release_version: String,
    pub os_platform: Option<String>,
    pub user_count: i64,
    pub share: f64,
}

#[derive(Debug, Clone, Serialize)]
pub struct AnalyticsOverview {
    pub total_users: i64,
    pub users_with_threads: i64,
    pub developer_unlocked_users: i64,
    pub dau: i64,
    pub wau: i64,
    pub mau: i64,
    pub new_users_today: i64,
    pub new_users_7d: i64,
    pub new_users_30d: i64,
    pub crashes_24h: i64,
    pub crashes_7d: i64,
    pub diagnostic_uploads_7d: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct DailyActiveUsersRow {
    pub day: String,
    pub active_users: i64,
    pub total_requests: i64,
    pub new_users: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct CohortRetentionRow {
    pub cohort_day: String,
    pub cohort_size: i64,
    pub d1_retained: i64,
    pub d7_retained: i64,
    pub d14_retained: i64,
    pub d30_retained: i64,
    pub d1_rate: f64,
    pub d7_rate: f64,
    pub d14_rate: f64,
    pub d30_rate: f64,
}

#[derive(Debug, Clone)]
pub struct NewAnalyticsEvent {
    pub device_id: String,
    pub event_name: String,
    pub event_day: String,
    pub occurred_at_ms: i64,
    pub release_version: Option<String>,
    pub build_version: Option<String>,
    pub os_platform: Option<String>,
    pub os_version: Option<String>,
    pub properties_json: Option<String>,
}

#[derive(Debug, Clone, Serialize, FromRow)]
pub struct AnalyticsEventRow {
    pub id: i64,
    pub device_id: String,
    pub event_name: String,
    pub event_day: String,
    pub occurred_at_ms: i64,
    pub release_version: Option<String>,
    pub build_version: Option<String>,
    pub os_platform: Option<String>,
    pub os_version: Option<String>,
    pub properties_json: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct AnalyticsEventFilter {
    pub event_name: Option<String>,
    pub device_id: Option<String>,
    pub release_version: Option<String>,
    pub os_platform: Option<String>,
    pub since_day: Option<String>,
    pub until_day: Option<String>,
}

#[derive(Debug, Clone, Serialize, FromRow)]
pub struct AnalyticsEventSummary {
    pub event_name: String,
    pub event_day: String,
    pub count: i64,
    pub unique_devices: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, FromRow)]
pub struct DiagnosticUpload {
    pub id: String,
    pub device_id: String,
    #[serde(serialize_with = "i64_to_string_optional")]
    pub thread_id: Option<i64>,
    pub received_at_ms: i64,
    pub release_version: Option<String>,
    pub build_version: Option<String>,
    pub os_platform: Option<String>,
    pub os_version: Option<String>,
    pub user_locale: Option<String>,
    pub payload_count: i64,
    pub log_count: i64,
    pub debug_error_count: i64,
    pub device_count: i64,
    pub diagnostics_path: Option<String>,
    pub debug_errors_json: Option<String>,
    pub faulting_backtraces_json: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct DiagnosticUploadFilter {
    pub device_id: Option<String>,
    pub release_version: Option<String>,
    pub since_ms: Option<i64>,
}

#[derive(Debug, Clone)]
pub struct NewDiagnosticLog {
    pub upload_id: String,
    pub device_id: String,
    pub logged_at: Option<String>,
    pub logged_at_ms: Option<i64>,
    pub level: Option<String>,
    pub category: Option<String>,
    pub source: Option<String>,
    pub message: String,
    pub release_version: Option<String>,
    pub os_version: Option<String>,
    pub automated: bool,
}

#[derive(Debug, Clone, Serialize, FromRow)]
pub struct DiagnosticLog {
    pub id: i64,
    pub upload_id: String,
    pub device_id: String,
    pub logged_at: Option<String>,
    pub logged_at_ms: Option<i64>,
    pub level: Option<String>,
    pub category: Option<String>,
    pub source: Option<String>,
    pub message: String,
    pub release_version: Option<String>,
    pub os_version: Option<String>,
    pub automated: bool,
}

#[derive(Debug, Clone, Default)]
pub struct DiagnosticLogFilter {
    pub q: Option<String>,
    pub device_id: Option<String>,
    pub upload_id: Option<String>,
    pub level: Option<String>,
    pub category: Option<String>,
    pub source: Option<String>,
    pub release_version: Option<String>,
    pub since_ms: Option<i64>,
    pub until_ms: Option<i64>,
    pub automated: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize, FromRow)]
pub struct CrashReport {
    pub id: String,
    pub upload_id: Option<String>,
    pub device_id: String,
    #[serde(serialize_with = "i64_to_string_optional")]
    pub thread_id: Option<i64>,
    #[serde(serialize_with = "i64_to_string_optional")]
    pub discord_message_id: Option<i64>,
    pub received_at_ms: i64,
    pub symbolicated_at_ms: i64,
    pub app_version: Option<String>,
    pub app_build_version: Option<String>,
    pub installed_version: Option<String>,
    pub device_type: Option<String>,
    pub os_version: Option<String>,
    pub exception_type: Option<i64>,
    pub signal: Option<i64>,
    pub termination_code: Option<String>,
    pub matched_rule_id: Option<String>,
    pub fix_status: Option<String>,
    pub has_crashes: bool,
    pub has_hangs: bool,
    pub report_path: String,
    pub report_bytes: i64,
    pub summary: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct CrashReportFilter {
    pub device_id: Option<String>,
    pub thread_id: Option<i64>,
    pub app_version: Option<String>,
    pub installed_version: Option<String>,
    pub matched_rule_id: Option<String>,
    pub has_crashes: Option<bool>,
    pub since_ms: Option<i64>,
}

#[derive(Debug, Clone, Serialize, FromRow)]
pub struct CrashSignatureSummary {
    pub matched_rule_id: Option<String>,
    pub exception_type: Option<i64>,
    pub signal: Option<i64>,
    pub termination_code: Option<String>,
    pub app_version: Option<String>,
    pub crash_count: i64,
    pub affected_devices: i64,
    pub latest_received_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, FromRow)]
pub struct CachedMessage {
    pub id: i64,
    pub thread_id: i64,
    pub device_id: String,
    pub author_id: i64,
    pub message_type: i64,
    pub content: String,
    pub nonce: Option<String>,
    pub ai_message: bool,
    pub human_support_message: bool,
    pub is_hidden: bool,
    pub attachments_json: String,
    pub created_at_ms: i64,
}

impl CachedMessage {
    pub fn from_discord_message(
        device_id: &str,
        thread_id: i64,
        msg: &DiscordMessage,
        ai_bot_id: Option<i64>,
        human_support_user_id: Option<i64>,
    ) -> Self {
        let translated_support = msg.is_translated_support_message();
        let ai_message = !translated_support && Some(msg.author.id) == ai_bot_id;
        let human_support_message =
            translated_support || Some(msg.author.id) == human_support_user_id;
        let attachments_json =
            serde_json::to_string(&msg.attachments).unwrap_or_else(|_| "[]".to_string());
        Self {
            id: msg.id,
            thread_id,
            device_id: device_id.to_string(),
            author_id: msg.author.id,
            message_type: i64::from(msg.message_type),
            content: msg.content.clone(),
            nonce: msg.nonce.clone(),
            ai_message,
            human_support_message,
            is_hidden: msg.is_hidden(),
            attachments_json,
            created_at_ms: snowflake_ms(msg.id),
        }
    }

    pub fn attachments(&self) -> Vec<MessageAttachment> {
        serde_json::from_str(&self.attachments_json).unwrap_or_default()
    }

    pub fn to_discord_message(&self) -> DiscordMessage {
        DiscordMessage {
            id: self.id,
            nonce: self.nonce.clone(),
            content: self.content.clone(),
            author: DiscordAuthor { id: self.author_id },
            message_type: self.message_type as u8,
            attachments: self.attachments(),
            timestamp: None,
        }
    }
}

#[derive(Debug, FromRow)]
struct ExistingVersionFields {
    release_version: Option<String>,
    build_version: Option<String>,
    os_platform: Option<String>,
    os_version: Option<String>,
    user_locale: Option<String>,
}

fn has_version_fields(info: &DeviceInfo) -> bool {
    info.release_version.is_some()
        || info.build_version.is_some()
        || info.os_platform.is_some()
        || info.os_version.is_some()
        || info.user_locale.is_some()
}

fn version_fields_changed(prev: Option<&ExistingVersionFields>, next: &DeviceInfo) -> bool {
    let Some(prev) = prev else {
        return has_version_fields(next);
    };
    let field_changed = |new_val: &Option<String>, old_val: &Option<String>| {
        new_val.is_some() && new_val != old_val
    };
    field_changed(&next.release_version, &prev.release_version)
        || field_changed(&next.build_version, &prev.build_version)
        || field_changed(&next.os_platform, &prev.os_platform)
        || field_changed(&next.os_version, &prev.os_version)
        || field_changed(&next.user_locale, &prev.user_locale)
}

async fn apply_user_activity_in_tx(
    tx: &mut sqlx::Transaction<'_, Sqlite>,
    item: &UserActivityBatchItem,
) -> Result<(), anyhow::Error> {
    let existing: Option<ExistingVersionFields> = sqlx::query_as(
        "SELECT release_version, build_version, os_platform, os_version, user_locale
         FROM users WHERE device_id = ?",
    )
    .bind(&item.device_id)
    .fetch_optional(&mut **tx)
    .await
    .context("Error loading existing user version fields")?;

    let info_json = item.device_info.as_ref().map(|info| Json(info.clone()));
    let release_version = item
        .device_info
        .as_ref()
        .and_then(|i| i.release_version.as_deref());
    let build_version = item
        .device_info
        .as_ref()
        .and_then(|i| i.build_version.as_deref());
    let os_platform = item
        .device_info
        .as_ref()
        .and_then(|i| i.os_platform.as_deref());
    let os_version = item
        .device_info
        .as_ref()
        .and_then(|i| i.os_version.as_deref());
    let user_locale = item
        .device_info
        .as_ref()
        .and_then(|i| i.user_locale.as_deref());

    sqlx::query(
        r#"
        INSERT INTO users (
            device_id, device_info_json,
            first_seen_at_ms, last_seen_at_ms,
            release_version, build_version, os_platform, os_version, user_locale
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(device_id) DO UPDATE SET
            device_info_json = COALESCE(excluded.device_info_json, users.device_info_json),
            first_seen_at_ms = CASE
                WHEN users.first_seen_at_ms = 0 THEN excluded.first_seen_at_ms
                WHEN excluded.first_seen_at_ms > 0 AND excluded.first_seen_at_ms < users.first_seen_at_ms THEN excluded.first_seen_at_ms
                ELSE users.first_seen_at_ms
            END,
            last_seen_at_ms = MAX(users.last_seen_at_ms, excluded.last_seen_at_ms),
            release_version = COALESCE(excluded.release_version, users.release_version),
            build_version = COALESCE(excluded.build_version, users.build_version),
            os_platform = COALESCE(excluded.os_platform, users.os_platform),
            os_version = COALESCE(excluded.os_version, users.os_version),
            user_locale = COALESCE(excluded.user_locale, users.user_locale)
        "#,
    )
    .bind(&item.device_id)
    .bind(&info_json)
    .bind(item.first_seen_at_ms)
    .bind(item.last_seen_at_ms)
    .bind(release_version)
    .bind(build_version)
    .bind(os_platform)
    .bind(os_version)
    .bind(user_locale)
    .execute(&mut **tx)
    .await
    .context("Error upserting user activity")?;

    if let Some(info) = item.device_info.as_ref()
        && version_fields_changed(existing.as_ref(), info)
    {
        sqlx::query(
            r#"
            INSERT INTO user_version_history (
                device_id, release_version, build_version,
                os_platform, os_version, user_locale, seen_at_ms
            )
            VALUES (?, ?, ?, ?, ?, ?, ?)
            "#,
        )
        .bind(&item.device_id)
        .bind(
            release_version
                .or_else(|| existing.as_ref().and_then(|e| e.release_version.as_deref())),
        )
        .bind(build_version.or_else(|| existing.as_ref().and_then(|e| e.build_version.as_deref())))
        .bind(os_platform.or_else(|| existing.as_ref().and_then(|e| e.os_platform.as_deref())))
        .bind(os_version.or_else(|| existing.as_ref().and_then(|e| e.os_version.as_deref())))
        .bind(user_locale.or_else(|| existing.as_ref().and_then(|e| e.user_locale.as_deref())))
        .bind(item.last_seen_at_ms)
        .execute(&mut **tx)
        .await
        .context("Error recording user version history")?;
    }

    let eff_release =
        release_version.or_else(|| existing.as_ref().and_then(|e| e.release_version.as_deref()));
    let eff_build =
        build_version.or_else(|| existing.as_ref().and_then(|e| e.build_version.as_deref()));
    let eff_platform =
        os_platform.or_else(|| existing.as_ref().and_then(|e| e.os_platform.as_deref()));
    let eff_os = os_version.or_else(|| existing.as_ref().and_then(|e| e.os_version.as_deref()));

    sqlx::query(
        r#"
        INSERT INTO user_daily_activity (
            device_id, activity_day,
            release_version, build_version, os_platform, os_version,
            first_seen_at_ms, last_seen_at_ms, request_count
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(device_id, activity_day) DO UPDATE SET
            release_version = COALESCE(excluded.release_version, user_daily_activity.release_version),
            build_version = COALESCE(excluded.build_version, user_daily_activity.build_version),
            os_platform = COALESCE(excluded.os_platform, user_daily_activity.os_platform),
            os_version = COALESCE(excluded.os_version, user_daily_activity.os_version),
            first_seen_at_ms = MIN(user_daily_activity.first_seen_at_ms, excluded.first_seen_at_ms),
            last_seen_at_ms = MAX(user_daily_activity.last_seen_at_ms, excluded.last_seen_at_ms),
            request_count = user_daily_activity.request_count + excluded.request_count
        "#,
    )
    .bind(&item.device_id)
    .bind(&item.activity_day)
    .bind(eff_release)
    .bind(eff_build)
    .bind(eff_platform)
    .bind(eff_os)
    .bind(item.first_seen_at_ms)
    .bind(item.last_seen_at_ms)
    .bind(item.request_count)
    .execute(&mut **tx)
    .await
    .context("Error upserting user_daily_activity")?;

    Ok(())
}

/// Converts a user search string into a safe FTS5 MATCH expression.
///
/// Quotes each token so punctuation such as hyphens, colons, and slashes does
/// not trigger FTS5 syntax errors, while preserving quoted phrases, boolean
/// operators (`AND`, `OR`, `NOT`), and trailing `*` prefix wildcards.
pub fn format_fts5_query(raw: &str) -> Option<String> {
    let mut parts: Vec<String> = Vec::new();
    let chars: Vec<char> = raw.chars().collect();
    let mut i = 0;

    while i < chars.len() {
        while i < chars.len() && chars[i].is_whitespace() {
            i += 1;
        }
        if i >= chars.len() {
            break;
        }
        if chars[i] == '"' {
            i += 1;
            let mut phrase = String::new();
            while i < chars.len() && chars[i] != '"' {
                phrase.push(chars[i]);
                i += 1;
            }
            if i < chars.len() && chars[i] == '"' {
                i += 1;
            }
            let trimmed = phrase.trim();
            if !trimmed.is_empty() {
                parts.push(format!("\"{}\"", trimmed.replace('"', "\"\"")));
            }
        } else {
            let mut token = String::new();
            while i < chars.len() && !chars[i].is_whitespace() {
                token.push(chars[i]);
                i += 1;
            }
            if matches!(token.as_str(), "AND" | "OR" | "NOT") && !parts.is_empty() {
                parts.push(token);
                continue;
            }
            let has_prefix = token.ends_with('*') && token.len() > 1;
            let core = if has_prefix {
                &token[..token.len() - 1]
            } else {
                token.as_str()
            };
            let cleaned = core.replace('"', "");
            if !cleaned.is_empty() {
                if has_prefix {
                    parts.push(format!("\"{cleaned}\"*"));
                } else {
                    parts.push(format!("\"{cleaned}\""));
                }
            }
        }
    }

    while matches!(parts.last().map(String::as_str), Some("AND" | "OR" | "NOT")) {
        parts.pop();
    }

    if parts.is_empty() {
        None
    } else {
        Some(parts.join(" "))
    }
}

impl DatabaseClient {
    // -----------------------------------------------------------------------
    // User lifecycle, activity, and metadata
    // -----------------------------------------------------------------------

    pub async fn upsert_user_activity(
        &self,
        device_id: &str,
        device_info: Option<&DeviceInfo>,
        activity_day: &str,
        first_seen_at_ms: i64,
        last_seen_at_ms: i64,
        request_count: i64,
    ) -> Result<(), anyhow::Error> {
        let item = UserActivityBatchItem {
            device_id: device_id.to_string(),
            device_info: device_info.cloned(),
            activity_day: activity_day.to_string(),
            first_seen_at_ms,
            last_seen_at_ms,
            request_count,
        };
        self.upsert_user_activity_batch(&[item]).await
    }

    pub async fn upsert_user_activity_batch(
        &self,
        items: &[UserActivityBatchItem],
    ) -> Result<(), anyhow::Error> {
        if items.is_empty() {
            return Ok(());
        }
        let mut tx = self.writer_pool.begin().await?;
        for item in items {
            apply_user_activity_in_tx(&mut tx, item).await?;
        }
        tx.commit().await?;
        Ok(())
    }

    pub async fn ensure_user_row(
        &self,
        device_id: &str,
        seed: &UserUpdate,
        now_ms: i64,
    ) -> Result<User, anyhow::Error> {
        let mut tx = self.writer_pool.begin().await?;

        let existing: Option<ExistingVersionFields> = sqlx::query_as(
            "SELECT release_version, build_version, os_platform, os_version, user_locale
             FROM users WHERE device_id = ?",
        )
        .bind(device_id)
        .fetch_optional(&mut *tx)
        .await
        .context("Error checking existing user")?;

        let info_json = seed.device_info.as_ref().map(|info| Json(info.clone()));
        let release_version = seed
            .device_info
            .as_ref()
            .and_then(|i| i.release_version.as_deref());
        let build_version = seed
            .device_info
            .as_ref()
            .and_then(|i| i.build_version.as_deref());
        let os_platform = seed
            .device_info
            .as_ref()
            .and_then(|i| i.os_platform.as_deref());
        let os_version = seed
            .device_info
            .as_ref()
            .and_then(|i| i.os_version.as_deref());
        let user_locale = seed
            .device_info
            .as_ref()
            .and_then(|i| i.user_locale.as_deref());

        let user: User = sqlx::query_as(concat!(
            "INSERT INTO users (
                device_id, thread_id, apns_token, device_info_json,
                first_seen_at_ms, last_seen_at_ms,
                release_version, build_version, os_platform, os_version, user_locale
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(device_id) DO UPDATE SET
                thread_id = COALESCE(users.thread_id, excluded.thread_id),
                apns_token = COALESCE(excluded.apns_token, users.apns_token),
                device_info_json = COALESCE(excluded.device_info_json, users.device_info_json),
                first_seen_at_ms = CASE
                    WHEN users.first_seen_at_ms = 0 THEN excluded.first_seen_at_ms
                    ELSE users.first_seen_at_ms
                END,
                last_seen_at_ms = MAX(users.last_seen_at_ms, excluded.last_seen_at_ms),
                release_version = COALESCE(excluded.release_version, users.release_version),
                build_version = COALESCE(excluded.build_version, users.build_version),
                os_platform = COALESCE(excluded.os_platform, users.os_platform),
                os_version = COALESCE(excluded.os_version, users.os_version),
                user_locale = COALESCE(excluded.user_locale, users.user_locale)
            RETURNING ",
            user_select_cols!()
        ))
        .bind(device_id)
        .bind(seed.thread_id)
        .bind(&seed.apns_token)
        .bind(&info_json)
        .bind(now_ms)
        .bind(now_ms)
        .bind(release_version)
        .bind(build_version)
        .bind(os_platform)
        .bind(os_version)
        .bind(user_locale)
        .fetch_one(&mut *tx)
        .await
        .context("Error ensuring user row")?;

        if let Some(info) = seed.device_info.as_ref()
            && version_fields_changed(existing.as_ref(), info)
        {
            sqlx::query(
                r#"
                INSERT INTO user_version_history (
                    device_id, release_version, build_version,
                    os_platform, os_version, user_locale, seen_at_ms
                )
                VALUES (?, ?, ?, ?, ?, ?, ?)
                "#,
            )
            .bind(device_id)
            .bind(user.release_version.as_deref())
            .bind(user.build_version.as_deref())
            .bind(user.os_platform.as_deref())
            .bind(user.os_version.as_deref())
            .bind(user.user_locale.as_deref())
            .bind(now_ms)
            .execute(&mut *tx)
            .await
            .context("Error recording user version history")?;
        }

        tx.commit().await?;
        Ok(user)
    }

    pub async fn attach_user_thread(
        &self,
        device_id: &str,
        thread_id: i64,
    ) -> Result<User, anyhow::Error> {
        sqlx::query_as(concat!(
            "UPDATE users SET thread_id = ? WHERE device_id = ? RETURNING ",
            user_select_cols!()
        ))
        .bind(thread_id)
        .bind(device_id)
        .fetch_one(&self.writer_pool)
        .await
        .context("Error attaching Discord thread to user")
    }

    pub async fn set_user_ai_disabled(
        &self,
        device_id: &str,
        ai_disabled: bool,
    ) -> Result<Option<User>, anyhow::Error> {
        sqlx::query_as(concat!(
            "UPDATE users SET ai_disabled = ? WHERE device_id = ? RETURNING ",
            user_select_cols!()
        ))
        .bind(ai_disabled)
        .bind(device_id)
        .fetch_optional(&self.writer_pool)
        .await
        .context("Error updating user ai_disabled flag")
    }

    pub async fn set_user_log_collection_enabled(
        &self,
        device_id: &str,
        enabled: bool,
    ) -> Result<Option<User>, anyhow::Error> {
        sqlx::query_as(concat!(
            "UPDATE users SET log_collection_enabled = ? WHERE device_id = ? RETURNING ",
            user_select_cols!()
        ))
        .bind(enabled)
        .bind(device_id)
        .fetch_optional(&self.writer_pool)
        .await
        .context("Error updating user log_collection_enabled flag")
    }

    pub async fn set_user_developer_unlocked(
        &self,
        device_id: &str,
        unlocked: bool,
        unlocked_by: Option<&str>,
        now_ms: i64,
    ) -> Result<Option<User>, anyhow::Error> {
        let unlocked_at_ms = unlocked.then_some(now_ms);
        let unlocked_by = unlocked.then_some(unlocked_by).flatten();
        sqlx::query_as(concat!(
            "UPDATE users
             SET developer_unlocked = ?,
                 unlocked_at_ms = ?,
                 unlocked_by = ?
             WHERE device_id = ?
             RETURNING ",
            user_select_cols!()
        ))
        .bind(unlocked)
        .bind(unlocked_at_ms)
        .bind(unlocked_by)
        .bind(device_id)
        .fetch_optional(&self.writer_pool)
        .await
        .context("Error updating user developer_unlocked flag")
    }

    pub async fn set_thread_developer_unlocked(
        &self,
        thread_id: i64,
        unlocked: bool,
        unlocked_by: Option<&str>,
        now_ms: i64,
    ) -> Result<Option<User>, anyhow::Error> {
        let unlocked_at_ms = unlocked.then_some(now_ms);
        let unlocked_by = unlocked.then_some(unlocked_by).flatten();
        sqlx::query_as(concat!(
            "UPDATE users
             SET developer_unlocked = ?,
                 unlocked_at_ms = ?,
                 unlocked_by = ?
             WHERE thread_id = ?
             RETURNING ",
            user_select_cols!()
        ))
        .bind(unlocked)
        .bind(unlocked_at_ms)
        .bind(unlocked_by)
        .bind(thread_id)
        .fetch_optional(&self.writer_pool)
        .await
        .context("Error updating thread developer_unlocked flag")
    }

    pub async fn mark_user_messages_synced(
        &self,
        device_id: &str,
        synced_at_ms: i64,
    ) -> Result<(), anyhow::Error> {
        sqlx::query("UPDATE users SET messages_synced_at_ms = ? WHERE device_id = ?")
            .bind(synced_at_ms)
            .bind(device_id)
            .execute(&self.writer_pool)
            .await
            .context("Error marking user messages synced")?;
        Ok(())
    }

    pub async fn mark_user_history_exhausted(
        &self,
        device_id: &str,
        exhausted: bool,
    ) -> Result<(), anyhow::Error> {
        sqlx::query("UPDATE users SET history_exhausted = ? WHERE device_id = ?")
            .bind(exhausted)
            .bind(device_id)
            .execute(&self.writer_pool)
            .await
            .context("Error updating user history_exhausted flag")?;
        Ok(())
    }

    pub async fn list_users(
        &self,
        filter: &UserListFilter,
        limit: i64,
    ) -> Result<Vec<User>, anyhow::Error> {
        let mut qb = QueryBuilder::<Sqlite>::new(concat!(
            "SELECT ",
            user_select_cols!(),
            " FROM users WHERE 1=1"
        ));

        if let Some(q) = filter.query.as_deref().filter(|s| !s.trim().is_empty()) {
            let pattern = format!("%{}%", q.trim());
            qb.push(" AND (device_id LIKE ");
            qb.push_bind(pattern.clone());
            qb.push(" OR release_version LIKE ");
            qb.push_bind(pattern.clone());
            qb.push(" OR os_version LIKE ");
            qb.push_bind(pattern);
            qb.push(")");
        }
        if let Some(ver) = filter.release_version.as_deref() {
            qb.push(" AND release_version = ").push_bind(ver);
        }
        if let Some(platform) = filter.os_platform.as_deref() {
            qb.push(" AND os_platform = ").push_bind(platform);
        }
        if let Some(has_thread) = filter.has_thread {
            if has_thread {
                qb.push(" AND thread_id IS NOT NULL");
            } else {
                qb.push(" AND thread_id IS NULL");
            }
        }
        if let Some(unlocked) = filter.developer_unlocked {
            qb.push(" AND developer_unlocked = ").push_bind(unlocked);
        }
        if let Some(since_ms) = filter.active_since_ms {
            qb.push(" AND last_seen_at_ms >= ").push_bind(since_ms);
        }
        if let Some(before_ms) = filter.before_last_seen_ms {
            if let Some(before_id) = filter.before_device_id.as_deref() {
                qb.push(" AND (last_seen_at_ms < ");
                qb.push_bind(before_ms);
                qb.push(" OR (last_seen_at_ms = ");
                qb.push_bind(before_ms);
                qb.push(" AND device_id < ");
                qb.push_bind(before_id);
                qb.push("))");
            } else {
                qb.push(" AND last_seen_at_ms < ").push_bind(before_ms);
            }
        }

        qb.push(" ORDER BY last_seen_at_ms DESC, device_id DESC LIMIT ")
            .push_bind(limit.clamp(1, 500));

        qb.build_query_as::<User>()
            .fetch_all(&self.reader_pool)
            .await
            .context("Error listing users")
    }

    pub async fn get_user_version_history(
        &self,
        device_id: &str,
        limit: i64,
    ) -> Result<Vec<UserVersionHistoryEntry>, anyhow::Error> {
        sqlx::query_as(
            r#"
            SELECT id, device_id, release_version, build_version,
                   os_platform, os_version, user_locale, seen_at_ms
            FROM user_version_history
            WHERE device_id = ?
            ORDER BY seen_at_ms DESC, id DESC
            LIMIT ?
            "#,
        )
        .bind(device_id)
        .bind(limit.clamp(1, 500))
        .fetch_all(&self.reader_pool)
        .await
        .context("Error fetching user version history")
    }

    pub async fn get_user_recent_activity(
        &self,
        device_id: &str,
        days: i64,
    ) -> Result<Vec<UserDailyActivity>, anyhow::Error> {
        sqlx::query_as(
            r#"
            SELECT device_id, activity_day, release_version, build_version,
                   os_platform, os_version, first_seen_at_ms, last_seen_at_ms, request_count
            FROM user_daily_activity
            WHERE device_id = ?
            ORDER BY activity_day DESC
            LIMIT ?
            "#,
        )
        .bind(device_id)
        .bind(days.clamp(1, 365))
        .fetch_all(&self.reader_pool)
        .await
        .context("Error fetching user recent activity")
    }

    pub async fn get_user_message_count(&self, device_id: &str) -> Result<i64, anyhow::Error> {
        let count: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM messages_cache WHERE device_id = ? AND is_hidden = 0",
        )
        .bind(device_id)
        .fetch_one(&self.reader_pool)
        .await
        .context("Error counting user messages")?;
        Ok(count)
    }

    pub async fn get_user_crash_count_since(
        &self,
        device_id: &str,
        since_ms: i64,
    ) -> Result<i64, anyhow::Error> {
        let count: i64 = sqlx::query_scalar(
            r#"
            SELECT COUNT(*)
            FROM crash_records
            WHERE (device_id = ?1 OR user_id = ?1)
              AND dev_build = 0
              AND received_at_ms >= ?2
            "#,
        )
        .bind(device_id)
        .bind(since_ms)
        .fetch_one(&self.reader_pool)
        .await
        .context("Error counting user crashes")?;
        Ok(count)
    }

    // -----------------------------------------------------------------------
    // Analytics
    // -----------------------------------------------------------------------

    pub async fn get_version_breakdown(
        &self,
        active_within_days: Option<i64>,
        now_ms: i64,
    ) -> Result<Vec<VersionBreakdownRow>, anyhow::Error> {
        #[derive(FromRow)]
        struct RawRow {
            release_version: String,
            os_platform: Option<String>,
            user_count: i64,
        }

        let cutoff_ms = active_within_days.map(|days| now_ms - days * 24 * 60 * 60 * 1000);
        let rows: Vec<RawRow> = sqlx::query_as(
            r#"
            SELECT
                COALESCE(release_version, 'unknown') AS release_version,
                os_platform,
                COUNT(*) AS user_count
            FROM users
            WHERE (?1 IS NULL OR last_seen_at_ms >= ?1)
            GROUP BY 1, 2
            ORDER BY user_count DESC, release_version DESC
            "#,
        )
        .bind(cutoff_ms)
        .fetch_all(&self.reader_pool)
        .await
        .context("Error querying version breakdown")?;

        let total: i64 = rows.iter().map(|r| r.user_count).sum();
        Ok(rows
            .into_iter()
            .map(|r| VersionBreakdownRow {
                release_version: r.release_version,
                os_platform: r.os_platform,
                user_count: r.user_count,
                share: if total > 0 {
                    r.user_count as f64 / total as f64
                } else {
                    0.0
                },
            })
            .collect())
    }

    pub async fn get_analytics_overview(
        &self,
        now_ms: i64,
    ) -> Result<AnalyticsOverview, anyhow::Error> {
        let today_str = utc_day_string(now_ms);
        let today = NaiveDate::parse_from_str(&today_str, "%Y-%m-%d")
            .unwrap_or_else(|_| NaiveDate::from_ymd_opt(1970, 1, 1).expect("epoch"));
        let wau_since = (today - ChronoDuration::days(6))
            .format("%Y-%m-%d")
            .to_string();
        let mau_since = (today - ChronoDuration::days(29))
            .format("%Y-%m-%d")
            .to_string();
        let start_of_today_ms = today
            .and_hms_opt(0, 0, 0)
            .expect("midnight")
            .and_utc()
            .timestamp_millis();
        let since_24h_ms = (now_ms - 24 * 60 * 60 * 1000).max(1);
        let since_7d_ms = (now_ms - 7 * 24 * 60 * 60 * 1000).max(1);
        let since_30d_ms = (now_ms - 30 * 24 * 60 * 60 * 1000).max(1);

        #[derive(FromRow)]
        struct UserCounts {
            total_users: i64,
            users_with_threads: i64,
            developer_unlocked_users: i64,
            new_users_today: i64,
            new_users_7d: i64,
            new_users_30d: i64,
        }

        let users: UserCounts = sqlx::query_as(
            r#"
            SELECT
                COUNT(*) AS total_users,
                COALESCE(SUM(CASE WHEN thread_id IS NOT NULL THEN 1 ELSE 0 END), 0) AS users_with_threads,
                COALESCE(SUM(CASE WHEN developer_unlocked != 0 THEN 1 ELSE 0 END), 0) AS developer_unlocked_users,
                COALESCE(SUM(CASE WHEN first_seen_at_ms >= ?1 THEN 1 ELSE 0 END), 0) AS new_users_today,
                COALESCE(SUM(CASE WHEN first_seen_at_ms >= ?2 THEN 1 ELSE 0 END), 0) AS new_users_7d,
                COALESCE(SUM(CASE WHEN first_seen_at_ms >= ?3 THEN 1 ELSE 0 END), 0) AS new_users_30d
            FROM users
            "#,
        )
        .bind(start_of_today_ms.max(1))
        .bind(since_7d_ms)
        .bind(since_30d_ms)
        .fetch_one(&self.reader_pool)
        .await
        .context("Error querying user overview counts")?;

        let dau: i64 = sqlx::query_scalar(
            "SELECT COUNT(DISTINCT device_id) FROM user_daily_activity WHERE activity_day = ?",
        )
        .bind(&today_str)
        .fetch_one(&self.reader_pool)
        .await
        .context("Error querying DAU")?;

        let wau: i64 = sqlx::query_scalar(
            "SELECT COUNT(DISTINCT device_id) FROM user_daily_activity WHERE activity_day >= ? AND activity_day <= ?",
        )
        .bind(&wau_since)
        .bind(&today_str)
        .fetch_one(&self.reader_pool)
        .await
        .context("Error querying WAU")?;

        let mau: i64 = sqlx::query_scalar(
            "SELECT COUNT(DISTINCT device_id) FROM user_daily_activity WHERE activity_day >= ? AND activity_day <= ?",
        )
        .bind(&mau_since)
        .bind(&today_str)
        .fetch_one(&self.reader_pool)
        .await
        .context("Error querying MAU")?;

        let crashes_24h: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM crash_records WHERE dev_build = 0 AND received_at_ms >= ?",
        )
        .bind(since_24h_ms)
        .fetch_one(&self.reader_pool)
        .await
        .context("Error querying 24h crash count")?;

        let crashes_7d: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM crash_records WHERE dev_build = 0 AND received_at_ms >= ?",
        )
        .bind(since_7d_ms)
        .fetch_one(&self.reader_pool)
        .await
        .context("Error querying 7d crash count")?;

        let diagnostic_uploads_7d: i64 =
            sqlx::query_scalar("SELECT COUNT(*) FROM diagnostic_uploads WHERE received_at_ms >= ?")
                .bind(since_7d_ms)
                .fetch_one(&self.reader_pool)
                .await
                .context("Error querying 7d diagnostic upload count")?;

        Ok(AnalyticsOverview {
            total_users: users.total_users,
            users_with_threads: users.users_with_threads,
            developer_unlocked_users: users.developer_unlocked_users,
            dau,
            wau,
            mau,
            new_users_today: users.new_users_today,
            new_users_7d: users.new_users_7d,
            new_users_30d: users.new_users_30d,
            crashes_24h,
            crashes_7d,
            diagnostic_uploads_7d,
        })
    }

    pub async fn get_daily_active_users(
        &self,
        since_day: &str,
        until_day: Option<&str>,
        release_version: Option<&str>,
        os_platform: Option<&str>,
    ) -> Result<Vec<DailyActiveUsersRow>, anyhow::Error> {
        #[derive(FromRow)]
        struct ActivityRow {
            day: String,
            active_users: i64,
            total_requests: i64,
        }

        let mut qb = QueryBuilder::<Sqlite>::new(
            "SELECT activity_day AS day, COUNT(DISTINCT device_id) AS active_users, COALESCE(SUM(request_count), 0) AS total_requests FROM user_daily_activity WHERE activity_day >= ",
        );
        qb.push_bind(since_day);
        if let Some(until) = until_day {
            qb.push(" AND activity_day <= ").push_bind(until);
        }
        if let Some(ver) = release_version {
            qb.push(" AND release_version = ").push_bind(ver);
        }
        if let Some(platform) = os_platform {
            qb.push(" AND os_platform = ").push_bind(platform);
        }
        qb.push(" GROUP BY activity_day ORDER BY activity_day ASC");

        let activity_rows: Vec<ActivityRow> = qb
            .build_query_as()
            .fetch_all(&self.reader_pool)
            .await
            .context("Error querying daily active users")?;

        #[derive(FromRow)]
        struct NewUserDayRow {
            day: String,
            new_users: i64,
        }

        let mut new_qb = QueryBuilder::<Sqlite>::new(
            "SELECT date(first_seen_at_ms / 1000, 'unixepoch') AS day, COUNT(*) AS new_users FROM users WHERE first_seen_at_ms > 0 AND date(first_seen_at_ms / 1000, 'unixepoch') >= ",
        );
        new_qb.push_bind(since_day);
        if let Some(until) = until_day {
            new_qb
                .push(" AND date(first_seen_at_ms / 1000, 'unixepoch') <= ")
                .push_bind(until);
        }
        if let Some(ver) = release_version {
            new_qb.push(" AND release_version = ").push_bind(ver);
        }
        if let Some(platform) = os_platform {
            new_qb.push(" AND os_platform = ").push_bind(platform);
        }
        new_qb.push(" GROUP BY 1 ORDER BY 1 ASC");

        let new_rows: Vec<NewUserDayRow> = new_qb
            .build_query_as()
            .fetch_all(&self.reader_pool)
            .await
            .context("Error querying daily new users")?;

        let mut merged: BTreeMap<String, DailyActiveUsersRow> = BTreeMap::new();
        for row in activity_rows {
            merged.insert(
                row.day.clone(),
                DailyActiveUsersRow {
                    day: row.day,
                    active_users: row.active_users,
                    total_requests: row.total_requests,
                    new_users: 0,
                },
            );
        }
        for row in new_rows {
            merged
                .entry(row.day.clone())
                .and_modify(|e| e.new_users = row.new_users)
                .or_insert(DailyActiveUsersRow {
                    day: row.day,
                    active_users: 0,
                    total_requests: 0,
                    new_users: row.new_users,
                });
        }

        Ok(merged.into_values().collect())
    }

    pub async fn get_cohort_retention(
        &self,
        since_day: &str,
        until_day: Option<&str>,
    ) -> Result<Vec<CohortRetentionRow>, anyhow::Error> {
        #[derive(FromRow)]
        struct RawCohort {
            cohort_day: String,
            cohort_size: i64,
            d1_retained: i64,
            d7_retained: i64,
            d14_retained: i64,
            d30_retained: i64,
        }

        let rows: Vec<RawCohort> = sqlx::query_as(
            r#"
            WITH cohorts AS (
                SELECT
                    device_id,
                    date(first_seen_at_ms / 1000, 'unixepoch') AS cohort_day
                FROM users
                WHERE first_seen_at_ms > 0
                  AND date(first_seen_at_ms / 1000, 'unixepoch') >= ?1
                  AND (?2 IS NULL OR date(first_seen_at_ms / 1000, 'unixepoch') <= ?2)
            )
            SELECT
                c.cohort_day AS cohort_day,
                COUNT(DISTINCT c.device_id) AS cohort_size,
                COUNT(DISTINCT CASE WHEN uda.activity_day = date(c.cohort_day, '+1 day') THEN c.device_id END) AS d1_retained,
                COUNT(DISTINCT CASE WHEN uda.activity_day = date(c.cohort_day, '+7 days') THEN c.device_id END) AS d7_retained,
                COUNT(DISTINCT CASE WHEN uda.activity_day = date(c.cohort_day, '+14 days') THEN c.device_id END) AS d14_retained,
                COUNT(DISTINCT CASE WHEN uda.activity_day = date(c.cohort_day, '+30 days') THEN c.device_id END) AS d30_retained
            FROM cohorts c
            LEFT JOIN user_daily_activity uda
                ON uda.device_id = c.device_id
               AND uda.activity_day IN (
                   date(c.cohort_day, '+1 day'),
                   date(c.cohort_day, '+7 days'),
                   date(c.cohort_day, '+14 days'),
                   date(c.cohort_day, '+30 days')
               )
            GROUP BY c.cohort_day
            ORDER BY c.cohort_day ASC
            "#,
        )
        .bind(since_day)
        .bind(until_day)
        .fetch_all(&self.reader_pool)
        .await
        .context("Error querying cohort retention")?;

        let rate = |retained: i64, size: i64| {
            if size > 0 {
                retained as f64 / size as f64
            } else {
                0.0
            }
        };

        Ok(rows
            .into_iter()
            .map(|r| CohortRetentionRow {
                cohort_day: r.cohort_day,
                cohort_size: r.cohort_size,
                d1_retained: r.d1_retained,
                d7_retained: r.d7_retained,
                d14_retained: r.d14_retained,
                d30_retained: r.d30_retained,
                d1_rate: rate(r.d1_retained, r.cohort_size),
                d7_rate: rate(r.d7_retained, r.cohort_size),
                d14_rate: rate(r.d14_retained, r.cohort_size),
                d30_rate: rate(r.d30_retained, r.cohort_size),
            })
            .collect())
    }

    pub async fn insert_analytics_events(
        &self,
        events: &[NewAnalyticsEvent],
    ) -> Result<u64, anyhow::Error> {
        if events.is_empty() {
            return Ok(0);
        }
        let mut tx = self.writer_pool.begin().await?;
        let mut inserted = 0u64;
        for ev in events {
            inserted += sqlx::query(
                r#"
                INSERT INTO analytics_events (
                    device_id, event_name, event_day, occurred_at_ms,
                    release_version, build_version, os_platform, os_version, properties_json
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                "#,
            )
            .bind(&ev.device_id)
            .bind(&ev.event_name)
            .bind(&ev.event_day)
            .bind(ev.occurred_at_ms)
            .bind(&ev.release_version)
            .bind(&ev.build_version)
            .bind(&ev.os_platform)
            .bind(&ev.os_version)
            .bind(&ev.properties_json)
            .execute(&mut *tx)
            .await
            .context("Error inserting analytics event")?
            .rows_affected();
        }
        tx.commit().await?;
        Ok(inserted)
    }

    pub async fn query_analytics_events(
        &self,
        filter: &AnalyticsEventFilter,
        limit: i64,
    ) -> Result<Vec<AnalyticsEventSummary>, anyhow::Error> {
        let mut qb = QueryBuilder::<Sqlite>::new(
            "SELECT event_name, event_day, COUNT(*) AS count, COUNT(DISTINCT device_id) AS unique_devices FROM analytics_events WHERE 1=1",
        );
        if let Some(name) = filter.event_name.as_deref() {
            qb.push(" AND event_name = ").push_bind(name);
        }
        if let Some(device_id) = filter.device_id.as_deref() {
            qb.push(" AND device_id = ").push_bind(device_id);
        }
        if let Some(ver) = filter.release_version.as_deref() {
            qb.push(" AND release_version = ").push_bind(ver);
        }
        if let Some(platform) = filter.os_platform.as_deref() {
            qb.push(" AND os_platform = ").push_bind(platform);
        }
        if let Some(since) = filter.since_day.as_deref() {
            qb.push(" AND event_day >= ").push_bind(since);
        }
        if let Some(until) = filter.until_day.as_deref() {
            qb.push(" AND event_day <= ").push_bind(until);
        }
        qb.push(" GROUP BY event_name, event_day ORDER BY event_day DESC, count DESC LIMIT ")
            .push_bind(limit.clamp(1, 1000));

        qb.build_query_as::<AnalyticsEventSummary>()
            .fetch_all(&self.reader_pool)
            .await
            .context("Error querying analytics events")
    }

    /// Headphones mode sessions, newest first.
    pub async fn list_audio_sessions(
        &self,
        since_day: &str,
        until_day: Option<&str>,
        os_platform: Option<&str>,
    ) -> Result<Vec<AudioSessionRow>, anyhow::Error> {
        sqlx::query_as(
            r#"
            SELECT device_id, release_version, properties_json
            FROM analytics_events
            WHERE event_name = ?1 AND event_day >= ?2
              AND (?3 IS NULL OR event_day <= ?3)
              AND (?4 IS NULL OR os_platform = ?4)
            ORDER BY id DESC
            "#,
        )
        .bind(AUDIO_SESSION_EVENT)
        .bind(since_day)
        .bind(until_day)
        .bind(os_platform)
        .fetch_all(&self.reader_pool)
        .await
        .context("Error listing audio sessions")
    }

    pub async fn get_active_users_by_version(
        &self,
        since_day: &str,
        until_day: Option<&str>,
        os_platform: Option<&str>,
    ) -> Result<HashMap<String, i64>, anyhow::Error> {
        let rows: Vec<(String, i64)> = sqlx::query_as(
            r#"
            SELECT release_version, COUNT(DISTINCT device_id)
            FROM user_daily_activity
            WHERE release_version IS NOT NULL AND activity_day >= ?1
              AND (?2 IS NULL OR activity_day <= ?2)
              AND (?3 IS NULL OR os_platform = ?3)
            GROUP BY release_version
            "#,
        )
        .bind(since_day)
        .bind(until_day)
        .bind(os_platform)
        .fetch_all(&self.reader_pool)
        .await
        .context("Error counting active users by version")?;
        Ok(rows.into_iter().collect())
    }

    pub async fn list_analytics_events(
        &self,
        filter: &AnalyticsEventFilter,
        before_id: Option<i64>,
        limit: i64,
    ) -> Result<Vec<AnalyticsEventRow>, anyhow::Error> {
        let mut qb = QueryBuilder::<Sqlite>::new(
            "SELECT id, device_id, event_name, event_day, occurred_at_ms, release_version, build_version, os_platform, os_version, properties_json FROM analytics_events WHERE 1=1",
        );
        if let Some(name) = filter.event_name.as_deref() {
            qb.push(" AND event_name = ").push_bind(name);
        }
        if let Some(device_id) = filter.device_id.as_deref() {
            qb.push(" AND device_id = ").push_bind(device_id);
        }
        if let Some(ver) = filter.release_version.as_deref() {
            qb.push(" AND release_version = ").push_bind(ver);
        }
        if let Some(platform) = filter.os_platform.as_deref() {
            qb.push(" AND os_platform = ").push_bind(platform);
        }
        if let Some(since) = filter.since_day.as_deref() {
            qb.push(" AND event_day >= ").push_bind(since);
        }
        if let Some(until) = filter.until_day.as_deref() {
            qb.push(" AND event_day <= ").push_bind(until);
        }
        if let Some(before) = before_id {
            qb.push(" AND id < ").push_bind(before);
        }
        qb.push(" ORDER BY id DESC LIMIT ")
            .push_bind(limit.clamp(1, 1000));

        qb.build_query_as::<AnalyticsEventRow>()
            .fetch_all(&self.reader_pool)
            .await
            .context("Error listing analytics events")
    }

    // -----------------------------------------------------------------------
    // Diagnostics and indexed logs
    // -----------------------------------------------------------------------

    pub async fn insert_diagnostic_upload(
        &self,
        upload: &DiagnosticUpload,
    ) -> Result<(), anyhow::Error> {
        sqlx::query(
            r#"
            INSERT INTO diagnostic_uploads (
                id, device_id, thread_id, received_at_ms,
                release_version, build_version, os_platform, os_version, user_locale,
                payload_count, log_count, debug_error_count, device_count,
                diagnostics_path, debug_errors_json, faulting_backtraces_json
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            "#,
        )
        .bind(&upload.id)
        .bind(&upload.device_id)
        .bind(upload.thread_id)
        .bind(upload.received_at_ms)
        .bind(&upload.release_version)
        .bind(&upload.build_version)
        .bind(&upload.os_platform)
        .bind(&upload.os_version)
        .bind(&upload.user_locale)
        .bind(upload.payload_count)
        .bind(upload.log_count)
        .bind(upload.debug_error_count)
        .bind(upload.device_count)
        .bind(&upload.diagnostics_path)
        .bind(&upload.debug_errors_json)
        .bind(&upload.faulting_backtraces_json)
        .execute(&self.writer_pool)
        .await
        .context("Error inserting diagnostic upload")?;
        Ok(())
    }

    pub async fn insert_diagnostic_logs(
        &self,
        logs: &[NewDiagnosticLog],
    ) -> Result<u64, anyhow::Error> {
        if logs.is_empty() {
            return Ok(0);
        }
        let mut tx = self.writer_pool.begin().await?;
        let mut inserted = 0u64;
        for log in logs {
            inserted += sqlx::query(
                r#"
                INSERT INTO diagnostic_logs (
                    upload_id, device_id, logged_at, logged_at_ms,
                    level, category, source, message, release_version, os_version,
                    automated
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                "#,
            )
            .bind(&log.upload_id)
            .bind(&log.device_id)
            .bind(&log.logged_at)
            .bind(log.logged_at_ms)
            .bind(&log.level)
            .bind(&log.category)
            .bind(&log.source)
            .bind(&log.message)
            .bind(&log.release_version)
            .bind(&log.os_version)
            .bind(log.automated)
            .execute(&mut *tx)
            .await
            .context("Error inserting diagnostic log")?
            .rows_affected();
        }
        tx.commit().await?;
        Ok(inserted)
    }

    pub async fn list_diagnostic_uploads(
        &self,
        filter: &DiagnosticUploadFilter,
        before_ms: Option<i64>,
        limit: i64,
    ) -> Result<Vec<DiagnosticUpload>, anyhow::Error> {
        let mut qb = QueryBuilder::<Sqlite>::new(
            r#"
            SELECT id, device_id, thread_id, received_at_ms,
                   release_version, build_version, os_platform, os_version, user_locale,
                   payload_count, log_count, debug_error_count, device_count,
                   diagnostics_path, debug_errors_json, faulting_backtraces_json
            FROM diagnostic_uploads
            WHERE 1=1
            "#,
        );
        if let Some(device_id) = filter.device_id.as_deref() {
            qb.push(" AND device_id = ").push_bind(device_id);
        }
        if let Some(ver) = filter.release_version.as_deref() {
            qb.push(" AND release_version = ").push_bind(ver);
        }
        if let Some(since_ms) = filter.since_ms {
            qb.push(" AND received_at_ms >= ").push_bind(since_ms);
        }
        if let Some(before) = before_ms {
            qb.push(" AND received_at_ms < ").push_bind(before);
        }
        qb.push(" ORDER BY received_at_ms DESC LIMIT ")
            .push_bind(limit.clamp(1, 500));

        qb.build_query_as::<DiagnosticUpload>()
            .fetch_all(&self.reader_pool)
            .await
            .context("Error listing diagnostic uploads")
    }

    pub async fn get_diagnostic_upload(
        &self,
        id: &str,
    ) -> Result<Option<DiagnosticUpload>, anyhow::Error> {
        sqlx::query_as(
            r#"
            SELECT id, device_id, thread_id, received_at_ms,
                   release_version, build_version, os_platform, os_version, user_locale,
                   payload_count, log_count, debug_error_count, device_count,
                   diagnostics_path, debug_errors_json, faulting_backtraces_json
            FROM diagnostic_uploads
            WHERE id = ?
            "#,
        )
        .bind(id)
        .fetch_optional(&self.reader_pool)
        .await
        .context("Error fetching diagnostic upload")
    }

    pub async fn search_diagnostic_logs(
        &self,
        filter: &DiagnosticLogFilter,
        before_id: Option<i64>,
        limit: i64,
    ) -> Result<Vec<DiagnosticLog>, anyhow::Error> {
        let fts_query = filter.q.as_deref().and_then(format_fts5_query);

        let mut qb = if fts_query.is_some() {
            QueryBuilder::<Sqlite>::new(
                r#"
                SELECT l.id, l.upload_id, l.device_id, l.logged_at, l.logged_at_ms,
                       l.level, l.category, l.source, l.message, l.release_version, l.os_version,
                       l.automated
                FROM diagnostic_logs l
                JOIN diagnostic_logs_fts fts ON fts.rowid = l.id
                WHERE diagnostic_logs_fts MATCH "#,
            )
        } else {
            QueryBuilder::<Sqlite>::new(
                r#"
                SELECT l.id, l.upload_id, l.device_id, l.logged_at, l.logged_at_ms,
                       l.level, l.category, l.source, l.message, l.release_version, l.os_version,
                       l.automated
                FROM diagnostic_logs l
                WHERE 1=1"#,
            )
        };

        if let Some(ref expr) = fts_query {
            qb.push_bind(expr);
        }
        if let Some(device_id) = filter.device_id.as_deref() {
            qb.push(" AND l.device_id = ").push_bind(device_id);
        }
        if let Some(upload_id) = filter.upload_id.as_deref() {
            qb.push(" AND l.upload_id = ").push_bind(upload_id);
        }
        if let Some(level) = filter.level.as_deref() {
            qb.push(" AND l.level = ").push_bind(level);
        }
        if let Some(category) = filter.category.as_deref() {
            qb.push(" AND l.category = ").push_bind(category);
        }
        if let Some(source) = filter.source.as_deref() {
            qb.push(" AND l.source = ").push_bind(source);
        }
        if let Some(ver) = filter.release_version.as_deref() {
            qb.push(" AND l.release_version = ").push_bind(ver);
        }
        if let Some(since_ms) = filter.since_ms {
            qb.push(" AND l.logged_at_ms >= ").push_bind(since_ms);
        }
        if let Some(until_ms) = filter.until_ms {
            qb.push(" AND l.logged_at_ms <= ").push_bind(until_ms);
        }
        if let Some(automated) = filter.automated {
            qb.push(" AND l.automated = ").push_bind(automated);
        }
        if let Some(before) = before_id {
            qb.push(" AND l.id < ").push_bind(before);
        }

        qb.push(" ORDER BY l.id DESC LIMIT ")
            .push_bind(limit.clamp(1, 1000));

        qb.build_query_as::<DiagnosticLog>()
            .fetch_all(&self.reader_pool)
            .await
            .context("Error searching diagnostic logs")
    }

    pub async fn reap_old_diagnostic_logs(&self, cutoff_ms: i64) -> Result<u64, anyhow::Error> {
        let result = sqlx::query(
            r#"
            DELETE FROM diagnostic_logs
            WHERE automated = 0
              AND ((logged_at_ms IS NOT NULL AND logged_at_ms < ?1)
                OR (logged_at_ms IS NULL AND upload_id IN (
                    SELECT id FROM diagnostic_uploads WHERE received_at_ms < ?1
                )))
            "#,
        )
        .bind(cutoff_ms)
        .execute(&self.writer_pool)
        .await
        .context("Error reaping old diagnostic logs")?;
        Ok(result.rows_affected())
    }

    pub async fn reap_old_automated_logs(&self, cutoff_ms: i64) -> Result<u64, anyhow::Error> {
        let result = sqlx::query(
            r#"
            DELETE FROM diagnostic_logs
            WHERE automated = 1 AND (logged_at_ms IS NULL OR logged_at_ms < ?)
            "#,
        )
        .bind(cutoff_ms)
        .execute(&self.writer_pool)
        .await
        .context("Error reaping old automated logs")?;
        Ok(result.rows_affected())
    }

    // -----------------------------------------------------------------------
    // Local crash reports, crash records v2, and crash reviews v2
    // -----------------------------------------------------------------------

    pub async fn insert_crash_report(&self, report: &CrashReport) -> Result<(), anyhow::Error> {
        sqlx::query(
            r#"
            INSERT INTO crash_reports (
                id, upload_id, device_id, thread_id, discord_message_id,
                received_at_ms, symbolicated_at_ms,
                app_version, app_build_version, installed_version,
                device_type, os_version, exception_type, signal, termination_code,
                matched_rule_id, fix_status, has_crashes, has_hangs,
                report_path, report_bytes, summary
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            "#,
        )
        .bind(&report.id)
        .bind(&report.upload_id)
        .bind(&report.device_id)
        .bind(report.thread_id)
        .bind(report.discord_message_id)
        .bind(report.received_at_ms)
        .bind(report.symbolicated_at_ms)
        .bind(&report.app_version)
        .bind(&report.app_build_version)
        .bind(&report.installed_version)
        .bind(&report.device_type)
        .bind(&report.os_version)
        .bind(report.exception_type)
        .bind(report.signal)
        .bind(&report.termination_code)
        .bind(&report.matched_rule_id)
        .bind(&report.fix_status)
        .bind(report.has_crashes)
        .bind(report.has_hangs)
        .bind(&report.report_path)
        .bind(report.report_bytes)
        .bind(&report.summary)
        .execute(&self.writer_pool)
        .await
        .context("Error inserting crash report")?;
        Ok(())
    }

    pub async fn list_crash_reports(
        &self,
        filter: &CrashReportFilter,
        before_ms: Option<i64>,
        limit: i64,
    ) -> Result<Vec<CrashReport>, anyhow::Error> {
        let mut qb = QueryBuilder::<Sqlite>::new(
            r#"
            SELECT id, upload_id, device_id, thread_id, discord_message_id,
                   received_at_ms, symbolicated_at_ms,
                   app_version, app_build_version, installed_version,
                   device_type, os_version, exception_type, signal, termination_code,
                   matched_rule_id, fix_status, has_crashes, has_hangs,
                   report_path, report_bytes, summary
            FROM crash_reports
            WHERE 1=1
            "#,
        );
        if let Some(device_id) = filter.device_id.as_deref() {
            qb.push(" AND device_id = ").push_bind(device_id);
        }
        if let Some(thread_id) = filter.thread_id {
            qb.push(" AND thread_id = ").push_bind(thread_id);
        }
        if let Some(app_version) = filter.app_version.as_deref() {
            qb.push(" AND app_version = ").push_bind(app_version);
        }
        if let Some(installed) = filter.installed_version.as_deref() {
            qb.push(" AND installed_version = ").push_bind(installed);
        }
        if let Some(rule_id) = filter.matched_rule_id.as_deref() {
            qb.push(" AND matched_rule_id = ").push_bind(rule_id);
        }
        if let Some(has_crashes) = filter.has_crashes {
            qb.push(" AND has_crashes = ").push_bind(has_crashes);
        }
        if let Some(since_ms) = filter.since_ms {
            qb.push(" AND received_at_ms >= ").push_bind(since_ms);
        }
        if let Some(before) = before_ms {
            qb.push(" AND received_at_ms < ").push_bind(before);
        }
        qb.push(" ORDER BY received_at_ms DESC LIMIT ")
            .push_bind(limit.clamp(1, 500));

        qb.build_query_as::<CrashReport>()
            .fetch_all(&self.reader_pool)
            .await
            .context("Error listing crash reports")
    }

    pub async fn get_crash_report(&self, id: &str) -> Result<Option<CrashReport>, anyhow::Error> {
        sqlx::query_as(
            r#"
            SELECT id, upload_id, device_id, thread_id, discord_message_id,
                   received_at_ms, symbolicated_at_ms,
                   app_version, app_build_version, installed_version,
                   device_type, os_version, exception_type, signal, termination_code,
                   matched_rule_id, fix_status, has_crashes, has_hangs,
                   report_path, report_bytes, summary
            FROM crash_reports
            WHERE id = ?
            "#,
        )
        .bind(id)
        .fetch_optional(&self.reader_pool)
        .await
        .context("Error fetching crash report")
    }

    pub async fn get_crash_signature_summary(
        &self,
        filter: &CrashRecordFilter,
        limit: i64,
    ) -> Result<Vec<CrashSignatureSummary>, anyhow::Error> {
        let mut qb = QueryBuilder::<Sqlite>::new(
            r#"
            SELECT
                matched_rule_id,
                exception_type,
                signal,
                termination_code,
                app_version,
                COUNT(*) AS crash_count,
                COUNT(DISTINCT COALESCE(device_id, CAST(thread_id AS TEXT), user_id)) AS affected_devices,
                MAX(received_at_ms) AS latest_received_at_ms
            FROM crash_records
            WHERE 1=1
            "#,
        );
        if !filter.include_dev {
            qb.push(" AND dev_build = 0");
        }
        if let Some(app_version) = filter.app_version.as_deref() {
            qb.push(" AND app_version = ").push_bind(app_version);
        }
        if let Some(thread_id) = filter.thread_id {
            qb.push(" AND thread_id = ").push_bind(thread_id);
        }
        if let Some(device_id) = filter.device_id.as_deref() {
            qb.push(" AND (device_id = ");
            qb.push_bind(device_id);
            qb.push(" OR user_id = ");
            qb.push_bind(device_id);
            qb.push(")");
        }
        if let Some(since_day) = filter.since_day.as_deref() {
            qb.push(" AND COALESCE(crash_day, date(received_at_ms / 1000, 'unixepoch')) >= ")
                .push_bind(since_day);
        }
        qb.push(
            " GROUP BY matched_rule_id, exception_type, signal, termination_code, app_version \
              ORDER BY crash_count DESC, latest_received_at_ms DESC LIMIT ",
        )
        .push_bind(limit.clamp(1, 500));

        qb.build_query_as::<CrashSignatureSummary>()
            .fetch_all(&self.reader_pool)
            .await
            .context("Error summarizing crash signatures")
    }

    /// Inserts per-crash rows for either a Discord-posted report or a locally
    /// stored crash report (or both).
    pub async fn insert_crash_records_v2(
        &self,
        device_id: Option<&str>,
        thread_id: Option<i64>,
        message_id: Option<i64>,
        report_id: Option<&str>,
        received_at_ms: i64,
        crashes: &[ParsedCrash],
    ) -> Result<u64, anyhow::Error> {
        let mut tx = self.writer_pool.begin().await?;
        let mut inserted = 0;
        for crash in crashes {
            let facts = &crash.facts;
            let eff_device_id = device_id.or(crash.user_id.as_deref());
            inserted += sqlx::query(
                r#"
                INSERT OR IGNORE INTO crash_records (
                    thread_id, message_id, device_id, report_id, crash_index, received_at_ms,
                    window_begin, window_end, crash_day, user_id,
                    app_version, app_build_version, installed_version,
                    device_type, os_version, exception_type, signal,
                    termination_code, matched_rule_id, dev_build
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                "#,
            )
            .bind(thread_id)
            .bind(message_id)
            .bind(eff_device_id)
            .bind(report_id)
            .bind(crash.crash_index)
            .bind(received_at_ms)
            .bind(crash.window_begin.as_deref())
            .bind(crash.window_end.as_deref())
            .bind(crash.crash_day.as_deref())
            .bind(crash.user_id.as_deref())
            .bind(facts.app_version.as_deref())
            .bind(crash.app_build_version.as_deref())
            .bind(facts.installed_version.as_deref())
            .bind(facts.device_type.as_deref())
            .bind(facts.os_version.as_deref())
            .bind(facts.exception_type)
            .bind(facts.signal)
            .bind(facts.termination_code.as_deref())
            .bind(crash.matched_rule_id)
            .bind(crash.dev_build)
            .execute(&mut *tx)
            .await
            .context("Error inserting crash record")?
            .rows_affected();
        }
        tx.commit().await?;
        Ok(inserted)
    }

    /// Upserts a crash review keyed by `review_key`, supporting users both with
    /// and without a Discord thread.
    pub async fn record_crash_for_review_v2(
        &self,
        device_id: Option<&str>,
        thread_id: Option<i64>,
        latest_crash_message_id: Option<i64>,
        latest_report_id: Option<&str>,
        facts: &CrashFacts,
    ) -> Result<CrashReview, anyhow::Error> {
        let now_ms = chrono::Utc::now().timestamp_millis();
        let mut tx = self.writer_pool.begin().await?;

        // Reuse an existing review_key if this thread or device already has one,
        // so a user who crashes before creating a thread keeps one review row.
        let existing_key: Option<String> = if let Some(tid) = thread_id {
            let by_thread: Option<String> =
                sqlx::query_scalar("SELECT review_key FROM crash_reviews WHERE thread_id = ?")
                    .bind(tid)
                    .fetch_optional(&mut *tx)
                    .await?;
            if by_thread.is_some() {
                by_thread
            } else if let Some(did) = device_id {
                sqlx::query_scalar("SELECT review_key FROM crash_reviews WHERE device_id = ?")
                    .bind(did)
                    .fetch_optional(&mut *tx)
                    .await?
            } else {
                None
            }
        } else if let Some(did) = device_id {
            sqlx::query_scalar("SELECT review_key FROM crash_reviews WHERE device_id = ?")
                .bind(did)
                .fetch_optional(&mut *tx)
                .await?
        } else {
            None
        };

        let review_key =
            existing_key.unwrap_or_else(|| match (thread_id, device_id, latest_report_id) {
                (Some(tid), _, _) => tid.to_string(),
                (None, Some(did), _) => format!("device:{did}"),
                (None, None, Some(rid)) => format!("report:{rid}"),
                (None, None, None) => format!("unknown:{now_ms}"),
            });

        let review: CrashReview = sqlx::query_as(concat!(
            "INSERT INTO crash_reviews (
                review_key, thread_id, device_id, latest_report_id,
                latest_crash_message_id, latest_crash_at_ms,
                app_version, installed_version, device_type, os_version,
                exception_type, signal, termination_code
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(review_key) DO UPDATE SET
                thread_id = COALESCE(excluded.thread_id, crash_reviews.thread_id),
                device_id = COALESCE(excluded.device_id, crash_reviews.device_id),
                latest_report_id = COALESCE(excluded.latest_report_id, crash_reviews.latest_report_id),
                latest_crash_message_id = COALESCE(excluded.latest_crash_message_id, crash_reviews.latest_crash_message_id),
                latest_crash_at_ms = excluded.latest_crash_at_ms,
                app_version = excluded.app_version,
                installed_version = excluded.installed_version,
                device_type = excluded.device_type,
                os_version = excluded.os_version,
                exception_type = excluded.exception_type,
                signal = excluded.signal,
                termination_code = excluded.termination_code
            RETURNING ",
            crash_review_select_cols!()
        ))
        .bind(&review_key)
        .bind(thread_id)
        .bind(device_id)
        .bind(latest_report_id)
        .bind(latest_crash_message_id)
        .bind(now_ms)
        .bind(facts.app_version.as_deref())
        .bind(facts.installed_version.as_deref())
        .bind(facts.device_type.as_deref())
        .bind(facts.os_version.as_deref())
        .bind(facts.exception_type)
        .bind(facts.signal)
        .bind(facts.termination_code.as_deref())
        .fetch_one(&mut *tx)
        .await
        .context("Error recording crash review")?;

        tx.commit().await?;
        Ok(review)
    }

    pub async fn note_rule_match_by_key_or_id(
        &self,
        key_or_id: &str,
        matched_rule_id: &str,
        review_note: &str,
    ) -> Result<bool, anyhow::Error> {
        let parsed_thread_id = key_or_id.parse::<i64>().ok();
        let result = sqlx::query(
            r#"
            UPDATE crash_reviews
            SET matched_rule_id = ?, review_note = ?
            WHERE review_key = ? OR device_id = ? OR (? IS NOT NULL AND thread_id = ?)
            "#,
        )
        .bind(matched_rule_id)
        .bind(review_note)
        .bind(key_or_id)
        .bind(key_or_id)
        .bind(parsed_thread_id)
        .bind(parsed_thread_id)
        .execute(&self.writer_pool)
        .await
        .context("Error noting rule match on crash review")?;
        Ok(result.rows_affected() > 0)
    }

    pub async fn get_crash_review_by_key_or_id(
        &self,
        key_or_id: &str,
    ) -> Result<Option<CrashReview>, anyhow::Error> {
        let parsed_thread_id = key_or_id.parse::<i64>().ok();
        sqlx::query_as(concat!(
            "SELECT ",
            crash_review_select_cols!(),
            " FROM crash_reviews
              WHERE review_key = ? OR device_id = ? OR (? IS NOT NULL AND thread_id = ?)
              LIMIT 1"
        ))
        .bind(key_or_id)
        .bind(key_or_id)
        .bind(parsed_thread_id)
        .bind(parsed_thread_id)
        .fetch_optional(&self.reader_pool)
        .await
        .context("Error fetching crash review by key or id")
    }

    pub async fn mark_crash_reviewed_by_key_or_id(
        &self,
        key_or_id: &str,
        reviewed_by: Option<&str>,
        reviewed_message_id: Option<i64>,
        matched_rule_id: Option<&str>,
        review_note: Option<&str>,
    ) -> Result<Option<CrashReview>, anyhow::Error> {
        let now_ms = chrono::Utc::now().timestamp_millis();
        let parsed_thread_id = key_or_id.parse::<i64>().ok();
        sqlx::query_as(concat!(
            "UPDATE crash_reviews
             SET reviewed_at_ms = ?,
                 reviewed_by = ?,
                 reviewed_message_id = COALESCE(?, reviewed_message_id),
                 matched_rule_id = COALESCE(?, matched_rule_id),
                 review_note = COALESCE(?, review_note)
             WHERE review_key = ? OR device_id = ? OR (? IS NOT NULL AND thread_id = ?)
             RETURNING ",
            crash_review_select_cols!()
        ))
        .bind(now_ms)
        .bind(reviewed_by)
        .bind(reviewed_message_id)
        .bind(matched_rule_id)
        .bind(review_note)
        .bind(key_or_id)
        .bind(key_or_id)
        .bind(parsed_thread_id)
        .bind(parsed_thread_id)
        .fetch_optional(&self.writer_pool)
        .await
        .context("Error marking crash review reviewed")
    }

    pub async fn clear_crash_review_by_key_or_id(
        &self,
        key_or_id: &str,
    ) -> Result<Option<CrashReview>, anyhow::Error> {
        let parsed_thread_id = key_or_id.parse::<i64>().ok();
        sqlx::query_as(concat!(
            "UPDATE crash_reviews
             SET reviewed_at_ms = NULL,
                 reviewed_by = NULL,
                 reviewed_message_id = NULL,
                 matched_rule_id = NULL,
                 review_note = NULL
             WHERE review_key = ? OR device_id = ? OR (? IS NOT NULL AND thread_id = ?)
             RETURNING ",
            crash_review_select_cols!()
        ))
        .bind(key_or_id)
        .bind(key_or_id)
        .bind(parsed_thread_id)
        .bind(parsed_thread_id)
        .fetch_optional(&self.writer_pool)
        .await
        .context("Error clearing crash review")
    }

    // -----------------------------------------------------------------------
    // Local messages cache
    // -----------------------------------------------------------------------

    pub async fn upsert_cached_messages(
        &self,
        messages: &[CachedMessage],
    ) -> Result<u64, anyhow::Error> {
        if messages.is_empty() {
            return Ok(0);
        }
        let mut tx = self.writer_pool.begin().await?;
        let mut affected = 0u64;
        for msg in messages {
            affected += sqlx::query(
                r#"
                INSERT INTO messages_cache (
                    id, thread_id, device_id, author_id, message_type,
                    content, nonce, ai_message, human_support_message,
                    is_hidden, attachments_json, created_at_ms
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    content = excluded.content,
                    nonce = COALESCE(excluded.nonce, messages_cache.nonce),
                    ai_message = excluded.ai_message,
                    human_support_message = excluded.human_support_message,
                    is_hidden = excluded.is_hidden,
                    attachments_json = excluded.attachments_json
                "#,
            )
            .bind(msg.id)
            .bind(msg.thread_id)
            .bind(&msg.device_id)
            .bind(msg.author_id)
            .bind(msg.message_type)
            .bind(&msg.content)
            .bind(&msg.nonce)
            .bind(msg.ai_message)
            .bind(msg.human_support_message)
            .bind(msg.is_hidden)
            .bind(&msg.attachments_json)
            .bind(msg.created_at_ms)
            .execute(&mut *tx)
            .await
            .context("Error upserting cached message")?
            .rows_affected();
        }
        tx.commit().await?;
        Ok(affected)
    }

    pub async fn upsert_cached_message(
        &self,
        message: &CachedMessage,
    ) -> Result<(), anyhow::Error> {
        self.upsert_cached_messages(std::slice::from_ref(message))
            .await?;
        Ok(())
    }

    pub async fn update_cached_message_content(
        &self,
        message_id: i64,
        content: &str,
        is_hidden: bool,
        ai_message: bool,
        human_support_message: bool,
    ) -> Result<bool, anyhow::Error> {
        let result = sqlx::query(
            r#"
            UPDATE messages_cache
            SET content = ?,
                is_hidden = ?,
                ai_message = ?,
                human_support_message = ?
            WHERE id = ?
            "#,
        )
        .bind(content)
        .bind(is_hidden)
        .bind(ai_message)
        .bind(human_support_message)
        .bind(message_id)
        .execute(&self.writer_pool)
        .await
        .context("Error updating cached message content")?;
        Ok(result.rows_affected() > 0)
    }

    pub async fn update_cached_message_attachments(
        &self,
        message_id: i64,
        attachments_json: &str,
    ) -> Result<bool, anyhow::Error> {
        let result = sqlx::query("UPDATE messages_cache SET attachments_json = ? WHERE id = ?")
            .bind(attachments_json)
            .bind(message_id)
            .execute(&self.writer_pool)
            .await
            .context("Error updating cached message attachments")?;
        Ok(result.rows_affected() > 0)
    }

    pub async fn delete_cached_message(&self, message_id: i64) -> Result<bool, anyhow::Error> {
        let result = sqlx::query("DELETE FROM messages_cache WHERE id = ?")
            .bind(message_id)
            .execute(&self.writer_pool)
            .await
            .context("Error deleting cached message")?;
        Ok(result.rows_affected() > 0)
    }

    /// Returns cached messages after `after_id` (or the latest `limit` messages
    /// when `after_id` is `None`), ordered newest-first to match Discord's API.
    pub async fn get_cached_messages_after(
        &self,
        device_id: &str,
        after_id: Option<i64>,
        include_hidden: bool,
        limit: i64,
    ) -> Result<Vec<CachedMessage>, anyhow::Error> {
        let limit = limit.clamp(1, 200);
        match after_id {
            Some(after) => sqlx::query_as(
                r#"
                SELECT id, thread_id, device_id, author_id, message_type,
                       content, nonce, ai_message, human_support_message,
                       is_hidden, attachments_json, created_at_ms
                FROM (
                    SELECT id, thread_id, device_id, author_id, message_type,
                           content, nonce, ai_message, human_support_message,
                           is_hidden, attachments_json, created_at_ms
                    FROM messages_cache
                    WHERE device_id = ?1
                      AND (?2 OR is_hidden = 0)
                      AND id > ?3
                    ORDER BY id ASC
                    LIMIT ?4
                )
                ORDER BY id DESC
                "#,
            )
            .bind(device_id)
            .bind(include_hidden)
            .bind(after)
            .bind(limit)
            .fetch_all(&self.reader_pool)
            .await
            .context("Error fetching cached messages after cursor"),
            None => sqlx::query_as(
                r#"
                SELECT id, thread_id, device_id, author_id, message_type,
                       content, nonce, ai_message, human_support_message,
                       is_hidden, attachments_json, created_at_ms
                FROM messages_cache
                WHERE device_id = ?1
                  AND (?2 OR is_hidden = 0)
                ORDER BY id DESC
                LIMIT ?3
                "#,
            )
            .bind(device_id)
            .bind(include_hidden)
            .bind(limit)
            .fetch_all(&self.reader_pool)
            .await
            .context("Error fetching latest cached messages"),
        }
    }

    /// Returns cached messages strictly older than `before_id`, ordered newest-first.
    pub async fn get_cached_messages_before(
        &self,
        device_id: &str,
        before_id: i64,
        include_hidden: bool,
        limit: i64,
    ) -> Result<Vec<CachedMessage>, anyhow::Error> {
        sqlx::query_as(
            r#"
            SELECT id, thread_id, device_id, author_id, message_type,
                   content, nonce, ai_message, human_support_message,
                   is_hidden, attachments_json, created_at_ms
            FROM messages_cache
            WHERE device_id = ?1
              AND (?2 OR is_hidden = 0)
              AND id < ?3
            ORDER BY id DESC
            LIMIT ?4
            "#,
        )
        .bind(device_id)
        .bind(include_hidden)
        .bind(before_id)
        .bind(limit.clamp(1, 200))
        .fetch_all(&self.reader_pool)
        .await
        .context("Error fetching cached messages before cursor")
    }

    pub async fn get_cached_message(
        &self,
        message_id: i64,
    ) -> Result<Option<CachedMessage>, anyhow::Error> {
        sqlx::query_as(
            r#"
            SELECT id, thread_id, device_id, author_id, message_type,
                   content, nonce, ai_message, human_support_message,
                   is_hidden, attachments_json, created_at_ms
            FROM messages_cache
            WHERE id = ?
            "#,
        )
        .bind(message_id)
        .fetch_optional(&self.reader_pool)
        .await
        .context("Error fetching cached message")
    }

    pub async fn oldest_cached_message_id(
        &self,
        device_id: &str,
    ) -> Result<Option<i64>, anyhow::Error> {
        let oldest: Option<i64> =
            sqlx::query_scalar("SELECT MIN(id) FROM messages_cache WHERE device_id = ?")
                .bind(device_id)
                .fetch_one(&self.reader_pool)
                .await
                .context("Error fetching oldest cached message id")?;
        Ok(oldest)
    }

    pub async fn count_cached_messages_before(
        &self,
        device_id: &str,
        before_id: i64,
        include_hidden: bool,
    ) -> Result<i64, anyhow::Error> {
        let count: i64 = sqlx::query_scalar(
            r#"
            SELECT COUNT(*)
            FROM messages_cache
            WHERE device_id = ?1
              AND (?2 OR is_hidden = 0)
              AND id < ?3
            "#,
        )
        .bind(device_id)
        .bind(include_hidden)
        .bind(before_id)
        .fetch_one(&self.reader_pool)
        .await
        .context("Error counting cached messages before cursor")?;
        Ok(count)
    }
}

#[cfg(test)]
mod tests {
    use std::str::FromStr;

    use sqlx::sqlite::{SqliteConnectOptions, SqlitePoolOptions};

    use super::*;
    use crate::{activity::ActivityCoalescer, discord::SUPPORT_ONLY_PREFIX};

    async fn test_client() -> (DatabaseClient, tempfile::TempDir) {
        let dir = tempfile::tempdir().expect("tempdir");
        let db_path = dir.path().join("test.db");
        let opts = SqliteConnectOptions::from_str(db_path.to_str().unwrap())
            .expect("parse opts")
            .create_if_missing(true);
        let writer_pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect_with(opts.clone())
            .await
            .expect("writer pool");
        let reader_pool = SqlitePoolOptions::new()
            .max_connections(2)
            .connect_with(opts)
            .await
            .expect("reader pool");
        sqlx::migrate!("./migrations")
            .run(&writer_pool)
            .await
            .expect("migrations");
        (
            DatabaseClient {
                reader_pool,
                writer_pool,
            },
            dir,
        )
    }

    fn day_ms(year: i32, month: u32, day: u32, hour: u32) -> i64 {
        NaiveDate::from_ymd_opt(year, month, day)
            .unwrap()
            .and_hms_opt(hour, 0, 0)
            .unwrap()
            .and_utc()
            .timestamp_millis()
    }

    fn device_info(release: &str, build: &str, platform: &str, os: &str) -> DeviceInfo {
        DeviceInfo {
            user_id: None,
            build_version: Some(build.to_string()),
            release_version: Some(release.to_string()),
            os_platform: Some(platform.to_string()),
            os_version: Some(os.to_string()),
            user_locale: Some("en_US".to_string()),
        }
    }

    #[tokio::test]
    async fn migration_backfills_structured_columns_from_device_info_json() {
        let (db, _dir) = test_client().await;
        // `cce-qze-vmi` comes from `20250121190418_dump.up.sql` with JSON metadata.
        let user = db
            .get_user_with_id(&"cce-qze-vmi".to_string())
            .await
            .expect("query")
            .expect("migrated user exists");
        assert_eq!(user.os_platform.as_deref(), Some("iOS"));
        assert_eq!(user.build_version.as_deref(), Some("20250109.9545509.0"));
        assert_eq!(
            user.os_version.as_deref(),
            Some("Version 18.1.1 (Build 22B91)")
        );
        assert_eq!(user.user_locale.as_deref(), Some("en"));
        assert!(user.thread_id.is_some());
    }

    #[tokio::test]
    async fn nullable_thread_users_can_attach_thread_and_serialize_cleanly() {
        let (db, _dir) = test_client().await;
        let now = day_ms(2026, 12, 8, 12);

        // Multiple users without a Discord thread must coexist under UNIQUE(thread_id).
        let u1 = db
            .ensure_user_row(
                "dev-no-thread-1",
                &UserUpdate {
                    apns_token: Some("tok1".to_string()),
                    thread_id: None,
                    device_info: Some(device_info("2.0.0", "200", "iOS", "18.2")),
                },
                now,
            )
            .await
            .expect("ensure u1");
        let u2 = db
            .ensure_user_row(
                "dev-no-thread-2",
                &UserUpdate {
                    apns_token: None,
                    thread_id: None,
                    device_info: Some(device_info("2.0.0", "200", "macOS", "15.2")),
                },
                now + 1000,
            )
            .await
            .expect("ensure u2");

        assert_eq!(u1.thread_id, None);
        assert_eq!(u2.thread_id, None);
        assert_eq!(u1.release_version.as_deref(), Some("2.0.0"));

        let json_none = serde_json::to_value(&u1).expect("serialize");
        assert!(json_none["thread_id"].is_null());
        assert_eq!(json_none["device_id"], "dev-no-thread-1");

        let attached = db
            .attach_user_thread("dev-no-thread-1", 9_999_888_777)
            .await
            .expect("attach");
        assert_eq!(attached.thread_id, Some(9_999_888_777));

        let json_some = serde_json::to_value(&attached).expect("serialize");
        assert_eq!(json_some["thread_id"], "9999888777");

        let unlocked = db
            .set_user_developer_unlocked("dev-no-thread-1", true, Some("admin:1"), now + 2000)
            .await
            .expect("unlock")
            .expect("user exists");
        assert!(unlocked.developer_unlocked);
        assert_eq!(unlocked.unlocked_by.as_deref(), Some("admin:1"));
        assert_eq!(unlocked.unlocked_at_ms, Some(now + 2000));

        let ai_off = db
            .set_user_ai_disabled("dev-no-thread-1", true)
            .await
            .expect("disable ai")
            .expect("user exists");
        assert!(ai_off.ai_disabled);

        let no_thread_users = db
            .list_users(
                &UserListFilter {
                    has_thread: Some(false),
                    os_platform: Some("macOS".to_string()),
                    ..Default::default()
                },
                50,
            )
            .await
            .expect("list");
        assert_eq!(no_thread_users.len(), 1);
        assert_eq!(no_thread_users[0].device_id, "dev-no-thread-2");
    }

    #[tokio::test]
    async fn analytics_dau_wau_mau_version_history_and_cohort_retention() {
        let (db, _dir) = test_client().await;
        let d0 = day_ms(2026, 12, 1, 10);
        let d1 = day_ms(2026, 12, 2, 10);
        let d7 = day_ms(2026, 12, 8, 10);

        // Cohort 2026-12-01: two users (u1, u2).
        // u1 is active on D0, D1, and D7 (and upgrades from 1.9 to 2.0 on D7).
        // u2 is active on D0 and D1 only.
        // u3 joins on 2026-12-08 (D7).
        let v19 = device_info("1.9.0", "190", "iOS", "18.1");
        let v20 = device_info("2.0.0", "200", "iOS", "18.2");
        let v20_mac = device_info("2.0.0", "200", "macOS", "15.2");

        db.upsert_user_activity("u1", Some(&v19), "2026-12-01", d0, d0, 3)
            .await
            .unwrap();
        db.upsert_user_activity("u1", Some(&v19), "2026-12-02", d1, d1, 2)
            .await
            .unwrap();
        db.upsert_user_activity("u1", Some(&v20), "2026-12-08", d7, d7, 5)
            .await
            .unwrap();

        db.upsert_user_activity("u2", Some(&v19), "2026-12-01", d0, d0, 1)
            .await
            .unwrap();
        db.upsert_user_activity("u2", None, "2026-12-02", d1, d1, 4)
            .await
            .unwrap();

        db.upsert_user_activity("u3", Some(&v20_mac), "2026-12-08", d7, d7, 2)
            .await
            .unwrap();

        // Version history for u1 recorded two distinct versions (1.9.0 -> 2.0.0).
        let history = db.get_user_version_history("u1", 10).await.unwrap();
        assert_eq!(history.len(), 2);
        assert_eq!(history[0].release_version.as_deref(), Some("2.0.0"));
        assert_eq!(history[1].release_version.as_deref(), Some("1.9.0"));

        // Overview as of 2026-12-08:
        // DAU (Dec 8) = u1, u3 = 2
        // WAU (Dec 2..=Dec 8) = u1, u2, u3 = 3
        // MAU (Nov 9..=Dec 8) = u1, u2, u3 = 3
        let overview = db.get_analytics_overview(d7 + 3_600_000).await.unwrap();
        assert_eq!(overview.dau, 2);
        assert_eq!(overview.wau, 3);
        assert_eq!(overview.mau, 3);
        assert_eq!(overview.new_users_today, 1);

        // Daily active users series.
        let daily = db
            .get_daily_active_users("2026-12-01", Some("2026-12-08"), None, None)
            .await
            .unwrap();
        assert_eq!(daily.len(), 3);
        assert_eq!(daily[0].day, "2026-12-01");
        assert_eq!(daily[0].active_users, 2);
        assert_eq!(daily[0].new_users, 2);
        assert_eq!(daily[1].day, "2026-12-02");
        assert_eq!(daily[1].active_users, 2);
        assert_eq!(daily[1].total_requests, 6);
        assert_eq!(daily[2].day, "2026-12-08");
        assert_eq!(daily[2].active_users, 2);
        assert_eq!(daily[2].new_users, 1);

        // Cohort retention: 2026-12-01 cohort has size 2, D1 retained 2 (100%), D7 retained 1 (50%).
        let cohorts = db
            .get_cohort_retention("2026-12-01", Some("2026-12-08"))
            .await
            .unwrap();
        assert_eq!(cohorts.len(), 2);
        let c0 = &cohorts[0];
        assert_eq!(c0.cohort_day, "2026-12-01");
        assert_eq!(c0.cohort_size, 2);
        assert_eq!(c0.d1_retained, 2);
        assert_eq!(c0.d7_retained, 1);
        assert!((c0.d1_rate - 1.0).abs() < 1e-9);
        assert!((c0.d7_rate - 0.5).abs() < 1e-9);

        // Version breakdown for active users within 7 days.
        let breakdown = db
            .get_version_breakdown(Some(7), d7 + 3_600_000)
            .await
            .unwrap();
        let active_total: i64 = breakdown.iter().map(|b| b.user_count).sum();
        assert_eq!(active_total, 3);
    }

    #[tokio::test]
    async fn analytics_events_insert_and_query() {
        let (db, _dir) = test_client().await;
        let t1 = day_ms(2026, 12, 8, 9);
        let events = vec![
            NewAnalyticsEvent {
                device_id: "u1".to_string(),
                event_name: "remote_connect".to_string(),
                event_day: "2026-12-08".to_string(),
                occurred_at_ms: t1,
                release_version: Some("2.0.0".to_string()),
                build_version: Some("200".to_string()),
                os_platform: Some("iOS".to_string()),
                os_version: Some("18.2".to_string()),
                properties_json: Some(r#"{"method":"ecp"}"#.to_string()),
            },
            NewAnalyticsEvent {
                device_id: "u1".to_string(),
                event_name: "remote_connect".to_string(),
                event_day: "2026-12-08".to_string(),
                occurred_at_ms: t1 + 1000,
                release_version: Some("2.0.0".to_string()),
                build_version: Some("200".to_string()),
                os_platform: Some("iOS".to_string()),
                os_version: Some("18.2".to_string()),
                properties_json: None,
            },
            NewAnalyticsEvent {
                device_id: "u2".to_string(),
                event_name: "remote_connect".to_string(),
                event_day: "2026-12-08".to_string(),
                occurred_at_ms: t1 + 2000,
                release_version: Some("2.0.0".to_string()),
                build_version: Some("200".to_string()),
                os_platform: Some("macOS".to_string()),
                os_version: Some("15.2".to_string()),
                properties_json: None,
            },
        ];

        assert_eq!(db.insert_analytics_events(&events).await.unwrap(), 3);

        let summary = db
            .query_analytics_events(
                &AnalyticsEventFilter {
                    event_name: Some("remote_connect".to_string()),
                    since_day: Some("2026-12-08".to_string()),
                    ..Default::default()
                },
                50,
            )
            .await
            .unwrap();
        assert_eq!(summary.len(), 1);
        assert_eq!(summary[0].count, 3);
        assert_eq!(summary[0].unique_devices, 2);

        let rows = db
            .list_analytics_events(
                &AnalyticsEventFilter {
                    os_platform: Some("macOS".to_string()),
                    ..Default::default()
                },
                None,
                10,
            )
            .await
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].device_id, "u2");
    }

    #[tokio::test]
    async fn diagnostic_uploads_fts5_log_search_and_reaping() {
        let (db, _dir) = test_client().await;
        let old_ms = day_ms(2026, 8, 1, 10);
        let new_ms = day_ms(2026, 12, 8, 10);

        let upload = DiagnosticUpload {
            id: "upl-1".to_string(),
            device_id: "dev-1".to_string(),
            thread_id: None,
            received_at_ms: new_ms,
            release_version: Some("2.0.0".to_string()),
            build_version: Some("200".to_string()),
            os_platform: Some("iOS".to_string()),
            os_version: Some("18.2".to_string()),
            user_locale: Some("en".to_string()),
            payload_count: 1,
            log_count: 3,
            debug_error_count: 1,
            device_count: 2,
            diagnostics_path: Some("/tmp/upl-1.json".to_string()),
            debug_errors_json: Some("[]".to_string()),
            faulting_backtraces_json: None,
        };
        db.insert_diagnostic_upload(&upload).await.unwrap();
        assert!(db.get_diagnostic_upload("upl-1").await.unwrap().is_some());

        let logs = vec![
            NewDiagnosticLog {
                upload_id: "upl-1".to_string(),
                device_id: "dev-1".to_string(),
                logged_at: Some("2026-08-01T10:00:00Z".to_string()),
                logged_at_ms: Some(old_ms),
                level: Some("error".to_string()),
                category: Some("ecp-ws".to_string()),
                source: Some("app".to_string()),
                message: "WebSocket handshake failed with roku-tv:8060 timeout".to_string(),
                release_version: Some("2.0.0".to_string()),
                os_version: Some("18.2".to_string()),
                automated: false,
            },
            NewDiagnosticLog {
                upload_id: "upl-1".to_string(),
                device_id: "dev-1".to_string(),
                logged_at: Some("2026-12-08T10:00:00Z".to_string()),
                logged_at_ms: Some(new_ms),
                level: Some("info".to_string()),
                category: Some("discovery".to_string()),
                source: Some("app".to_string()),
                message: "Discovered Living Room TV via SSDP".to_string(),
                release_version: Some("2.0.0".to_string()),
                os_version: Some("18.2".to_string()),
                automated: false,
            },
            NewDiagnosticLog {
                upload_id: "upl-1".to_string(),
                device_id: "dev-1".to_string(),
                logged_at: Some("2026-12-08T10:01:00Z".to_string()),
                logged_at_ms: Some(new_ms + 60_000),
                level: Some("error".to_string()),
                category: Some("ecp-ws".to_string()),
                source: Some("widget".to_string()),
                message: "WebSocket connection reset by peer".to_string(),
                release_version: Some("2.0.0".to_string()),
                os_version: Some("18.2".to_string()),
                automated: false,
            },
        ];
        assert_eq!(db.insert_diagnostic_logs(&logs).await.unwrap(), 3);

        // FTS5 query with hyphen and colon punctuation must not error.
        let found = db
            .search_diagnostic_logs(
                &DiagnosticLogFilter {
                    q: Some("roku-tv:8060".to_string()),
                    ..Default::default()
                },
                None,
                50,
            )
            .await
            .unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].level.as_deref(), Some("error"));

        // Combined FTS5 + source filter.
        let widget_ws = db
            .search_diagnostic_logs(
                &DiagnosticLogFilter {
                    q: Some("WebSocket".to_string()),
                    source: Some("widget".to_string()),
                    ..Default::default()
                },
                None,
                50,
            )
            .await
            .unwrap();
        assert_eq!(widget_ws.len(), 1);
        assert!(widget_ws[0].message.contains("reset by peer"));

        // Non-FTS filter by category.
        let discovery = db
            .search_diagnostic_logs(
                &DiagnosticLogFilter {
                    category: Some("discovery".to_string()),
                    ..Default::default()
                },
                None,
                50,
            )
            .await
            .unwrap();
        assert_eq!(discovery.len(), 1);

        // Reap logs older than 2026-10-01: deletes old row and updates FTS5 index via trigger.
        let reaped = db
            .reap_old_diagnostic_logs(day_ms(2026, 10, 1, 0))
            .await
            .unwrap();
        assert_eq!(reaped, 1);

        let after_reap = db
            .search_diagnostic_logs(
                &DiagnosticLogFilter {
                    q: Some("roku-tv:8060".to_string()),
                    ..Default::default()
                },
                None,
                50,
            )
            .await
            .unwrap();
        assert!(after_reap.is_empty());
    }

    #[tokio::test]
    async fn log_collection_flag_and_automated_log_retention() {
        let (db, _dir) = test_client().await;
        let now = day_ms(2026, 12, 8, 12);

        let user = db
            .ensure_user_row("dev-logs", &UserUpdate::default(), now)
            .await
            .expect("ensure user");
        assert!(!user.log_collection_enabled);

        let on = db
            .set_user_log_collection_enabled("dev-logs", true)
            .await
            .unwrap()
            .expect("user exists");
        assert!(on.log_collection_enabled);
        let fetched = db
            .get_user_with_id(&"dev-logs".to_string())
            .await
            .unwrap()
            .expect("user exists");
        assert!(fetched.log_collection_enabled);
        assert!(
            db.set_user_log_collection_enabled("missing", true)
                .await
                .unwrap()
                .is_none()
        );

        let log = |upload_id: &str, logged_at_ms: i64, automated: bool| NewDiagnosticLog {
            upload_id: upload_id.to_string(),
            device_id: "dev-logs".to_string(),
            logged_at: None,
            logged_at_ms: Some(logged_at_ms),
            level: Some("Notice".to_string()),
            category: Some("Backend".to_string()),
            source: Some("file-log".to_string()),
            message: format!("line from {upload_id}"),
            release_version: None,
            os_version: None,
            automated,
        };
        let ten_days_ago = now - 10 * 24 * 60 * 60 * 1000;
        db.insert_diagnostic_logs(&[
            log("manual-old", ten_days_ago, false),
            log("auto-old", ten_days_ago, true),
            log("auto-new", now, true),
        ])
        .await
        .unwrap();

        let cutoff = now - 7 * 24 * 60 * 60 * 1000;
        assert_eq!(db.reap_old_automated_logs(cutoff).await.unwrap(), 1);
        // The manual-diagnostics reaper leaves automated rows alone.
        assert_eq!(db.reap_old_diagnostic_logs(now + 1).await.unwrap(), 1);

        let remaining = db
            .search_diagnostic_logs(&DiagnosticLogFilter::default(), None, 50)
            .await
            .unwrap();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].upload_id, "auto-new");
        assert!(remaining[0].automated);

        let manual_only = db
            .search_diagnostic_logs(
                &DiagnosticLogFilter {
                    automated: Some(false),
                    ..Default::default()
                },
                None,
                50,
            )
            .await
            .unwrap();
        assert!(manual_only.is_empty());
    }

    #[tokio::test]
    async fn local_crash_reports_signatures_and_threadless_crash_reviews() {
        let (db, _dir) = test_client().await;
        let now = day_ms(2026, 12, 8, 12);

        let report = CrashReport {
            id: "rep-1".to_string(),
            upload_id: Some("upl-1".to_string()),
            device_id: "dev-no-thread".to_string(),
            thread_id: None,
            discord_message_id: None,
            received_at_ms: now,
            symbolicated_at_ms: now + 500,
            app_version: Some("2.0.0".to_string()),
            app_build_version: Some("200".to_string()),
            installed_version: Some("2.0.0".to_string()),
            device_type: Some("iPhone16,1".to_string()),
            os_version: Some("iOS 18.2".to_string()),
            exception_type: Some(6),
            signal: Some(6),
            termination_code: Some("0xdead10cc".to_string()),
            matched_rule_id: None,
            fix_status: None,
            has_crashes: true,
            has_hangs: false,
            report_path: "/tmp/rep-1.txt".to_string(),
            report_bytes: 4096,
            summary: Some("SIGABRT in ECPClient".to_string()),
        };
        db.insert_crash_report(&report).await.unwrap();
        assert_eq!(
            db.get_crash_report("rep-1")
                .await
                .unwrap()
                .unwrap()
                .device_id,
            "dev-no-thread"
        );
        assert_eq!(
            db.list_crash_reports(
                &CrashReportFilter {
                    device_id: Some("dev-no-thread".to_string()),
                    has_crashes: Some(true),
                    ..Default::default()
                },
                None,
                20,
            )
            .await
            .unwrap()
            .len(),
            1
        );

        let facts = CrashFacts {
            app_version: Some("2.0.0".to_string()),
            installed_version: Some("2.0.0".to_string()),
            device_type: Some("iPhone16,1".to_string()),
            os_version: Some("iOS 18.2".to_string()),
            exception_type: Some(6),
            signal: Some(6),
            termination_code: Some("0xdead10cc".to_string()),
            ..Default::default()
        };

        // Insert crash records with NULL thread_id and NULL message_id, keyed by report_id.
        let parsed = ParsedCrash {
            crash_index: 1,
            window_begin: Some("2026-12-08 09:00:00".to_string()),
            window_end: Some("2026-12-08 10:00:00".to_string()),
            crash_day: Some("2026-12-08".to_string()),
            user_id: Some("dev-no-thread".to_string()),
            app_build_version: Some("200".to_string()),
            facts: facts.clone(),
            matched_rule_id: None,
            dev_build: false,
        };
        assert_eq!(
            db.insert_crash_records_v2(
                Some("dev-no-thread"),
                None,
                None,
                Some("rep-1"),
                now,
                &[parsed.clone()]
            )
            .await
            .unwrap(),
            1
        );
        // Re-inserting same (report_id, crash_index) is idempotent.
        assert_eq!(
            db.insert_crash_records_v2(
                Some("dev-no-thread"),
                None,
                None,
                Some("rep-1"),
                now,
                &[parsed]
            )
            .await
            .unwrap(),
            0
        );

        let sigs = db
            .get_crash_signature_summary(&CrashRecordFilter::default(), 20)
            .await
            .unwrap();
        assert_eq!(sigs.len(), 1);
        assert_eq!(sigs[0].crash_count, 1);
        assert_eq!(sigs[0].affected_devices, 1);

        // Record a threadless crash review, look it up by review_key and device_id,
        // mark reviewed, clear, and later attach a thread without creating duplicates.
        let review = db
            .record_crash_for_review_v2(Some("dev-no-thread"), None, None, Some("rep-1"), &facts)
            .await
            .unwrap();
        assert_eq!(review.review_key, "device:dev-no-thread");
        assert_eq!(review.thread_id, None);
        assert_eq!(review.latest_report_id.as_deref(), Some("rep-1"));

        let by_device = db
            .get_crash_review_by_key_or_id("dev-no-thread")
            .await
            .unwrap()
            .unwrap();
        assert_eq!(by_device.review_key, "device:dev-no-thread");

        let reviewed = db
            .mark_crash_reviewed_by_key_or_id(
                "device:dev-no-thread",
                Some("scott"),
                None,
                Some("rule-1"),
                Some("fixed"),
            )
            .await
            .unwrap()
            .unwrap();
        assert!(!reviewed.is_unreviewed());

        let cleared = db
            .clear_crash_review_by_key_or_id("dev-no-thread")
            .await
            .unwrap()
            .unwrap();
        assert!(cleared.is_unreviewed());

        // Later, same device gets a thread and crashes again: reuses the single row.
        let upgraded = db
            .record_crash_for_review_v2(
                Some("dev-no-thread"),
                Some(555_111),
                Some(888),
                Some("rep-2"),
                &facts,
            )
            .await
            .unwrap();
        assert_eq!(upgraded.review_key, "device:dev-no-thread");
        assert_eq!(upgraded.thread_id, Some(555_111));
        assert!(
            db.get_crash_review_by_key_or_id("555111")
                .await
                .unwrap()
                .is_some()
        );
    }

    #[tokio::test]
    async fn messages_cache_pagination_edits_and_deletes() {
        let (db, _dir) = test_client().await;
        let device = "chat-user-1";
        let thread = 123456i64;
        let ai_bot = Some(9001i64);
        let human = Some(9002i64);

        let msgs = vec![
            DiscordMessage::new(
                100,
                "Hello".to_string(),
                500,
                0,
                vec![],
                Some("n1".to_string()),
            ),
            DiscordMessage::new(
                101,
                format!("{SUPPORT_ONLY_PREFIX} internal note"),
                500,
                0,
                vec![],
                None,
            ),
            DiscordMessage::new(102, "AI reply".to_string(), 9001, 0, vec![], None),
            DiscordMessage::new(103, "Human reply".to_string(), 9002, 0, vec![], None),
            DiscordMessage::new(104, "Thanks!".to_string(), 500, 0, vec![], None),
        ];
        let cached: Vec<CachedMessage> = msgs
            .iter()
            .map(|m| CachedMessage::from_discord_message(device, thread, m, ai_bot, human))
            .collect();
        db.upsert_cached_messages(&cached).await.unwrap();

        assert_eq!(db.get_user_message_count(device).await.unwrap(), 4);
        assert_eq!(
            db.oldest_cached_message_id(device).await.unwrap(),
            Some(100)
        );
        assert_eq!(
            db.count_cached_messages_before(device, 103, false)
                .await
                .unwrap(),
            2
        );

        // Forward pagination after 100, excluding hidden (skips 101), limit 2 -> [103, 102] newest-first.
        let fwd = db
            .get_cached_messages_after(device, Some(100), false, 2)
            .await
            .unwrap();
        let fwd_ids: Vec<i64> = fwd.iter().map(|m| m.id).collect();
        assert_eq!(fwd_ids, vec![103, 102]);
        assert!(fwd[0].human_support_message);
        assert!(fwd[1].ai_message);

        // Latest without cursor -> [104, 103]
        let latest = db
            .get_cached_messages_after(device, None, false, 2)
            .await
            .unwrap();
        assert_eq!(
            latest.iter().map(|m| m.id).collect::<Vec<_>>(),
            vec![104, 103]
        );

        // Backward pagination before 104, including hidden -> [103, 102, 101]
        let back = db
            .get_cached_messages_before(device, 104, true, 3)
            .await
            .unwrap();
        assert_eq!(
            back.iter().map(|m| m.id).collect::<Vec<_>>(),
            vec![103, 102, 101]
        );

        // Edit content + attachments
        assert!(
            db.update_cached_message_content(104, "Edited thanks!", false, false, false)
                .await
                .unwrap()
        );
        let updated = db.get_cached_message(104).await.unwrap().unwrap();
        assert_eq!(updated.content, "Edited thanks!");

        let att_json = serde_json::to_string(&vec![MessageAttachment {
            id: 77,
            filename: "photo.png".to_string(),
            content_type: Some("image/png".to_string()),
            url: "https://cdn.example/photo.png".to_string(),
        }])
        .unwrap();
        assert!(
            db.update_cached_message_attachments(104, &att_json)
                .await
                .unwrap()
        );
        let updated = db.get_cached_message(104).await.unwrap().unwrap();
        assert_eq!(updated.attachments().len(), 1);
        assert_eq!(updated.attachments()[0].filename, "photo.png");

        // Delete
        assert!(db.delete_cached_message(104).await.unwrap());
        assert!(db.get_cached_message(104).await.unwrap().is_none());
    }

    #[tokio::test]
    async fn activity_coalescer_buffers_and_flushes() {
        let (db, _dir) = test_client().await;
        let coalescer = ActivityCoalescer::new();
        let t0 = day_ms(2026, 12, 8, 10);
        let v1 = device_info("2.0.0", "200", "iOS", "18.2");
        let v2 = device_info("2.1.0", "210", "iOS", "18.2");

        // First touch flushes immediately.
        coalescer
            .record(&db, "coal-1", Some(&v1), t0)
            .await
            .unwrap();
        let act = db.get_user_recent_activity("coal-1", 5).await.unwrap();
        assert_eq!(act.len(), 1);
        assert_eq!(act[0].request_count, 1);

        // Two more touches within 15 minutes with same device_info stay buffered in memory.
        coalescer
            .record(&db, "coal-1", Some(&v1), t0 + 10_000)
            .await
            .unwrap();
        coalescer
            .record(&db, "coal-1", None, t0 + 20_000)
            .await
            .unwrap();
        let act = db.get_user_recent_activity("coal-1", 5).await.unwrap();
        assert_eq!(act[0].request_count, 1);

        // Periodic flush_all writes the 2 buffered touches.
        assert_eq!(coalescer.flush_all(&db).await.unwrap(), 1);
        let act = db.get_user_recent_activity("coal-1", 5).await.unwrap();
        assert_eq!(act[0].request_count, 3);
        assert_eq!(act[0].last_seen_at_ms, t0 + 20_000);

        // Changing device_info flushes immediately and records version transition.
        coalescer
            .record(&db, "coal-1", Some(&v2), t0 + 30_000)
            .await
            .unwrap();
        let act = db.get_user_recent_activity("coal-1", 5).await.unwrap();
        assert_eq!(act[0].request_count, 4);
        assert_eq!(act[0].release_version.as_deref(), Some("2.1.0"));
        assert_eq!(
            db.get_user_version_history("coal-1", 10)
                .await
                .unwrap()
                .len(),
            2
        );

        // Rolling over to the next UTC day flushes previous dirty counts and the new day.
        coalescer
            .record(&db, "coal-1", Some(&v2), t0 + 40_000)
            .await
            .unwrap();
        let next_day = day_ms(2026, 12, 9, 1);
        coalescer
            .record(&db, "coal-1", Some(&v2), next_day)
            .await
            .unwrap();
        let act = db.get_user_recent_activity("coal-1", 5).await.unwrap();
        assert_eq!(act.len(), 2);
        assert_eq!(act[0].activity_day, "2026-12-09");
        assert_eq!(act[0].request_count, 1);
        assert_eq!(act[1].activity_day, "2026-12-08");
        assert_eq!(act[1].request_count, 5);
    }

    #[test]
    fn fts5_query_formatter_handles_punctuation_and_operators() {
        assert_eq!(format_fts5_query("   "), None);
        assert_eq!(
            format_fts5_query("connection refused"),
            Some("\"connection\" \"refused\"".to_string())
        );
        assert_eq!(
            format_fts5_query("roku-tv:8060"),
            Some("\"roku-tv:8060\"".to_string())
        );
        assert_eq!(
            format_fts5_query("err* OR timeout"),
            Some("\"err\"* OR \"timeout\"".to_string())
        );
        assert_eq!(
            format_fts5_query("\"exact phrase\" AND bar"),
            Some("\"exact phrase\" AND \"bar\"".to_string())
        );
    }
}
