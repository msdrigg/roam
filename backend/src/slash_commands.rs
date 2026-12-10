use std::{
    collections::HashMap,
    fmt::Write as _,
    sync::{Arc, Mutex},
};

use chrono::{DateTime, Duration as ChronoDuration, NaiveDate, Utc};
use serde_json::{Value, json};
use serenity::all::{
    CommandDataOptionValue, CommandInteraction, Context, CreateInteractionResponse,
    CreateInteractionResponseMessage, EditInteractionResponse,
};

use crate::{
    AppContext,
    activity::utc_day_string,
    database::{
        AnalyticsOverview, CohortRetentionRow, CrashRecord, CrashRecordFilter, CrashReport,
        CrashReportFilter, CrashSignatureSummary, DatabaseClient, User, UserVersionHistoryEntry,
        VersionBreakdownRow,
    },
    discord::DiscordClient,
};

pub const DISCORD_REPLY_MAX_CHARS: usize = 2000;

const CMD_USERINFO: &str = "userinfo";
const CMD_VERSIONS: &str = "versions";
const CMD_STATS: &str = "stats";
const CMD_UNLOCK: &str = "unlock";
const CMD_REVOKEUNLOCK: &str = "revokeunlock";
const CMD_CRASHES: &str = "crashes";
const CMD_DISABLEAI: &str = "disableai";
const CMD_ENABLEAI: &str = "enableai";
const CMD_ENABLELOGS: &str = "enablelogs";
const CMD_DISABLELOGS: &str = "disablelogs";
const CMD_TRANSLATE: &str = "translate";

const DAY_MS: i64 = 24 * 60 * 60 * 1000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SlashBot {
    Bridge,
    AiResponder,
}

pub fn should_handle_slash_commands(ctx: &AppContext, bot: SlashBot) -> bool {
    should_handle_slash_commands_for(ctx.slash_commands_bot(), ctx.ai_responder_enabled(), bot)
}

pub(crate) fn should_handle_slash_commands_for(
    configured: &str,
    ai_responder_enabled: bool,
    bot: SlashBot,
) -> bool {
    match configured.trim().to_ascii_lowercase().as_str() {
        "ai" => bot == SlashBot::AiResponder,
        "bridge" => bot == SlashBot::Bridge,
        _ => {
            if ai_responder_enabled {
                bot == SlashBot::AiResponder
            } else {
                bot == SlashBot::Bridge
            }
        }
    }
}

pub fn guild_command_definitions(include_translate: bool) -> Vec<Value> {
    let mut commands = vec![
        json!({
            "name": CMD_USERINFO,
            "type": 1,
            "description": "Show metadata, version history, and counts for a Roam user",
            "options": [{
                "type": 3,
                "name": "user_id",
                "description": "Install ID; defaults to the current support thread's user",
                "required": false
            }]
        }),
        json!({
            "name": CMD_VERSIONS,
            "type": 1,
            "description": "Show active user distribution by app version",
            "options": [
                {
                    "type": 4,
                    "name": "days",
                    "description": "Active window in days (1-365, default 7; 0 for all time)",
                    "required": false,
                    "min_value": 0,
                    "max_value": 365
                },
                {
                    "type": 3,
                    "name": "platform",
                    "description": "Filter by OS platform, e.g. iOS, macOS, watchOS, visionOS",
                    "required": false
                }
            ]
        }),
        json!({
            "name": CMD_STATS,
            "type": 1,
            "description": "Show usage, retention, and crash overview",
            "options": [{
                "type": 4,
                "name": "days",
                "description": "Retention lookback window in days (1-90, default 30)",
                "required": false,
                "min_value": 1,
                "max_value": 90
            }]
        }),
        json!({
            "name": CMD_UNLOCK,
            "type": 1,
            "description": "Grant developer unlock and post unlock token to the user's thread",
            "options": [{
                "type": 3,
                "name": "user_id",
                "description": "Install ID; defaults to the current support thread's user",
                "required": false
            }]
        }),
        json!({
            "name": CMD_REVOKEUNLOCK,
            "type": 1,
            "description": "Revoke developer unlock for a user",
            "options": [{
                "type": 3,
                "name": "user_id",
                "description": "Install ID; defaults to the current support thread's user",
                "required": false
            }]
        }),
        json!({
            "name": CMD_CRASHES,
            "type": 1,
            "description": "Show recent crash reports and top signatures",
            "options": [
                {
                    "type": 3,
                    "name": "user_id",
                    "description": "Install ID; defaults to current thread's user, or global outside threads",
                    "required": false
                },
                {
                    "type": 3,
                    "name": "app_version",
                    "description": "Filter by crashing app version",
                    "required": false
                }
            ]
        }),
        json!({
            "name": CMD_DISABLEAI,
            "type": 1,
            "description": "Disable the AI responder for a user or current thread",
            "options": [{
                "type": 3,
                "name": "user_id",
                "description": "Install ID; defaults to the current support thread's user",
                "required": false
            }]
        }),
        json!({
            "name": CMD_ENABLEAI,
            "type": 1,
            "description": "Re-enable the AI responder for a user or current thread",
            "options": [{
                "type": 3,
                "name": "user_id",
                "description": "Install ID; defaults to the current support thread's user",
                "required": false
            }]
        }),
        json!({
            "name": CMD_ENABLELOGS,
            "type": 1,
            "description": "Start automated log uploads from a user's app",
            "options": [{
                "type": 3,
                "name": "user_id",
                "description": "Install ID; defaults to the current support thread's user",
                "required": false
            }]
        }),
        json!({
            "name": CMD_DISABLELOGS,
            "type": 1,
            "description": "Stop automated log uploads from a user's app",
            "options": [{
                "type": 3,
                "name": "user_id",
                "description": "Install ID; defaults to the current support thread's user",
                "required": false
            }]
        }),
    ];

    if include_translate {
        commands.push(json!({
            "name": CMD_TRANSLATE,
            "type": 1,
            "description": "Translate a support reply to the user's language",
            "options": [{
                "type": 3,
                "name": "text",
                "description": "Support message to translate",
                "required": true
            }]
        }));
    }

    commands
}

