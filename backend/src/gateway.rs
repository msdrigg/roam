use serenity::{
    Client,
    all::{
        ChannelId, Context, EventHandler, GatewayIntents, GuildId, Interaction, Message, MessageId,
        MessageUpdateEvent, Nonce, Ready, ResumedEvent, TypingStartEvent,
    },
    async_trait,
};

use crate::{
    AppContext,
    database::CachedMessage,
    discord::{DiscordMessage, MessageAttachment},
    slash_commands::{self, SlashBot},
};

pub async fn setup_client(ctx: AppContext) -> Result<Client, serenity::Error> {
    let intents = GatewayIntents::GUILD_MESSAGES
        | GatewayIntents::MESSAGE_CONTENT
        | GatewayIntents::GUILD_MESSAGE_TYPING;
    let token = ctx.discord_token().to_string();
    let handler = Handler::new(ctx);
    Client::builder(token, intents).event_handler(handler).await
}

struct Handler {
    ctx: AppContext,
}

impl Handler {
    pub fn new(ctx: AppContext) -> Handler {
        Handler { ctx }
    }
}

fn discord_message_from_gateway(msg: &Message) -> DiscordMessage {
    DiscordMessage::new(
        u64::from(msg.id) as i64,
        msg.content.clone(),
        u64::from(msg.author.id) as i64,
        u8::from(msg.kind),
        msg.attachments
            .iter()
            .map(|a| MessageAttachment {
                id: u64::from(a.id) as i64,
                filename: a.filename.clone(),
                content_type: a.content_type.clone(),
                url: a.url.clone(),
            })
            .collect(),
        msg.nonce.clone().map(|n| match n {
            Nonce::Number(n) => n.to_string(),
            Nonce::String(s) => s,
        }),
    )
}

#[async_trait]
impl EventHandler for Handler {
    async fn typing_start(&self, _ctx: Context, event: TypingStartEvent) {
        tracing::info!("Typing start event received");
        if self.ctx.discord_bot_id() == u64::from(event.user_id) as i64 {
            tracing::info!("Bot typing start event received");
            return;
        } else {
            tracing::info!("Support start event received");
        }
        let thread_id = u64::from(event.channel_id) as i64;

        match self.ctx.db_client().get_user_with_thread(thread_id).await {
            Ok(Some(user)) => {
                self.ctx
                    .notify_support_typing(&user)
                    .await
                    .inspect_err(|e| tracing::warn!("Notifying user of typing: {:?}", e))
                    .ok();
            }
            Err(err) => {
                tracing::error!("Error getting user with thread: {:?}", err);
            }
            Ok(None) => {
                tracing::info!("No user found for thread {}", thread_id);
            }
        }
    }

    async fn message(&self, _ctx: Context, msg: Message) {
        let is_bridge_bot = msg.author.id == self.ctx.discord_bot_id as u64;
        let thread_id = u64::from(msg.channel_id) as i64;
        let message_id = u64::from(msg.id) as i64;
        let discord_msg = discord_message_from_gateway(&msg);

        let user_result = self.ctx.db_client().get_user_with_thread(thread_id).await;
        if let Ok(Some(ref user)) = user_result
            && let Err(err) = self
                .ctx
                .cache_discord_message(&user.device_id, thread_id, &discord_msg)
                .await
        {
            tracing::warn!(
                thread_id,
                message_id,
                error = ?err,
                "Error caching gateway message"
            );
        }

        if is_bridge_bot {
            tracing::info!(
                "Received gateway message from bot at channel {}",
                msg.channel_id
            );
            return;
        } else {
            tracing::info!(
                "Received gateway message from non-bot at channel {}",
                msg.channel_id
            );
        }

        if let Err(err) = self
            .ctx
            .db_client()
            .set_last_alerted_message(message_id)
            .await
        {
            tracing::error!("Error setting last alerted message: {:?}", err);
            return;
        }

        match user_result {
            Ok(Some(user)) => {
                self.ctx
                    .notify_user(&user, discord_msg)
                    .await
                    .inspect_err(|e| tracing::warn!("Error sending apple alerts: {:?}", e))
                    .ok();
            }
            Ok(None) => {
                tracing::info!("No user found for thread {}", thread_id);
            }
            Err(e) => {
                tracing::error!("Error getting user for thread {}: {:?}", thread_id, e);
            }
        }
    }

