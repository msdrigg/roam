# Roam Backend (new)

## Motivation

-   Had to rewrite away from cloudflare workers due to being blocked by discord (shared public IP) and having no recourse

## Discord Bots

This service can run two Discord bots at the same time:

-   The bridge bot uses `DISCORD_TOKEN` and keeps the existing Roam app bridge working. It creates/reads support threads and sends user messages into Discord.
-   The optional AI responder bot uses a separate Discord application and token. It watches the same support threads, treats messages from the bridge bot as user messages, waits before responding, and sends normal Discord messages from the AI bot when it can answer.

The AI responder is disabled unless `AI_RESPONDER_ENABLED=true`.

## AI Responder Behavior

The responder is intentionally conservative:

-   It only considers messages sent by the bridge bot in threads that map to a known Roam user.
-   It waits `AI_RESPONDER_DELAY_SECONDS` seconds, default `30`, before answering. If the user sends another message during that window, the older pending response is cancelled.
-   Before answering, it re-reads the thread. If human support or the AI bot already replied after the triggering user message, it skips the response.
-   It makes one OpenAI Responses API call per reply, with two function tools: `bring_in_human_support` and `reply_and_bring_in_human_support`.
-   Every call carries the whole knowledge base: the support notes in `src/ai_responder_roam_docs.md`, then the website pages listed in `KNOWLEDGE_PAGES`, read from `AI_RESPONDER_DOCS_DIR` at startup. The notes are compiled in and win where the two disagree. Update them with each release, including the version section.
-   The prompt and knowledge are one developer message that is identical for every thread, so OpenAI caches it. Anything that varies (date, version, conversation) goes in the user message after it. The `OpenAI usage` log line shows cached and uncached tokens.
-   Rate limits, timeouts and server errors are retried twice. If a reply still cannot be produced, the thread is handed to human support.
-   Images and files are not sent to OpenAI, only their filenames.
-   `bring_in_human_support` posts a hidden Discord message that mentions `AI_RESPONDER_HUMAN_SUPPORT_USER_ID`.

Human handoff messages start with `!HiddenMessage`, for example:

```text
!HiddenMessage <@123456789> AI responder handoff requested.
Reason: user asked for the developer
```

The existing message-read APIs already filter `!HiddenMessage` and `:ninja:` messages, so handoff mentions alert Discord support without being returned to the app user.

## Environment

Existing bridge/backend variables:

```text
DISCORD_HELP_CHANNEL=
DISCORD_BOT_ID=
DISCORD_GUILD_ID=
DISCORD_TOKEN=
DISCORD_POST_CRASHES=false
SLASH_COMMANDS_BOT=auto
DISCORD_ADMIN_USER_IDS=
BACKEND_URL=
CRASH_API_KEY=
LEGACY_APP_API_KEY=
ECP_AUTH_KEYS=
ECP_DECOY_SECRET=
APNS_KEY_ID=
APNS_TEAM_ID=
APNS_PRIVATE_KEY=
APNS_BUNDLE_ID=
APNS_DISABLED=false
DATA_DIR=
DATABASE_URL=
LOG_RETENTION_DAYS=90
AUTOMATED_LOG_RETENTION_DAYS=7
SQLX_OFFLINE=true
```

Behavior toggles and retention:

-   `DISCORD_POST_CRASHES` (default `false`): when `false`, crashes, diagnostic uploads, and auto-review results are stored locally in SQLite and `DATA_DIR` instead of being posted into Discord threads. Set to `true` to restore Discord crash and diagnostic thread posts.
-   `SLASH_COMMANDS_BOT` (default `auto`): selects which bot registers and handles guild slash commands (`auto`, `ai`, or `bridge`). In `auto` mode, the AI responder bot owns slash commands when enabled and the bridge bot takes over otherwise.
-   `DISCORD_ADMIN_USER_IDS`: optional comma-separated Discord user IDs authorized to run admin slash commands. When unset, falls back to `AI_RESPONDER_HUMAN_SUPPORT_USER_ID`.
-   `LOG_RETENTION_DAYS` (default `90`): number of days to retain detailed rows in `diagnostic_logs` and `diagnostic_logs_fts` before background cleanup. Covers diagnostics a user submits by hand, not automated rows.
-   `AUTOMATED_LOG_RETENTION_DAYS` (default `7`): number of days to retain log lines the app uploads on its own while `/enablelogs` is on for that user (rows with `automated = 1` in `diagnostic_logs`). An hourly task deletes older rows, and the upload route drops lines already older than the window.