pub async fn register_for_bot(ctx: &AppContext, client: &DiscordClient, bot: SlashBot) {
    if !should_handle_slash_commands(ctx, bot) {
        return;
    }

    let include_translate = bot == SlashBot::AiResponder;
    let commands = guild_command_definitions(include_translate);
    if let Err(err) = client.register_guild_commands(&commands).await {
        tracing::warn!(
            bot = ?bot,
            error = ?err,
            "Failed to register guild slash commands"
        );
    }
}

pub async fn resolve_target_user(
    db: &DatabaseClient,
    channel_id: i64,
    optional_user_id: Option<&str>,
) -> Result<Option<User>, anyhow::Error> {
    if let Some(uid) = optional_user_id.map(str::trim).filter(|s| !s.is_empty()) {
        db.get_user_with_id(&uid.to_string()).await
    } else {
        db.get_user_with_thread(channel_id).await
    }
}

pub async fn handle_interaction(
    ctx: AppContext,
    serenity_ctx: Context,
    command: CommandInteraction,
    bot: SlashBot,
    pending_messages: Option<Arc<Mutex<HashMap<i64, i64>>>>,
) -> bool {
    let command_name = command.data.name.as_str();
    if !matches!(
        command_name,
        CMD_USERINFO
            | CMD_VERSIONS
            | CMD_STATS
            | CMD_UNLOCK
            | CMD_REVOKEUNLOCK
            | CMD_CRASHES
            | CMD_DISABLEAI
            | CMD_ENABLEAI
            | CMD_ENABLELOGS
            | CMD_DISABLELOGS
    ) {
        return false;
    }

    let invoker_id = u64::from(command.user.id) as i64;
    if !ctx.is_discord_admin(invoker_id) {
        let msg = if ctx.discord_admin_user_ids().is_empty()
            && ctx.ai_responder_human_support_user_id().is_none()
        {
            "No Discord admin users are configured. Set DISCORD_ADMIN_USER_IDS or AI_RESPONDER_HUMAN_SUPPORT_USER_ID on the backend to enable admin slash commands."
        } else {
            "You are not authorized to run this command."
        };
        send_ephemeral_immediate(&serenity_ctx, &command, msg).await;
        return true;
    }

    if let Err(err) = command
        .create_response(
            &serenity_ctx.http,
            CreateInteractionResponse::Defer(
                CreateInteractionResponseMessage::new().ephemeral(true),
            ),
        )
        .await
    {
        tracing::warn!(
            bot = ?bot,
            command = command_name,
            error = ?err,
            "Failed to defer slash command interaction"
        );
        return true;
    }

    let reply = match command_name {
        CMD_USERINFO => handle_userinfo(&ctx, &command).await,
        CMD_VERSIONS => handle_versions(&ctx, &command).await,
        CMD_STATS => handle_stats(&ctx, &command).await,
        CMD_UNLOCK => handle_unlock(&ctx, &command, invoker_id, true).await,
        CMD_REVOKEUNLOCK => handle_unlock(&ctx, &command, invoker_id, false).await,
        CMD_CRASHES => handle_crashes(&ctx, &command).await,
        CMD_DISABLEAI => handle_set_ai(&ctx, &command, pending_messages, true).await,
        CMD_ENABLEAI => handle_set_ai(&ctx, &command, pending_messages, false).await,
        CMD_ENABLELOGS => handle_set_log_collection(&ctx, &command, invoker_id, true).await,
        CMD_DISABLELOGS => handle_set_log_collection(&ctx, &command, invoker_id, false).await,
        _ => unreachable!(),
    };

    let body = match reply {
        Ok(text) => clamp_discord_reply(&text),
        Err(err) => {
            tracing::warn!(
                bot = ?bot,
                command = command_name,
                invoker_id,
                error = ?err,
                "Slash command execution failed"
            );
            clamp_discord_reply(&format!("Command /{command_name} failed: {err}"))
        }
    };

    if let Err(err) = command
        .edit_response(
            &serenity_ctx.http,
            EditInteractionResponse::new().content(body),
        )
        .await
    {
        tracing::warn!(
            bot = ?bot,
            command = command_name,
            error = ?err,
            "Failed to edit deferred slash command response"
        );
    }

    true
}

async fn send_ephemeral_immediate(
    serenity_ctx: &Context,
    command: &CommandInteraction,
    content: &str,
) {
    if let Err(err) = command
        .create_response(
            &serenity_ctx.http,
            CreateInteractionResponse::Message(
                CreateInteractionResponseMessage::new()
                    .content(clamp_discord_reply(content))
                    .ephemeral(true),
            ),
        )
        .await
    {
        tracing::warn!(
            command = %command.data.name,
            error = ?err,
            "Failed to send ephemeral slash command response"
        );
    }
}

fn option_str<'a>(command: &'a CommandInteraction, name: &str) -> Option<&'a str> {
    command
        .data
        .options
        .iter()
        .find(|opt| opt.name == name)
        .and_then(|opt| match &opt.value {
            CommandDataOptionValue::String(s) => {
                let trimmed = s.trim();
                (!trimmed.is_empty()).then_some(trimmed)
            }
            _ => None,
        })
}

fn option_i64(command: &CommandInteraction, name: &str) -> Option<i64> {
    command
        .data
        .options
        .iter()
        .find(|opt| opt.name == name)
        .and_then(|opt| match &opt.value {
            CommandDataOptionValue::Integer(n) => Some(*n),
            _ => None,
        })
}

