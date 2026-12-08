use std::sync::Arc;

use ahash::AHashMap;
use chrono::{DateTime, Utc};
use tokio::sync::Mutex;

use crate::database::{DatabaseClient, DeviceInfo, UserActivityBatchItem};

const FLUSH_INTERVAL_MS: i64 = 15 * 60 * 1000;
const EVICT_STALE_AFTER_MS: i64 = 2 * 24 * 60 * 60 * 1000;
const MAX_CACHED_ENTRIES: usize = 50_000;

/// Formats a Unix millisecond timestamp as a UTC `YYYY-MM-DD` day string.
pub fn utc_day_string(ts_ms: i64) -> String {
    DateTime::<Utc>::from_timestamp_millis(ts_ms)
        .unwrap_or_else(|| DateTime::<Utc>::from_timestamp(0, 0).expect("unix epoch"))
        .format("%Y-%m-%d")
        .to_string()
}

#[derive(Debug, Clone)]
struct PendingActivity {
    activity_day: String,
    device_info: Option<DeviceInfo>,
    first_seen_at_ms: i64,
    last_seen_at_ms: i64,
    pending_count: i64,
    last_flushed_at_ms: i64,
    dirty: bool,
}

/// Buffers repeated per-device activity touches in memory so polling loops do
/// not contend on the single SQLite writer connection.
#[derive(Debug, Clone, Default)]
pub struct ActivityCoalescer {
    entries: Arc<Mutex<AHashMap<String, PendingActivity>>>,
}

impl ActivityCoalescer {
    pub fn new() -> Self {
        Self::default()
    }

    /// Records a device touch at `now_ms`.
    ///
    /// Flushes to SQLite immediately on a device's first touch of a UTC day,
    /// when `device_info` changes, or once at least 15 minutes have elapsed
    /// since the last flush for that device.
    pub async fn record(
        &self,
        db: &DatabaseClient,
        device_id: &str,
        device_info: Option<&DeviceInfo>,
        now_ms: i64,
    ) -> anyhow::Result<()> {
        let activity_day = utc_day_string(now_ms);
        let mut to_flush = Vec::new();

        {
            let mut entries = self.entries.lock().await;
            match entries.get_mut(device_id) {
                None => {
                    entries.insert(
                        device_id.to_string(),
                        PendingActivity {
                            activity_day: activity_day.clone(),
                            device_info: device_info.cloned(),
                            first_seen_at_ms: now_ms,
                            last_seen_at_ms: now_ms,
                            pending_count: 0,
                            last_flushed_at_ms: now_ms,
                            dirty: false,
                        },
                    );
                    to_flush.push(UserActivityBatchItem {
                        device_id: device_id.to_string(),
                        device_info: device_info.cloned(),
                        activity_day,
                        first_seen_at_ms: now_ms,
                        last_seen_at_ms: now_ms,
                        request_count: 1,
                    });
                }
                Some(entry) => {
                    let day_changed = entry.activity_day != activity_day;
                    let info_changed =
                        device_info.is_some() && device_info != entry.device_info.as_ref();

                    if day_changed {
                        if entry.dirty && entry.pending_count > 0 {
                            to_flush.push(UserActivityBatchItem {
                                device_id: device_id.to_string(),
                                device_info: entry.device_info.clone(),
                                activity_day: entry.activity_day.clone(),
                                first_seen_at_ms: entry.first_seen_at_ms,
                                last_seen_at_ms: entry.last_seen_at_ms,
                                request_count: entry.pending_count,
                            });
                        }
                        if let Some(info) = device_info {
                            entry.device_info = Some(info.clone());
                        }
                        entry.activity_day = activity_day.clone();
                        entry.first_seen_at_ms = now_ms;
                        entry.last_seen_at_ms = now_ms;
                        entry.pending_count = 0;
                        entry.last_flushed_at_ms = now_ms;
                        entry.dirty = false;

                        to_flush.push(UserActivityBatchItem {
                            device_id: device_id.to_string(),
                            device_info: entry.device_info.clone(),
                            activity_day,
                            first_seen_at_ms: now_ms,
                            last_seen_at_ms: now_ms,
                            request_count: 1,
                        });
                    } else if info_changed {
                        entry.device_info = device_info.cloned();
                        entry.first_seen_at_ms = entry.first_seen_at_ms.min(now_ms);
                        entry.last_seen_at_ms = entry.last_seen_at_ms.max(now_ms);
                        let count = entry.pending_count + 1;
                        entry.pending_count = 0;
                        entry.last_flushed_at_ms = now_ms;
                        entry.dirty = false;

                        to_flush.push(UserActivityBatchItem {
                            device_id: device_id.to_string(),
                            device_info: entry.device_info.clone(),
                            activity_day,
                            first_seen_at_ms: entry.first_seen_at_ms,
                            last_seen_at_ms: entry.last_seen_at_ms,
                            request_count: count,
                        });
                    } else {
                        entry.first_seen_at_ms = entry.first_seen_at_ms.min(now_ms);
                        entry.last_seen_at_ms = entry.last_seen_at_ms.max(now_ms);
                        entry.pending_count += 1;
                        entry.dirty = true;

                        if now_ms - entry.last_flushed_at_ms >= FLUSH_INTERVAL_MS {
                            let count = entry.pending_count;
                            entry.pending_count = 0;
                            entry.last_flushed_at_ms = now_ms;
                            entry.dirty = false;

                            to_flush.push(UserActivityBatchItem {
                                device_id: device_id.to_string(),
                                device_info: entry.device_info.clone(),
                                activity_day,
                                first_seen_at_ms: entry.first_seen_at_ms,
                                last_seen_at_ms: entry.last_seen_at_ms,
                                request_count: count,
                            });
                        }
                    }
                }
            }
        }

        if to_flush.is_empty() {
            return Ok(());
        }

        if let Err(err) = db.upsert_user_activity_batch(&to_flush).await {
            self.recredit_failed_batches(to_flush).await;
            return Err(err);
        }

        Ok(())
    }