    async fn message_update(
        &self,
        _ctx: Context,
        _old_if_available: Option<Message>,
        new: Option<Message>,
        event: MessageUpdateEvent,
    ) {
        let thread_id = u64::from(event.channel_id) as i64;
        let message_id = u64::from(event.id) as i64;

        let user = match self.ctx.db_client().get_user_with_thread(thread_id).await {
            Ok(Some(user)) => user,
            Ok(None) => return,
            Err(err) => {
                tracing::warn!(
                    thread_id,
                    message_id,
                    error = ?err,
                    "Error loading user for message_update"
                );
                return;
            }
        };

        if let Some(full_msg) = new {
            let discord_msg = discord_message_from_gateway(&full_msg);
            if let Err(err) = self
                .ctx
                .cache_discord_message(&user.device_id, thread_id, &discord_msg)
                .await
            {
                tracing::warn!(
                    thread_id,
                    message_id,
                    error = ?err,
                    "Error caching updated gateway message"
                );
            }
            return;
        }

        let db = self.ctx.db_client();
        let existing = match db.get_cached_message(message_id).await {
            Ok(existing) => existing,
            Err(err) => {
                tracing::warn!(
                    thread_id,
                    message_id,
                    error = ?err,
                    "Error loading cached message for message_update"
                );
                None
            }
        };

        let author_id = event
            .author
            .as_ref()
            .map(|a| u64::from(a.id) as i64)
            .or_else(|| existing.as_ref().map(|m| m.author_id));
        let content = event
            .content
            .clone()
            .or_else(|| existing.as_ref().map(|m| m.content.clone()));
        let Some((author_id, content)) = author_id.zip(content) else {
            return;
        };

        let message_type = event
            .kind
            .map(u8::from)
            .or_else(|| existing.as_ref().map(|m| m.message_type as u8))
            .unwrap_or(0);
        let attachments: Vec<MessageAttachment> = event
            .attachments
            .as_ref()
            .map(|atts| {
                atts.iter()
                    .map(|a| MessageAttachment {
                        id: u64::from(a.id) as i64,
                        filename: a.filename.clone(),
                        content_type: a.content_type.clone(),
                        url: a.url.clone(),
                    })
                    .collect()
            })
            .or_else(|| existing.as_ref().map(CachedMessage::attachments))
            .unwrap_or_default();

        let discord_msg = DiscordMessage::new(
            message_id,
            content,
            author_id,
            message_type,
            attachments,
            existing.as_ref().and_then(|m| m.nonce.clone()),
        );
        let updated = CachedMessage::from_discord_message(
            &user.device_id,
            thread_id,
            &discord_msg,
            self.ctx.ai_responder_discord_bot_id(),
            self.ctx.ai_responder_human_support_user_id(),
        );

        match db
            .update_cached_message_content(
                message_id,
                &updated.content,
                updated.is_hidden,
                updated.ai_message,
                updated.human_support_message,
            )
            .await
        {
            Ok(true) => {
                if event.attachments.is_some()
                    && let Err(err) = db
                        .update_cached_message_attachments(message_id, &updated.attachments_json)
                        .await
                {
                    tracing::warn!(
                        thread_id,
                        message_id,
                        error = ?err,
                        "Error updating cached message attachments"
                    );
                }
            }
            Ok(false) => {
                if let Err(err) = db.upsert_cached_message(&updated).await {
                    tracing::warn!(
                        thread_id,
                        message_id,
                        error = ?err,
                        "Error upserting edited gateway message"
                    );
                }
            }
            Err(err) => {
                tracing::warn!(
                    thread_id,
                    message_id,
                    error = ?err,
                    "Error updating cached message content"
                );
            }
        }
    }

    async fn message_delete(
        &self,
        _ctx: Context,
        _channel_id: ChannelId,
        deleted_message_id: MessageId,
        _guild_id: Option<GuildId>,
    ) {
        let message_id = u64::from(deleted_message_id) as i64;
        if let Err(err) = self.ctx.db_client().delete_cached_message(message_id).await {
            tracing::warn!(message_id, error = ?err, "Error deleting cached message");
        }
    }

    async fn message_delete_bulk(
        &self,
        _ctx: Context,
        _channel_id: ChannelId,
        multiple_deleted_messages_ids: Vec<MessageId>,
        _guild_id: Option<GuildId>,
    ) {
        for id in multiple_deleted_messages_ids {
            let message_id = u64::from(id) as i64;
            if let Err(err) = self.ctx.db_client().delete_cached_message(message_id).await {
                tracing::warn!(
                    message_id,
                    error = ?err,
                    "Error deleting cached message in bulk"
                );
            }
        }
    }

    async fn interaction_create(&self, ctx: Context, interaction: Interaction) {
        let Interaction::Command(command) = interaction else {
            return;
        };

        slash_commands::handle_interaction(self.ctx.clone(), ctx, command, SlashBot::Bridge, None)
            .await;
    }

    async fn ready(&self, _: Context, ready: Ready) {
        tracing::info!("{} is connected!", ready.user.name);
        if slash_commands::should_handle_slash_commands(&self.ctx, SlashBot::Bridge) {
            let ctx = self.ctx.clone();
            tokio::spawn(async move {
                slash_commands::register_for_bot(&ctx, ctx.discord_client(), SlashBot::Bridge)
                    .await;
            });
        }
    }

    async fn resume(&self, _: Context, _: ResumedEvent) {
        tracing::info!("Handler resumed!");
    }
}