async fn handle_userinfo(
    ctx: &AppContext,
    command: &CommandInteraction,
) -> Result<String, anyhow::Error> {
    let channel_id = u64::from(command.channel_id) as i64;
    let user_id_opt = option_str(command, "user_id");
    let Some(user) = resolve_target_user(ctx.db_client(), channel_id, user_id_opt).await? else {
        return Ok(
            "No user found. Pass `user_id` or run this inside a Roam support thread.".to_string(),
        );
    };

    let now_ms = Utc::now().timestamp_millis();
    let db = ctx.db_client();
    let message_count = db.get_user_message_count(&user.device_id).await?;
    let crash_count_30d = db
        .get_user_crash_count_since(&user.device_id, (now_ms - 30 * DAY_MS).max(0))
        .await?;
    let history = db.get_user_version_history(&user.device_id, 5).await?;

    Ok(format_userinfo(
        &user,
        message_count,
        crash_count_30d,
        &history,
    ))
}

async fn handle_versions(
    ctx: &AppContext,
    command: &CommandInteraction,
) -> Result<String, anyhow::Error> {
    let raw_days = option_i64(command, "days").unwrap_or(7);
    let active_within_days = if raw_days == 0 {
        None
    } else {
        Some(raw_days.clamp(1, 365))
    };
    let platform_filter = option_str(command, "platform");

    let now_ms = Utc::now().timestamp_millis();
    let mut rows = ctx
        .db_client()
        .get_version_breakdown(active_within_days, now_ms)
        .await?;

    if let Some(platform) = platform_filter {
        rows.retain(|row| {
            row.os_platform
                .as_deref()
                .is_some_and(|p| p.eq_ignore_ascii_case(platform))
        });
        let total: i64 = rows.iter().map(|r| r.user_count).sum();
        for row in &mut rows {
            row.share = if total > 0 {
                row.user_count as f64 / total as f64
            } else {
                0.0
            };
        }
    }

    Ok(format_versions(&rows, active_within_days, platform_filter))
}

async fn handle_stats(
    ctx: &AppContext,
    command: &CommandInteraction,
) -> Result<String, anyhow::Error> {
    let days = option_i64(command, "days").unwrap_or(30).clamp(1, 90);
    let now_ms = Utc::now().timestamp_millis();
    let today_str = utc_day_string(now_ms);
    let today = NaiveDate::parse_from_str(&today_str, "%Y-%m-%d")
        .unwrap_or_else(|_| NaiveDate::from_ymd_opt(1970, 1, 1).expect("epoch"));
    let since_day = (today - ChronoDuration::days(days - 1))
        .format("%Y-%m-%d")
        .to_string();

    let db = ctx.db_client();
    let overview = db.get_analytics_overview(now_ms).await?;
    let cohorts = db.get_cohort_retention(&since_day, None).await?;
    let crashed_devices_24h = count_crashing_devices_since(db, (now_ms - DAY_MS).max(1)).await?;
    let crashed_devices_7d = count_crashing_devices_since(db, (now_ms - 7 * DAY_MS).max(1)).await?;
    let unreviewed_crashes = count_unreviewed_crashes(db, None, None).await?;

    Ok(format_stats(
        &overview,
        &cohorts,
        today,
        days,
        crashed_devices_24h,
        crashed_devices_7d,
        unreviewed_crashes,
    ))
}

async fn handle_unlock(
    ctx: &AppContext,
    command: &CommandInteraction,
    invoker_id: i64,
    unlock: bool,
) -> Result<String, anyhow::Error> {
    let channel_id = u64::from(command.channel_id) as i64;
    let user_id_opt = option_str(command, "user_id");
    let Some(user) = resolve_target_user(ctx.db_client(), channel_id, user_id_opt).await? else {
        return Ok(
            "No user found. Pass `user_id` or run this inside a Roam support thread.".to_string(),
        );
    };

    let actor = format!("discord:{invoker_id}");
    let updated = ctx
        .set_user_developer_unlocked(&user.device_id, unlock, &actor, unlock)
        .await
        .map_err(|err| anyhow::anyhow!("{err}"))?;

    if unlock {
        let thread_note = updated
            .thread_id
            .map(|tid| format!(" and posted unlock token to <#{tid}>"))
            .unwrap_or_default();
        Ok(format!(
            "Enabled developer unlock for `{}`{thread_note}.",
            updated.device_id
        ))
    } else {
        Ok(format!(
            "Revoked developer unlock for `{}`.",
            updated.device_id
        ))
    }
}

async fn handle_crashes(
    ctx: &AppContext,
    command: &CommandInteraction,
) -> Result<String, anyhow::Error> {
    let channel_id = u64::from(command.channel_id) as i64;
    let user_id_opt = option_str(command, "user_id");
    let app_version = option_str(command, "app_version").map(ToString::to_string);
    let db = ctx.db_client();

    let (device_id, scope_label) = if let Some(uid) = user_id_opt {
        (Some(uid.to_string()), format!("user `{uid}`"))
    } else if let Some(user) = db.get_user_with_thread(channel_id).await? {
        let label = format!("user `{}`", user.device_id);
        (Some(user.device_id), label)
    } else {
        (None, "global".to_string())
    };

    let record_filter = CrashRecordFilter {
        include_dev: false,
        app_version: app_version.clone(),
        thread_id: None,
        device_id: device_id.clone(),
        since_day: None,
    };
    let report_filter = CrashReportFilter {
        device_id: device_id.clone(),
        thread_id: None,
        app_version: app_version.clone(),
        installed_version: None,
        matched_rule_id: None,
        has_crashes: None,
        since_ms: None,
    };

    let signatures = db.get_crash_signature_summary(&record_filter, 8).await?;
    let recent_reports = db.list_crash_reports(&report_filter, None, 5).await?;
    let recent_records = db.list_crash_records(&record_filter, None, 5).await?;
    let unreviewed =
        count_unreviewed_crashes(db, device_id.as_deref(), app_version.as_deref()).await?;

    Ok(format_crashes(
        &scope_label,
        app_version.as_deref(),
        unreviewed,
        &signatures,
        &recent_reports,
        &recent_records,
    ))
}