    /// Flushes all buffered dirty activity counts into SQLite in one
    /// transaction. Returns the number of device-day rows flushed.
    pub async fn flush_all(&self, db: &DatabaseClient) -> anyhow::Result<usize> {
        let mut to_flush = Vec::new();
        let now_ms = Utc::now().timestamp_millis();

        {
            let mut entries = self.entries.lock().await;
            for (device_id, entry) in entries.iter_mut() {
                if entry.dirty && entry.pending_count > 0 {
                    to_flush.push(UserActivityBatchItem {
                        device_id: device_id.clone(),
                        device_info: entry.device_info.clone(),
                        activity_day: entry.activity_day.clone(),
                        first_seen_at_ms: entry.first_seen_at_ms,
                        last_seen_at_ms: entry.last_seen_at_ms,
                        request_count: entry.pending_count,
                    });
                    entry.pending_count = 0;
                    entry.dirty = false;
                    entry.last_flushed_at_ms = entry.last_seen_at_ms;
                }
            }

            if entries.len() > MAX_CACHED_ENTRIES {
                let cutoff = now_ms - EVICT_STALE_AFTER_MS;
                entries.retain(|_, entry| entry.dirty || entry.last_seen_at_ms >= cutoff);
            }
        }

        if to_flush.is_empty() {
            return Ok(0);
        }

        let count = to_flush.len();
        if let Err(err) = db.upsert_user_activity_batch(&to_flush).await {
            self.recredit_failed_batches(to_flush).await;
            return Err(err);
        }

        Ok(count)
    }

    async fn recredit_failed_batches(&self, batches: Vec<UserActivityBatchItem>) {
        let mut entries = self.entries.lock().await;
        for batch in batches {
            match entries.get_mut(&batch.device_id) {
                Some(entry) if entry.activity_day == batch.activity_day => {
                    entry.pending_count += batch.request_count;
                    entry.first_seen_at_ms = entry.first_seen_at_ms.min(batch.first_seen_at_ms);
                    entry.last_seen_at_ms = entry.last_seen_at_ms.max(batch.last_seen_at_ms);
                    entry.dirty = true;
                }
                _ => {
                    entries.insert(
                        batch.device_id,
                        PendingActivity {
                            activity_day: batch.activity_day,
                            device_info: batch.device_info,
                            first_seen_at_ms: batch.first_seen_at_ms,
                            last_seen_at_ms: batch.last_seen_at_ms,
                            pending_count: batch.request_count,
                            last_flushed_at_ms: 0,
                            dirty: true,
                        },
                    );
                }
            }
        }
    }
}
