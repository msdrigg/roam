-- Analytics, indexed diagnostic logs, local crash reports, nullable Discord
-- threads on users/symbolications/crashes, and a local messages cache.

-- 1. Rebuild users with nullable thread_id, activity/version metadata,
-- developer unlock state, and message cache sync markers.
CREATE TABLE users_new (
    device_id TEXT PRIMARY KEY,
    thread_id INTEGER UNIQUE,
    apns_token TEXT,
    device_info_json TEXT,
    ai_disabled INTEGER NOT NULL DEFAULT 0,
    first_seen_at_ms INTEGER NOT NULL DEFAULT 0,
    last_seen_at_ms INTEGER NOT NULL DEFAULT 0,
    release_version TEXT,
    build_version TEXT,
    os_platform TEXT,
    os_version TEXT,
    user_locale TEXT,
    developer_unlocked INTEGER NOT NULL DEFAULT 0,
    unlocked_at_ms INTEGER,
    unlocked_by TEXT,
    messages_synced_at_ms INTEGER,
    history_exhausted INTEGER NOT NULL DEFAULT 0
);

INSERT INTO users_new (
    device_id,
    thread_id,
    apns_token,
    device_info_json,
    ai_disabled,
    release_version,
    build_version,
    os_platform,
    os_version,
    user_locale
)
SELECT
    device_id,
    thread_id,
    apns_token,
    device_info_json,
    ai_disabled,
    CASE WHEN device_info_json IS NOT NULL AND json_valid(device_info_json)
        THEN json_extract(device_info_json, '$.releaseVersion') END,
    CASE WHEN device_info_json IS NOT NULL AND json_valid(device_info_json)
        THEN json_extract(device_info_json, '$.buildVersion') END,
    CASE WHEN device_info_json IS NOT NULL AND json_valid(device_info_json)
        THEN json_extract(device_info_json, '$.osPlatform') END,
    CASE WHEN device_info_json IS NOT NULL AND json_valid(device_info_json)
        THEN json_extract(device_info_json, '$.osVersion') END,
    CASE WHEN device_info_json IS NOT NULL AND json_valid(device_info_json)
        THEN json_extract(device_info_json, '$.userLocale') END
FROM users;

DROP TABLE users;
ALTER TABLE users_new RENAME TO users;

CREATE INDEX idx_users_release_version ON users (release_version);
CREATE INDEX idx_users_last_seen ON users (last_seen_at_ms DESC);
CREATE INDEX idx_users_first_seen ON users (first_seen_at_ms);
CREATE INDEX idx_users_os ON users (os_platform, os_version);

-- 2. Version transitions per device.
CREATE TABLE user_version_history (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id TEXT NOT NULL,
    release_version TEXT,
    build_version TEXT,
    os_platform TEXT,
    os_version TEXT,
    user_locale TEXT,
    seen_at_ms INTEGER NOT NULL
);

CREATE INDEX idx_user_version_history_device ON user_version_history (device_id, seen_at_ms DESC);
CREATE INDEX idx_user_version_history_release ON user_version_history (release_version, seen_at_ms DESC);

-- 3. Daily active user rollups (UTC YYYY-MM-DD).
CREATE TABLE user_daily_activity (
    device_id TEXT NOT NULL,
    activity_day TEXT NOT NULL,
    release_version TEXT,
    build_version TEXT,
    os_platform TEXT,
    os_version TEXT,
    first_seen_at_ms INTEGER NOT NULL,
    last_seen_at_ms INTEGER NOT NULL,
    request_count INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY (device_id, activity_day)
);

CREATE INDEX idx_user_daily_activity_day ON user_daily_activity (activity_day);
CREATE INDEX idx_user_daily_activity_release_day ON user_daily_activity (release_version, activity_day);

-- 4. App analytics events.
CREATE TABLE analytics_events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id TEXT NOT NULL,
    event_name TEXT NOT NULL,
    event_day TEXT NOT NULL,
    occurred_at_ms INTEGER NOT NULL,
    release_version TEXT,
    build_version TEXT,
    os_platform TEXT,
    os_version TEXT,
    properties_json TEXT
);