async fn handle_set_ai(
    ctx: &AppContext,
    command: &CommandInteraction,
    pending_messages: Option<Arc<Mutex<HashMap<i64, i64>>>>,
    disabled: bool,
) -> Result<String, anyhow::Error> {
    let channel_id = u64::from(command.channel_id) as i64;
    let user_id_opt = option_str(command, "user_id");
    let Some(user) = resolve_target_user(ctx.db_client(), channel_id, user_id_opt).await? else {
        return Ok(
            "No user found. Pass `user_id` or run this inside a Roam support thread.".to_string(),
        );
    };

    let updated = ctx
        .set_user_ai_disabled(&user.device_id, disabled)
        .await
        .map_err(|err| anyhow::anyhow!("{err}"))?;

    if disabled && let Some(pending) = pending_messages {
        let mut guard = pending
            .lock()
            .expect("AI responder pending mutex should not poison");
        if let Some(tid) = updated.thread_id {
            guard.remove(&tid);
        }
        guard.remove(&channel_id);
    }

    if disabled {
        Ok(format!(
            "AI responder disabled for `{}`. Use `/enableai` to turn it back on.",
            updated.device_id
        ))
    } else {
        Ok(format!(
            "AI responder re-enabled for `{}`.",
            updated.device_id
        ))
    }
}

async fn handle_set_log_collection(
    ctx: &AppContext,
    command: &CommandInteraction,
    invoker_id: i64,
    enabled: bool,
) -> Result<String, anyhow::Error> {
    let channel_id = u64::from(command.channel_id) as i64;
    let user_id_opt = option_str(command, "user_id");
    let Some(user) = resolve_target_user(ctx.db_client(), channel_id, user_id_opt).await? else {
        return Ok(
            "No user found. Pass `user_id` or run this inside a Roam support thread.".to_string(),
        );
    };

    let updated = ctx
        .set_user_log_collection_enabled(&user.device_id, enabled)
        .await
        .map_err(|err| anyhow::anyhow!("{err}"))?;
    tracing::info!(
        device_id = %updated.device_id,
        enabled,
        invoker_id,
        "Changed automated log collection"
    );

    let nudged = ctx.nudge_user_refresh(&updated).await;

    Ok(format_log_collection_reply(
        &updated.device_id,
        enabled,
        nudged,
        ctx.automated_log_retention_days(),
    ))
}

pub fn format_log_collection_reply(
    device_id: &str,
    enabled: bool,
    nudged: bool,
    retention_days: u64,
) -> String {
    let pickup = if nudged {
        "A refresh push was sent, so the app should pick this up within a minute"
    } else {
        "No push token is on file, so the app picks this up the next time it checks for messages"
    };
    if enabled {
        format!(
            "Automated log collection is now **on** for `{device_id}`. {pickup}, then uploads \
             new log lines every 15 minutes while it runs. Lines are kept for {retention_days} \
             days. Use `/disablelogs` to stop."
        )
    } else {
        format!(
            "Automated log collection is now **off** for `{device_id}`. {pickup}. Lines already \
             uploaded are deleted after {retention_days} days."
        )
    }
}

async fn count_crashing_devices_since(
    db: &DatabaseClient,
    since_ms: i64,
) -> Result<i64, anyhow::Error> {
    let count: i64 = sqlx::query_scalar(
        "SELECT COUNT(DISTINCT COALESCE(device_id, CAST(thread_id AS TEXT), user_id))
         FROM crash_records
         WHERE dev_build = 0 AND received_at_ms >= ?",
    )
    .bind(since_ms)
    .fetch_one(&db.reader_pool)
    .await?;
    Ok(count)
}

async fn count_unreviewed_crashes(
    db: &DatabaseClient,
    device_id: Option<&str>,
    app_version: Option<&str>,
) -> Result<i64, anyhow::Error> {
    let count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)
         FROM crash_reviews
         WHERE (reviewed_at_ms IS NULL OR reviewed_at_ms < latest_crash_at_ms)
           AND (?1 IS NULL OR device_id = ?1)
           AND (?2 IS NULL OR app_version = ?2)",
    )
    .bind(device_id)
    .bind(app_version)
    .fetch_one(&db.reader_pool)
    .await?;
    Ok(count)
}

pub fn clamp_discord_reply(text: &str) -> String {
    if text.chars().count() <= DISCORD_REPLY_MAX_CHARS {
        return text.to_string();
    }
    const SUFFIX: &str = "\n...(truncated)";
    let keep = DISCORD_REPLY_MAX_CHARS - SUFFIX.chars().count();
    let mut out: String = text.chars().take(keep).collect();
    out.push_str(SUFFIX);
    out
}

fn format_timestamp_ms(ms: i64) -> String {
    if ms <= 0 {
        return "unknown".to_string();
    }
    DateTime::<Utc>::from_timestamp_millis(ms)
        .map(|dt| dt.format("%Y-%m-%d %H:%M UTC").to_string())
        .unwrap_or_else(|| "unknown".to_string())
}

fn format_date_ms(ms: i64) -> String {
    if ms <= 0 {
        return "unknown".to_string();
    }
    DateTime::<Utc>::from_timestamp_millis(ms)
        .map(|dt| dt.format("%Y-%m-%d").to_string())
        .unwrap_or_else(|| "unknown".to_string())
}