Optional AI responder variables:

```text
AI_RESPONDER_ENABLED=false
AI_RESPONDER_DISCORD_TOKEN=
AI_RESPONDER_DISCORD_BOT_ID=
AI_RESPONDER_HUMAN_SUPPORT_USER_ID=
OPENAI_API_KEY=
AI_RESPONDER_MODEL=gpt-6.1-terra
AI_RESPONDER_DELAY_SECONDS=30
AI_RESPONDER_DOCS_DIR=../docs/src/pages
```

When `AI_RESPONDER_ENABLED=true`, these are required:

-   `AI_RESPONDER_DISCORD_TOKEN`
-   `AI_RESPONDER_DISCORD_BOT_ID`
-   `AI_RESPONDER_HUMAN_SUPPORT_USER_ID`
-   `OPENAI_API_KEY`

## Discord Setup

This backend uses two Discord applications. Keep their tokens and bot user IDs separate:

-   The bridge bot is configured by `DISCORD_TOKEN` and `DISCORD_BOT_ID`.
-   The AI responder bot is configured by `AI_RESPONDER_DISCORD_TOKEN` and `AI_RESPONDER_DISCORD_BOT_ID`.

Set `AI_RESPONDER_DISCORD_BOT_ID` to the bot user's numeric Discord id, not the application id if those differ.

### Bridge bot install

The bridge bot creates support threads and posts app-user messages into them.

OAuth2 guild install scopes:

-   `bot`
-   `applications.commands` when `SLASH_COMMANDS_BOT` resolves to `bridge` (for example `SLASH_COMMANDS_BOT=bridge`, or `auto` when the AI responder is disabled).

Bot permissions:

-   View Channels
-   Send Messages
-   Send Messages in Threads
-   Create Public Threads
-   Create Private Threads, only if support threads are changed to private threads.
-   Read Message History

Privileged gateway intents:

-   Message Content Intent, because the bridge bot reads support-thread messages and forwards human replies back to app users.

### AI responder bot install

Create a second Discord application for the AI responder. Do not reuse the bridge bot token.

OAuth2 guild install scopes:

-   `bot`
-   `applications.commands`, when `SLASH_COMMANDS_BOT` resolves to `ai` (the default under `auto` when `AI_RESPONDER_ENABLED=true`), so the bot can register guild slash commands at startup.

Bot permissions:

-   View Channels
-   Send Messages
-   Send Messages in Threads
-   Read Message History

Whichever bot owns slash commands under `SLASH_COMMANDS_BOT` registers the guild commands at startup so changes take effect immediately in the support server.

Privileged gateway intents:

-   Message Content Intent, because the responder receives thread messages over the gateway and needs message text for context.
-   Server Members Intent is not required.
-   Presence Intent is not required.

The AI bot does not create support threads. It watches existing support threads, joins them when needed, sends typing indicators, posts AI replies, and posts hidden handoff/translation messages.

### Adding bots to the server

For each Discord application:

1.  Open the Discord Developer Portal.
2.  Select the application.
3.  Go to OAuth2 -> URL Generator.
4.  Select the guild install scopes listed above.
5.  Select the bot permissions listed above.
6.  Open the generated authorization URL in a browser.
7.  Choose the support server and authorize the bot.
8.  Go to Bot -> Privileged Gateway Intents and enable Message Content Intent.

After installing, verify the bot role has access to the parent support channel. Channel-specific permission overrides can deny access even when the OAuth install permissions are correct.

### Support channel and thread access

The parent support channel must allow both bot roles to:

-   View Channel
-   Read Message History
-   Send Messages in Threads
-   Send Messages

If support threads are public threads, the AI bot can join a thread itself as long as it can view the parent channel and the thread is not archived.

If support threads are private threads, the AI bot must be explicitly added to each private thread, or it must have a moderator-style permission such as Manage Threads that lets it see private threads. Private threads are only visible to invited members and moderators. A bot that cannot see a private thread will not receive gateway `MESSAGE_CREATE` events for that thread and REST calls such as joining the thread will fail with `403 Missing Access`.

The current backend attempts to have the AI bot add itself to a support thread before the bridge bot posts a user message. That means the actor is the AI bot, using `AI_RESPONDER_DISCORD_TOKEN`. If this logs `Missing Access`, fix the AI bot role's support-channel access or explicitly add the AI bot to the private thread.

