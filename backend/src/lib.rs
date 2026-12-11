use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use anyhow::Context;
use apns::ApnsClient;
use database::{CachedMessage, DatabaseClient, DeviceInfo, User, UserUpdate};
use discord::{DiscordClient, DiscordMessage, DiscordMessageOptions, SUPPORT_ONLY_PREFIX};
use presence::{PresenceClient, UserPresenceInfo};
use server::ApiError;

use crate::symbolicate::{DsymUploadMetadata, StoredDsymArchive, SymbolicationClient};

pub mod activity;
pub mod ai_responder;
pub mod apns;
pub mod appletv_icons;
pub mod attest;
pub mod auth;
pub mod cli;
pub mod crash_records;
pub mod crash_rules;
pub mod database;
pub mod database_analytics;
pub mod discord;
pub mod ecp_keys;
pub mod gateway;
pub mod logging;
pub mod presence;
pub mod server;
pub mod slash_commands;
pub mod symbolicate;
pub mod tasks;
pub mod tls;
mod utils;

pub type UserId = String;

#[derive(Clone)]
pub struct AppContext {
    db_client: DatabaseClient,
    activity_coalescer: activity::ActivityCoalescer,
    presence_info: PresenceClient,
    discord_client: DiscordClient,
    symbolicate_client: symbolicate::SymbolicationClient,
    apns_client: ApnsClient,
    user_create_lock: Arc<tokio::sync::Mutex<()>>,
    discord_token: String,
    discord_bot_id: i64,
    backend_url: String,
    apns_disabled: bool,
    crash_api_key: String,
    legacy_app_api_key: Option<String>,
    ecp_auth_keys: Arc<ecp_keys::EcpAuthKeyMap>,
    ecp_decoy_secret: Arc<Vec<u8>>,
    attest_policy: Arc<attest::AttestPolicy>,
    app_session_ttl: Duration,
    message_hourly_limit: u32,
    legacy_hourly_limit: u32,
    unattested_hourly_limit: u32,
    app_attest_fallback_enabled: bool,
    rate_limiter: auth::RateLimiter,
    data_dir: PathBuf,
    port: u16,
    ai_responder_enabled: bool,
    ai_responder_discord_client: Option<DiscordClient>,
    ai_responder_discord_token: Option<String>,
    ai_responder_discord_bot_id: Option<i64>,
    ai_responder_human_support_user_id: Option<i64>,
    openai_api_key: Option<String>,
    ai_responder_model: String,
    ai_responder_delay: Duration,
    ai_responder_docs: Arc<ai_responder::DocsIndex>,
    discord_post_crashes: bool,
    slash_commands_bot: String,
    discord_admin_user_ids: Arc<Vec<i64>>,
    log_retention_days: u64,
    automated_log_retention_days: u64,
}