pub fn format_userinfo(
    user: &User,
    message_count: i64,
    crash_count_30d: i64,
    version_history: &[UserVersionHistoryEntry],
) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "**User Info: `{}`**", user.device_id);

    let thread_str = user
        .thread_id
        .map(|tid| format!("<#{tid}> (`{tid}`)"))
        .unwrap_or_else(|| "none".to_string());
    let _ = writeln!(out, "- **Thread**: {thread_str}");

    let version_str = match (
        user.release_version.as_deref(),
        user.build_version.as_deref(),
    ) {
        (Some(rel), Some(build)) => format!("{rel} ({build})"),
        (Some(rel), None) => rel.to_string(),
        (None, Some(build)) => format!("unknown ({build})"),
        (None, None) => "unknown".to_string(),
    };
    let _ = writeln!(out, "- **App version**: {version_str}");

    let os_str = match (user.os_platform.as_deref(), user.os_version.as_deref()) {
        (Some(p), Some(v)) => format!("{p} / {v}"),
        (Some(p), None) => p.to_string(),
        (None, Some(v)) => v.to_string(),
        (None, None) => "unknown".to_string(),
    };
    let _ = writeln!(out, "- **OS**: {os_str}");
    let _ = writeln!(
        out,
        "- **Locale**: {}",
        user.user_locale.as_deref().unwrap_or("unknown")
    );
    let _ = writeln!(
        out,
        "- **First seen**: {} | **Last seen**: {}",
        format_timestamp_ms(user.first_seen_at_ms),
        format_timestamp_ms(user.last_seen_at_ms)
    );
    let _ = writeln!(
        out,
        "- **AI disabled**: {} | **APNs token**: {}",
        if user.ai_disabled { "yes" } else { "no" },
        if user.apns_token.is_some() {
            "present"
        } else {
            "absent"
        }
    );

    let unlock_str = if user.developer_unlocked {
        match (user.unlocked_by.as_deref(), user.unlocked_at_ms) {
            (Some(by), Some(ts)) => format!("yes (by `{by}` on {})", format_date_ms(ts)),
            (Some(by), None) => format!("yes (by `{by}`)"),
            (None, Some(ts)) => format!("yes (on {})", format_date_ms(ts)),
            (None, None) => "yes".to_string(),
        }
    } else {
        "no".to_string()
    };
    let _ = writeln!(out, "- **Developer unlocked**: {unlock_str}");
    let _ = writeln!(
        out,
        "- **Log collection**: {}",
        if user.log_collection_enabled {
            "on"
        } else {
            "off"
        }
    );
    let _ = writeln!(
        out,
        "- **Messages (cached)**: {message_count} | **Crashes (30d)**: {crash_count_30d}"
    );

    if !version_history.is_empty() {
        let _ = writeln!(out, "\n**Recent version transitions**");
        for entry in version_history.iter().take(5) {
            let rel = entry.release_version.as_deref().unwrap_or("unknown");
            let build = entry
                .build_version
                .as_deref()
                .map(|b| format!(" ({b})"))
                .unwrap_or_default();
            let os = match (entry.os_platform.as_deref(), entry.os_version.as_deref()) {
                (Some(p), Some(v)) => format!(" on {p} {v}"),
                (Some(p), None) => format!(" on {p}"),
                (None, Some(v)) => format!(" on {v}"),
                (None, None) => String::new(),
            };
            let _ = writeln!(
                out,
                "- {}: `{rel}`{build}{os}",
                format_date_ms(entry.seen_at_ms)
            );
        }
    }

    clamp_discord_reply(out.trim_end())
}

pub fn format_versions(
    rows: &[VersionBreakdownRow],
    days: Option<i64>,
    platform_filter: Option<&str>,
) -> String {
    let window = match days {
        Some(d) => format!("last {d}d"),
        None => "all time".to_string(),
    };
    let total: i64 = rows.iter().map(|r| r.user_count).sum();
    let platform_note = platform_filter
        .map(|p| format!(", platform: `{p}`"))
        .unwrap_or_default();

    let mut out = String::new();
    let _ = writeln!(
        out,
        "**Active App Versions ({window}{platform_note})**\nTotal active users: **{total}**"
    );

    if rows.is_empty() {
        let _ = writeln!(out, "No users matched the selected filters.");
        return clamp_discord_reply(out.trim_end());
    }

    const MAX_ROWS: usize = 20;
    for row in rows.iter().take(MAX_ROWS) {
        let pct = row.share * 100.0;
        let platform_suffix = match (&platform_filter, row.os_platform.as_deref()) {
            (None, Some(p)) => format!(" ({p})"),
            _ => String::new(),
        };
        let _ = writeln!(
            out,
            "- `{}`{platform_suffix}: **{}** ({pct:.1}%)",
            row.release_version, row.user_count
        );
    }

    if rows.len() > MAX_ROWS {
        let remaining_rows = rows.len() - MAX_ROWS;
        let remaining_users: i64 = rows[MAX_ROWS..].iter().map(|r| r.user_count).sum();
        let _ = writeln!(
            out,
            "- ... and {remaining_rows} more version buckets ({remaining_users} users)"
        );
    }

    clamp_discord_reply(out.trim_end())
}

fn aggregate_cohort_retention(
    cohorts: &[CohortRetentionRow],
    today: NaiveDate,
    offset_days: i64,
    extract: impl Fn(&CohortRetentionRow) -> i64,
) -> Option<(i64, i64, f64)> {
    let cutoff = today - ChronoDuration::days(offset_days);
    let mut size = 0i64;
    let mut retained = 0i64;
    for row in cohorts {
        let Ok(day) = NaiveDate::parse_from_str(&row.cohort_day, "%Y-%m-%d") else {
            continue;
        };
        if day <= cutoff {
            size += row.cohort_size;
            retained += extract(row);
        }
    }
    if size > 0 {
        Some((retained, size, (retained as f64 / size as f64) * 100.0))
    } else {
        None
    }
}

fn format_crash_free(active: i64, crashed: i64) -> String {
    if active <= 0 {
        return "n/a".to_string();
    }
    let clean = (active - crashed).max(0);
    let pct = (clean as f64 / active as f64) * 100.0;
    format!("{pct:.2}% ({crashed} affected)")
}

