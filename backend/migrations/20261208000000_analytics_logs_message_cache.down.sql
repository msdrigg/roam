DROP TABLE IF EXISTS messages_cache;

-- Restore crash_records
CREATE TABLE crash_records_old (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    thread_id INTEGER NOT NULL,
    message_id INTEGER NOT NULL,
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
    dev_build INTEGER NOT NULL DEFAULT 0,
    UNIQUE (message_id, crash_index),
    UNIQUE (thread_id, window_begin, window_end, crash_index)
);

INSERT INTO crash_records_old (
    id, thread_id, message_id, crash_index, received_at_ms,
    window_begin, window_end, crash_day, user_id,
    app_version, app_build_version, installed_version,
    device_type, os_version, exception_type, signal,
    termination_code, matched_rule_id, dev_build
)
SELECT
    id, thread_id, message_id, crash_index, received_at_ms,
    window_begin, window_end, crash_day, user_id,
    app_version, app_build_version, installed_version,
    device_type, os_version, exception_type, signal,
    termination_code, matched_rule_id, dev_build
FROM crash_records
WHERE thread_id IS NOT NULL AND message_id IS NOT NULL;

DROP TABLE crash_records;
ALTER TABLE crash_records_old RENAME TO crash_records;

CREATE INDEX idx_crash_records_day ON crash_records (crash_day);
CREATE INDEX idx_crash_records_received ON crash_records (received_at_ms DESC);
CREATE INDEX idx_crash_records_thread ON crash_records (thread_id);

-- Restore crash_reviews
CREATE TABLE crash_reviews_old (
    thread_id INTEGER PRIMARY KEY,
    latest_crash_message_id INTEGER,
    latest_crash_at_ms INTEGER NOT NULL,
    app_version TEXT,
    device_type TEXT,
    os_version TEXT,
    exception_type INTEGER,
    signal INTEGER,
    termination_code TEXT,
    reviewed_at_ms INTEGER,
    reviewed_by TEXT,
    reviewed_message_id INTEGER,
    matched_rule_id TEXT,
    review_note TEXT,
    installed_version TEXT
);

INSERT INTO crash_reviews_old (
    thread_id, latest_crash_message_id, latest_crash_at_ms,
    app_version, device_type, os_version,
    exception_type, signal, termination_code,
    reviewed_at_ms, reviewed_by, reviewed_message_id,
    matched_rule_id, review_note, installed_version
)
SELECT
    thread_id, latest_crash_message_id, latest_crash_at_ms,
    app_version, device_type, os_version,
    exception_type, signal, termination_code,
    reviewed_at_ms, reviewed_by, reviewed_message_id,
    matched_rule_id, review_note, installed_version
FROM crash_reviews
WHERE thread_id IS NOT NULL;

DROP TABLE crash_reviews;
ALTER TABLE crash_reviews_old RENAME TO crash_reviews;

CREATE INDEX idx_crash_reviews_unreviewed
    ON crash_reviews (reviewed_at_ms, latest_crash_at_ms DESC);
CREATE INDEX idx_crash_reviews_recent
    ON crash_reviews (latest_crash_at_ms DESC);

-- Restore pending_symbolications
CREATE TABLE pending_symbolications_old (
    id TEXT PRIMARY KEY,
    device_id TEXT NOT NULL,
    thread_id INTEGER NOT NULL,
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

INSERT INTO pending_symbolications_old (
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
FROM pending_symbolications
WHERE thread_id IS NOT NULL;

DROP TABLE pending_symbolications;
ALTER TABLE pending_symbolications_old RENAME TO pending_symbolications;

CREATE INDEX idx_pending_symbolications_lease
    ON pending_symbolications (
        completed_at_ms, failed_at_ms, leased_at_ms, retry_after_ms, received_at_ms
    );
CREATE INDEX idx_pending_symbolications_reap
    ON pending_symbolications (failed_at_ms, payload_reaped_at_ms);

DROP TABLE IF EXISTS crash_reports;
DROP TRIGGER IF EXISTS diagnostic_logs_ai;
DROP TRIGGER IF EXISTS diagnostic_logs_ad;
DROP TABLE IF EXISTS diagnostic_logs_fts;
DROP TABLE IF EXISTS diagnostic_logs;
DROP TABLE IF EXISTS diagnostic_uploads;
DROP TABLE IF EXISTS analytics_events;
DROP TABLE IF EXISTS user_daily_activity;
DROP TABLE IF EXISTS user_version_history;

-- Restore users
CREATE TABLE users_old (
    device_id TEXT PRIMARY KEY,
    thread_id int8 NOT NULL UNIQUE,
    apns_token TEXT,
    device_info_json TEXT,
    ai_disabled INTEGER NOT NULL DEFAULT 0
);

INSERT INTO users_old (device_id, thread_id, apns_token, device_info_json, ai_disabled)
SELECT device_id, thread_id, apns_token, device_info_json, ai_disabled
FROM users
WHERE thread_id IS NOT NULL;

DROP TABLE users;
ALTER TABLE users_old RENAME TO users;