CREATE INDEX idx_analytics_events_name_day ON analytics_events (event_name, event_day);
CREATE INDEX idx_analytics_events_device_time ON analytics_events (device_id, occurred_at_ms DESC);
CREATE INDEX idx_analytics_events_day ON analytics_events (event_day);

-- 5. Locally stored diagnostic uploads.
CREATE TABLE diagnostic_uploads (
    id TEXT PRIMARY KEY,
    device_id TEXT NOT NULL,
    thread_id INTEGER,
    received_at_ms INTEGER NOT NULL,
    release_version TEXT,
    build_version TEXT,
    os_platform TEXT,
    os_version TEXT,
    user_locale TEXT,
    payload_count INTEGER NOT NULL DEFAULT 0,
    log_count INTEGER NOT NULL DEFAULT 0,
    debug_error_count INTEGER NOT NULL DEFAULT 0,
    device_count INTEGER NOT NULL DEFAULT 0,
    diagnostics_path TEXT,
    debug_errors_json TEXT,
    faulting_backtraces_json TEXT
);

CREATE INDEX idx_diagnostic_uploads_device_time ON diagnostic_uploads (device_id, received_at_ms DESC);
CREATE INDEX idx_diagnostic_uploads_received ON diagnostic_uploads (received_at_ms DESC);
CREATE INDEX idx_diagnostic_uploads_release ON diagnostic_uploads (release_version, received_at_ms DESC);

-- 6. Indexed diagnostic log entries backed by FTS5.
CREATE TABLE diagnostic_logs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    upload_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    logged_at TEXT,
    logged_at_ms INTEGER,
    level TEXT,
    category TEXT,
    source TEXT,
    message TEXT NOT NULL,
    release_version TEXT,
    os_version TEXT
);

CREATE INDEX idx_diagnostic_logs_upload ON diagnostic_logs (upload_id, id);
CREATE INDEX idx_diagnostic_logs_device_time ON diagnostic_logs (device_id, logged_at_ms DESC);
CREATE INDEX idx_diagnostic_logs_level_cat ON diagnostic_logs (level, category, logged_at_ms DESC);
CREATE INDEX idx_diagnostic_logs_logged_at ON diagnostic_logs (logged_at_ms DESC);

CREATE VIRTUAL TABLE diagnostic_logs_fts USING fts5(
    message,
    category,
    level,
    content='diagnostic_logs',
    content_rowid='id'
);

CREATE TRIGGER diagnostic_logs_ai AFTER INSERT ON diagnostic_logs BEGIN
    INSERT INTO diagnostic_logs_fts(rowid, message, category, level)
    VALUES (new.id, new.message, new.category, new.level);
END;

CREATE TRIGGER diagnostic_logs_ad AFTER DELETE ON diagnostic_logs BEGIN
    INSERT INTO diagnostic_logs_fts(diagnostic_logs_fts, rowid, message, category, level)
    VALUES ('delete', old.id, old.message, old.category, old.level);
END;

-- 7. Locally stored symbolicated crash reports.
CREATE TABLE crash_reports (
    id TEXT PRIMARY KEY,
    upload_id TEXT,
    device_id TEXT NOT NULL,
    thread_id INTEGER,
    discord_message_id INTEGER,
    received_at_ms INTEGER NOT NULL,
    symbolicated_at_ms INTEGER NOT NULL,
    app_version TEXT,
    app_build_version TEXT,
    installed_version TEXT,
    device_type TEXT,
    os_version TEXT,
    exception_type INTEGER,
    signal INTEGER,
    termination_code TEXT,
    matched_rule_id TEXT,
    fix_status TEXT,
    has_crashes INTEGER NOT NULL DEFAULT 0,
    has_hangs INTEGER NOT NULL DEFAULT 0,
    report_path TEXT NOT NULL,
    report_bytes INTEGER NOT NULL DEFAULT 0,
    summary TEXT
);