pub fn format_stats(
    overview: &AnalyticsOverview,
    cohorts: &[CohortRetentionRow],
    today: NaiveDate,
    days: i64,
    crashed_devices_24h: i64,
    crashed_devices_7d: i64,
    unreviewed_crashes: i64,
) -> String {
    let mut out = String::new();
    let _ = writeln!(
        out,
        "**Roam Usage & Health Overview ({days}d retention window)**"
    );

    let stickiness = if overview.mau > 0 {
        format!(
            " ({:.1}% DAU/MAU)",
            (overview.dau as f64 / overview.mau as f64) * 100.0
        )
    } else {
        String::new()
    };
    let _ = writeln!(
        out,
        "- **Active users**: DAU **{}** | WAU **{}** | MAU **{}**{stickiness}",
        overview.dau, overview.wau, overview.mau
    );
    let _ = writeln!(
        out,
        "- **Tracked users**: **{}** total | **{}** with threads | **{}** dev-unlocked",
        overview.total_users, overview.users_with_threads, overview.developer_unlocked_users
    );
    let _ = writeln!(
        out,
        "- **New users**: **{}** today | **{}** (7d) | **{}** (30d)",
        overview.new_users_today, overview.new_users_7d, overview.new_users_30d
    );
    let _ = writeln!(
        out,
        "- **Crash-free rate**: DAU {} | WAU {}",
        format_crash_free(overview.dau, crashed_devices_24h),
        format_crash_free(overview.wau, crashed_devices_7d)
    );
    let _ = writeln!(
        out,
        "- **Crashes**: **{}** (24h) | **{}** (7d) | **{}** unreviewed in queue",
        overview.crashes_24h, overview.crashes_7d, unreviewed_crashes
    );
    let _ = writeln!(
        out,
        "- **Diagnostic uploads (7d)**: **{}**",
        overview.diagnostic_uploads_7d
    );

    let d1 = aggregate_cohort_retention(cohorts, today, 1, |r| r.d1_retained);
    let d7 = aggregate_cohort_retention(cohorts, today, 7, |r| r.d7_retained);
    let d30 = aggregate_cohort_retention(cohorts, today, 30, |r| r.d30_retained);

    let fmt_ret = |label: &str, val: Option<(i64, i64, f64)>| match val {
        Some((ret, size, pct)) => format!("{label}: **{pct:.1}%** ({ret}/{size})"),
        None => format!("{label}: n/a"),
    };
    let _ = writeln!(
        out,
        "- **Cohort retention**: {} | {} | {}",
        fmt_ret("D1", d1),
        fmt_ret("D7", d7),
        fmt_ret("D30", d30)
    );

    clamp_discord_reply(out.trim_end())
}

pub fn format_crashes(
    scope_label: &str,
    app_version: Option<&str>,
    unreviewed_count: i64,
    signatures: &[CrashSignatureSummary],
    recent_reports: &[CrashReport],
    recent_records: &[CrashRecord],
) -> String {
    let mut out = String::new();
    let ver_note = app_version
        .map(|v| format!(", app_version: `{v}`"))
        .unwrap_or_default();
    let _ = writeln!(
        out,
        "**Crash Summary ({scope_label}{ver_note})**\nUnreviewed queue: **{unreviewed_count}**"
    );

    if signatures.is_empty() && recent_reports.is_empty() && recent_records.is_empty() {
        let _ = writeln!(out, "No non-dev crashes found for this filter.");
        return clamp_discord_reply(out.trim_end());
    }

    if !signatures.is_empty() {
        let _ = writeln!(out, "\n**Top crash signatures**");
        for sig in signatures.iter().take(6) {
            let rule = sig.matched_rule_id.as_deref().unwrap_or("unmatched");
            let ver = sig.app_version.as_deref().unwrap_or("unknown");
            let detail = match (
                sig.exception_type,
                sig.signal,
                sig.termination_code.as_deref(),
            ) {
                (_, _, Some(code)) => format!("code `{code}`"),
                (Some(exc), Some(s), None) => format!("exc {exc}/sig {s}"),
                (Some(exc), None, None) => format!("exc {exc}"),
                (None, Some(s), None) => format!("sig {s}"),
                (None, None, None) => "no code".to_string(),
            };
            let _ = writeln!(
                out,
                "- `{rule}` (`{ver}`, {detail}): **{}** crashes, **{}** devices, last {}",
                sig.crash_count,
                sig.affected_devices,
                format_date_ms(sig.latest_received_at_ms)
            );
        }
    }

    if !recent_reports.is_empty() {
        let _ = writeln!(out, "\n**Recent crash reports**");
        for rep in recent_reports.iter().take(5) {
            let ver = rep.app_version.as_deref().unwrap_or("unknown");
            let dev = rep.device_type.as_deref().unwrap_or("unknown");
            let rule = rep
                .matched_rule_id
                .as_deref()
                .map(|r| format!(" [{r}]"))
                .unwrap_or_default();
            let summary = rep
                .summary
                .as_deref()
                .map(|s| {
                    let first_line = s.lines().next().unwrap_or("").trim();
                    if first_line.is_empty() {
                        String::new()
                    } else {
                        let clipped: String = first_line.chars().take(80).collect();
                        format!(": {clipped}")
                    }
                })
                .unwrap_or_default();
            let _ = writeln!(
                out,
                "- {} `{ver}` ({dev}){rule} (`{}`){summary}",
                format_date_ms(rep.received_at_ms),
                rep.id
            );
        }
    } else if !recent_records.is_empty() {
        let _ = writeln!(out, "\n**Recent crash records**");
        for rec in recent_records.iter().take(5) {
            let ver = rec.app_version.as_deref().unwrap_or("unknown");
            let dev = rec.device_type.as_deref().unwrap_or("unknown");
            let rule = rec
                .matched_rule_id
                .as_deref()
                .map(|r| format!(" [{r}]"))
                .unwrap_or_default();
            let code = rec
                .termination_code
                .as_deref()
                .map(|c| format!(" `{c}`"))
                .unwrap_or_default();
            let _ = writeln!(out, "- {} `{ver}` ({dev}){rule}{code}", rec.crash_day);
        }
    }

    clamp_discord_reply(out.trim_end())
}