If the design changes so the bridge bot adds the AI bot to private threads, the actor would be the bridge bot. In that case the bridge bot must already be able to access the thread and send messages in it, and it must call Discord's add-thread-member endpoint for `AI_RESPONDER_DISCORD_BOT_ID`.

## Fly Deployment

The checked-in `fly.toml` keeps non-secret runtime config in `[env]`, including `DATA_DIR` and `RUST_LOG`. Keep tokens and API keys in Fly secrets.

For the existing bridge/backend secrets:

```sh
fly secrets set \
  DISCORD_HELP_CHANNEL=... \
  DISCORD_BOT_ID=... \
  DISCORD_GUILD_ID=... \
  DISCORD_TOKEN=... \
  BACKEND_URL=... \
  CRASH_API_KEY=... \
  APNS_KEY_ID=... \
  APNS_TEAM_ID=... \
  APNS_PRIVATE_KEY=... \
  APNS_BUNDLE_ID=...
```

To enable the AI responder:

```sh
fly secrets set \
  AI_RESPONDER_ENABLED=true \
  AI_RESPONDER_DISCORD_TOKEN=... \
  AI_RESPONDER_DISCORD_BOT_ID=... \
  AI_RESPONDER_HUMAN_SUPPORT_USER_ID=... \
  OPENAI_API_KEY=... \
  AI_RESPONDER_MODEL=gpt-6.1-terra \
  AI_RESPONDER_DELAY_SECONDS=30
```

`AI_RESPONDER_DOCS_DIR` can be left unset on Fly. `fly.toml` sets it to `/app/docs/pages`, and the Dockerfile copies `docs/src/pages` there.

Deploy from the repository root, not from `backend/`, because the Docker image needs both `backend/` and `docs/src/pages` in the build context:

```sh
fly deploy . --config backend/fly.toml --dockerfile backend/Dockerfile
```

`--dockerfile` is needed because the `dockerfile` path in `fly.toml` resolves
relative to that file, not to the build context. The root `.dockerignore`
applies automatically and is what keeps `backend/target` (many GB) out of the
context - don't pass `--ignorefile`, which would override it.

Useful checks after deploy:

```sh
fly logs
curl https://backend.roam.msd3.io/health
```

## Using the system

Human support can send `:translate: text`, `/translate text`, or `<@bot> :translate: text`; reply-style `:translate:` also uses the referenced message text.

### Discord Slash Commands

Guild slash commands are registered and handled by the bot selected via `SLASH_COMMANDS_BOT` (`auto`, `ai`, or `bridge`). Admin commands check `DISCORD_ADMIN_USER_IDS` and fall back to `AI_RESPONDER_HUMAN_SUPPORT_USER_ID` when unset. When optional `user_id` is omitted inside a support thread, the command resolves the user mapped to that thread.

| Command | Purpose |
|---|---|
| `/userinfo [user_id]` | Show user profile, version history, recent activity, crash count, and unlock status. |
| `/versions [days] [platform]` | Show active user breakdown by app version and platform. |
| `/stats [days]` | Show analytics overview (DAU/WAU/MAU, new users, crashes, crash-free rates). |
| `/unlock [user_id]` | Grant developer unlock for a user. |
| `/revokeunlock [user_id]` | Revoke developer unlock for a user. |
| `/crashes [user_id] [app_version]` | List recent crash reports and summaries. |
| `/disableai [user_id]` | Disable the AI responder for a user. |
| `/enableai [user_id]` | Re-enable the AI responder for a user. |
| `/enablelogs [user_id]` | Turn on automated log collection for a user. Off by default. |
| `/disablelogs [user_id]` | Turn automated log collection back off. |
| `/translate text:<string>` | Translate a reply and post it visibly in the support thread (ephemeral ack to support). |

With log collection on, the app learns the flag from `log_collection_enabled` in the `/updates/{user_id}` and `/v3/messages/{user_id}` responses and posts the file-log lines written since its last successful upload to `POST /v3/logs` every 15 minutes while it runs. The route stores them in `diagnostic_logs` with `automated = 1` and answers `{ log_collection_enabled, accepted }`; once the flag is off it stores nothing and the app stops. Search them with `/v3/admin/logs?device_id=...&automated=true`.

Upgrade/device-info notices and crash/diagnostic dumps are no longer posted into Discord threads by default. User version changes and activity are tracked in SQLite, and crash reports, diagnostics, and auto-review results are stored locally in SQLite and `DATA_DIR`. Set `DISCORD_POST_CRASHES=true` if you want crash reports and diagnostics posted to Discord threads again.