CREATE INDEX idx_crash_reports_device_time ON crash_reports (device_id, received_at_ms DESC);
CREATE INDEX idx_crash_reports_received ON crash_reports (received_at_ms DESC);
CREATE INDEX idx_crash_reports_app_version ON crash_reports (app_version, received_at_ms DESC);
CREATE INDEX idx_crash_reports_rule ON crash_reports (matched_rule_id, received_at_ms DESC);
CREATE INDEX idx_crash_reports_thread ON crash_reports (thread_id, received_at_ms DESC);

-- 8. Rebuild pending_symbolications with nullable thread_id and upload_id.
CREATE TABLE pending_symbolications_new (
    id TEXT PRIMARY KEY,
    device_id TEXT NOT NULL,
    thread_id INTEGER,
    upload_id TEXT,
    payload_path TEXT NOT NULL,
    diagnostics_json TEXT NOT NULL,
    installation_info_json TEXT NOT NULL,
    binary_uuids_json TEXT NOT NULL,
    payload_index INTEGER NOT NULL,
    received_at_ms INTEGER NOT NULL,
    leased_at_ms INTEGER,
    completed_at_ms INTEGER,
    failed_at_ms INTEGER,
    attempts INTEGER NOT NULL DEFAULT 0,
    last_error TEXT,
    retry_after_ms INTEGER,
    payload_reaped_at_ms INTEGER
);

INSERT INTO pending_symbolications_new (
    id, device_id, thread_id, payload_path, diagnostics_json,
    installation_info_json, binary_uuids_json, payload_index,
    received_at_ms, leased_at_ms, completed_at_ms, failed_at_ms,
    attempts, last_error, retry_after_ms, payload_reaped_at_ms
)
SELECT
    id, device_id, thread_id, payload_path, diagnostics_json,
    installation_info_json, binary_uuids_json, payload_index,
    received_at_ms, leased_at_ms, completed_at_ms, failed_at_ms,
    attempts, last_error, retry_after_ms, payload_reaped_at_ms
FROM pending_symbolications;

DROP TABLE pending_symbolications;
ALTER TABLE pending_symbolications_new RENAME TO pending_symbolications;

CREATE INDEX idx_pending_symbolications_lease
    ON pending_symbolications (
        completed_at_ms, failed_at_ms, leased_at_ms, retry_after_ms, received_at_ms
    );

CREATE INDEX idx_pending_symbolications_reap
    ON pending_symbolications (failed_at_ms, payload_reaped_at_ms);

-- 9. Rebuild crash_reviews keyed by review_key with nullable thread_id,
-- device_id, and latest_report_id.
CREATE TABLE crash_reviews_new (
    review_key TEXT PRIMARY KEY,
    thread_id INTEGER UNIQUE,
    device_id TEXT,
    latest_report_id TEXT,
    latest_crash_message_id INTEGER,
    latest_crash_at_ms INTEGER NOT NULL,
    app_version TEXT,
    installed_version TEXT,
    device_type TEXT,
    os_version TEXT,
    exception_type INTEGER,
    signal INTEGER,
    termination_code TEXT,
    reviewed_at_ms INTEGER,
    reviewed_by TEXT,
    reviewed_message_id INTEGER,
    matched_rule_id TEXT,
    review_note TEXT
);

INSERT INTO crash_reviews_new (
    review_key, thread_id, device_id, latest_crash_message_id, latest_crash_at_ms,
    app_version, installed_version, device_type, os_version,
    exception_type, signal, termination_code,
    reviewed_at_ms, reviewed_by, reviewed_message_id, matched_rule_id, review_note
)
SELECT
    CAST(cr.thread_id AS TEXT),
    cr.thread_id,
    u.device_id,
    cr.latest_crash_message_id,
    cr.latest_crash_at_ms,
    cr.app_version,
    cr.installed_version,
    cr.device_type,
    cr.os_version,
    cr.exception_type,
    cr.signal,
    cr.termination_code,
    cr.reviewed_at_ms,
    cr.reviewed_by,
    cr.reviewed_message_id,
    cr.matched_rule_id,
    cr.review_note
FROM crash_reviews cr
LEFT JOIN users u ON u.thread_id = cr.thread_id;