#[cfg(test)]
mod tests {
    use std::str::FromStr;

    use sqlx::sqlite::{SqliteConnectOptions, SqlitePoolOptions};

    use super::*;
    use crate::database::{DeviceInfo, UserUpdate};

    async fn test_db() -> (DatabaseClient, tempfile::TempDir) {
        let dir = tempfile::tempdir().expect("tempdir");
        let db_path = dir.path().join("slash_test.db");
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

    #[test]
    fn should_handle_slash_commands_routing() {
        assert!(should_handle_slash_commands_for(
            "auto",
            true,
            SlashBot::AiResponder
        ));
        assert!(!should_handle_slash_commands_for(
            "auto",
            true,
            SlashBot::Bridge
        ));
        assert!(!should_handle_slash_commands_for(
            "auto",
            false,
            SlashBot::AiResponder
        ));
        assert!(should_handle_slash_commands_for(
            "auto",
            false,
            SlashBot::Bridge
        ));

        assert!(should_handle_slash_commands_for(
            "ai",
            false,
            SlashBot::AiResponder
        ));
        assert!(!should_handle_slash_commands_for(
            "ai",
            false,
            SlashBot::Bridge
        ));

        assert!(!should_handle_slash_commands_for(
            "bridge",
            true,
            SlashBot::AiResponder
        ));
        assert!(should_handle_slash_commands_for(
            "bridge",
            true,
            SlashBot::Bridge
        ));
    }

    #[test]
    fn guild_command_definitions_match_discord_schema() {
        let with_translate = guild_command_definitions(true);
        let without_translate = guild_command_definitions(false);

        let names_with: Vec<&str> = with_translate
            .iter()
            .map(|c| c["name"].as_str().expect("name"))
            .collect();
        assert_eq!(
            names_with,
            vec![
                "userinfo",
                "versions",
                "stats",
                "unlock",
                "revokeunlock",
                "crashes",
                "disableai",
                "enableai",
                "enablelogs",
                "disablelogs",
                "translate",
            ]
        );
        assert_eq!(without_translate.len(), 10);
        assert!(!without_translate.iter().any(|c| c["name"] == "translate"));

        for cmd in &with_translate {
            let name = cmd["name"].as_str().expect("command name");
            let desc = cmd["description"].as_str().expect("command description");
            assert!(!name.is_empty() && name.len() <= 32);
            assert!(name.chars().all(|ch| ch.is_ascii_lowercase()
                || ch.is_ascii_digit()
                || ch == '-'
                || ch == '_'));
            assert!(!desc.is_empty() && desc.chars().count() <= 100);
            assert!(!desc.contains('\u{2014}'));
            assert_eq!(cmd["type"].as_i64(), Some(1));

            if let Some(options) = cmd.get("options").and_then(Value::as_array) {
                for opt in options {
                    let opt_name = opt["name"].as_str().expect("option name");
                    let opt_desc = opt["description"].as_str().expect("option desc");
                    assert!(!opt_name.is_empty() && opt_name.len() <= 32);
                    assert!(
                        opt_name
                            .chars()
                            .all(|ch| ch.is_ascii_lowercase() || ch.is_ascii_digit() || ch == '_')
                    );
                    assert!(!opt_desc.is_empty() && opt_desc.chars().count() <= 100);
                    assert!(!opt_desc.contains('\u{2014}'));
                }
            }
        }
    }

    #[test]
    fn formatters_stay_within_limit_and_have_no_em_dashes() {
        let user = User {
            device_id: "install-abc-123".to_string(),
            thread_id: Some(987654321),
            apns_token: Some("apns-tok".to_string()),
            device_info: None,
            ai_disabled: true,
            first_seen_at_ms: 1_770_000_000_000,
            last_seen_at_ms: 1_775_000_000_000,
            release_version: Some("1.60.0".to_string()),
            build_version: Some("420".to_string()),
            os_platform: Some("iOS".to_string()),
            os_version: Some("18.4".to_string()),
            user_locale: Some("en_US".to_string()),
            developer_unlocked: true,
            unlocked_at_ms: Some(1_774_000_000_000),
            unlocked_by: Some("discord:42".to_string()),
            messages_synced_at_ms: None,
            history_exhausted: false,
            log_collection_enabled: true,
        };
        let history = vec![UserVersionHistoryEntry {
            id: 1,
            device_id: user.device_id.clone(),
            release_version: Some("1.60.0".to_string()),
            build_version: Some("420".to_string()),
            os_platform: Some("iOS".to_string()),
            os_version: Some("18.4".to_string()),
            user_locale: Some("en_US".to_string()),
            seen_at_ms: 1_775_000_000_000,
        }];
        let userinfo = format_userinfo(&user, 14, 2, &history);
        assert!(userinfo.chars().count() <= DISCORD_REPLY_MAX_CHARS);
        assert!(!userinfo.contains('\u{2014}'));
        assert!(userinfo.contains("install-abc-123"));
        assert!(userinfo.contains("1.60.0 (420)"));
        assert!(userinfo.contains("present"));
        assert!(userinfo.contains("Messages (cached)**: 14"));
        assert!(userinfo.contains("Crashes (30d)**: 2"));
        assert!(userinfo.contains("Log collection**: on"));

        for (enabled, nudged) in [(true, true), (false, false)] {
            let reply = format_log_collection_reply("install-abc-123", enabled, nudged, 7);
            assert!(reply.chars().count() <= DISCORD_REPLY_MAX_CHARS);
            assert!(!reply.contains('\u{2014}'));
            assert!(reply.contains("install-abc-123"));
            assert!(reply.contains("7 days"));
            assert!(reply.contains(if enabled { "**on**" } else { "**off**" }));
        }

        let versions_rows: Vec<VersionBreakdownRow> = (0..30)
            .map(|i| VersionBreakdownRow {
                release_version: format!("1.{i}.0"),
                os_platform: Some("iOS".to_string()),
                user_count: 100 - i as i64,
                share: 0.03,
            })
            .collect();
        let versions = format_versions(&versions_rows, Some(7), None);
        assert!(versions.chars().count() <= DISCORD_REPLY_MAX_CHARS);
        assert!(!versions.contains('\u{2014}'));
        assert!(versions.contains("last 7d"));
        assert!(versions.contains("10 more version buckets"));

        let overview = AnalyticsOverview {
            total_users: 12000,
            users_with_threads: 420,
            developer_unlocked_users: 15,
            dau: 2500,
            wau: 6000,
            mau: 10000,
            new_users_today: 45,
            new_users_7d: 310,
            new_users_30d: 1250,
            crashes_24h: 12,
            crashes_7d: 75,
            diagnostic_uploads_7d: 90,
        };
        let today = NaiveDate::from_ymd_opt(2026, 10, 15).unwrap();
        let cohorts = vec![
            CohortRetentionRow {
                cohort_day: "2026-09-10".to_string(),
                cohort_size: 100,
                d1_retained: 60,
                d7_retained: 40,
                d14_retained: 30,
                d30_retained: 25,
                d1_rate: 0.6,
                d7_rate: 0.4,
                d14_rate: 0.3,
                d30_rate: 0.25,
            },
            CohortRetentionRow {
                cohort_day: "2026-10-15".to_string(),
                cohort_size: 50,
                d1_retained: 0,
                d7_retained: 0,
                d14_retained: 0,
                d30_retained: 0,
                d1_rate: 0.0,
                d7_rate: 0.0,
                d14_rate: 0.0,
                d30_rate: 0.0,
            },
        ];
        let stats = format_stats(&overview, &cohorts, today, 30, 5, 24, 3);
        assert!(stats.chars().count() <= DISCORD_REPLY_MAX_CHARS);
        assert!(!stats.contains('\u{2014}'));
        assert!(stats.contains("DAU **2500**"));
        assert!(stats.contains("D1: **60.0%** (60/100)"));
        assert!(stats.contains("D30: **25.0%** (25/100)"));
        assert!(stats.contains("**3** unreviewed"));

        let sigs = vec![CrashSignatureSummary {
            matched_rule_id: Some("watch-timeout".to_string()),
            exception_type: Some(10),
            signal: Some(9),
            termination_code: Some("0xdead10cc".to_string()),
            app_version: Some("1.60.0".to_string()),
            crash_count: 14,
            affected_devices: 8,
            latest_received_at_ms: 1_775_000_000_000,
        }];
        let reports = vec![CrashReport {
            id: "rep-1".to_string(),
            upload_id: None,
            device_id: "install-abc-123".to_string(),
            thread_id: Some(987654321),
            discord_message_id: None,
            received_at_ms: 1_775_000_000_000,
            symbolicated_at_ms: 1_775_000_001_000,
            app_version: Some("1.60.0".to_string()),
            app_build_version: Some("420".to_string()),
            installed_version: Some("1.60.0".to_string()),
            device_type: Some("iPhone16,1".to_string()),
            os_version: Some("iOS 18.4".to_string()),
            exception_type: Some(10),
            signal: Some(9),
            termination_code: Some("0xdead10cc".to_string()),
            matched_rule_id: Some("watch-timeout".to_string()),
            fix_status: None,
            has_crashes: true,
            has_hangs: false,
            report_path: "crashes/rep-1.txt".to_string(),
            report_bytes: 1234,
            summary: Some("EXC_CRASH in background refresh".to_string()),
        }];
        let crashes = format_crashes("global", Some("1.60.0"), 3, &sigs, &reports, &[]);
        assert!(crashes.chars().count() <= DISCORD_REPLY_MAX_CHARS);
        assert!(!crashes.contains('\u{2014}'));
        assert!(crashes.contains("watch-timeout"));
        assert!(crashes.contains("rep-1"));

        let huge = "x".repeat(5000);
        let clamped = clamp_discord_reply(&huge);
        assert_eq!(clamped.chars().count(), DISCORD_REPLY_MAX_CHARS);
        assert!(clamped.ends_with("...(truncated)"));
    }

    #[tokio::test]
    async fn resolve_target_user_by_id_and_by_thread() {
        let (db, _dir) = test_db().await;
        let now_ms = 1_775_000_000_000;
        db.ensure_user_row(
            "dev-one",
            &UserUpdate {
                thread_id: Some(555_001),
                apns_token: None,
                device_info: Some(DeviceInfo {
                    user_id: None,
                    build_version: Some("100".to_string()),
                    release_version: Some("1.59".to_string()),
                    os_platform: Some("iOS".to_string()),
                    os_version: Some("18.3".to_string()),
                    user_locale: Some("en_US".to_string()),
                }),
            },
            now_ms,
        )
        .await
        .expect("insert user 1");

        db.ensure_user_row("dev-two", &UserUpdate::default(), now_ms)
            .await
            .expect("insert user 2");

        let by_thread = resolve_target_user(&db, 555_001, None)
            .await
            .expect("lookup by thread")
            .expect("user exists");
        assert_eq!(by_thread.device_id, "dev-one");

        let by_id = resolve_target_user(&db, 999_999, Some(" dev-two "))
            .await
            .expect("lookup by id")
            .expect("user exists");
        assert_eq!(by_id.device_id, "dev-two");

        let missing = resolve_target_user(&db, 999_999, None)
            .await
            .expect("lookup missing");
        assert!(missing.is_none());
    }
}