## Authentication

The API is split into three zones, and which credential a route wants depends
only on which zone it is in.

**Public.** `/health`, `/`, and the `/v3/attest/*` handshake. A client that has
never attested holds nothing to present, so these are rate limited by IP
instead of authenticated.

**Crash tooling**, guarded by `CRASH_API_KEY`. The symbolication worker,
`scripts/roam_crashes.py`, dSYM upload from CI, the Discord proxy,
`/v3/admin/*`, and `/user-info` and `/thread-info`. No app build has ever
carried this key and none should: it can read and post to the support Discord
and query admin analytics.

**App routes**, guarded by an App Attest session. Everything the app calls.
A client registers a Secure Enclave key once (`POST /v3/attest/register`),
then exchanges an assertion for a session (`POST /v3/attest/session`) on each
launch. The session token is a bearer credential the app holds only in memory.

Inside that zone, routes are classified by what they cost, not by HTTP method.
Only the four that create something durable (`/v2/new-message`, `/new-message`,
`/v2/upload-diagnostics`, `/new-apns`, plus the legacy
`/upload-diagnostics/{key}`) require `X-Roam-Assertion` and
`X-Roam-Client-Data`, and only those are metered. So a token lifted out of the
app's memory can read that install's own messages and nothing more.
`GET /v3/ecp/auth-keys` (below) also checks an assertion, in its handler.
`POST /v3/logs` stays off the list: the app sends it on a 15-minute timer, and
it stores nothing unless a developer turned on log collection for that install.

Method-based classification looks equivalent and is not. `/typing` is a POST
the app sends every five seconds while someone is composing (720/hour), and
polling repeats every ten to sixty seconds (up to 360/hour). Metering either
breaks an ordinary conversation, and signing `/typing` puts a Secure Enclave
operation on a five-second timer, which is the assertion volume Apple's
guidance warns about. `auth.rs::requires_proof` and `requiresProof` in
`Shared/Backend/AppAttestation.swift` are the two halves of this list and have
to agree. `attest_keys.sign_count` plus
`replay_window` implement a 64-wide anti-replay window over assertion
counters, which rejects a captured assertion on its second use while still
accepting two that raced.

Apple's guidance is to require a strictly increasing counter. A strict
high-water mark also rejects the older of any two assertions that arrive out of
order, which HTTP does whenever the app has two writes in flight, so the window
trades that for a bounded reordering tolerance. Every counter is still spendable
exactly once, which is the property the anti-replay rule is there to provide.

An attested key is bound to the install id it first registered and never moves
to another, so a session can only address its own conversation. When a
reinstall clears `UserDefaults`, the backend hands the original id back and the
client adopts it, which is why the support thread survives a reinstall.

`LEGACY_APP_API_KEY` is the key older releases still send. It is accepted on
app routes only and carries no install binding. Only durable writes are
metered, at `LEGACY_HOURLY_LIMIT` per address per hour; polling and typing are
never metered, because throttling those would break the installs this key
exists to keep working. The budget is keyed by address because a release that
predates attestation cannot prove which install it is, which is also why it has
to be loose enough to tolerate several subscribers behind one carrier NAT
address. Unset it to refuse those releases outright.

The budget applies to message posting only, never to diagnostics upload. A
rejected send stays queued in the app and goes out on the next attempt, so a 429
there costs a delay; `MetricManager` in every shipped build deletes its cached
payload whatever the response says, so a 429 on diagnostics would destroy the
crash report instead. `auth.rs::is_metered` is deliberately narrower than
`requires_proof` for that reason. (The client bug is fixed going forward, but
the builds already in the field cannot be.)

The three write budgets are `ATTESTED_HOURLY_LIMIT` (60), `LEGACY_HOURLY_LIMIT`
(120 per address) and `UNATTESTED_HOURLY_LIMIT` (60). Attested and unattested
sit at the same number on purpose: with App Attest unavailable below macOS 27,
an unattested caller is an ordinary Mac user far more often than a suspect, and
the detection signal is the logged platform rather than a tighter cap.

### ECP auth key map

`GET /v3/ecp/auth-keys` returns the map the app uses to pick the key it
answers a Roku's `ecp-session` challenge with. Roku firmware below 14.5 takes
the key built into the app; newer firmware takes a key that must never ship in
the app or this repository, so it lives only in the `ECP_AUTH_KEYS` Fly secret.