DROP TABLE crash_reviews;
ALTER TABLE crash_reviews_new RENAME TO crash_reviews;

CREATE INDEX idx_crash_reviews_unreviewed
    ON crash_reviews (reviewed_at_ms, latest_crash_at_ms DESC);

CREATE INDEX idx_crash_reviews_recent
    ON crash_reviews (latest_crash_at_ms DESC);

CREATE INDEX idx_crash_reviews_device
    ON crash_reviews (device_id);

-- 10. Rebuild crash_records with nullable thread_id/message_id and device_id/report_id.
CREATE TABLE crash_records_new (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    thread_id INTEGER,
    message_id INTEGER,
    device_id TEXT,
    report_id TEXT,
    crash_index INTEGER NOT NULL,
    received_at_ms INTEGER NOT NULL,
    window_begin TEXT,
    window_end TEXT,
    crash_day TEXT,
    user_id TEXT,
    app_version TEXT,
    app_build_version TEXT,
    installed_version TEXT,
    device_type TEXT,
    os_version TEXT,
    exception_type INTEGER,
    signal INTEGER,
    termination_code TEXT,
    matched_rule_id TEXT,
    dev_build INTEGER NOT NULL DEFAULT 0
);

INSERT INTO crash_records_new (
    id, thread_id, message_id, device_id, crash_index, received_at_ms,
    window_begin, window_end, crash_day, user_id,
    app_version, app_build_version, installed_version,
    device_type, os_version, exception_type, signal,
    termination_code, matched_rule_id, dev_build
)
SELECT
    cr.id,
    cr.thread_id,
    cr.message_id,
    COALESCE(cr.user_id, u.device_id),
    cr.crash_index,
    cr.received_at_ms,
    cr.window_begin,
    cr.window_end,
    cr.crash_day,
    cr.user_id,
    cr.app_version,
    cr.app_build_version,
    cr.installed_version,
    cr.device_type,
    cr.os_version,
    cr.exception_type,
    cr.signal,
    cr.termination_code,
    cr.matched_rule_id,
    cr.dev_build
FROM crash_records cr
LEFT JOIN users u ON u.thread_id = cr.thread_id;

DROP TABLE crash_records;
ALTER TABLE crash_records_new RENAME TO crash_records;

CREATE UNIQUE INDEX idx_crash_records_msg_crash
    ON crash_records (message_id, crash_index)
    WHERE message_id IS NOT NULL;

CREATE UNIQUE INDEX idx_crash_records_report_crash
    ON crash_records (report_id, crash_index)
    WHERE report_id IS NOT NULL;

CREATE UNIQUE INDEX idx_crash_records_thread_window
    ON crash_records (thread_id, window_begin, window_end, crash_index)
    WHERE thread_id IS NOT NULL;

CREATE INDEX idx_crash_records_day ON crash_records (crash_day);
CREATE INDEX idx_crash_records_received ON crash_records (received_at_ms DESC);
CREATE INDEX idx_crash_records_thread ON crash_records (thread_id);
CREATE INDEX idx_crash_records_device ON crash_records (device_id);
CREATE INDEX idx_crash_records_report ON crash_records (report_id);

-- 11. Local mirror of Discord support messages.
CREATE TABLE messages_cache (
    id INTEGER PRIMARY KEY,
    thread_id INTEGER NOT NULL,
    device_id TEXT NOT NULL,
    author_id INTEGER NOT NULL,
    message_type INTEGER NOT NULL,
    content TEXT NOT NULL,
    nonce TEXT,
    ai_message INTEGER NOT NULL DEFAULT 0,
    human_support_message INTEGER NOT NULL DEFAULT 0,
    is_hidden INTEGER NOT NULL DEFAULT 0,
    attachments_json TEXT NOT NULL DEFAULT '[]',
    created_at_ms INTEGER NOT NULL
);

CREATE INDEX idx_messages_cache_thread_id ON messages_cache (thread_id, id DESC);
CREATE INDEX idx_messages_cache_device_visible ON messages_cache (device_id, is_hidden, id DESC);