impl AppContext {
    pub async fn new(cli: cli::RoamCli) -> anyhow::Result<Self> {
        let db_client = DatabaseClient::new(&cli)
            .await
            .context("Error creating database client")?;
        let dsym_dir = cli.dsym_dir().await.context("Error getting dsym dir")?;

        let discord_client = DiscordClient::new(
            cli.discord_token.clone(),
            cli.discord_help_channel,
            cli.discord_guild_id,
        );
        let ai_responder_discord_client = cli.ai_responder_discord_token.as_ref().map(|token| {
            DiscordClient::new(
                token.clone(),
                cli.discord_help_channel,
                cli.discord_guild_id,
            )
        });
        let ai_responder_docs = ai_responder::DocsIndex::load(&cli.ai_responder_docs_dir)
            .unwrap_or_else(|err| {
                tracing::warn!(
                    error = ?err,
                    docs_dir = %cli.ai_responder_docs_dir,
                    "Could not load AI responder docs directory; using bundled fallback docs"
                );
                ai_responder::DocsIndex::fallback()
            });
        let apns_client = ApnsClient::new(
            cli.apns_key_id,
            cli.apns_team_id,
            cli.apns_bundle_id,
            cli.apns_private_key,
        )
        .context("Error creating APNS client")?;
        let ecp_auth_keys = ecp_keys::EcpAuthKeyMap::from_env_value(cli.ecp_auth_keys.as_deref())
            .context("Error loading ECP_AUTH_KEYS")?;
        tracing::info!(
            version = ecp_auth_keys.version,
            ranges = ecp_auth_keys.keys.len(),
            "Loaded the ECP auth key map"
        );
        let ecp_decoy_secret = match cli.ecp_decoy_secret.filter(|secret| !secret.is_empty()) {
            Some(secret) => secret.into_bytes(),
            None => {
                tracing::warn!(
                    "ECP_DECOY_SECRET is unset; decoy keys will change when the server restarts"
                );
                auth::random_token().into_bytes()
            }
        };

        Ok(Self {
            db_client,
            activity_coalescer: activity::ActivityCoalescer::new(),
            discord_client,
            apns_client,
            discord_bot_id: cli.discord_bot_id,
            discord_token: cli.discord_token,
            backend_url: cli.backend_url,
            crash_api_key: cli.crash_api_key,
            legacy_app_api_key: cli.legacy_app_api_key,
            ecp_auth_keys: Arc::new(ecp_auth_keys),
            ecp_decoy_secret: Arc::new(ecp_decoy_secret),
            attest_policy: Arc::new(attest::AttestPolicy {
                team_id: cli.app_attest_team_id,
                bundle_ids: cli.app_attest_bundle_ids,
                allow_development: cli.app_attest_allow_development,
            }),
            app_session_ttl: Duration::from_secs(cli.app_session_ttl_seconds),
            message_hourly_limit: cli.message_hourly_limit,
            legacy_hourly_limit: cli.legacy_hourly_limit,
            unattested_hourly_limit: cli.unattested_hourly_limit,
            app_attest_fallback_enabled: cli.app_attest_fallback_enabled,
            rate_limiter: auth::RateLimiter::default(),
            user_create_lock: Arc::new(tokio::sync::Mutex::new(())),
            presence_info: Default::default(),
            port: cli.port,
            symbolicate_client: symbolicate::SymbolicationClient::new(dsym_dir),
            data_dir: cli.data_dir.clone().into(),
            apns_disabled: cli.apns_disabled,
            ai_responder_enabled: cli.ai_responder_enabled,
            ai_responder_discord_client,
            ai_responder_discord_token: cli.ai_responder_discord_token,
            ai_responder_discord_bot_id: cli.ai_responder_discord_bot_id,
            ai_responder_human_support_user_id: cli.ai_responder_human_support_user_id,
            openai_api_key: cli.openai_api_key,
            ai_responder_model: cli.ai_responder_model,
            ai_responder_delay: Duration::from_secs(cli.ai_responder_delay_seconds),
            ai_responder_docs: Arc::new(ai_responder_docs),
            discord_post_crashes: cli.discord_post_crashes,
            slash_commands_bot: cli.slash_commands_bot,
            discord_admin_user_ids: Arc::new(cli.discord_admin_user_ids),
            log_retention_days: cli.log_retention_days,
            automated_log_retention_days: cli.automated_log_retention_days,
        })
    }

    pub fn db_client(&self) -> &DatabaseClient {
        &self.db_client
    }

    pub fn activity_coalescer(&self) -> &activity::ActivityCoalescer {
        &self.activity_coalescer
    }

    pub fn discord_post_crashes(&self) -> bool {
        self.discord_post_crashes
    }

    pub fn slash_commands_bot(&self) -> &str {
        &self.slash_commands_bot
    }

    pub fn discord_admin_user_ids(&self) -> &[i64] {
        &self.discord_admin_user_ids
    }

    pub fn is_discord_admin(&self, user_id: i64) -> bool {
        if self.discord_admin_user_ids.is_empty() {
            self.ai_responder_human_support_user_id == Some(user_id)
        } else {
            self.discord_admin_user_ids.contains(&user_id)
        }
    }

    pub fn log_retention_days(&self) -> u64 {
        self.log_retention_days
    }

    pub fn automated_log_retention_days(&self) -> u64 {
        self.automated_log_retention_days
    }

