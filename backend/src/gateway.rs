use std::sync::Arc;

use serenity::{
    Client,
    all::{
        Context, EventHandler, FullEvent, GatewayIntents, Interaction, Message, MessageId, Nonce,
        Ready, Token, TypingStartEvent,
    },
    async_trait,
};

use crate::{
    AppContext,
    discord::{DiscordMessage, MessageAttachment},
    slash_commands::{self, SlashBot},
};

pub async fn setup_client(ctx: AppContext) -> Result<Client, serenity::Error> {
    let intents = GatewayIntents::GUILD_MESSAGES
        | GatewayIntents::MESSAGE_CONTENT
        | GatewayIntents::GUILD_MESSAGE_TYPING;
    let token = Token::try_from(ctx.discord_token())?;
    let handler = Handler::new(ctx);
    Client::builder(token, intents)
        .event_handler(Arc::new(handler))
        .await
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
        msg.content.to_string(),
        u64::from(msg.author.id) as i64,
        msg.kind.0,
        msg.attachments
            .iter()
            .map(|a| MessageAttachment {
                id: u64::from(a.id) as i64,
                filename: a.filename.to_string(),
                content_type: a.content_type.as_ref().map(|c| c.to_string()),
                url: a.url.to_string(),
            })
            .collect(),
        msg.nonce.clone().map(|n| match n {
            Nonce::Number(n) => n.to_string(),
            Nonce::String(s) => s.to_string(),
        }),
    )
}

impl Handler {
    async fn on_typing_start(&self, event: &TypingStartEvent) {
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

    async fn on_message(&self, msg: &Message) {
        let is_bridge_bot = msg.author.id == self.ctx.discord_bot_id as u64;
        let thread_id = u64::from(msg.channel_id) as i64;
        let message_id = u64::from(msg.id) as i64;
        let discord_msg = discord_message_from_gateway(msg);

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

    async fn on_message_update(&self, msg: &Message) {
        let thread_id = u64::from(msg.channel_id) as i64;
        let message_id = u64::from(msg.id) as i64;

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

        let discord_msg = discord_message_from_gateway(msg);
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
    }

    async fn on_message_delete(&self, deleted_message_id: MessageId) {
        let message_id = u64::from(deleted_message_id) as i64;
        if let Err(err) = self.ctx.db_client().delete_cached_message(message_id).await {
            tracing::warn!(message_id, error = ?err, "Error deleting cached message");
        }
    }

    async fn on_message_delete_bulk(&self, multiple_deleted_messages_ids: &[MessageId]) {
        for &id in multiple_deleted_messages_ids {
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

    async fn on_ready(&self, ready: &Ready) {
        tracing::info!("{} is connected!", ready.user.name);
        if slash_commands::should_handle_slash_commands(&self.ctx, SlashBot::Bridge) {
            let ctx = self.ctx.clone();
            tokio::spawn(async move {
                slash_commands::register_for_bot(&ctx, ctx.discord_client(), SlashBot::Bridge)
                    .await;
            });
        }
    }
}

#[async_trait]
impl EventHandler for Handler {
    async fn dispatch(&self, ctx: &Context, event: &FullEvent) {
        match event {
            FullEvent::TypingStart { event, .. } => self.on_typing_start(event).await,
            FullEvent::Message { new_message, .. } => self.on_message(new_message).await,
            FullEvent::MessageUpdate { event, .. } => self.on_message_update(&event.message).await,
            FullEvent::MessageDelete {
                deleted_message_id, ..
            } => self.on_message_delete(*deleted_message_id).await,
            FullEvent::MessageDeleteBulk {
                multiple_deleted_messages_ids,
                ..
            } => {
                self.on_message_delete_bulk(multiple_deleted_messages_ids)
                    .await
            }
            FullEvent::InteractionCreate {
                interaction: Interaction::Command(command),
                ..
            } => {
                slash_commands::handle_interaction(
                    self.ctx.clone(),
                    ctx.clone(),
                    command.clone(),
                    SlashBot::Bridge,
                    None,
                )
                .await;
            }
            FullEvent::Ready { data_about_bot, .. } => self.on_ready(data_about_bot).await,
            FullEvent::Resume { .. } => tracing::info!("Handler resumed!"),
            _ => {}
        }
    }
}
