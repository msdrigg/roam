use std::time::Duration;

use tokio::task::JoinHandle;

use crate::{AppContext, ai_responder};

pub async fn start_tasks(app_context: AppContext) -> Result<JoinHandle<()>, Box<anyhow::Error>> {
    let task_handle = tokio::spawn(async move {
        let mut push_interval = tokio::time::interval(Duration::from_secs(60 * 5));
        let mut rename_interval = tokio::time::interval(Duration::from_secs(60 * 30));
        let mut attest_reap_interval = tokio::time::interval(Duration::from_secs(60 * 15));
        let mut activity_flush_interval = tokio::time::interval(Duration::from_secs(30));
        let mut log_reap_interval = tokio::time::interval(Duration::from_secs(60 * 60 * 24));
        let mut automated_log_reap_interval = tokio::time::interval(Duration::from_secs(60 * 60));
        loop {
            tokio::select! {
                _ = push_interval.tick() => {
                    tracing::info!("Checking apple alerts to send");
                    if let Err(err) = app_context.send_pushes().await {
                        tracing::error!("Error sending apple alerts: {:?}", err);
                    } else {
                        tracing::info!("Apple alerts sent");
                    }
                }
                _ = rename_interval.tick() => {
                    tracing::info!("Checking old support threads for AI responder follow-up");
                    if let Err(err) = ai_responder::respond_to_old_messages(app_context.clone()).await {
                        tracing::error!("Error responding to old support threads: {:?}", err);
                    } else {
                        tracing::info!("Old support thread AI responder check finished");
                    }

                    tracing::info!("Checking recent support threads to rename");
                    if let Err(err) = ai_responder::rename_recent_threads(app_context.clone()).await {
                        tracing::error!("Error renaming recent support threads: {:?}", err);
                    } else {
                        tracing::info!("Recent support thread rename check finished");
                    }
                }
                _ = attest_reap_interval.tick() => {
                    // Sessions and challenges are written once per app launch
                    // and never read again after they expire, so without a
                    // sweep both tables grow with every install forever.
                    let now_ms = chrono::Utc::now().timestamp_millis();
                    match app_context.db_client().reap_expired_attest_state(now_ms).await {
                        Ok((sessions, challenges)) if sessions > 0 || challenges > 0 => {
                            tracing::info!(sessions, challenges, "Reaped expired attestation state");
                        }
                        Ok(_) => {}
                        Err(err) => {
                            tracing::error!("Error reaping expired attestation state: {:?}", err);
                        }
                    }
                }
                _ = activity_flush_interval.tick() => {
                    match app_context
                        .activity_coalescer()
                        .flush_all(app_context.db_client())
                        .await
                    {
                        Ok(flushed) if flushed > 0 => {
                            tracing::debug!(flushed, "Flushed coalesced user activity");
                        }
                        Ok(_) => {}
                        Err(err) => {
                            tracing::error!("Error flushing coalesced user activity: {:?}", err);
                        }
                    }
                }
                _ = log_reap_interval.tick() => {
                    let retention_days = app_context.log_retention_days();
                    let retention_ms = (retention_days.min(36_500) as i64) * 24 * 60 * 60 * 1000;
                    let cutoff_ms = chrono::Utc::now().timestamp_millis() - retention_ms;
                    match app_context
                        .db_client()
                        .reap_old_diagnostic_logs(cutoff_ms)
                        .await
                    {
                        Ok(reaped) if reaped > 0 => {
                            tracing::info!(
                                reaped,
                                retention_days,
                                "Reaped expired diagnostic logs"
                            );
                        }
                        Ok(_) => {}
                        Err(err) => {
                            tracing::error!("Error reaping expired diagnostic logs: {:?}", err);
                        }
                    }
                }
                _ = automated_log_reap_interval.tick() => {
                    let retention_days = app_context.automated_log_retention_days();
                    let retention_ms = (retention_days.min(36_500) as i64) * 24 * 60 * 60 * 1000;
                    let cutoff_ms = chrono::Utc::now().timestamp_millis() - retention_ms;
                    match app_context
                        .db_client()
                        .reap_old_automated_logs(cutoff_ms)
                        .await
                    {
                        Ok(reaped) if reaped > 0 => {
                            tracing::info!(
                                reaped,
                                retention_days,
                                "Reaped expired automated logs"
                            );
                        }
                        Ok(_) => {}
                        Err(err) => {
                            tracing::error!("Error reaping expired automated logs: {:?}", err);
                        }
                    }
                }
            }
        }
    });

    Ok(task_handle)
}