    pub fn symbolicate_client(&self) -> &SymbolicationClient {
        &self.symbolicate_client
    }

    pub fn data_dir(&self) -> &Path {
        &self.data_dir
    }

    pub fn discord_client(&self) -> &DiscordClient {
        &self.discord_client
    }

    pub fn apns_client(&self) -> &ApnsClient {
        &self.apns_client
    }

    pub fn discord_token(&self) -> &str {
        &self.discord_token
    }

    pub fn discord_bot_id(&self) -> i64 {
        self.discord_bot_id
    }

    pub fn backend_url(&self) -> &str {
        &self.backend_url
    }

    pub fn crash_api_key(&self) -> &str {
        &self.crash_api_key
    }

    pub fn legacy_app_api_key(&self) -> Option<&str> {
        self.legacy_app_api_key.as_deref()
    }

    pub fn ecp_auth_keys(&self) -> &ecp_keys::EcpAuthKeyMap {
        &self.ecp_auth_keys
    }

    pub fn ecp_decoy_secret(&self) -> &[u8] {
        &self.ecp_decoy_secret
    }

    pub fn attest_policy(&self) -> &attest::AttestPolicy {
        &self.attest_policy
    }

    pub fn app_session_ttl(&self) -> Duration {
        self.app_session_ttl
    }

    pub fn message_hourly_limit(&self) -> u32 {
        self.message_hourly_limit
    }

    pub fn legacy_hourly_limit(&self) -> u32 {
        self.legacy_hourly_limit
    }

    pub fn unattested_hourly_limit(&self) -> u32 {
        self.unattested_hourly_limit
    }

    pub fn app_attest_fallback_enabled(&self) -> bool {
        self.app_attest_fallback_enabled
    }

    pub fn rate_limiter(&self) -> &auth::RateLimiter {
        &self.rate_limiter
    }

    pub fn ai_responder_enabled(&self) -> bool {
        self.ai_responder_enabled
    }

    pub fn ai_responder_discord_client(&self) -> Option<&DiscordClient> {
        self.ai_responder_discord_client.as_ref()
    }

    pub fn ai_responder_discord_token(&self) -> Option<&str> {
        self.ai_responder_discord_token.as_deref()
    }

    pub fn ai_responder_discord_bot_id(&self) -> Option<i64> {
        self.ai_responder_discord_bot_id
    }

    pub fn ai_responder_human_support_user_id(&self) -> Option<i64> {
        self.ai_responder_human_support_user_id
    }

    pub fn openai_api_key(&self) -> Option<&str> {
        self.openai_api_key.as_deref()
    }

    pub fn ai_responder_model(&self) -> &str {
        &self.ai_responder_model
    }

    pub fn ai_responder_delay(&self) -> Duration {
        self.ai_responder_delay
    }

    pub fn ai_responder_docs(&self) -> Arc<ai_responder::DocsIndex> {
        self.ai_responder_docs.clone()
    }

    async fn presence_info(&self, device_id: &UserId) -> UserPresenceInfo {
        self.presence_info.get_user_presence_info(device_id).await
    }

    async fn store_dsym_zip(
        &self,
        metadata: DsymUploadMetadata,
        zip_path: PathBuf,
    ) -> Result<StoredDsymArchive, ApiError> {
        self.symbolicate_client
            .store_dsym_zip_file_with_metadata(Some(metadata), zip_path)
            .await
            .map_err(ApiError::SymbolicationError)
    }
}