Only an **attested session whose request carries a valid assertion** gets the
real map. Every other caller that `app_auth` admits (an unattested session,
the legacy key, an attested bearer token with a missing or failing assertion)
gets a 200 with a **decoy**: the real map's version and ranges, with each key
replaced by an uppercase GUID computed as
`HMAC-SHA256(ECP_DECOY_SECRET, caller id || range index)`. The caller id is
the install id, or the client address for the legacy key. A decoy is stable
for a caller, never derived from a real key, and logged at warn level with the
reason and caller id but no values. A request with no usable credential still
gets the auth layer's 401, and a database fault a 500, so a genuine client is
never handed a decoy for the server's own failure. The response is
`Cache-Control: no-store`.

`ECP_DECOY_SECRET` is an optional Fly secret, any long random string (for
example `openssl rand -hex 32`). Unset, each process picks a random one, so
decoys change on every deploy or restart, which a patient scraper could
notice.

The server cannot tell whether a client pinned its TLS connection. Pinning is
enforced only inside the app (`Shared/Backend/PinnedBackendSession.swift`);
a client that skips it and passes attestation still gets the real map.

A genuine Roam build only calls this route with an attested session. If it is
ever handed a decoy (for example an assertion that failed in transit), the TV
answers the decoy key with 601, the app falls back to its built-in key, and the
601 triggers a fresh fetch.

`ECP_AUTH_KEYS` holds the JSON the route returns, verbatim:

```json
{
  "version": 1,
  "keys": [
    { "min_firmware": "14.5", "max_firmware": null, "key": "EXAMPLE-NOT-A-REAL-KEY" }
  ]
}
```

- `version` is an integer. Bump it whenever the keys change; the app logs it.
- Each range is `min_firmware <= software-version < max_firmware`, compared
  numerically per dotted component (`14.5` equals `14.5.0`). `null` leaves
  that side open. Ranges may not overlap.
- `key` is the **final** key: the exact string the app appends to the
  challenge before `base64(SHA1(challenge + key))`. It is not passed through
  the character transform the built-in key goes through. Printable ASCII only.

The value is parsed and validated once at startup, and a malformed value stops
the server with an error that names the problem but never echoes the value.
Unset or empty serves `{"version": 0, "keys": []}`, and the app keeps using
its built-in key. Key values are never logged; only the version and the number
of ranges are. To set it:

```sh
fly secrets set ECP_AUTH_KEYS='{"version":1,"keys":[{"min_firmware":"14.5","max_firmware":null,"key":"..."}]}' ECP_DECOY_SECRET=... --app roam-backend
```

The app fetches the map at launch and at most once a day after that, plus
whenever a TV rejects the key it chose, so a changed secret reaches clients
within a day.

