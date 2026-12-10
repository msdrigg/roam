-- Per-user switch for automated log uploads, off for everyone until a
-- developer turns it on from Discord.
ALTER TABLE users ADD COLUMN log_collection_enabled INTEGER NOT NULL DEFAULT 0;

-- Marks rows the app uploaded on its own so they can be reaped on a shorter
-- schedule than diagnostics a user submits by hand.
ALTER TABLE diagnostic_logs ADD COLUMN automated INTEGER NOT NULL DEFAULT 0;