impl AppContext {
    async fn send_pushes(&self) -> anyhow::Result<()> {
        if self.apns_disabled {
            return Ok(());
        }
        tracing::info!("Sending pushes");
        let last_alerted_message = self
            .db_client
            .get_last_alerted_message()
            .await?
            .context("Error getting last alerted message")?;
        let threads = self
            .discord_client
            .get_active_threads_updated_since(Some(last_alerted_message))
            .await
            .context("Error getting active threads")?;

        let max_alerted_message = threads
            .iter()
            .map(|thread| thread.last_message_id)
            .max()
            .unwrap_or(last_alerted_message)
            .max(last_alerted_message);

        self.db_client
            .set_last_alerted_message(max_alerted_message)
            .await
            .context("Error setting last alerted message")?;

        tracing::info!(
            "Found {} active threads since {}. Last Message Ids: {:?}",
            threads.len(),
            last_alerted_message,
            threads
                .iter()
                .map(|thread| &thread.last_message_id)
                .collect::<Vec<_>>()
        );

        for thread in threads {
            let user = self
                .db_client
                .get_user_with_thread(thread.id)
                .await
                .context("Error getting user")?;
            let Some(user) = user else {
                tracing::warn!("No user found for thread {}", thread.id);
                continue;
            };
            let messages = self
                .discord_client
                .get_messages_in_thread(thread.id, Some(last_alerted_message))
                .await
                .context("Error getting messages in thread for user")?;

            tracing::info!(
                "Found {} notifiable messages in thread {} since {}. Last Message Ids: {:?}",
                messages.len(),
                thread.id,
                last_alerted_message,
                messages
                    .iter()
                    .map(|message| &message.id)
                    .collect::<Vec<_>>()
            );

            let Some(apns_token) = user.apns_token.as_ref() else {
                tracing::info!("No APNS token found for user {}", user.device_id);
                continue;
            };

            self.apns_client
                .send_background_push_notification(apns_token, "CHECK_MESSAGES")
                .await?;

            for message in messages.into_iter().filter(|message| !message.is_hidden()) {
                if let Err(err) = self.notify_user(&user, message).await {
                    tracing::warn!("Error sending apple alerts: {:?}", err);
                }
            }
        }

        Ok(())
    }

    async fn notify_self_typing(&self, user: &User) -> anyhow::Result<()> {
        self.presence_info
            .notify_self_typing(user.device_id.clone())
            .await?;
        Ok(())
    }

    async fn notify_support_typing(&self, user: &User) -> anyhow::Result<()> {
        self.presence_info
            .notify_support_typing(user.device_id.clone())
            .await;
        if let Some(apns_token) = user.apns_token.as_ref() {
            if let Err(err) = self
                .apns_client
                .send_background_push_notification(apns_token, "TYPING_ALERT")
                .await
            {
                self.handle_apns_error(&err, user).await?;
                return Err(err.into());
            }
        } else {
            tracing::info!("No APNS token found for user {}", user.device_id);
        }
        Ok(())
    }

    async fn notify_user(&self, user: &User, message: DiscordMessage) -> anyhow::Result<()> {
        if self.apns_disabled {
            return Ok(());
        }
        let apns_token = user
            .apns_token
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("No APNS token found for user {}", user.device_id))?;
        if message.author.id == self.discord_bot_id
            || message.suppress_notification()
            || message.is_hidden()
        {
            tracing::info!(
                "Skipping foreground push notification for message: {}",
                message.content,
            );
            return Ok(());
        } else {
            tracing::info!(
                "Sending foreground push notification for message: {} to {}",
                message.content,
                apns_token
            );
        }

        tracing::info!(
            "Sending foreground push notification for message: {} to {}",
            message.content,
            apns_token
        );