`POST /v3/ecp/auth-report` is an ordinary app route. The app calls it once
per TV and app build when a TV refuses sign-in without offering the
`client-id` method, sending `firmware`, `model`, `offeredMethods` and the usual
`installationInfo`. The server only logs it at warn level ("A Roku refused ECP
sign-in without offering client-id"), so look for it in `fly logs`.

`APP_ATTEST_ALLOW_DEVELOPMENT` must stay off in production. Builds signed with
a development profile attest against Apple's development environment, and
accepting those means the attestation proves nothing about the app that sent
it.

### The macOS fallback

App Attest reached macOS only in **macOS 27** (WWDC 2026 session 201), and the
Roam target deploys to macOS 15, so Macs below 27 cannot attest at all. They
authenticate at `POST /v3/attest/unattested` with their **Mac App Store
receipt** instead, which every copy carries because Roam ships
`app-store-connect` on every platform.

The receipt is verified properly: CMS SignedData, chain walked to the pinned
**Apple Root CA** (`apple_root_ca.der`, which is *not* the App Attest root),
RSA signature checked over the signed attributes with the `messageDigest`
binding the payload, then the bundle id matched against the policy. An earlier
cut took the client's word for "I cannot attest", which any caller can say;
that was not a credential.

What a receipt proves is narrower than an attestation, and the gap is worth
stating. It is a static file, so verifying it establishes that a genuine App
Store receipt for this bundle exists, not that the request came from the Mac it
was issued to. `receipt_bindings` maps one receipt to the first install that
presented it and hands that install id back on every later use, so a copied
receipt reaches the conversation it was copied from rather than opening a new
one.

**No other platform has a fallback, and no other platform ships the code for
one.** iOS 18, watchOS 11 and visionOS 2 all support App Attest, so a client
there claiming it cannot attest is tampering rather than an old OS. The client
half is inside `#if os(macOS)`, so an iOS binary does not contain the path at
all, and the server half refuses without a valid receipt. Both halves come out
together when macOS 27 becomes the floor.

Widget extensions cannot attest on any platform (Apple supports App Attest in
Action and SSO extensions only) and an extension bundle carries no receipt
either. Rather than give them a weaker credential, `sendBackendError` in a
widget writes the report into the shared app group and the containing app
sends it on its next launch. See `Shared/Backend/DeferredErrors.swift`.

An unattested session has the same capabilities as an attested one under a
lower message ceiling (`UNATTESTED_HOURLY_LIMIT`, 30, against
`MESSAGE_HOURLY_LIMIT`, 60): a receipt is replayable where an assertion is not,
so the weaker credential buys the smaller budget, and a refused send stays
queued in the app rather than being lost. Each session is logged at `warn` with
the platform, bundle id and app version the receipt named.

`APP_ATTEST_FALLBACK_ENABLED=false` closes the route outright. Set it once
macOS 27 is the deployment floor, in the same release that removes the
`#if os(macOS)` block from the client.

Two limits are worth stating plainly. A local Xcode build carries no receipt at
all, so developing against a production backend on a Mac below 27 needs a real
App Store or TestFlight build rather than a client-side bypass. And an iOS
receipt names the same bundle id as a Mac one, so a receipt extracted from an
iOS device would satisfy this route; the install binding, the lower ceiling and
the logging are what bound that, not the receipt check itself.

## Message History, Attachments, and Client Analytics

Support chat history is cached in SQLite (`messages_cache`) and synced from Discord as messages arrive or are paged backwards. Reading history for a user who has never sent a chat message returns an empty response without creating a Discord thread.

- `GET /updates/{user_id}`: preserves existing `?after=` polling and adds optional `?before=`, `?limit=`, and `?include_attachment_data=` (default `true` for older clients). Responses include additive `has_more`, `oldest_id`, and `developer_unlocked` fields.
- `GET /v3/messages/{user_id}`: paginated message history with the same response shape as `/updates/{user_id}`, except `include_attachment_data` defaults to `false` so clients fetch attachments on demand.
- `GET /v3/messages/{user_id}/{message_id}/attachments/{attachment_id}`: streams an attachment on demand for the user's message, refreshing expired Discord CDN URLs server-side when needed.
- `POST /v3/analytics/events`: ingests up to 50 client analytics events per request alongside `installationInfo`. Authenticated with the app Bearer session token and does not require a Secure Enclave assertion.

## Crash review API

Every endpoint below sits behind `x-api-key: $CRASH_API_KEY`, so a triage
client needs `BACKEND_URL` and `CRASH_API_KEY` and no Discord credentials of
its own. No app build carries this key; see [Authentication](#authentication).
The `roam-crash-triage` skill in `.claude/skills/` drives all of this.

When a symbolication completes, the backend stores the local report in SQLite
and `DATA_DIR`, records the crash review state keyed by `review_key` (which
works even when a user has never opened a Discord thread), and matches the
report against the auto-review rules in `src/crash_rules.rs`. A match marks the
entry reviewed as `auto:<rule id>`; no match leaves it in the unreviewed queue
for a human. An entry counts as unreviewed when it was never reviewed or when a
newer crash landed after the last review.

By default (`DISCORD_POST_CRASHES=false`), crash reports and auto-review notes
stay local and are not posted to Discord threads. When
`DISCORD_POST_CRASHES=true`, every message this flow writes into Discord is
prefixed `:ninja:` via `discord::support_only`, which is what
`DiscordMessage::is_hidden` keys on. Skipping it puts backtraces, rule ids and
fix verdicts into the reporter's in-app support chat and feeds them to the AI
responder as if the user had written them.

#### The two versions on a report

A report names both, and after an App Store update they differ:

- **`app_version`** - the crash's own MetricKit `appVersion`, the build that
  died. This is the matching key: scoring against anything else would report
  every historical crash from an updated device as a fix that did not hold.
- **`installed_version`** - `release=` off the report's `Install:` line, what
  the device was running when it *uploaded* the payload, up to a day later.

Fix status combines them. A crash predating the rule's `fixed_in` on a device
still behind it is `fixed` (update prompt); the same crash on a device that has
already updated past it is `already_updated` - reviewed, but with no update
prompt, because telling a reporter on 1.54 to update to 1.54 is how this system
loses their trust. A crash from the fixing release or later is `unfixed` and is
left in the queue. A report with neither version is `unknown`.

Both are filterable on `/v2/crashes`, and they answer different questions:
`app_version=1.53` finds the crashes that build *produced*,
`installed_version=1.53` finds the reporters still *running* it.

| Method | Path | Purpose |
|---|---|---|
| GET | `/v2/crashes` | List tracked crashes. `unreviewed=true`, `app_version=`, `installed_version=`, `before_ms=`, `limit=` (1-200). The two version filters AND together. Entries include `device_id`, `review_key`, `latest_report_id`, and nullable `thread_id`. Response carries `next_before_ms` as the page cursor. |
| GET | `/v2/crashes/records` | Individual crashes, newest first. `since=YYYY-MM-DD`, `app_version=`, `thread_id=`, `include_dev=true`, `before_id=`, `limit=` (1-1000). Response carries `next_before_id`. |
| GET | `/v2/crashes/daily` | Crash and device counts per day. Same filters as `/records`. |
| POST | `/v2/crashes/{thread_id}/backfill` | Re-read every `symbolicated.txt` already in a thread into `crash_records`. Idempotent. |
| GET | `/v2/crashes/{id}` | One entry's review state. `{id}` accepts a numeric `thread_id`, a `device_id`, or a `review_key`. |
| POST | `/v2/crashes/{id}/review` | Mark reviewed. `{id}` accepts `thread_id`, `device_id`, or `review_key`. Optional `reviewed_by`, `reviewed_message_id`, `matched_rule_id`, `note`. |
| DELETE | `/v2/crashes/{id}/review` | Reopen for review. `{id}` accepts `thread_id`, `device_id`, or `review_key`. |
| GET | `/v2/crashes/rules` | The auto-review rules. |
| GET | `/v2/discord/threads` | Forum threads. `archived_pages=` walks 100 archived per page (max 20). |
| GET | `/v2/discord/threads/{id}/messages` | Messages, newest first. `before=`, `after=`, `limit=` (1-100). |
| POST | `/v2/discord/threads/{id}/messages` | Post a reply. `content`, optional `reply_to_message_id`, `notify`. Mentions always suppressed. |
| GET | `/v2/discord/threads/{id}/messages/{mid}` | One message. |
| GET | `/v2/discord/threads/{id}/messages/{mid}/attachments/{aid}` | Stream an attachment through from Discord's CDN. Never buffered server-side. |

Snowflake ids are strings in every request and response, since they exceed
JavaScript's safe integer range.

#### Individual crash records

`crash_reviews` keeps one row per thread, and one report can hold hundreds of
`Crash N` sections, so neither answers "how many crashes". `crash_records`
stores one row per section, keyed by `(message_id, crash_index)`, written when
a report is posted and by the backfill endpoint for reports that predate the
table (`python3 scripts/roam_crashes.py backfill`).

`crash_day` is the device-local date of MetricKit's payload window, which has
no offset. Simulator and debug builds (`dyld_sim`, `Roam.debug.dylib`) are
flagged `dev_build` and left out of `/records` and `/daily` unless
`include_dev=true`.

### Adding an auto-review rule

Rules are a compiled-in list in `src/crash_rules.rs`, matched in order with
first-match-wins, so narrower rules go first - several distinct bugs share
`EXC_CRASH (10)` / `SIGKILL (9)`. Add a test alongside the rule that covers the
new report shape and asserts it does not steal matches from existing rules.

## Admin and Analytics API (`/v3/admin/*`)

All `/v3/admin/*` endpoints sit behind `x-api-key: $CRASH_API_KEY` and are
wrapped by `scripts/roam_crashes.py` (`python3 scripts/roam_crashes.py --help`).

| Method | Path | Purpose |
|---|---|---|
| GET | `/v3/admin/users` | List and filter users. Query: `release_version`, `build_version`, `os_platform`, `os_version`, `active_since_ms`, `has_thread`, `ai_disabled`, `developer_unlocked`, `search`, `before_ms`, `limit` (1-200, default 50). Returns `{ users, next_before_ms }`. |
| GET | `/v3/admin/users/{device_id}` | Detailed user record with `version_history`, `recent_activity`, `recent_crashes`, `recent_diagnostics`, `message_count`, and `crashes_30d`. |
| POST | `/v3/admin/users/{device_id}/ai` | Toggle AI responder for a user. Body: `{ "ai_disabled": bool }`. Returns updated `User`. |
| POST | `/v3/admin/users/{device_id}/unlock` | Grant or revoke developer unlock. Body: `{ "unlocked": bool, "post_to_thread": bool, "actor": string }`. Returns updated `User`. |
| GET | `/v3/admin/versions` | Active and total user breakdown by release, build, platform, and OS version. Query: `days` (default 7), `since` (`YYYY-MM-DD`), `os_platform`. |
| GET | `/v3/admin/analytics/overview` | Top-level overview: total users, DAU/WAU/MAU, new users (1d/7d/30d), crashes (24h/7d/unreviewed), crash-free DAU/WAU percentages, users with threads, and unlocked users. Query: `days` (default 30). |
| GET | `/v3/admin/analytics/dau` | Daily active users, new users, and request counts. Query: `since`, `until`, `os_platform`, `release_version`. |
| GET | `/v3/admin/analytics/retention` | Daily cohort retention (`cohort_size`, D1/D3/D7/D14/D30 retained counts). Query: `since`, `days` (default 30), `os_platform`, `release_version`. |
| GET | `/v3/admin/analytics/events` | Aggregated event summary (`{ summary }`), or raw rows (`{ events }`) when `raw=true`. Query: `event_name`, `device_id`, `since`, `until`, `release_version`, `raw`, `limit`. |
| GET | `/v3/admin/analytics/audio` | Headphones mode health per app version, newest first: users, sessions, hours, healthy / choppy / silent / failed / out-of-sync counts, latency, and errors, from the `audio_session` events. Query: `since` (default 30 days ago), `until`, `release_version`, `os_platform`, `transport`, `include_dev`. |
| GET | `/v3/admin/crashes/reports` | List local symbolicated crash reports stored on disk. Query: `device_id`, `app_version`, `installed_version`, `matched_rule_id`, `termination_code`, `since_ms`, `before_ms`, `limit`. Returns `{ reports, next_before_ms }`. |
| GET | `/v3/admin/crashes/reports/{report_id}` | Stream the local `symbolicated.txt` report (`text/plain`) without touching Discord. |
| GET | `/v3/admin/crashes/summary` | Top crash signatures grouped by rule, exception, signal, termination code, and `app_version`. Query: `since_ms`, `app_version`, `limit`. |
| GET | `/v3/admin/diagnostics` | List diagnostic uploads stored locally. Query: `device_id`, `release_version`, `since_ms`, `before_ms`, `limit`. Returns `{ uploads, next_before_ms }`. |
| GET | `/v3/admin/diagnostics/{upload_id}` | Return diagnostic upload metadata as JSON, or stream raw `Diagnostics.json` when `raw=true`. |
| GET | `/v3/admin/logs` | Full-text search (SQLite FTS5) over indexed diagnostic and crash logs. Query: `q`, `device_id`, `upload_id`, `level`, `category`, `source`, `release_version`, `since_ms`, `until_ms`, `automated`, `before_id`, `limit`. Returns `{ logs, next_before_id }`. |

### Regenerating the `.sqlx` offline cache

Adding or changing a `query_as!` needs the cache regenerated against a probe
database built from *every* migration, not just the initial one:

```bash
rm -f /tmp/probe.db
for f in migrations/*.up.sql; do sqlite3 /tmp/probe.db < "$f"; done
DATABASE_URL="sqlite:///tmp/probe.db" cargo sqlx prepare -- --lib --tests
```

`--tests` is not optional: several fixtures in `#[cfg(test)]` use `query_as!`,
and preparing with `-- --lib` alone silently drops their cache entries, so
`SQLX_OFFLINE=true cargo test` then fails to compile.

These queries used to be runtime-checked (`query_as::<_, T>`) because
`sqlx_sqlite`'s `column_nullable` calls `CStr::from_ptr` on the declared type
from `sqlite3_table_column_metadata` with no null check, and SQLite returns NULL
there for a column declared with no type - `users.device_id PRIMARY KEY` in the
initial migration was one, so `cargo sqlx prepare` segfaulted rustc.
`20260811120000_users_device_id_text` gave it an explicit `TEXT` type and the
macros went back to `query_as!`; preparing locally has worked since.