        if let Err(err) = self
            .apns_client
            .send_push_notification(
                apns_token,
                "Message from roam",
                &message.normalize().content,
            )
            .await
        {
            tracing::error!("Error sending push notification: {:?}", err);
            self.handle_apns_error(&err, user).await?;
        } else {
            tracing::info!("Push notification sent successfully");
        }
        Ok(())
    }
    /// Sends a silent push so the app polls `/updates` now rather than at its
    /// next foreground. Returns whether a push went out.
    pub async fn nudge_user_refresh(&self, user: &User) -> bool {
        let Some(apns_token) = user.apns_token.as_ref().filter(|_| !self.apns_disabled) else {
            return false;
        };
        match self
            .apns_client
            .send_background_push_notification(apns_token, "REFRESH")
            .await
        {
            Ok(()) => true,
            Err(err) => {
                tracing::warn!(device_id = %user.device_id, error = ?err, "Refresh push failed");
                if let Err(err) = self.handle_apns_error(&err, user).await {
                    tracing::warn!(error = ?err, "Failed to clear rejected APNs token");
                }
                false
            }
        }
    }

    async fn handle_apns_error(&self, err: &apns::ApnsError, user: &User) -> anyhow::Result<()> {
        if matches!(
            err.a2_reason(),
            Some(
                a2::ErrorReason::Unregistered
                    | a2::ErrorReason::BadDeviceToken
                    | a2::ErrorReason::DeviceTokenNotForTopic
            )
        ) {
            self.db_client.clear_user_apns(&user.device_id).await?;
        }
        Ok(())
    }

    pub async fn refresh_user(
        &self,
        mut user: database::User,
        apns_token: Option<&String>,
        installation_info: &Option<DeviceInfo>,
    ) -> Result<database::User, ApiError> {
        let now_ms = chrono::Utc::now().timestamp_millis();
        let old_apns_token = user.apns_token.clone();
        let old_installation_info = user.device_info.clone().map(|it| it.0);
        if (apns_token.is_some() && apns_token != old_apns_token.as_ref())
            || (installation_info != &old_installation_info && installation_info.is_some())
        {
            user = self
                .db_client()
                .ensure_user_row(
                    &user.device_id,
                    &UserUpdate {
                        apns_token: apns_token.cloned(),
                        device_info: installation_info.clone(),
                        ..Default::default()
                    },
                    now_ms,
                )
                .await
                .map_err(ApiError::DatabaseError)?;
        }

        if let Err(err) = self
            .activity_coalescer
            .record(
                self.db_client(),
                &user.device_id,
                installation_info.as_ref(),
                now_ms,
            )
            .await
        {
            tracing::warn!(
                user_id = %user.device_id,
                error = ?err,
                "Failed to record user activity"
            );
        }

        Ok(user)
    }

    /// Creates or updates a SQLite user row without creating a Discord thread
    /// or posting device info to Discord.
    pub async fn ensure_user_record(
        &self,
        device_id: &UserId,
        seed: &UserUpdate,
    ) -> Result<User, ApiError> {
        let now_ms = chrono::Utc::now().timestamp_millis();
        let user = self
            .db_client()
            .ensure_user_row(device_id, seed, now_ms)
            .await
            .map_err(ApiError::DatabaseError)?;

        if let Err(err) = self
            .activity_coalescer
            .record(
                self.db_client(),
                &user.device_id,
                seed.device_info.as_ref(),
                now_ms,
            )
            .await
        {
            tracing::warn!(
                user_id = %user.device_id,
                error = ?err,
                "Failed to record user activity"
            );
        }

        Ok(user)
    }

    /// Ensures the user exists in SQLite and has a Discord support thread,
    /// creating the thread lazily under `user_create_lock` only if needed.
    pub async fn ensure_user_thread(
        &self,
        device_id: &UserId,
        seed: &UserUpdate,
    ) -> Result<(User, i64), ApiError> {
        if let Some(existing) = self
            .db_client()
            .get_user_with_id(device_id)
            .await
            .map_err(ApiError::DatabaseError)?
            && let Some(thread_id) = existing.thread_id
        {
            return Ok((existing, thread_id));
        }

        let _guard = self.user_create_lock.lock().await;
        if let Some(existing) = self
            .db_client()
            .get_user_with_id(device_id)
            .await
            .map_err(ApiError::DatabaseError)?
            && let Some(thread_id) = existing.thread_id
        {
            return Ok((existing, thread_id));
        }

        let now_ms = chrono::Utc::now().timestamp_millis();
        self.db_client()
            .ensure_user_row(device_id, seed, now_ms)
            .await
            .map_err(ApiError::DatabaseError)?;

        let thread_id = self
            .discord_client()
            .create_thread(
                &format!("New message from {device_id}"),
                SUPPORT_ONLY_PREFIX,
                None,
            )
            .await
            .map_err(ApiError::DiscordError)?;

        let user = self
            .db_client()
            .attach_user_thread(device_id, thread_id)
            .await
            .map_err(ApiError::DatabaseError)?;

        // The thread already exists and is attached, so a failed post must not
        // fail the caller: a retry would find the thread and never repost.
        if let Some(message) = device_info_message(&user)
            && let Err(err) = self
                .discord_client()
                .send_message(
                    thread_id,
                    &message,
                    None,
                    Some(&DiscordMessageOptions {
                        notify: false,
                        ..Default::default()
                    }),
                )
                .await
        {
            tracing::warn!(
                user_id = %device_id,
                thread_id,
                error = ?err,
                "Failed to post device info to new thread"
            );
        }

        Ok((user, thread_id))
    }

    pub async fn cache_discord_message(
        &self,
        device_id: &str,
        thread_id: i64,
        message: &DiscordMessage,
    ) -> anyhow::Result<()> {
        let cached = CachedMessage::from_discord_message(
            device_id,
            thread_id,
            message,
            self.ai_responder_discord_bot_id,
            self.ai_responder_human_support_user_id,
        );
        self.db_client().upsert_cached_message(&cached).await
    }

    /// Populates `messages_cache` from Discord on first access for a thread
    /// whose history has not been synced yet.
    pub async fn ensure_messages_synced(&self, user: &User) -> Result<(), ApiError> {
        let Some(thread_id) = user.thread_id else {
            return Ok(());
        };
        if user.messages_synced_at_ms.is_some() {
            return Ok(());
        }

        const INITIAL_SYNC_LIMIT: u8 = 100;
        let messages = self
            .discord_client()
            .get_messages_paginated(thread_id, None, None, Some(INITIAL_SYNC_LIMIT))
            .await
            .map_err(ApiError::DiscordError)?;

        let cached: Vec<CachedMessage> = messages
            .iter()
            .map(|msg| {
                CachedMessage::from_discord_message(
                    &user.device_id,
                    thread_id,
                    msg,
                    self.ai_responder_discord_bot_id,
                    self.ai_responder_human_support_user_id,
                )
            })
            .collect();

        self.db_client()
            .upsert_cached_messages(&cached)
            .await
            .map_err(ApiError::DatabaseError)?;

        let now_ms = chrono::Utc::now().timestamp_millis();
        self.db_client()
            .mark_user_messages_synced(&user.device_id, now_ms)
            .await
            .map_err(ApiError::DatabaseError)?;

        if messages.len() < usize::from(INITIAL_SYNC_LIMIT) {
            self.db_client()
                .mark_user_history_exhausted(&user.device_id, true)
                .await
                .map_err(ApiError::DatabaseError)?;
        }

        Ok(())
    }

    /// Backfills one older page of messages from Discord into `messages_cache`
    /// when scrollback reaches past the oldest cached message.
    pub async fn fetch_and_cache_older_messages(
        &self,
        user: &User,
        before_id: i64,
        limit: u8,
    ) -> Result<usize, ApiError> {
        if user.history_exhausted {
            return Ok(0);
        }
        let Some(thread_id) = user.thread_id else {
            return Ok(0);
        };

        let fetch_limit = limit.clamp(1, 100);
        let messages = self
            .discord_client()
            .get_messages_paginated(thread_id, None, Some(before_id), Some(fetch_limit))
            .await
            .map_err(ApiError::DiscordError)?;

        let fetched = messages.len();
        if fetched > 0 {
            let cached: Vec<CachedMessage> = messages
                .iter()
                .map(|msg| {
                    CachedMessage::from_discord_message(
                        &user.device_id,
                        thread_id,
                        msg,
                        self.ai_responder_discord_bot_id,
                        self.ai_responder_human_support_user_id,
                    )
                })
                .collect();
            self.db_client()
                .upsert_cached_messages(&cached)
                .await
                .map_err(ApiError::DatabaseError)?;
        }

        if fetched < usize::from(fetch_limit) {
            self.db_client()
                .mark_user_history_exhausted(&user.device_id, true)
                .await
                .map_err(ApiError::DatabaseError)?;
        }

        Ok(fetched)
    }

    pub async fn set_user_ai_disabled(
        &self,
        device_id: &str,
        disabled: bool,
    ) -> Result<User, ApiError> {
        self.db_client()
            .set_user_ai_disabled(device_id, disabled)
            .await
            .map_err(ApiError::DatabaseError)?
            .ok_or_else(|| ApiError::NotFound(format!("User with id {device_id} not found")))
    }

    pub async fn set_user_log_collection_enabled(
        &self,
        device_id: &str,
        enabled: bool,
    ) -> Result<User, ApiError> {
        self.db_client()
            .set_user_log_collection_enabled(device_id, enabled)
            .await
            .map_err(ApiError::DatabaseError)?
            .ok_or_else(|| ApiError::NotFound(format!("User with id {device_id} not found")))
    }

    pub async fn set_user_developer_unlocked(
        &self,
        device_id: &str,
        unlocked: bool,
        actor: &str,
        post_to_thread: bool,
    ) -> Result<User, ApiError> {
        let now_ms = chrono::Utc::now().timestamp_millis();
        let mut user = self
            .db_client()
            .set_user_developer_unlocked(device_id, unlocked, Some(actor), now_ms)
            .await
            .map_err(ApiError::DatabaseError)?
            .ok_or_else(|| ApiError::NotFound(format!("User with id {device_id} not found")))?;

        if unlocked && post_to_thread {
            let thread_id = match user.thread_id {
                Some(tid) => tid,
                None => {
                    let (updated, tid) = self
                        .ensure_user_thread(&user.device_id, &UserUpdate::default())
                        .await?;
                    user = updated;
                    tid
                }
            };

            // Older clients treat messages from the bridge bot as `.me` and
            // only redeem `:auto_unlock_iap_v1:` when `author == .support`, so
            // post via the secondary bot whenever it is configured.
            let sender = if let Some(ai_client) = self.ai_responder_discord_client() {
                let _ = ai_client.join_thread(thread_id).await;
                ai_client
            } else {
                self.discord_client()
            };
            let posted = sender
                .send_message(
                    thread_id,
                    ":auto_unlock_iap_v1:",
                    None,
                    Some(&DiscordMessageOptions {
                        notify: false,
                        nonce: None,
                    }),
                )
                .await
                .map_err(ApiError::DiscordError)?;

            self.cache_discord_message(&user.device_id, thread_id, &posted)
                .await
                .map_err(ApiError::DatabaseError)?;
        }

        Ok(user)
    }
}

/// The support-only block posted once when a user's thread is created, so
/// the platform and versions sit at the top of every thread.
/// `ai_responder::device_platform_from_content` parses the `OS platform` line.
fn device_info_message(user: &User) -> Option<String> {
    let stored = user.device_info.as_ref().map(|info| &info.0);
    let field = |from_info: Option<&Option<String>>, column: &Option<String>| {
        from_info
            .and_then(|value| value.clone())
            .or_else(|| column.clone())
    };
    let build_version = field(stored.map(|d| &d.build_version), &user.build_version);
    let release_version = field(stored.map(|d| &d.release_version), &user.release_version);
    let os_platform = field(stored.map(|d| &d.os_platform), &user.os_platform);
    let os_version = field(stored.map(|d| &d.os_version), &user.os_version);
    let user_locale = field(stored.map(|d| &d.user_locale), &user.user_locale);
    if [
        &build_version,
        &release_version,
        &os_platform,
        &os_version,
        &user_locale,
    ]
    .iter()
    .all(|value| value.is_none())
    {
        return None;
    }
    let user_id = stored
        .and_then(|d| d.user_id.clone())
        .unwrap_or_else(|| user.device_id.clone());
    Some(format!(
        "{SUPPORT_ONLY_PREFIX}\n\n### Device info\n\n- **User ID**: {}\n- **Build version**: {}\n- **Release version**: {}\n- **OS platform**: {}\n- **OS version**: {}\n- **User Locale**: {}\n- **APNS Token**: {}",
        user_id,
        build_version.as_deref().unwrap_or("--"),
        release_version.as_deref().unwrap_or("--"),
        os_platform.as_deref().unwrap_or("--"),
        os_version.as_deref().unwrap_or("--"),
        user_locale.as_deref().unwrap_or("--"),
        user.apns_token.as_deref().unwrap_or("--"),
    ))
}
