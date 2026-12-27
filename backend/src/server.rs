use std::{path::PathBuf, time::Duration};

use crate::{
    audio_report::{self, AudioVersionReport},
    database::{
        AnalyticsEventFilter, AnalyticsEventRow, AnalyticsEventSummary, AnalyticsOverview,
        CohortRetentionRow, CrashReport, CrashReportFilter, CrashSignatureSummary,
        DailyActiveUsersRow, DeviceInfo, DiagnosticLog, DiagnosticLogFilter, DiagnosticUpload,
        DiagnosticUploadFilter, NewAnalyticsEvent, NewDiagnosticLog, PendingSymbolication, User,
        UserDailyActivity, UserListFilter, UserUpdate, UserVersionHistoryEntry,
        VersionBreakdownRow,
    },
    discord::{
        DiscordAuthor, DiscordFile, DiscordFileUpload, DiscordMessageOptions, SUPPORT_ONLY_PREFIX,
        support_only,
    },
    presence::UserPresenceInfo,
    symbolicate::{DsymUploadMetadata, LogEntry, RoamDebugInfo, scan_binary_uuids},
    utils::{i64_to_string, string_to_i64_optional},
};
use anyhow::Context;
use axum::{
    Extension, Json,
    body::{Body, to_bytes},
    extract::{DefaultBodyLimit, Multipart, Path, Query, State},
    http::{HeaderName, Request, StatusCode, header},
    response::{IntoResponse, Response},
    routing::{patch, post},
};
use axum::{Router, routing::get, serve::ListenerExt};
use base64::{Engine, prelude::BASE64_STANDARD};
#[cfg(test)]
use clap::Parser;
pub use error::{ApiError, UnauthorizedReason};
use futures::{StreamExt, stream};
use opentelemetry::trace::{SpanKind, TraceContextExt};
use serde::{Deserialize, Serialize};
use tokio::{io::AsyncWriteExt, net::TcpListener, task::JoinHandle};
use tokio_util::io::ReaderStream;
use tower_http::{
    catch_panic::CatchPanicLayer,
    cors::{AllowHeaders, AllowMethods, AllowOrigin, CorsLayer},
    request_id::{MakeRequestId, PropagateRequestIdLayer, RequestId, SetRequestIdLayer},
    trace::{DefaultOnFailure, DefaultOnRequest, DefaultOnResponse, TraceLayer},
};
use tracing::{Level, Span};
use tracing_opentelemetry::OpenTelemetrySpanExt;
use uuid::Uuid;

/// How long a leased payload stays out before another worker can re-claim it.
const LEASE_TTL: Duration = Duration::from_secs(15 * 60);

use crate::{AppContext, auth::Caller, discord::DiscordMessage};

const UPLOAD_LIMIT: usize = 10 * 1024 * 1024;

/// Ceiling for a streamed dSYM upload. Enforced while writing to disk rather than
/// by `DefaultBodyLimit`, which would buffer the body in memory.
const MAX_DSYM_UPLOAD_BYTES: u64 = 2 * 1024 * 1024 * 1024;

pub async fn start_server(
    app_context: AppContext,
) -> anyhow::Result<JoinHandle<anyhow::Result<()>>> {
    let port = app_context.port;
    let router = build_app(app_context);
    let router = router.clone();
    let future = async move {
        let tcp_listener = TcpListener::bind(format!("0.0.0.0:{port}"))
            .await
            .context(format!("Error binding to port {port}"))?
            .tap_io(|tcp_stream| {
                if let Err(err) = tcp_stream.set_nodelay(true) {
                    tracing::info!("failed to set TCP_NODELAY on incoming connection: {err:#}");
                }
            });

        let server = axum::serve(tcp_listener, router.into_make_service());
        server.await.context("error running HTTP server")?;
        anyhow::Result::Ok(())
    };

    tokio::task::Builder::new()
        .name("http-server")
        .spawn(future)
        .context("Error spawning http server")
}

fn build_app(app_context: AppContext) -> Router {
    let x_request_id: axum::http::HeaderName = HeaderName::from_static("x-request-id");

    let cors = CorsLayer::new()
        .allow_headers(AllowHeaders::mirror_request())
        .allow_methods(AllowMethods::mirror_request())
        .allow_origin(AllowOrigin::mirror_request());

    router(app_context.clone())
        .layer(
            TraceLayer::new_for_http()
                .make_span_with(|request: &Request<Body>| {
                    tracing::span!(
                        Level::DEBUG,
                        "request",
                        "otel.name" = %format!("{}: {}", request.method(), request.uri().path()),
                        "otel.kind" = ?SpanKind::Server,
                        method = %request.method(),
                        uri = %request.uri(),
                        version = ?request.version(),
                        headers = ?request.headers(),
                    )
                })
                .on_failure(DefaultOnFailure::default().level(Level::WARN))
                .on_request(DefaultOnRequest::new().level(Level::DEBUG))
                .on_response(
                    DefaultOnResponse::new()
                        .level(Level::DEBUG)
                        .include_headers(true),
                ),
        )
        .layer(SetRequestIdLayer::new(
            x_request_id.clone(),
            OpenTelemetryRequestId,
        ))
        .layer(cors)
        .layer(PropagateRequestIdLayer::new(x_request_id))
        .layer(CatchPanicLayer::new())
        .layer(DefaultBodyLimit::max(
            1024 * 1024 * 70, // 70 MB
        ))
}

// A `MakeRequestId` that increments an atomic counter
#[derive(Clone, Default)]
struct OpenTelemetryRequestId;

impl MakeRequestId for OpenTelemetryRequestId {
    fn make_request_id<B>(&mut self, _: &Request<B>) -> Option<RequestId> {
        let id: Uuid = get_current_trace_id();
        let request_id = id.as_simple().to_string().parse().unwrap();

        Some(RequestId::new(request_id))
    }
}

fn get_current_trace_id() -> Uuid {
    let trace_id = Span::current().context().span().span_context().trace_id();
    Uuid::from_bytes(trace_id.to_bytes())
}

/// The API is split into three zones by who is allowed to call them.
///
/// `public` is unauthenticated: health, and the attestation handshake a client
/// has to complete before it holds any credential. `crash` is the internal
/// tooling key, which no app build ever carries. `app` is everything the app
/// calls, behind an attested session or, for older releases, the legacy key.
fn router(app_context: AppContext) -> Router {
    let public = Router::new()
        .route("/health", get(|| async { "Healthy!" }))
        .route("/", get(|| async { "Hello, world!" }))
        .route(
            "/v3/appletv-icons/{bundle_id}",
            get(crate::appletv_icons::get_appletv_icon),
        )
        .route("/v3/attest/challenge", post(attest_challenge))
        .route("/v3/attest/register", post(attest_register))
        .route("/v3/attest/session", post(attest_session))
        .route("/v3/attest/unattested", post(attest_unattested_session));

    let crash = Router::new()
        // Crash review tracking.
        .route("/v2/crashes", get(list_crashes))
        .route("/v2/crashes/rules", get(list_crash_rules))
        .route("/v2/crashes/records", get(list_crash_records))
        .route("/v2/crashes/daily", get(daily_crash_counts))
        .route(
            "/v2/crashes/{thread_id}/backfill",
            post(backfill_crash_records),
        )
        .route("/v2/crashes/{id}", get(get_crash))
        .route(
            "/v2/crashes/{id}/review",
            post(review_crash).delete(unreview_crash),
        )
        // Discord proxy. Lets the crash key read threads, messages and
        // attachments without ever handling a bot token.
        .route("/v2/discord/threads", get(list_discord_threads))
        .route(
            "/v2/discord/threads/{thread_id}",
            patch(rename_discord_thread),
        )
        .route(
            "/v2/discord/threads/{thread_id}/messages",
            get(list_discord_messages).post(post_discord_message),
        )
        .route(
            "/v2/discord/threads/{thread_id}/messages/{message_id}",
            get(get_discord_message),
        )
        .route(
            "/v2/discord/threads/{thread_id}/messages/{message_id}/attachments/{attachment_id}",
            get(stream_discord_attachment),
        )
        .route("/v2/symbolicate/lease", get(lease_pending_symbolications))
        .route("/v2/symbolicate/dsym/{uuid}", get(get_dsym_by_uuid))
        .route("/v2/symbolicate/result", post(submit_symbolication_result))
        .route("/v2/symbolicate/requeue", post(requeue_symbolications))
        // Streams to disk, so the global 70 MB body limit must not apply here.
        .route(
            "/v2/upload-roam-dsym",
            post(upload_roam_dsym).layer(DefaultBodyLimit::disable()),
        )
        .route("/user-info/{user_id}", get(get_user_info))
        .route("/thread-info/{thread_id}", get(get_thread_info))
        // Agent and admin analytics, diagnostics, crash reports, and user management.
        .route("/v3/admin/users", get(admin_list_users))
        .route("/v3/admin/users/{device_id}", get(admin_get_user_detail))
        .route("/v3/admin/users/{device_id}/ai", post(admin_set_user_ai))
        .route(
            "/v3/admin/users/{device_id}/unlock",
            post(admin_set_user_unlock),
        )
        .route("/v3/admin/versions", get(admin_version_breakdown))
        .route(
            "/v3/admin/analytics/overview",
            get(admin_analytics_overview),
        )
        .route("/v3/admin/analytics/dau", get(admin_analytics_dau))
        .route(
            "/v3/admin/analytics/retention",
            get(admin_analytics_retention),
        )
        .route("/v3/admin/analytics/events", get(admin_analytics_events))
        .route("/v3/admin/analytics/audio", get(admin_analytics_audio))
        .route("/v3/admin/crashes/reports", get(admin_list_crash_reports))
        .route(
            "/v3/admin/crashes/reports/{report_id}",
            get(admin_get_crash_report_file),
        )
        .route("/v3/admin/crashes/summary", get(admin_crash_summary))
        .route("/v3/admin/diagnostics", get(admin_list_diagnostics))
        .route(
            "/v3/admin/diagnostics/{upload_id}",
            get(admin_get_diagnostic_upload),
        )
        .route("/v3/admin/logs", get(admin_search_logs))
        .layer(axum::middleware::from_fn_with_state(
            app_context.clone(),
            crate::auth::crash_auth,
        ));

    let app = Router::new()
        .route("/messages/{user_id}", get(get_user_messages))
        .route("/updates/{user_id}", get(get_user_state))
        .route("/v3/messages/{user_id}", get(get_user_messages_v3))
        .route(
            "/v3/messages/{user_id}/{message_id}/attachments/{attachment_id}",
            get(stream_user_attachment_v3),
        )
        .route("/v3/analytics/events", post(ingest_analytics_events))
        .route("/new-message", post(new_message_old))
        .route("/v2/new-message", post(new_message))
        .route("/v2/upload-diagnostics", post(upload_metric_diagnostics))
        .route(AUTOMATED_LOGS_PATH, post(upload_automated_logs))
        .route("/new-apns", post(new_apns))
        .route(
            "/upload-diagnostics/{diagnostic_key}",
            post(upload_diagnostics),
        )
        .route("/typing/{user_id}", post(update_user_typing))
        .route("/v3/ecp/auth-report", post(ecp_auth_report))
        .layer(axum::middleware::from_fn_with_state(
            app_context.clone(),
            crate::auth::app_auth,
        ));

    let attested = Router::new()
        .route(crate::auth::ECP_AUTH_KEYS_PATH, get(ecp_auth_keys))
        .layer(axum::middleware::from_fn_with_state(
            app_context.clone(),
            crate::auth::app_auth,
        ));

    public
        .merge(crash)
        .merge(app)
        .merge(attested)
        .with_state(app_context)
}

/// The firmware-range to ECP auth key map.
///
/// Only an attested session with a valid assertion gets the real map. Any
/// other caller `app_auth` admitted gets a decoy of the same shape with a 200,
/// so a scraper cannot tell it was refused. A request with no usable
/// credential still gets `app_auth`'s 401.
async fn ecp_auth_keys(
    State(app_context): State<AppContext>,
    Extension(caller): Extension<Caller>,
    headers: axum::http::HeaderMap,
) -> Result<Response, ApiError> {
    let refusal = match &caller.kind {
        crate::auth::CallerKind::Attested { .. } => {
            match crate::auth::verify_attested_request(
                &app_context,
                &headers,
                &axum::http::Method::GET,
                crate::auth::ECP_AUTH_KEYS_PATH,
            )
            .await
            {
                Ok(()) => None,
                // A database fault is ours, not the caller's; a decoy here
                // would mislead a genuine client.
                Err(ApiError::DatabaseError(err)) => return Err(ApiError::DatabaseError(err)),
                Err(ApiError::UnauthorizedBecause(reason, _)) => {
                    Some(format!("assertion rejected ({reason:?})"))
                }
                Err(_) => Some("assertion rejected".to_string()),
            }
        }
        crate::auth::CallerKind::Unattested => Some("unattested session".to_string()),
        crate::auth::CallerKind::Legacy => Some("legacy key".to_string()),
    };

    let real = app_context.ecp_auth_keys();
    let body = match refusal {
        None => {
            tracing::info!(
                user_id = caller.user_id.as_deref().unwrap_or("--"),
                version = real.version,
                "Served the ECP auth key map"
            );
            real.clone()
        }
        Some(reason) => {
            let caller_id = match &caller.user_id {
                Some(user_id) => format!("user:{user_id}"),
                None => format!("ip:{}", crate::auth::client_ip(&headers)),
            };
            tracing::warn!(%reason, %caller_id, "Served decoy ECP auth keys");
            real.decoy(app_context.ecp_decoy_secret(), &caller_id)
        }
    };
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(body)).into_response())
}

/// A TV that stopped offering the `client-id` sign-in method and then refused
/// the app. Sent once per TV per app version.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EcpAuthReport {
    firmware: Option<String>,
    model: Option<String>,
    offered_methods: Vec<String>,
    installation_info: Option<DeviceInfo>,
}

/// Caps each client-supplied string so a bad client cannot flood the log.
fn clip(value: &str) -> String {
    value.chars().take(64).collect()
}

async fn ecp_auth_report(
    State(app_context): State<AppContext>,
    Extension(caller): Extension<Caller>,
    Json(report): Json<EcpAuthReport>,
) -> StatusCode {
    if let Some(user_id) = caller.user_id.as_deref() {
        let now = crate::auth::now_ms();
        if let Err(err) = app_context
            .activity_coalescer()
            .record(
                app_context.db_client(),
                user_id,
                report.installation_info.as_ref(),
                now,
            )
            .await
        {
            tracing::warn!(
                user_id = %user_id,
                error = ?err,
                "Failed to record ECP auth report activity"
            );
        }
    }
    let methods: Vec<String> = report
        .offered_methods
        .iter()
        .take(8)
        .map(|m| clip(m))
        .collect();
    let info = report.installation_info.unwrap_or(DeviceInfo {
        user_id: None,
        build_version: None,
        release_version: None,
        os_platform: None,
        os_version: None,
        user_locale: None,
    });
    tracing::warn!(
        user_id = caller.user_id.as_deref().unwrap_or("--"),
        firmware = %clip(report.firmware.as_deref().unwrap_or("--")),
        model = %clip(report.model.as_deref().unwrap_or("--")),
        offered_methods = ?methods,
        build_version = %clip(info.build_version.as_deref().unwrap_or("--")),
        os_platform = %clip(info.os_platform.as_deref().unwrap_or("--")),
        os_version = %clip(info.os_version.as_deref().unwrap_or("--")),
        "A Roku refused ECP sign-in without offering client-id"
    );
    StatusCode::NO_CONTENT
}

// ---------------------------------------------------------------------------
// App Attest handshake
// ---------------------------------------------------------------------------

/// How long a challenge stays spendable.
const CHALLENGE_TTL: Duration = Duration::from_secs(5 * 60);

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ChallengeResponse {
    challenge: String,
    expires_at_ms: i64,
}

/// Hands out a single-use challenge.
///
/// Unauthenticated by necessity: a client that has never attested holds no
/// credential to present here, so the only control available is the rate limit.
async fn attest_challenge(
    State(app_context): State<AppContext>,
    headers: axum::http::HeaderMap,
) -> Result<Json<ChallengeResponse>, ApiError> {
    let now = crate::auth::now_ms();
    let ip = crate::auth::client_ip(&headers);
    if !app_context.rate_limiter().check(
        &format!("challenge:{ip}"),
        60,
        Duration::from_secs(3600),
        now,
    ) {
        return Err(ApiError::RateLimited("Too many challenges".to_string()));
    }

    let challenge = crate::auth::random_token();
    let expires_at_ms = now + CHALLENGE_TTL.as_millis() as i64;
    app_context
        .db_client()
        .issue_challenge(&challenge, now, expires_at_ms)
        .await
        .map_err(ApiError::DatabaseError)?;

    Ok(Json(ChallengeResponse {
        challenge,
        expires_at_ms,
    }))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RegisterRequest {
    /// The key identifier `DCAppAttestService.generateKey` returned, base64 as
    /// the framework hands it over.
    key_id: String,
    /// Base64 of the CBOR attestation object.
    attestation: String,
    challenge: String,
    /// Install id this device wants to own. Honoured only the first time a key
    /// registers; the response carries whatever the key is actually bound to.
    user_id: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SessionResponse {
    token: String,
    session_id: String,
    /// The install id the caller is bound to, which after a reinstall is the
    /// one already on file rather than the one the client just generated.
    user_id: String,
    expires_at_ms: i64,
    attested: bool,
}

async fn attest_register(
    State(app_context): State<AppContext>,
    headers: axum::http::HeaderMap,
    Json(request): Json<RegisterRequest>,
) -> Result<Json<SessionResponse>, ApiError> {
    let now = crate::auth::now_ms();
    let ip = crate::auth::client_ip(&headers);
    if !app_context.rate_limiter().check(
        &format!("register:{ip}"),
        20,
        Duration::from_secs(3600),
        now,
    ) {
        return Err(ApiError::RateLimited("Too many registrations".to_string()));
    }

    if !app_context
        .db_client()
        .consume_challenge(&request.challenge, now)
        .await
        .map_err(ApiError::DatabaseError)?
    {
        return Err(ApiError::unauthorized(
            UnauthorizedReason::ChallengeInvalid,
            "Challenge is unknown, spent, or expired",
        ));
    }

    let key_id = BASE64_STANDARD
        .decode(&request.key_id)
        .map_err(|_| ApiError::BadRequest("keyId is not valid base64".to_string()))?;
    let attestation = BASE64_STANDARD
        .decode(&request.attestation)
        .map_err(|_| ApiError::BadRequest("attestation is not valid base64".to_string()))?;

    let verified = crate::attest::verify_attestation(
        &attestation,
        &key_id,
        &request.challenge,
        app_context.attest_policy(),
        chrono::Utc::now(),
    )
    .map_err(|err| {
        tracing::warn!(?err, %ip, "Rejected App Attest registration");
        ApiError::unauthorized(
            UnauthorizedReason::AttestationInvalid,
            "Attestation is not valid",
        )
    })?;

    let key = crate::database::AttestKey {
        key_id: crate::auth::hex(&verified.key_id),
        public_key: verified.public_key,
        user_id: request.user_id.clone(),
        bundle_id: verified.bundle_id.clone(),
        environment: verified.environment.as_str().to_string(),
        sign_count: 0,
        replay_window: 0,
        revoked_at_ms: None,
    };
    let bound_user_id = app_context
        .db_client()
        .register_attest_key(&key, &verified.receipt, now)
        .await
        .map_err(ApiError::DatabaseError)?;

    if bound_user_id != request.user_id {
        tracing::info!(
            key_id = %key.key_id,
            bound_user_id = %bound_user_id,
            requested_user_id = %request.user_id,
            "Attested key kept its original install id"
        );
    }

    let (token, session) = crate::auth::mint_session(
        &app_context,
        &bound_user_id,
        Some(key.key_id.clone()),
        Some(verified.bundle_id),
        true,
    )
    .await?;

    if let Err(err) = app_context
        .activity_coalescer()
        .record(app_context.db_client(), &bound_user_id, None, now)
        .await
    {
        tracing::warn!(
            user_id = %bound_user_id,
            error = ?err,
            "Failed to record attested registration activity"
        );
    }

    tracing::info!(
        key_id = %key.key_id,
        user_id = %bound_user_id,
        environment = %verified.environment.as_str(),
        "Registered an attested key"
    );

    Ok(Json(SessionResponse {
        token,
        session_id: session.session_id,
        user_id: bound_user_id,
        expires_at_ms: session.expires_at_ms,
        attested: true,
    }))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RefreshRequest {
    key_id: String,
    /// Base64 of the CBOR assertion.
    assertion: String,
    /// Base64 of the exact client data bytes the assertion signed. On this
    /// route its `s` field carries the challenge rather than a session id,
    /// because the caller has no session yet.
    client_data: String,
}

/// Exchanges an assertion for a fresh session.
///
/// This is the only place a session comes from after the one-time registration,
/// so a client that loses its token proves possession of the Secure Enclave key
/// again rather than falling back to anything weaker.
async fn attest_session(
    State(app_context): State<AppContext>,
    Json(request): Json<RefreshRequest>,
) -> Result<Json<SessionResponse>, ApiError> {
    let now = crate::auth::now_ms();

    let assertion = BASE64_STANDARD
        .decode(&request.assertion)
        .map_err(|_| ApiError::BadRequest("assertion is not valid base64".to_string()))?;
    let client_data = BASE64_STANDARD
        .decode(&request.client_data)
        .map_err(|_| ApiError::BadRequest("clientData is not valid base64".to_string()))?;

    let key_id = crate::auth::hex(
        &BASE64_STANDARD
            .decode(&request.key_id)
            .map_err(|_| ApiError::BadRequest("keyId is not valid base64".to_string()))?,
    );

    let key = app_context
        .db_client()
        .get_attest_key(&key_id)
        .await
        .map_err(ApiError::DatabaseError)?
        .ok_or_else(|| {
            ApiError::unauthorized(UnauthorizedReason::KeyUnknown, "Attested key is unknown")
        })?;
    if key.revoked_at_ms.is_some() {
        return Err(ApiError::unauthorized(
            UnauthorizedReason::KeyRevoked,
            "Attested key was revoked",
        ));
    }

    let verified = crate::attest::verify_assertion(
        &assertion,
        &key.public_key,
        &client_data,
        app_context.attest_policy(),
        &key.bundle_id,
    )
    .map_err(|err| {
        tracing::warn!(%key_id, ?err, "Rejected session refresh assertion");
        ApiError::unauthorized(
            UnauthorizedReason::AssertionInvalid,
            "Assertion is not valid",
        )
    })?;

    let parsed: crate::auth::AssertionClientData = serde_json::from_slice(&client_data)
        .map_err(|_| ApiError::BadRequest("clientData is not the expected shape".to_string()))?;
    if parsed.p != "/v3/attest/session" || parsed.m != "POST" {
        return Err(ApiError::unauthorized(
            UnauthorizedReason::AssertionMismatch,
            "Assertion does not cover this request",
        ));
    }
    if !app_context
        .db_client()
        .consume_challenge(&parsed.s, now)
        .await
        .map_err(ApiError::DatabaseError)?
    {
        return Err(ApiError::unauthorized(
            UnauthorizedReason::ChallengeInvalid,
            "Challenge is unknown, spent, or expired",
        ));
    }

    crate::auth::commit_counter(
        &app_context,
        &key_id,
        key.sign_count,
        key.replay_window,
        verified.counter,
        now,
    )
    .await?;

    tracing::info!(
        %key_id,
        user_id = %key.user_id,
        counter = verified.counter,
        "Refreshed an attested session"
    );

    let (token, session) = crate::auth::mint_session(
        &app_context,
        &key.user_id,
        Some(key_id),
        Some(key.bundle_id),
        true,
    )
    .await?;

    if let Err(err) = app_context
        .activity_coalescer()
        .record(app_context.db_client(), &key.user_id, None, now)
        .await
    {
        tracing::warn!(
            user_id = %key.user_id,
            error = ?err,
            "Failed to record attested session refresh activity"
        );
    }

    Ok(Json(SessionResponse {
        token,
        session_id: session.session_id,
        user_id: key.user_id,
        expires_at_ms: session.expires_at_ms,
        attested: true,
    }))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UnattestedRequest {
    user_id: String,
    challenge: String,
    /// Base64 of the Mac App Store receipt from `Bundle.main.appStoreReceiptURL`.
    /// Required: without it the caller is only asserting it cannot attest, and
    /// an assertion is not a credential.
    receipt: String,
    /// What the client reported about why it cannot attest, recorded so the
    /// size of this population can be watched rather than guessed at.
    #[serde(default)]
    reason: Option<String>,
}

/// Issues a session to a Mac that cannot attest, against its App Store receipt.
///
/// App Attest reached macOS only in macOS 27 and Roam deploys to macOS 15, so
/// every Mac below 27 authenticates here. The receipt is what makes that a
/// credential rather than a claim: an earlier cut took the client's word for
/// "I cannot attest", which any caller can say. Only macOS builds compile the
/// code that calls this, and only a genuine Apple-signed receipt gets past it.
///
/// What a receipt proves is narrower than an attestation. It is a static file,
/// so it establishes that a genuine App Store receipt for this bundle exists,
/// not that this request came from the Mac it was issued to. Binding one
/// receipt to one install is what caps a copied receipt to a single
/// conversation.
async fn attest_unattested_session(
    State(app_context): State<AppContext>,
    headers: axum::http::HeaderMap,
    Json(request): Json<UnattestedRequest>,
) -> Result<Json<SessionResponse>, ApiError> {
    if !app_context.app_attest_fallback_enabled() {
        return Err(ApiError::unauthorized(
            UnauthorizedReason::FallbackClosed,
            "This build must attest; the receipt fallback is closed",
        ));
    }

    let now = crate::auth::now_ms();
    let ip = crate::auth::client_ip(&headers);
    if !app_context.rate_limiter().check(
        &format!("unattested-session:{ip}"),
        3,
        Duration::from_secs(3600),
        now,
    ) {
        return Err(ApiError::RateLimited(
            "Too many unattested sessions".to_string(),
        ));
    }

    if !app_context
        .db_client()
        .consume_challenge(&request.challenge, now)
        .await
        .map_err(ApiError::DatabaseError)?
    {
        return Err(ApiError::unauthorized(
            UnauthorizedReason::ChallengeInvalid,
            "Challenge is unknown, spent, or expired",
        ));
    }

    let receipt_der = BASE64_STANDARD
        .decode(&request.receipt)
        .map_err(|_| ApiError::BadRequest("receipt is not valid base64".to_string()))?;
    let receipt = crate::attest::verify_receipt(
        &receipt_der,
        &app_context.attest_policy().bundle_ids,
        chrono::Utc::now(),
    )
    .map_err(|err| {
        tracing::warn!(?err, %ip, "Rejected an App Store receipt");
        ApiError::unauthorized(
            UnauthorizedReason::ReceiptInvalid,
            "App Store receipt is not valid",
        )
    })?;

    let bound_user_id = app_context
        .db_client()
        .bind_receipt(
            &receipt.fingerprint,
            &request.user_id,
            &receipt.bundle_id,
            &receipt.app_version,
            now,
        )
        .await
        .map_err(ApiError::DatabaseError)?;

    tracing::warn!(
        user_id = %bound_user_id,
        requested_user_id = %request.user_id,
        %ip,
        bundle_id = %receipt.bundle_id,
        app_version = %receipt.app_version,
        reason = request.reason.as_deref().unwrap_or("--"),
        "Issued an unattested session against an App Store receipt"
    );

    let (token, session) = crate::auth::mint_session(
        &app_context,
        &bound_user_id,
        None,
        Some(receipt.bundle_id),
        false,
    )
    .await?;

    if let Err(err) = app_context
        .activity_coalescer()
        .record(app_context.db_client(), &bound_user_id, None, now)
        .await
    {
        tracing::warn!(
            user_id = %bound_user_id,
            error = ?err,
            "Failed to record unattested session activity"
        );
    }

    Ok(Json(SessionResponse {
        token,
        session_id: session.session_id,
        user_id: bound_user_id,
        expires_at_ms: session.expires_at_ms,
        attested: false,
    }))
}

#[derive(serde::Deserialize)]
struct AfterQuery {
    #[serde(default, deserialize_with = "string_to_i64_optional")]
    after: Option<i64>,
}

#[derive(serde::Deserialize)]
struct MessageListQuery {
    #[serde(default, deserialize_with = "string_to_i64_optional")]
    after: Option<i64>,
    #[serde(default, deserialize_with = "string_to_i64_optional")]
    before: Option<i64>,
    #[serde(default)]
    limit: Option<u8>,
    #[serde(default)]
    include_attachment_data: Option<bool>,
}

#[derive(Serialize)]
struct UserState {
    messages: Vec<DiscordMessageDownload>,
    presence: UserPresenceInfo,
    has_more: bool,
    oldest_id: Option<String>,
    developer_unlocked: bool,
    log_collection_enabled: bool,
}

#[derive(Serialize)]
pub struct DiscordMessageDownload {
    #[serde(serialize_with = "i64_to_string")]
    pub id: i64,
    pub nonce: Option<String>,
    pub content: String,
    pub author: DiscordAuthor,
    #[serde(rename = "type")]
    pub message_type: u8,
    pub attachments: Vec<DiscordFile>,
    pub ai_message: bool,
    pub human_support_message: bool,
}
impl DiscordMessageDownload {
    /// `include_attachment_data` pulls every attachment's bytes back off
    /// Discord's CDN so the caller gets the file inline. That is what a polling
    /// client needs for an incoming message it has never seen, and pure waste
    /// on the echo of a message the caller just uploaded: it re-fetched an 8MB
    /// diagnostics file only to base64 it into an 11MB response, for bytes the
    /// device already had on disk. The sender keeps its local copy instead, so
    /// that path asks for metadata only.
    async fn prepare(
        message: DiscordMessage,
        ai_bot_id: Option<i64>,
        human_support_user_id: Option<i64>,
        include_attachment_data: bool,
    ) -> Result<Self, error::ApiError> {
        let translated_support = message.is_translated_support_message();
        let message = message.normalize();
        let ai_message = !translated_support && Some(message.author.id) == ai_bot_id;
        let human_support_message =
            translated_support || Some(message.author.id) == human_support_user_id;
        let attachments = stream::iter(message.attachments)
            .map(|attachment| async move {
                let url = attachment.url;
                let id = attachment.id;
                if !include_attachment_data {
                    return Ok(DiscordFile {
                        id,
                        content_type: attachment
                            .content_type
                            .unwrap_or_else(|| "application/octet-stream".to_string()),
                        filename: attachment.filename,
                        data: Vec::new(),
                    });
                }
                let data = match reqwest::get(&url).await {
                    Ok(response) => match response.bytes().await {
                        Ok(bytes) => bytes.to_vec(),
                        Err(e) => {
                            return Err(ApiError::BadRequest(format!(
                                "Error reading attachment: {e}"
                            )));
                        }
                    },
                    Err(e) => {
                        return Err(ApiError::BadRequest(format!(
                            "Error downloading attachment: {e}"
                        )));
                    }
                };

                Ok(DiscordFile {
                    id,
                    content_type: attachment
                        .content_type
                        .unwrap_or_else(|| "application/octet-stream".to_string()),
                    filename: attachment.filename,
                    data,
                })
            })
            .buffer_unordered(10) // Adjust concurrency level
            .collect::<Vec<Result<DiscordFile, ApiError>>>()
            .await;

        let attachments = attachments.into_iter().collect::<Result<Vec<_>, _>>()?;

        Ok(Self {
            id: message.id,
            nonce: message.nonce,
            content: message.content,
            author: message.author,
            message_type: message.message_type,
            attachments,
            ai_message,
            human_support_message,
        })
    }
}

async fn fetch_user_state(
    device_id: String,
    query: MessageListQuery,
    default_include_attachment_data: bool,
    caller: Caller,
    app_context: AppContext,
) -> Result<Json<UserState>, ApiError> {
    caller.authorize_user(&device_id)?;
    let presence = app_context.presence_info(&device_id).await;
    let Some(mut user) = app_context
        .db_client()
        .get_user_with_id(&device_id)
        .await
        .map_err(ApiError::DatabaseError)?
    else {
        return Ok(Json(UserState {
            messages: Vec::new(),
            presence,
            has_more: false,
            oldest_id: None,
            developer_unlocked: false,
            log_collection_enabled: false,
        }));
    };

    if user.thread_id.is_none() {
        return Ok(Json(UserState {
            messages: Vec::new(),
            presence,
            has_more: false,
            oldest_id: None,
            developer_unlocked: user.developer_unlocked,
            log_collection_enabled: user.log_collection_enabled,
        }));
    }

    if user.messages_synced_at_ms.is_none() {
        app_context.ensure_messages_synced(&user).await?;
        if let Some(refreshed) = app_context
            .db_client()
            .get_user_with_id(&device_id)
            .await
            .map_err(ApiError::DatabaseError)?
        {
            user = refreshed;
        }
    }

    let limit = i64::from(query.limit.unwrap_or(50).clamp(1, 100));
    let include_attachment_data = query
        .include_attachment_data
        .unwrap_or(default_include_attachment_data);
    let db = app_context.db_client();

    let (rows, has_more) = if let Some(before_id) = query.before {
        let mut rows = db
            .get_cached_messages_before(&device_id, before_id, false, limit + 1)
            .await
            .map_err(ApiError::DatabaseError)?;
        if (rows.len() as i64) < limit && !user.history_exhausted {
            let oldest_in_cache = db
                .oldest_cached_message_id(&device_id)
                .await
                .map_err(ApiError::DatabaseError)?;
            let fetch_before = oldest_in_cache
                .map(|oldest| oldest.min(before_id))
                .unwrap_or(before_id);
            app_context
                .fetch_and_cache_older_messages(&user, fetch_before, limit as u8)
                .await?;
            if let Some(refreshed) = db
                .get_user_with_id(&device_id)
                .await
                .map_err(ApiError::DatabaseError)?
            {
                user = refreshed;
            }
            rows = db
                .get_cached_messages_before(&device_id, before_id, false, limit + 1)
                .await
                .map_err(ApiError::DatabaseError)?;
        }
        let has_extra = (rows.len() as i64) > limit;
        if has_extra {
            rows.truncate(limit as usize);
        }
        rows.reverse();
        (rows, has_extra || !user.history_exhausted)
    } else if let Some(after_id) = query.after {
        let mut rows = db
            .get_cached_messages_after(&device_id, Some(after_id), false, limit)
            .await
            .map_err(ApiError::DatabaseError)?;
        rows.reverse();
        let reference_id = rows.first().map(|m| m.id).unwrap_or(after_id);
        let older_count = db
            .count_cached_messages_before(&device_id, reference_id, false)
            .await
            .map_err(ApiError::DatabaseError)?;
        (rows, older_count > 0 || !user.history_exhausted)
    } else {
        let mut rows = db
            .get_cached_messages_before(&device_id, i64::MAX, false, limit + 1)
            .await
            .map_err(ApiError::DatabaseError)?;
        let has_extra = (rows.len() as i64) > limit;
        if has_extra {
            rows.truncate(limit as usize);
        }
        rows.reverse();
        (rows, has_extra || !user.history_exhausted)
    };

    let oldest_id = rows.first().map(|m| m.id.to_string());
    let ai_bot_id = app_context.ai_responder_discord_bot_id();
    let human_support_user_id = app_context.ai_responder_human_support_user_id();
    let messages = stream::iter(rows)
        .map(|cached| async move {
            let cached_ai = cached.ai_message;
            let cached_human = cached.human_support_message;
            let mut download = DiscordMessageDownload::prepare(
                cached.to_discord_message(),
                ai_bot_id,
                human_support_user_id,
                include_attachment_data,
            )
            .await?;
            download.ai_message = download.ai_message || cached_ai;
            download.human_support_message = download.human_support_message || cached_human;
            Ok::<_, ApiError>(download)
        })
        .buffered(10)
        .collect::<Vec<_>>()
        .await
        .into_iter()
        .collect::<Result<Vec<_>, _>>()?;

    Ok(Json(UserState {
        messages,
        presence,
        has_more,
        oldest_id,
        developer_unlocked: user.developer_unlocked,
        log_collection_enabled: user.log_collection_enabled,
    }))
}

async fn get_user_state(
    Path(device_id): Path<String>,
    Query(query): Query<MessageListQuery>,
    Extension(caller): Extension<Caller>,
    State(app_context): State<AppContext>,
) -> Result<Json<UserState>, ApiError> {
    fetch_user_state(device_id, query, true, caller, app_context).await
}

async fn get_user_messages_v3(
    Path(device_id): Path<String>,
    Query(query): Query<MessageListQuery>,
    Extension(caller): Extension<Caller>,
    State(app_context): State<AppContext>,
) -> Result<Json<UserState>, ApiError> {
    fetch_user_state(device_id, query, false, caller, app_context).await
}

async fn stream_user_attachment_v3(
    Path((user_id, message_id, attachment_id)): Path<(String, i64, i64)>,
    Extension(caller): Extension<Caller>,
    State(app_context): State<AppContext>,
) -> Result<Response, ApiError> {
    caller.authorize_user(&user_id)?;
    let Some(cached) = app_context
        .db_client()
        .get_cached_message(message_id)
        .await
        .map_err(ApiError::DatabaseError)?
    else {
        return Err(ApiError::NotFound(format!(
            "Message {message_id} not found"
        )));
    };

    if cached.device_id != user_id || cached.is_hidden {
        return Err(ApiError::NotFound(format!(
            "Message {message_id} not found"
        )));
    }

    let mut attachment = cached
        .attachments()
        .into_iter()
        .find(|a| a.id == attachment_id)
        .ok_or_else(|| {
            ApiError::NotFound(format!(
                "Message {message_id} has no attachment {attachment_id}"
            ))
        })?;

    let upstream = match app_context
        .discord_client()
        .stream_attachment(&attachment.url)
        .await
    {
        Ok(resp) => resp,
        Err(crate::discord::DiscordError::ApiError { status, .. })
            if status == reqwest::StatusCode::FORBIDDEN
                || status == reqwest::StatusCode::NOT_FOUND =>
        {
            // Discord signed CDN URLs expire after 24 hours; refresh the single
            // message to pick up fresh query parameters and retry once.
            let fresh = app_context
                .discord_client()
                .get_message(cached.thread_id, message_id)
                .await?;
            if let Ok(attachments_json) = serde_json::to_string(&fresh.attachments)
                && let Err(err) = app_context
                    .db_client()
                    .update_cached_message_attachments(message_id, &attachments_json)
                    .await
            {
                tracing::warn!(
                    message_id,
                    error = ?err,
                    "Failed to update refreshed attachment URLs in cache"
                );
            }
            attachment = fresh
                .attachments
                .into_iter()
                .find(|a| a.id == attachment_id)
                .ok_or_else(|| {
                    ApiError::NotFound(format!(
                        "Message {message_id} has no attachment {attachment_id}"
                    ))
                })?;
            app_context
                .discord_client()
                .stream_attachment(&attachment.url)
                .await?
        }
        Err(err) => return Err(err.into()),
    };

    let content_type = attachment
        .content_type
        .unwrap_or_else(|| "application/octet-stream".to_string());
    let content_length = upstream.content_length();
    let filename = attachment.filename;

    let mut response = Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, content_type)
        .header(header::CACHE_CONTROL, "private, max-age=300")
        .header(
            header::CONTENT_DISPOSITION,
            format!("inline; filename=\"{}\"", filename.replace('"', "")),
        );
    if let Some(len) = content_length {
        response = response.header(header::CONTENT_LENGTH, len);
    }

    response
        .body(Body::from_stream(upstream.bytes_stream()))
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))
}

async fn get_user_messages(
    Path(device_id): Path<String>,
    Query(query): Query<AfterQuery>,
    Extension(caller): Extension<Caller>,
    State(app_context): State<AppContext>,
) -> Result<Json<Vec<DiscordMessage>>, ApiError> {
    caller.authorize_user(&device_id)?;
    let Some(user) = app_context
        .db_client()
        .get_user_with_id(&device_id)
        .await
        .map_err(ApiError::DatabaseError)?
    else {
        return Ok(Json(Vec::new()));
    };

    if user.thread_id.is_none() {
        return Ok(Json(Vec::new()));
    }

    app_context.ensure_messages_synced(&user).await?;
    let mut cached = app_context
        .db_client()
        .get_cached_messages_after(&device_id, query.after, false, 100)
        .await
        .map_err(ApiError::DatabaseError)?;
    cached.reverse();
    let messages = cached
        .into_iter()
        .map(|m| m.to_discord_message().normalize())
        .collect();

    Ok(Json(messages))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AnalyticsEventsRequest {
    user_id: String,
    #[serde(default)]
    installation_info: Option<DeviceInfo>,
    events: Vec<ClientAnalyticsEvent>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClientAnalyticsEvent {
    name: String,
    #[serde(default, alias = "occurred_at_ms")]
    occurred_at_ms: Option<i64>,
    #[serde(default)]
    properties: Option<serde_json::Value>,
}

fn sanitize_event_name(raw: &str) -> Option<String> {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
        .take(64)
        .collect();
    (!cleaned.is_empty()).then_some(cleaned)
}

async fn ingest_analytics_events(
    State(app_context): State<AppContext>,
    Extension(caller): Extension<Caller>,
    Json(req): Json<AnalyticsEventsRequest>,
) -> Result<StatusCode, ApiError> {
    caller.authorize_user(&req.user_id)?;

    let user = app_context
        .ensure_user_record(
            &req.user_id,
            &UserUpdate {
                apns_token: None,
                device_info: req.installation_info.clone(),
                thread_id: None,
            },
        )
        .await?;
    let user = app_context
        .refresh_user(user, None, &req.installation_info)
        .await?;

    let now_ms = crate::auth::now_ms();
    let mut rows = Vec::new();
    for ev in req.events.into_iter().take(50) {
        let Some(event_name) = sanitize_event_name(&ev.name) else {
            continue;
        };
        let occurred_at_ms = ev.occurred_at_ms.filter(|&ts| ts > 0).unwrap_or(now_ms);
        let event_day = crate::activity::utc_day_string(occurred_at_ms);
        let properties_json = ev
            .properties
            .and_then(|val| serde_json::to_string(&val).ok().filter(|s| s.len() <= 4096));
        rows.push(NewAnalyticsEvent {
            device_id: req.user_id.clone(),
            event_name,
            event_day,
            occurred_at_ms,
            release_version: user.release_version.clone(),
            build_version: user.build_version.clone(),
            os_platform: user.os_platform.clone(),
            os_version: user.os_version.clone(),
            properties_json,
        });
    }

    if !rows.is_empty() {
        app_context
            .db_client()
            .insert_analytics_events(&rows)
            .await
            .map_err(ApiError::DatabaseError)?;
    }

    Ok(StatusCode::NO_CONTENT)
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct ApnsRequest {
    user_id: String,
    apns_token: String,
    installation_info: Option<DeviceInfo>,
}

async fn new_apns(
    State(app_context): State<AppContext>,
    Extension(caller): Extension<Caller>,
    Json(req): Json<ApnsRequest>,
) -> Result<String, ApiError> {
    let ApnsRequest {
        apns_token,
        user_id: device_id,
        installation_info,
    } = req;
    caller.authorize_user(&device_id)?;

    let user = app_context
        .ensure_user_record(
            &device_id,
            &UserUpdate {
                apns_token: Some(apns_token.clone()),
                device_info: installation_info.clone(),
                thread_id: None,
            },
        )
        .await?;

    app_context
        .refresh_user(user, Some(apns_token).as_ref(), &installation_info)
        .await?;

    Ok("OK".to_string())
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageRequest {
    user_id: String,
    apns_token: Option<String>,
    content: Option<String>,
    attachments: Option<Vec<DiscordFileUpload>>,
    nonce: Option<String>,
    installation_info: Option<DeviceInfo>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageRequestV2 {
    user_id: String,
    content: String,
    attachment: Option<DiscordFileUpload>,
    installation_info: Option<DeviceInfo>,
    nonce: Option<String>,
    /// Set by clients that keep their own copy of what they just uploaded, so
    /// the echo can skip re-fetching it off Discord and base64ing it back.
    /// Absent on every release that predates the flag, which still needs the
    /// bytes returned to build the sent message's attachment.
    #[serde(default)]
    omit_attachment_data: bool,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct DiagnosticRequest {
    user_id: String,
    metrics_payloads: Vec<String>,
    diagnostics: RoamDebugInfo,
    installation_info: DeviceInfo,
}

fn build_diagnostic_logs(
    upload_id: &str,
    device_id: &str,
    logs: &[LogEntry],
    release_version: Option<&str>,
    os_version: Option<&str>,
    automated: bool,
) -> Vec<NewDiagnosticLog> {
    logs.iter()
        .map(|entry| NewDiagnosticLog {
            upload_id: upload_id.to_string(),
            device_id: device_id.to_string(),
            logged_at: Some(entry.timestamp.to_rfc3339()),
            logged_at_ms: Some(entry.timestamp.timestamp_millis()),
            level: entry.level.clone(),
            category: entry.category.clone(),
            source: entry.source.clone(),
            message: entry.message.clone(),
            release_version: release_version.map(str::to_string),
            os_version: os_version.map(str::to_string),
            automated,
        })
        .collect()
}

pub const AUTOMATED_LOGS_PATH: &str = "/v3/logs";

/// Ceiling on lines stored from one automated upload. The app sends at most
/// this many per request and picks up the rest on its next pass.
const AUTOMATED_LOGS_MAX_LINES: usize = 5_000;

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct AutomatedLogsRequest {
    user_id: String,
    #[serde(default)]
    installation_info: Option<DeviceInfo>,
    logs: Vec<LogEntry>,
}

#[derive(Serialize)]
struct AutomatedLogsResponse {
    log_collection_enabled: bool,
    accepted: u64,
}

/// Stores lines the app collected on its own. Refuses nothing: when the flag
/// is off it stores nothing and says so, and the app stops uploading.
async fn upload_automated_logs(
    State(app_context): State<AppContext>,
    Extension(caller): Extension<Caller>,
    Json(request): Json<AutomatedLogsRequest>,
) -> Result<Json<AutomatedLogsResponse>, ApiError> {
    caller.authorize_user(&request.user_id)?;
    let user = app_context
        .db_client()
        .get_user_with_id(&request.user_id)
        .await
        .map_err(ApiError::DatabaseError)?;
    let Some(user) = user.filter(|u| u.log_collection_enabled) else {
        return Ok(Json(AutomatedLogsResponse {
            log_collection_enabled: false,
            accepted: 0,
        }));
    };

    // Lines the reaper would delete on its next pass, or stamped by a clock
    // far enough ahead to dodge it, are dropped at the door.
    let now_ms = chrono::Utc::now().timestamp_millis();
    let retention_ms =
        (app_context.automated_log_retention_days().min(36_500) as i64) * 24 * 60 * 60 * 1000;
    let oldest_ms = now_ms - retention_ms;
    let newest_ms = now_ms + 24 * 60 * 60 * 1000;
    let mut logs = request.logs;
    logs.retain(|entry| {
        let ts = entry.timestamp.timestamp_millis();
        (oldest_ms..=newest_ms).contains(&ts)
    });
    if logs.len() > AUTOMATED_LOGS_MAX_LINES {
        logs.drain(..logs.len() - AUTOMATED_LOGS_MAX_LINES);
    }

    let info = request.installation_info.as_ref();
    let release_version = info
        .and_then(|i| i.release_version.clone())
        .or(user.release_version.clone());
    let os_version = info
        .and_then(|i| i.os_version.clone())
        .or(user.os_version.clone());
    let upload_id = format!("auto-{}", Uuid::new_v4());
    let rows = build_diagnostic_logs(
        &upload_id,
        &user.device_id,
        &logs,
        release_version.as_deref(),
        os_version.as_deref(),
        true,
    );
    let accepted = app_context
        .db_client()
        .insert_diagnostic_logs(&rows)
        .await
        .map_err(ApiError::DatabaseError)?;

    Ok(Json(AutomatedLogsResponse {
        log_collection_enabled: true,
        accepted,
    }))
}

async fn upload_metric_diagnostics(
    State(app_context): State<AppContext>,
    Extension(caller): Extension<Caller>,
    Json(diagnostic_request): Json<DiagnosticRequest>,
) -> Result<(), ApiError> {
    let DiagnosticRequest {
        user_id: device_id,
        installation_info,
        diagnostics,
        metrics_payloads,
    } = diagnostic_request;
    caller.authorize_user(&device_id)?;

    let user = app_context
        .ensure_user_record(
            &device_id,
            &UserUpdate {
                apns_token: None,
                device_info: Some(installation_info.clone()),
                thread_id: None,
            },
        )
        .await?;
    let user = app_context
        .refresh_user(user, None, &Some(installation_info.clone()))
        .await?;

    let thread_id = if app_context.discord_post_crashes() {
        match user.thread_id {
            Some(tid) => Some(tid),
            None => {
                let (_updated, tid) = app_context
                    .ensure_user_thread(
                        &device_id,
                        &UserUpdate {
                            apns_token: None,
                            device_info: Some(installation_info.clone()),
                            thread_id: None,
                        },
                    )
                    .await?;
                Some(tid)
            }
        }
    } else {
        user.thread_id
    };

    let now_ms = chrono::Utc::now().timestamp_millis();
    let upload_id = Uuid::new_v4().to_string();
    let diagnostics_json = serde_json::to_string(&diagnostics)
        .map_err(|e| ApiError::BadRequest(format!("Error serializing diagnostics: {e}")))?;
    let installation_info_json = serde_json::to_string(&installation_info)
        .map_err(|e| ApiError::BadRequest(format!("Error serializing installation info: {e}")))?;

    let diagnostics_dir = app_context.data_dir().join("diagnostics");
    tokio::fs::create_dir_all(&diagnostics_dir)
        .await
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;
    let diagnostics_path = diagnostics_dir.join(format!("{upload_id}.json"));
    tokio::fs::write(&diagnostics_path, diagnostics_json.as_bytes())
        .await
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;

    let release_version = installation_info
        .release_version
        .clone()
        .or_else(|| diagnostics.installation_info.release_version.clone());
    let build_version = installation_info
        .build_version
        .clone()
        .or_else(|| diagnostics.installation_info.build_version.clone());
    let os_platform = installation_info
        .os_platform
        .clone()
        .or_else(|| diagnostics.installation_info.os_platform.clone());
    let os_version = installation_info
        .os_version
        .clone()
        .or_else(|| diagnostics.installation_info.os_version.clone());
    let user_locale = installation_info
        .user_locale
        .clone()
        .or_else(|| diagnostics.installation_info.user_locale.clone());

    let debug_errors_json = (!diagnostics.debug_errors.is_empty())
        .then(|| serde_json::to_string(&diagnostics.debug_errors).ok())
        .flatten();
    let faulting_backtraces_json = diagnostics
        .faulting_thread_backtraces
        .as_ref()
        .filter(|v| !v.is_empty())
        .and_then(|v| serde_json::to_string(v).ok());

    let upload_row = DiagnosticUpload {
        id: upload_id.clone(),
        device_id: device_id.clone(),
        thread_id,
        received_at_ms: now_ms,
        release_version: release_version.clone(),
        build_version,
        os_platform,
        os_version: os_version.clone(),
        user_locale,
        payload_count: metrics_payloads.len() as i64,
        log_count: diagnostics.logs.len() as i64,
        debug_error_count: diagnostics.debug_errors.len() as i64,
        device_count: diagnostics.devices.len() as i64,
        diagnostics_path: Some(diagnostics_path.to_string_lossy().to_string()),
        debug_errors_json,
        faulting_backtraces_json,
    };
    app_context
        .db_client()
        .insert_diagnostic_upload(&upload_row)
        .await
        .map_err(ApiError::DatabaseError)?;

    let new_logs = build_diagnostic_logs(
        &upload_id,
        &device_id,
        &diagnostics.logs,
        release_version.as_deref(),
        os_version.as_deref(),
        false,
    );
    if !new_logs.is_empty() {
        app_context
            .db_client()
            .insert_diagnostic_logs(&new_logs)
            .await
            .map_err(ApiError::DatabaseError)?;
    }

    if app_context.discord_post_crashes()
        && let Some(tid) = thread_id
    {
        app_context
            .discord_client()
            .send_message(
                tid,
                &support_only("MK Diagnostics Payload Received"),
                Some(DiscordFileUpload {
                    content_type: "application/json".to_string(),
                    filename: "diagnostics.json".to_string(),
                    data: serde_json::to_vec(&metrics_payloads).map_err(|e| {
                        ApiError::BadRequest(format!("Error serializing diagnostics: {e}"))
                    })?,
                    paired_messages: vec![],
                }),
                Some(&DiscordMessageOptions::default()),
            )
            .await?;

        app_context
            .discord_client()
            .send_message(
                tid,
                &support_only("MK Diagnostics Supporting Data"),
                Some(DiscordFileUpload {
                    content_type: "application/json".to_string(),
                    filename: "diagnostics.json".to_string(),
                    data: diagnostics_json.as_bytes().to_vec(),
                    paired_messages: vec![],
                }),
                Some(&DiscordMessageOptions::default()),
            )
            .await?;
    }

    let pending_dir = app_context.data_dir().join("pending-symbolication");
    tokio::fs::create_dir_all(&pending_dir)
        .await
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;

    let total = metrics_payloads.len();

    for (idx, payload_json) in metrics_payloads.into_iter().enumerate() {
        // Scan for binary UUIDs rather than parsing the payload. Ingest only
        // needs the UUID list as a dSYM pre-fetch hint, and the parser reserves
        // a 256 MiB stack to survive deep `subFrames` nesting - a reservation
        // this 256 MB VM cannot map, so calling it here panicked *after* the
        // Discord posts and before the insert, dropping every crash
        // uploaded while it was deployed. `scan_binary_uuids` is a flat pass
        // over bytes already in memory and cannot fail; the worker still parses
        // the payload properly on a machine with room for it.
        let binary_uuids: Vec<String> = scan_binary_uuids(payload_json.as_bytes())
            .into_iter()
            .collect();
        let binary_uuids_json = serde_json::to_string(&binary_uuids).map_err(|e| {
            ApiError::SymbolicationError(anyhow::anyhow!("Error serializing binary UUIDs: {e}"))
        })?;

        let id = Uuid::new_v4().to_string();
        let payload_path = pending_dir.join(format!("{id}.json"));
        tokio::fs::write(&payload_path, payload_json.as_bytes())
            .await
            .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;

        let row = PendingSymbolication {
            id,
            device_id: device_id.clone(),
            thread_id,
            upload_id: Some(upload_id.clone()),
            payload_path: payload_path.to_string_lossy().to_string(),
            diagnostics_json: diagnostics_json.clone(),
            installation_info_json: installation_info_json.clone(),
            binary_uuids_json,
            payload_index: idx as i64,
            received_at_ms: chrono::Utc::now().timestamp_millis(),
            leased_at_ms: None,
            completed_at_ms: None,
            failed_at_ms: None,
            attempts: 0,
            last_error: None,
        };
        app_context
            .db_client()
            .insert_pending_symbolication(&row)
            .await
            .map_err(ApiError::DatabaseError)?;
    }

    tracing::info!(
        user_id = %device_id,
        upload_id = %upload_id,
        thread_id = ?thread_id,
        enqueued = total,
        logs = new_logs.len(),
        "Stored diagnostic upload and enqueued MetricKit payloads for symbolication"
    );

    Ok(())
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct DsymUploadResponse {
    extracted_root: String,
    indexed_debug_ids: Vec<String>,
}

/// Deletes the temp upload on drop so an early return (bad request, extraction
/// failure, client hangup) can't leak a few hundred megabytes onto the volume.
struct TempUpload(PathBuf);

impl Drop for TempUpload {
    fn drop(&mut self) {
        if let Err(err) = std::fs::remove_file(&self.0)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::warn!(path = %self.0.display(), %err, "Failed to remove temp dSYM upload");
        }
    }
}

/// Accepts a `multipart/form-data` upload with text fields `bundleIdentifier`,
/// `appVersion`, `buildVersion`, `platform` and a file field `dsymZip`.
///
/// The zip is streamed straight to the data volume rather than buffered: dSYM
/// archives are 100 MB+ and the previous base64-in-JSON body OOM-killed the
/// 256 MB machine (three copies of the payload live at once).
async fn upload_roam_dsym(
    State(app_context): State<AppContext>,
    mut multipart: Multipart,
) -> Result<Json<DsymUploadResponse>, ApiError> {
    let mut bundle_identifier = String::new();
    let mut app_version = String::new();
    let mut build_version = String::new();
    let mut platform = String::new();
    let mut upload: Option<TempUpload> = None;
    let mut bytes_written: u64 = 0;

    let temp_dir = app_context.data_dir().join("tmp");
    tokio::fs::create_dir_all(&temp_dir)
        .await
        .with_context(|| format!("creating temp upload directory {}", temp_dir.display()))
        .map_err(ApiError::SymbolicationError)?;

    while let Some(mut field) = multipart
        .next_field()
        .await
        .map_err(|err| ApiError::BadRequest(format!("reading multipart field: {err}")))?
    {
        let Some(name) = field.name().map(str::to_string) else {
            continue;
        };

        if name == "dsymZip" {
            let temp_path = temp_dir.join(format!("dsym-upload-{}.zip", Uuid::new_v4()));
            let temp_upload = TempUpload(temp_path.clone());
            let mut file = tokio::fs::File::create(&temp_path)
                .await
                .with_context(|| format!("creating temp dSYM upload {}", temp_path.display()))
                .map_err(ApiError::SymbolicationError)?;

            while let Some(chunk) = field
                .chunk()
                .await
                .map_err(|err| ApiError::BadRequest(format!("reading dsymZip field: {err}")))?
            {
                bytes_written += chunk.len() as u64;
                if bytes_written > MAX_DSYM_UPLOAD_BYTES {
                    return Err(ApiError::BadRequest(format!(
                        "dsymZip exceeds the {} MB upload limit",
                        MAX_DSYM_UPLOAD_BYTES / (1024 * 1024)
                    )));
                }
                file.write_all(&chunk)
                    .await
                    .with_context(|| format!("writing temp dSYM upload {}", temp_path.display()))
                    .map_err(ApiError::SymbolicationError)?;
            }

            file.flush()
                .await
                .with_context(|| format!("flushing temp dSYM upload {}", temp_path.display()))
                .map_err(ApiError::SymbolicationError)?;
            drop(file);
            upload = Some(temp_upload);
            continue;
        }

        let value = field
            .text()
            .await
            .map_err(|err| ApiError::BadRequest(format!("reading field {name}: {err}")))?;
        match name.as_str() {
            "bundleIdentifier" => bundle_identifier = value,
            "appVersion" => app_version = value,
            "buildVersion" => build_version = value,
            "platform" => platform = value,
            _ => tracing::warn!(field = %name, "Ignoring unknown dSYM upload field"),
        }
    }

    if bundle_identifier.trim().is_empty()
        || app_version.trim().is_empty()
        || build_version.trim().is_empty()
        || platform.trim().is_empty()
    {
        return Err(ApiError::BadRequest(
            "bundleIdentifier, appVersion, buildVersion, and platform are required".to_string(),
        ));
    }

    let Some(upload) = upload else {
        return Err(ApiError::BadRequest(
            "a dsymZip file part is required".to_string(),
        ));
    };

    let metadata = DsymUploadMetadata {
        bundle_identifier,
        app_version,
        build_version,
        platform,
    };
    tracing::info!(
        bytes = bytes_written,
        platform = %metadata.platform,
        build_version = %metadata.build_version,
        "Received dSYM upload; extracting"
    );
    let stored = app_context
        .store_dsym_zip(metadata, upload.0.clone())
        .await?;
    drop(upload);
    tracing::info!(
        path = %stored.extracted_root.display(),
        indexed_uuids = stored.indexed_debug_ids.len(),
        "Stored uploaded dSYM archive"
    );
    Ok(Json(DsymUploadResponse {
        extracted_root: stored.extracted_root.display().to_string(),
        indexed_debug_ids: stored.indexed_debug_ids,
    }))
}

#[derive(serde::Deserialize)]
struct LeaseQuery {
    #[serde(default = "default_lease_n")]
    n: i64,
}

fn default_lease_n() -> i64 {
    5
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MatchedDsym {
    pub uuid: String,
    pub breakpad_id: String,
    pub filename: String,
    pub size_bytes: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LeasedPayload {
    pub id: String,
    pub payload_index: i64,
    pub device_id: String,
    #[serde(serialize_with = "crate::utils::i64_to_string")]
    pub thread_id: i64,
    pub metric_payload_json: String,
    pub diagnostics: serde_json::Value,
    pub installation_info: serde_json::Value,
    pub matched_dsyms: Vec<MatchedDsym>,
    pub attempts: i64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LeaseResponse {
    pub payloads: Vec<LeasedPayload>,
}

async fn lease_pending_symbolications(
    Query(query): Query<LeaseQuery>,
    State(app_context): State<AppContext>,
) -> Result<Json<LeaseResponse>, ApiError> {
    let n = query.n.clamp(1, 50);

    let (newly_failed, leased) = app_context
        .db_client()
        .lease_pending_symbolications(n, LEASE_TTL)
        .await
        .map_err(ApiError::DatabaseError)?;

    for failed in newly_failed {
        // Support-only like every other post in this flow. Without the prefix
        // this one reached the reporter's in-app chat, which is how a backend
        // retry budget became a user-facing message.
        let message = support_only(&format!(
            ":warning: MK Diagnostics {} symbolication failed (after {} attempts): {}",
            failed.payload_index,
            failed.attempts,
            failed
                .last_error
                .as_deref()
                .unwrap_or("(no error recorded)"),
        ))
        .into_owned();
        if app_context.discord_post_crashes()
            && let Some(thread_id) = failed.thread_id
            && let Err(err) = app_context
                .discord_client()
                .send_message(thread_id, &message, None, None)
                .await
        {
            tracing::error!(?err, id = %failed.id, "Failed to post Discord :warning: for exhausted symbolication");
        }
        // The payload outlives the failure, so a later symbolicator fix can
        // still reach it. `reap_expired_failed_payloads` clears it on age.
    }

    reap_expired_failed_payloads(&app_context).await;

    let mut payloads = Vec::with_capacity(leased.len());
    for row in leased {
        let metric_payload_json = match tokio::fs::read_to_string(&row.payload_path).await {
            Ok(text) => text,
            Err(err) => {
                tracing::error!(
                    ?err,
                    id = %row.id,
                    path = %row.payload_path,
                    "Could not read leased payload from disk; releasing lease"
                );
                let _ = app_context
                    .db_client()
                    .release_lease_with_error(&row.id, &format!("payload missing on disk: {err}"))
                    .await;
                continue;
            }
        };

        let diagnostics: serde_json::Value =
            serde_json::from_str(&row.diagnostics_json).map_err(|e| {
                ApiError::SymbolicationError(anyhow::anyhow!("invalid diagnostics_json: {e}"))
            })?;
        let installation_info: serde_json::Value =
            serde_json::from_str(&row.installation_info_json).map_err(|e| {
                ApiError::SymbolicationError(anyhow::anyhow!("invalid installation_info_json: {e}"))
            })?;
        let binary_uuids: Vec<String> =
            serde_json::from_str(&row.binary_uuids_json).map_err(|e| {
                ApiError::SymbolicationError(anyhow::anyhow!("invalid binary_uuids_json: {e}"))
            })?;

        let mut matched_dsyms = Vec::new();
        for uuid in binary_uuids {
            if let Some(path) = app_context.symbolicate_client().dsym_path_for_uuid(&uuid) {
                let metadata = match tokio::fs::metadata(&path).await {
                    Ok(m) => m,
                    Err(err) => {
                        tracing::warn!(?err, %uuid, "Cached dSYM unreadable; skipping");
                        continue;
                    }
                };
                let breakpad_id = uuid_to_breakpad_id(&uuid).unwrap_or_default();
                let filename = path
                    .file_name()
                    .map(|f| f.to_string_lossy().to_string())
                    .unwrap_or_else(|| uuid.clone());
                matched_dsyms.push(MatchedDsym {
                    uuid: uuid.to_ascii_uppercase(),
                    breakpad_id,
                    filename,
                    size_bytes: metadata.len(),
                });
            }
        }

        payloads.push(LeasedPayload {
            id: row.id,
            payload_index: row.payload_index,
            device_id: row.device_id,
            thread_id: row.thread_id.unwrap_or(0),
            metric_payload_json,
            diagnostics,
            installation_info,
            matched_dsyms,
            attempts: row.attempts,
        });
    }

    Ok(Json(LeaseResponse { payloads }))
}

fn uuid_to_breakpad_id(uuid: &str) -> Option<String> {
    let parsed = Uuid::parse_str(uuid).ok()?;
    if parsed.is_nil() {
        return None;
    }
    Some(
        samply_symbols::debugid::DebugId::from_uuid(parsed)
            .breakpad()
            .to_string(),
    )
}

async fn get_dsym_by_uuid(
    Path(uuid): Path<String>,
    State(app_context): State<AppContext>,
) -> Result<Response, ApiError> {
    let Some(path) = app_context.symbolicate_client().dsym_path_for_uuid(&uuid) else {
        return Err(ApiError::NotFound(format!(
            "No cached dSYM for UUID {uuid}"
        )));
    };

    let file = tokio::fs::File::open(&path)
        .await
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;
    let metadata = file
        .metadata()
        .await
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;
    let filename = path
        .file_name()
        .map(|f| f.to_string_lossy().to_string())
        .unwrap_or_else(|| uuid.clone());

    let stream = ReaderStream::new(file);
    let body = Body::from_stream(stream);
    Ok((
        StatusCode::OK,
        [
            (header::CONTENT_TYPE, "application/octet-stream".to_string()),
            (header::CONTENT_LENGTH, metadata.len().to_string()),
            (
                header::CONTENT_DISPOSITION,
                format!("attachment; filename=\"{filename}\""),
            ),
        ],
        body,
    )
        .into_response())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SymbolicationResultRequest {
    id: String,
    #[serde(default)]
    symbolicated_text: Option<String>,
    #[serde(default)]
    error: Option<String>,
}

/// How long a permanently-failed symbolication's payload is kept on disk.
///
/// Long enough that a symbolicator fix shipped in response to the failure can
/// still be applied to it, bounded so the volume does not grow without limit.
const FAILED_PAYLOAD_RETENTION: Duration = Duration::from_secs(30 * 24 * 60 * 60);

/// Delete payload files of symbolications that failed longer ago than
/// `FAILED_PAYLOAD_RETENTION`.
///
/// Driven from the lease endpoint rather than a timer: the worker polls it on a
/// schedule already, and a sweep that only runs when there is a worker to serve
/// is a sweep that cannot delete anything behind a stopped worker's back.
///
/// Best-effort - a payload that fails to delete is simply retried next sweep.
async fn reap_expired_failed_payloads(app_context: &AppContext) {
    let cutoff_ms =
        chrono::Utc::now().timestamp_millis() - (FAILED_PAYLOAD_RETENTION.as_millis() as i64);

    let expired = match app_context
        .db_client()
        .expired_failed_payloads(cutoff_ms)
        .await
    {
        Ok(rows) => rows,
        Err(err) => {
            tracing::warn!(?err, "Could not list expired failed symbolication payloads");
            return;
        }
    };

    for (id, payload_path) in expired {
        match tokio::fs::remove_file(&payload_path).await {
            Ok(()) => {}
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
            Err(err) => {
                tracing::warn!(?err, %id, path = %payload_path, "Could not reap failed symbolication payload");
                continue;
            }
        }
        if let Err(err) = app_context.db_client().mark_payload_reaped(&id).await {
            tracing::warn!(?err, %id, "Could not mark symbolication payload as reaped");
        } else {
            tracing::info!(%id, path = %payload_path, "Reaped payload of long-failed symbolication");
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RequeueSymbolicationsRequest {
    /// Restrict the requeue to payloads whose recorded error contains this
    /// substring. Omitting it requeues every exhausted payload.
    #[serde(default)]
    error_contains: Option<String>,
    /// Report what would be requeued without changing anything.
    #[serde(default)]
    dry_run: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct RequeueSymbolicationsResponse {
    requeued: usize,
    ids: Vec<String>,
}

/// Returns exhausted symbolications to the queue.
///
/// Exists because a payload that fails three times is out of the worker's reach
/// forever, even once the bug that failed it is fixed - the deep-stack crashes
/// rejected by the old parser being the case in point. Requeueing is how a
/// deploy that fixes symbolication gets applied to the crashes it already lost.
async fn requeue_symbolications(
    State(app_context): State<AppContext>,
    Json(req): Json<RequeueSymbolicationsRequest>,
) -> Result<Json<RequeueSymbolicationsResponse>, ApiError> {
    if req.dry_run {
        let candidates = app_context
            .db_client()
            .failed_symbolication_ids(req.error_contains.as_deref())
            .await
            .map_err(ApiError::DatabaseError)?;
        tracing::info!(
            count = candidates.len(),
            error_contains = req.error_contains.as_deref().unwrap_or("*"),
            "Dry run: symbolications eligible for requeue"
        );
        return Ok(Json(RequeueSymbolicationsResponse {
            requeued: candidates.len(),
            ids: candidates,
        }));
    }

    let rows = app_context
        .db_client()
        .requeue_failed_symbolications(req.error_contains.as_deref())
        .await
        .map_err(ApiError::DatabaseError)?;

    let ids: Vec<String> = rows.iter().map(|row| row.id.clone()).collect();
    tracing::info!(
        count = ids.len(),
        error_contains = req.error_contains.as_deref().unwrap_or("*"),
        "Requeued failed symbolications"
    );

    Ok(Json(RequeueSymbolicationsResponse {
        requeued: ids.len(),
        ids,
    }))
}

// ---------------------------------------------------------------------------
// Crash review tracking
// ---------------------------------------------------------------------------

fn fix_status_str(status: crate::crash_rules::FixStatus) -> &'static str {
    match status {
        crate::crash_rules::FixStatus::Fixed => "fixed",
        crate::crash_rules::FixStatus::AlreadyUpdated => "already_updated",
        crate::crash_rules::FixStatus::Unfixed => "unfixed",
        crate::crash_rules::FixStatus::NotADefect => "not_a_defect",
        crate::crash_rules::FixStatus::Unknown => "unknown",
    }
}

fn build_crash_summary(
    without_hangs: &str,
    facts: &crate::crash_rules::CrashFacts,
    matched: Option<crate::crash_rules::RuleMatch>,
    crash_count: usize,
    has_hangs: bool,
) -> Option<String> {
    if let Some(m) = matched {
        return Some(m.review_note(facts));
    }
    if crash_count == 0 {
        return has_hangs.then(|| "Hang report (no crashes)".to_string());
    }
    if let Some(diag_line) = without_hangs
        .lines()
        .find_map(|line| line.strip_prefix("Diagnosis: "))
    {
        return Some(format!("{crash_count} crash(es): {}", diag_line.trim()));
    }
    let mut parts = Vec::new();
    if let Some(ver) = facts.app_version.as_deref() {
        parts.push(format!("v{ver}"));
    }
    if let Some(code) = facts.termination_code.as_deref() {
        parts.push(format!("code {code}"));
    } else if let Some(sig) = facts.signal {
        parts.push(format!("signal {sig}"));
    }
    if parts.is_empty() {
        Some(format!("{crash_count} crash(es)"))
    } else {
        Some(format!("{crash_count} crash(es) ({})", parts.join(", ")))
    }
}

/// Records a freshly symbolicated crash and, when it matches a known rule,
/// optionally replies in-thread and marks it reviewed.
///
/// Crashes that match nothing stay unreviewed, forming the queue worked
/// through via `GET /v2/crashes?unreviewed=true`. A match from a version that
/// already carries the rule's fix
/// ([`FixStatus::Unfixed`](crate::crash_rules::FixStatus::Unfixed)) stays
/// unreviewed so a stack outliving its fix is never closed automatically.
async fn auto_review_crash_v2(
    app_context: &AppContext,
    device_id: &str,
    thread_id: Option<i64>,
    crash_message_id: Option<i64>,
    report_id: &str,
    facts: &crate::crash_rules::CrashFacts,
    matched: Option<crate::crash_rules::RuleMatch>,
) -> anyhow::Result<()> {
    let review = app_context
        .db_client()
        .record_crash_for_review_v2(
            Some(device_id),
            thread_id,
            crash_message_id,
            Some(report_id),
            facts,
        )
        .await?;

    let Some(matched) = matched else {
        tracing::info!(
            device_id,
            thread_id = ?thread_id,
            report_id,
            app_version = ?facts.app_version,
            "Crash recorded with no matching rule; left for manual review"
        );
        return Ok(());
    };
    let rule = matched.rule;

    let reply_message_id = if app_context.discord_post_crashes()
        && let Some(tid) = thread_id
        && crash_message_id.is_some()
    {
        let reply = app_context
            .discord_client()
            .send_reply(
                tid,
                &support_only(&matched.reply(facts)),
                crash_message_id,
                false,
            )
            .await?;
        Some(reply.id)
    } else {
        None
    };

    let review_note = matched.review_note(facts);

    if matched.status == crate::crash_rules::FixStatus::Unfixed {
        app_context
            .db_client()
            .note_rule_match_by_key_or_id(&review.review_key, rule.id, &review_note)
            .await?;
        tracing::warn!(
            device_id,
            thread_id = ?thread_id,
            report_id,
            rule = rule.id,
            app_version = ?facts.app_version,
            fixed_in = ?rule.fixed_in,
            "Crash matched a rule whose fix already shipped; left unreviewed"
        );
        return Ok(());
    }

    app_context
        .db_client()
        .mark_crash_reviewed_by_key_or_id(
            &review.review_key,
            Some(&format!("auto:{}", rule.id)),
            reply_message_id,
            Some(rule.id),
            Some(&review_note),
        )
        .await?;

    tracing::info!(
        device_id,
        thread_id = ?thread_id,
        report_id,
        rule = rule.id,
        status = ?matched.status,
        "Auto-reviewed crash"
    );
    Ok(())
}

/// Splits a symbolicated report into per-crash rows. Returns how many were new.
async fn record_crashes(
    app_context: &AppContext,
    thread_id: i64,
    message_id: i64,
    report: &str,
) -> anyhow::Result<u64> {
    let crashes = crate::crash_records::parse_report(report);
    app_context
        .db_client()
        .insert_crash_records(
            thread_id,
            message_id,
            crate::crash_records::snowflake_ms(message_id),
            &crashes,
        )
        .await
}

#[derive(Debug, Deserialize)]
pub struct CrashRecordsQuery {
    #[serde(default)]
    include_dev: bool,
    #[serde(default)]
    app_version: Option<String>,
    #[serde(default)]
    thread_id: Option<String>,
    #[serde(default)]
    device_id: Option<String>,
    /// Inclusive `YYYY-MM-DD`.
    #[serde(default)]
    since: Option<String>,
    #[serde(default)]
    before_id: Option<i64>,
    #[serde(default = "default_crash_limit")]
    limit: i64,
}

impl CrashRecordsQuery {
    fn filter(&self) -> Result<crate::database::CrashRecordFilter, ApiError> {
        if let Some(since) = &self.since
            && chrono::NaiveDate::parse_from_str(since, "%Y-%m-%d").is_err()
        {
            return Err(ApiError::BadRequest(format!(
                "since must be YYYY-MM-DD, got {since}"
            )));
        }
        Ok(crate::database::CrashRecordFilter {
            include_dev: self.include_dev,
            app_version: self.app_version.clone(),
            thread_id: parse_snowflake(self.thread_id.as_ref(), "thread_id")?,
            device_id: self.device_id.clone(),
            since_day: self.since.clone(),
        })
    }
}

#[derive(Debug, Serialize)]
pub struct CrashRecordsResponse {
    records: Vec<crate::database::CrashRecord>,
    next_before_id: Option<i64>,
}

async fn list_crash_records(
    State(app_context): State<AppContext>,
    Query(query): Query<CrashRecordsQuery>,
) -> Result<Json<CrashRecordsResponse>, ApiError> {
    let limit = query.limit.clamp(1, 1000);
    let records = app_context
        .db_client()
        .list_crash_records(&query.filter()?, query.before_id, limit)
        .await
        .map_err(ApiError::DatabaseError)?;
    let next_before_id = (records.len() as i64 == limit)
        .then(|| records.last().map(|r| r.id))
        .flatten();
    Ok(Json(CrashRecordsResponse {
        records,
        next_before_id,
    }))
}

async fn daily_crash_counts(
    State(app_context): State<AppContext>,
    Query(query): Query<CrashRecordsQuery>,
) -> Result<Json<Vec<crate::database::DailyCrashCount>>, ApiError> {
    let counts = app_context
        .db_client()
        .crash_counts_by_day(&query.filter()?)
        .await
        .map_err(ApiError::DatabaseError)?;
    Ok(Json(counts))
}

#[derive(Debug, Serialize)]
pub struct BackfillResponse {
    reports: u64,
    crashes_inserted: u64,
}

/// Re-reads every `symbolicated.txt` already posted in a thread into
/// `crash_records`. Safe to repeat: rows are keyed by message and section.
async fn backfill_crash_records(
    State(app_context): State<AppContext>,
    Path(thread_id): Path<i64>,
) -> Result<Json<BackfillResponse>, ApiError> {
    let discord = app_context.discord_client();
    let mut before = None;
    let mut reports = 0;
    let mut crashes_inserted = 0;
    loop {
        let page = discord
            .get_messages_paginated(thread_id, None, before, Some(100))
            .await?;
        let Some(last) = page.last() else { break };
        before = Some(last.id);

        for message in &page {
            if !(message.content.contains("MK Diagnostics")
                && message.content.contains("Symbolicated"))
            {
                continue;
            }
            let Some(attachment) = message
                .attachments
                .iter()
                .find(|a| a.filename == "symbolicated.txt")
            else {
                continue;
            };
            let text = discord
                .stream_attachment(&attachment.url)
                .await?
                .text()
                .await
                .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;
            reports += 1;
            crashes_inserted += record_crashes(&app_context, thread_id, message.id, &text)
                .await
                .map_err(ApiError::DatabaseError)?;
        }
        if page.len() < 100 {
            break;
        }
    }
    Ok(Json(BackfillResponse {
        reports,
        crashes_inserted,
    }))
}

fn default_crash_limit() -> i64 {
    50
}

#[derive(Debug, Deserialize)]
pub struct ListCrashesQuery {
    /// Only threads whose newest crash has not been reviewed yet.
    #[serde(default)]
    unreviewed: bool,
    /// Exact match on the crash's `appVersion` - the build that died.
    #[serde(default)]
    app_version: Option<String>,
    /// Exact match on the release the reporting device had installed when it
    /// uploaded the payload, which after an update is newer than
    /// `app_version`. See `CrashFacts::installed_version`.
    #[serde(default)]
    installed_version: Option<String>,
    /// Page backwards: pass the previous page's last `latest_crash_at_ms`.
    #[serde(default)]
    before_ms: Option<i64>,
    #[serde(default = "default_crash_limit")]
    limit: i64,
}

#[derive(Debug, Serialize)]
pub struct ListCrashesResponse {
    crashes: Vec<crate::database::CrashReview>,
    /// Cursor for the next page, or `null` when the last page was returned.
    next_before_ms: Option<i64>,
}

async fn list_crashes(
    State(app_context): State<AppContext>,
    Query(query): Query<ListCrashesQuery>,
) -> Result<Json<ListCrashesResponse>, ApiError> {
    let limit = query.limit.clamp(1, 200);
    let crashes = app_context
        .db_client()
        .list_crash_reviews(
            query.unreviewed,
            query.app_version.as_deref(),
            query.installed_version.as_deref(),
            query.before_ms,
            limit,
        )
        .await
        .map_err(ApiError::DatabaseError)?;

    // Only advertise another page when this one was full; otherwise the caller
    // would loop once more just to get an empty list.
    let next_before_ms = (crashes.len() as i64 == limit)
        .then(|| crashes.last().map(|c| c.latest_crash_at_ms))
        .flatten();

    Ok(Json(ListCrashesResponse {
        crashes,
        next_before_ms,
    }))
}

async fn get_crash(
    State(app_context): State<AppContext>,
    Path(id_or_key): Path<String>,
) -> Result<Json<crate::database::CrashReview>, ApiError> {
    app_context
        .db_client()
        .get_crash_review_by_key_or_id(&id_or_key)
        .await
        .map_err(ApiError::DatabaseError)?
        .map(Json)
        .ok_or_else(|| ApiError::NotFound(format!("No tracked crash for {id_or_key}")))
}

async fn list_crash_rules() -> Json<&'static [crate::crash_rules::CrashRule]> {
    Json(crate::crash_rules::RULES)
}

#[derive(Debug, Default, Deserialize)]
pub struct ReviewCrashRequest {
    /// Free-form attribution, e.g. a person's handle. Defaults to `manual`.
    #[serde(default)]
    reviewed_by: Option<String>,
    /// Id of the reply that resolved this crash, if one was posted.
    #[serde(default)]
    reviewed_message_id: Option<String>,
    #[serde(default)]
    matched_rule_id: Option<String>,
    #[serde(default)]
    note: Option<String>,
}

async fn review_crash(
    State(app_context): State<AppContext>,
    Path(id_or_key): Path<String>,
    body: Option<Json<ReviewCrashRequest>>,
) -> Result<Json<crate::database::CrashReview>, ApiError> {
    let Json(req) = body.unwrap_or_default();
    let reviewed_message_id =
        parse_snowflake(req.reviewed_message_id.as_ref(), "reviewed_message_id")?;
    app_context
        .db_client()
        .mark_crash_reviewed_by_key_or_id(
            &id_or_key,
            Some(req.reviewed_by.as_deref().unwrap_or("manual")),
            reviewed_message_id,
            req.matched_rule_id.as_deref(),
            req.note.as_deref(),
        )
        .await
        .map_err(ApiError::DatabaseError)?
        .map(Json)
        .ok_or_else(|| ApiError::NotFound(format!("No tracked crash for {id_or_key}")))
}

async fn unreview_crash(
    State(app_context): State<AppContext>,
    Path(id_or_key): Path<String>,
) -> Result<Json<crate::database::CrashReview>, ApiError> {
    app_context
        .db_client()
        .clear_crash_review_by_key_or_id(&id_or_key)
        .await
        .map_err(ApiError::DatabaseError)?
        .map(Json)
        .ok_or_else(|| ApiError::NotFound(format!("No tracked crash for {id_or_key}")))
}

// ---------------------------------------------------------------------------
// Discord proxy
// ---------------------------------------------------------------------------

fn default_archived_pages() -> usize {
    3
}

#[derive(Debug, Deserialize)]
pub struct ListThreadsQuery {
    /// How many pages (100 each) of archived threads to walk. 0 = active only.
    #[serde(default = "default_archived_pages")]
    archived_pages: usize,
}

async fn list_discord_threads(
    State(app_context): State<AppContext>,
    Query(query): Query<ListThreadsQuery>,
) -> Result<Json<Vec<crate::discord::Thread>>, ApiError> {
    let threads = app_context
        .discord_client()
        .list_all_threads(query.archived_pages.min(20))
        .await?;
    Ok(Json(threads))
}

/// Snowflake ids arrive as strings (they exceed JS's safe integer range), so
/// query and body fields carrying them are parsed rather than deserialized
/// straight to `i64`.
fn parse_snowflake(value: Option<&String>, field: &str) -> Result<Option<i64>, ApiError> {
    value
        .map(|raw| {
            raw.parse::<i64>()
                .map_err(|_| ApiError::BadRequest(format!("Invalid {field}: {raw}")))
        })
        .transpose()
}

#[derive(Debug, Deserialize)]
pub struct ListMessagesQuery {
    /// Newest-first pagination: return messages older than this id.
    #[serde(default)]
    before: Option<String>,
    /// Return messages newer than this id.
    #[serde(default)]
    after: Option<String>,
    #[serde(default)]
    limit: Option<u8>,
}

async fn list_discord_messages(
    State(app_context): State<AppContext>,
    Path(thread_id): Path<i64>,
    Query(query): Query<ListMessagesQuery>,
) -> Result<Json<Vec<DiscordMessage>>, ApiError> {
    let before = parse_snowflake(query.before.as_ref(), "before")?;
    let after = parse_snowflake(query.after.as_ref(), "after")?;
    let messages = app_context
        .discord_client()
        .get_messages_paginated(thread_id, after, before, query.limit.or(Some(50)))
        .await?;
    Ok(Json(messages))
}

async fn get_discord_message(
    State(app_context): State<AppContext>,
    Path((thread_id, message_id)): Path<(i64, i64)>,
) -> Result<Json<DiscordMessage>, ApiError> {
    let message = app_context
        .discord_client()
        .get_message(thread_id, message_id)
        .await?;
    Ok(Json(message))
}

#[derive(Debug, Deserialize)]
pub struct PostMessageRequest {
    content: String,
    /// Post as a threaded reply to this message.
    #[serde(default)]
    reply_to_message_id: Option<String>,
    #[serde(default)]
    notify: Option<bool>,
}

#[derive(Debug, Deserialize)]
pub struct RenameThreadRequest {
    name: String,
}

async fn rename_discord_thread(
    State(app_context): State<AppContext>,
    Path(thread_id): Path<i64>,
    Json(req): Json<RenameThreadRequest>,
) -> Result<StatusCode, ApiError> {
    let name = req.name.trim();
    // Discord rejects thread names outside 1 to 100 characters.
    if name.is_empty() || name.chars().count() > 100 {
        return Err(ApiError::BadRequest(
            "name must be 1 to 100 characters".to_string(),
        ));
    }
    app_context
        .discord_client()
        .update_thread_name(thread_id, name)
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn post_discord_message(
    State(app_context): State<AppContext>,
    Path(thread_id): Path<i64>,
    Json(req): Json<PostMessageRequest>,
) -> Result<Json<DiscordMessage>, ApiError> {
    let reply_to = parse_snowflake(req.reply_to_message_id.as_ref(), "reply_to_message_id")?;
    let message = app_context
        .discord_client()
        .send_reply(
            thread_id,
            &req.content,
            reply_to,
            req.notify.unwrap_or(false),
        )
        .await?;
    if let Ok(Some(user)) = app_context
        .db_client()
        .get_user_with_thread(thread_id)
        .await
        && let Err(err) = app_context
            .cache_discord_message(&user.device_id, thread_id, &message)
            .await
    {
        tracing::warn!(
            user_id = %user.device_id,
            thread_id,
            message_id = message.id,
            error = ?err,
            "Failed to cache Discord proxy message"
        );
    }
    Ok(Json(message))
}

/// Streams an attachment straight through from Discord's CDN.
///
/// The bytes are piped from the upstream response into the client response
/// without ever being collected: these are symbolicated reports and full
/// diagnostics dumps, and buffering them would put arbitrary attachment sizes
/// into backend memory.
async fn stream_discord_attachment(
    State(app_context): State<AppContext>,
    Path((thread_id, message_id, attachment_id)): Path<(i64, i64, i64)>,
) -> Result<Response, ApiError> {
    let message = app_context
        .discord_client()
        .get_message(thread_id, message_id)
        .await?;

    let attachment = message
        .attachments
        .iter()
        .find(|a| a.id == attachment_id)
        .ok_or_else(|| {
            ApiError::NotFound(format!(
                "Message {message_id} has no attachment {attachment_id}"
            ))
        })?;

    let upstream = app_context
        .discord_client()
        .stream_attachment(&attachment.url)
        .await?;

    let content_type = attachment
        .content_type
        .clone()
        .unwrap_or_else(|| "application/octet-stream".to_string());
    let content_length = upstream.content_length();
    let filename = attachment.filename.clone();

    let mut response = Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, content_type)
        .header(
            header::CONTENT_DISPOSITION,
            format!("inline; filename=\"{}\"", filename.replace('"', "")),
        );
    if let Some(len) = content_length {
        response = response.header(header::CONTENT_LENGTH, len);
    }

    response
        .body(Body::from_stream(upstream.bytes_stream()))
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))
}

async fn submit_symbolication_result(
    State(app_context): State<AppContext>,
    Json(req): Json<SymbolicationResultRequest>,
) -> Result<(), ApiError> {
    match (req.symbolicated_text, req.error) {
        (Some(text), _) => {
            let Some(row) = app_context
                .db_client()
                .complete_pending_symbolication(&req.id)
                .await
                .map_err(ApiError::DatabaseError)?
            else {
                return Err(ApiError::NotFound(format!(
                    "No pending symbolication with id {}",
                    req.id
                )));
            };

            let now_ms = chrono::Utc::now().timestamp_millis();
            let reports_dir = app_context.data_dir().join("crash-reports");
            tokio::fs::create_dir_all(&reports_dir)
                .await
                .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;
            let report_path = reports_dir.join(format!("{}.txt", row.id));
            tokio::fs::write(&report_path, text.as_bytes())
                .await
                .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;

            let without_hangs = crate::crash_records::without_hangs(&text);
            let has_hangs = matches!(without_hangs, std::borrow::Cow::Owned(_));
            let parsed_crashes = crate::crash_records::parse_report(&text);
            let has_crashes = !parsed_crashes.is_empty();
            let facts = crate::crash_rules::CrashFacts::from_report(&without_hangs);
            let app_build_version = parsed_crashes
                .first()
                .and_then(|c| c.app_build_version.clone())
                .or_else(|| crate::crash_rules::metadata_value(&without_hangs, "appBuildVersion"));
            let matched = has_crashes
                .then(|| crate::crash_rules::match_rule(&without_hangs, &facts))
                .flatten();
            let matched_rule_id = matched.map(|m| m.rule.id.to_string());
            let fix_status = matched.map(|m| fix_status_str(m.status).to_string());
            let summary = build_crash_summary(
                &without_hangs,
                &facts,
                matched,
                parsed_crashes.len(),
                has_hangs,
            );

            let mut discord_message_id: Option<i64> = None;
            if app_context.discord_post_crashes()
                && let Some(thread_id) = row.thread_id
            {
                let message = support_only(&format!(
                    "MK Diagnostics {} Symbolicated",
                    row.payload_index
                ))
                .into_owned();
                let posted = app_context
                    .discord_client()
                    .send_message(
                        thread_id,
                        &message,
                        Some(DiscordFileUpload {
                            content_type: "text/plain".to_string(),
                            filename: "symbolicated.txt".to_string(),
                            data: text.clone().into_bytes(),
                            paired_messages: vec![],
                        }),
                        Some(&DiscordMessageOptions::default()),
                    )
                    .await?;
                discord_message_id = Some(posted.id);
            }

            let crash_report = CrashReport {
                id: row.id.clone(),
                upload_id: row.upload_id.clone(),
                device_id: row.device_id.clone(),
                thread_id: row.thread_id,
                discord_message_id,
                received_at_ms: row.received_at_ms,
                symbolicated_at_ms: now_ms,
                app_version: facts.app_version.clone(),
                app_build_version,
                installed_version: facts.installed_version.clone(),
                device_type: facts.device_type.clone(),
                os_version: facts.os_version.clone(),
                exception_type: facts.exception_type,
                signal: facts.signal,
                termination_code: facts.termination_code.clone(),
                matched_rule_id,
                fix_status,
                has_crashes,
                has_hangs,
                report_path: report_path.to_string_lossy().to_string(),
                report_bytes: text.len() as i64,
                summary,
            };
            app_context
                .db_client()
                .insert_crash_report(&crash_report)
                .await
                .map_err(ApiError::DatabaseError)?;

            // Track the crash for review, then let the rules engine try to
            // close it out. A failure here must not fail the symbolication
            // result the worker just delivered, so errors are logged rather
            // than propagated. A report of hangs alone is stored locally
            // without queueing a crash review.
            if !has_crashes {
                tracing::info!(
                    report_id = %row.id,
                    device_id = %row.device_id,
                    "Symbolicated report has no crashes; not queued for review"
                );
            } else if let Err(err) = auto_review_crash_v2(
                &app_context,
                &row.device_id,
                row.thread_id,
                discord_message_id,
                &row.id,
                &facts,
                matched,
            )
            .await
            {
                tracing::error!(
                    ?err,
                    report_id = %row.id,
                    device_id = %row.device_id,
                    "Failed to record or auto-review crash"
                );
            }

            if !parsed_crashes.is_empty() {
                let crash_ts_ms = discord_message_id
                    .map(crate::crash_records::snowflake_ms)
                    .unwrap_or(row.received_at_ms);
                if let Err(err) = app_context
                    .db_client()
                    .insert_crash_records_v2(
                        Some(&row.device_id),
                        row.thread_id,
                        discord_message_id,
                        Some(&row.id),
                        crash_ts_ms,
                        &parsed_crashes,
                    )
                    .await
                {
                    tracing::error!(
                        ?err,
                        report_id = %row.id,
                        device_id = %row.device_id,
                        "Failed to record individual crashes"
                    );
                }
            }

            if let Err(err) = tokio::fs::remove_file(&row.payload_path).await
                && err.kind() != std::io::ErrorKind::NotFound
            {
                tracing::warn!(
                    ?err,
                    path = %row.payload_path,
                    "Failed to remove cached payload after symbolication"
                );
            }
            Ok(())
        }
        (None, Some(err_text)) => {
            let Some(row) = app_context
                .db_client()
                .release_lease_with_error(&req.id, &err_text)
                .await
                .map_err(ApiError::DatabaseError)?
            else {
                return Err(ApiError::NotFound(format!(
                    "No active pending symbolication with id {}",
                    req.id
                )));
            };
            tracing::warn!(
                id = %row.id,
                attempts = row.attempts,
                error = %err_text,
                "Worker reported symbolication failure"
            );
            Ok(())
        }
        (None, None) => Err(ApiError::BadRequest(
            "Body must include either `symbolicatedText` or `error`".to_string(),
        )),
    }
}

async fn new_message(
    State(app_context): State<AppContext>,
    Extension(caller): Extension<Caller>,
    Json(message_request): Json<MessageRequestV2>,
) -> Result<Json<DiscordMessageDownload>, ApiError> {
    let MessageRequestV2 {
        content,
        user_id: device_id,
        installation_info,
        attachment,
        nonce,
        omit_attachment_data,
    } = message_request;
    caller.authorize_user(&device_id)?;
    let attachment_summary = attachment
        .as_ref()
        .map(|attachment| {
            format!(
                "{} bytes={} type={} paired_messages={}",
                attachment.filename,
                attachment.data.len(),
                attachment.content_type,
                attachment.paired_messages.len()
            )
        })
        .unwrap_or_else(|| "none".to_string());
    tracing::info!(
        user_id = %device_id,
        nonce = nonce.as_deref().unwrap_or("--"),
        content_bytes = content.len(),
        attachment = %attachment_summary,
        "Received new-message request"
    );
    let options = DiscordMessageOptions {
        nonce,
        ..Default::default()
    };

    if content.is_empty() && attachment.is_none() {
        tracing::warn!(
            user_id = %device_id,
            "Rejecting new-message request with no content or attachment"
        );
        return Err(ApiError::BadRequest(
            "Content or attachments must be provided".to_string(),
        ));
    }

    let (user, thread_id) = app_context
        .ensure_user_thread(
            &device_id,
            &UserUpdate {
                apns_token: None,
                device_info: installation_info.clone(),
                thread_id: None,
            },
        )
        .await?;

    let _user = app_context
        .refresh_user(user, None, &installation_info)
        .await?;
    if app_context.ai_responder_enabled()
        && let Some(ai_client) = app_context.ai_responder_discord_client()
        && let Err(err) = ai_client.join_thread(thread_id).await
    {
        tracing::warn!(
            user_id = %device_id,
            thread_id,
            error = ?err,
            "AI responder bot could not access or join support thread before user message"
        );
    }
    tracing::info!(
        user_id = %device_id,
        thread_id,
        "Sending new-message request to Discord"
    );
    let message_result = app_context
        .discord_client()
        .send_message(thread_id, &content, attachment, Some(&options))
        .await?;
    tracing::info!(
        user_id = %device_id,
        thread_id,
        discord_message_id = message_result.id,
        "Sent new-message request to Discord"
    );
    if let Err(err) = app_context
        .cache_discord_message(&device_id, thread_id, &message_result)
        .await
    {
        tracing::warn!(
            user_id = %device_id,
            thread_id,
            message_id = message_result.id,
            error = ?err,
            "Failed to cache sent message"
        );
    }
    Ok(Json(
        DiscordMessageDownload::prepare(
            message_result,
            app_context.ai_responder_discord_bot_id(),
            app_context.ai_responder_human_support_user_id(),
            !omit_attachment_data,
        )
        .await?,
    ))
}

async fn new_message_old(
    State(app_context): State<AppContext>,
    Extension(caller): Extension<Caller>,
    Json(message_request): Json<MessageRequest>,
) -> Result<(), ApiError> {
    let MessageRequest {
        content,
        apns_token,
        user_id: device_id,
        installation_info,
        attachments,
        nonce,
    } = message_request;
    caller.authorize_user(&device_id)?;
    let options = DiscordMessageOptions {
        nonce,
        ..Default::default()
    };

    if content.is_none()
        && apns_token.is_none()
        && attachments.as_ref().is_none_or(|a| a.is_empty())
    {
        return Err(ApiError::BadRequest(
            "Content or apns_token must be provided".to_string(),
        ));
    }

    let has_message = content.as_ref().is_some_and(|c| !c.is_empty())
        || attachments.as_ref().is_some_and(|a| !a.is_empty());
    let seed = UserUpdate {
        apns_token: apns_token.clone(),
        device_info: installation_info.clone(),
        thread_id: None,
    };

    if has_message {
        let (user, thread_id) = app_context.ensure_user_thread(&device_id, &seed).await?;
        let _user = app_context
            .refresh_user(user, apns_token.as_ref(), &installation_info)
            .await?;
        let mut uploads = attachments.unwrap_or_default();
        if uploads.len() <= 1 {
            let sent = app_context
                .discord_client()
                .send_message(
                    thread_id,
                    &content.unwrap_or_default(),
                    uploads.pop(),
                    Some(&options),
                )
                .await?;
            if let Err(err) = app_context
                .cache_discord_message(&device_id, thread_id, &sent)
                .await
            {
                tracing::warn!(
                    user_id = %device_id,
                    thread_id,
                    message_id = sent.id,
                    error = ?err,
                    "Failed to cache legacy sent message"
                );
            }
        } else {
            app_context
                .discord_client()
                .send_message_multiple_attachments(
                    thread_id,
                    &content.unwrap_or_default(),
                    uploads,
                    Some(&options),
                )
                .await?;
        }
        return Ok(());
    }

    let user = app_context.ensure_user_record(&device_id, &seed).await?;
    let _user = app_context
        .refresh_user(user, apns_token.as_ref(), &installation_info)
        .await?;
    Ok(())
}

async fn upload_diagnostics(
    Path(diagnostic_key): Path<String>,
    Extension(caller): Extension<Caller>,
    State(app_context): State<AppContext>,
    body: Body,
) -> Result<String, ApiError> {
    // Previous versions of debug logs had a diagnostic key in the form of "xxx-xxx-xxx-date"
    if diagnostic_key.len() < 11 {
        return Err(ApiError::BadRequest(
            "Diagnostic key is too short to carry a user id".to_string(),
        ));
    }
    let device_id = diagnostic_key[..11].to_string();
    caller.authorize_user(&device_id)?;

    let body = to_bytes(body, UPLOAD_LIMIT)
        .await
        .map_err(|e| ApiError::BadRequest(format!("Error reading body: {e}")))?;

    let parsed_debug = serde_json::from_slice::<RoamDebugInfo>(&body).ok();
    let parsed_info = parsed_debug.as_ref().map(|d| d.installation_info.clone());

    let mut user = app_context
        .ensure_user_record(
            &device_id,
            &UserUpdate {
                apns_token: None,
                device_info: parsed_info.clone(),
                thread_id: None,
            },
        )
        .await?;
    if parsed_info.is_some() {
        user = app_context.refresh_user(user, None, &parsed_info).await?;
    }

    let thread_id = if app_context.discord_post_crashes() {
        match user.thread_id {
            Some(tid) => Some(tid),
            None => {
                let (updated, tid) = app_context
                    .ensure_user_thread(
                        &device_id,
                        &UserUpdate {
                            apns_token: None,
                            device_info: parsed_info.clone(),
                            thread_id: None,
                        },
                    )
                    .await?;
                user = updated;
                Some(tid)
            }
        }
    } else {
        user.thread_id
    };

    let now_ms = chrono::Utc::now().timestamp_millis();
    let upload_id = Uuid::new_v4().to_string();
    let diagnostics_dir = app_context.data_dir().join("diagnostics");
    tokio::fs::create_dir_all(&diagnostics_dir)
        .await
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;
    let diagnostics_path = diagnostics_dir.join(format!("{upload_id}.json"));
    tokio::fs::write(&diagnostics_path, &body)
        .await
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;

    let (
        release_version,
        build_version,
        os_platform,
        os_version,
        user_locale,
        log_count,
        debug_error_count,
        device_count,
        debug_errors_json,
        faulting_backtraces_json,
    ) = if let Some(ref debug_info) = parsed_debug {
        let info = &debug_info.installation_info;
        (
            info.release_version.clone(),
            info.build_version.clone(),
            info.os_platform.clone(),
            info.os_version.clone(),
            info.user_locale.clone(),
            debug_info.logs.len() as i64,
            debug_info.debug_errors.len() as i64,
            debug_info.devices.len() as i64,
            (!debug_info.debug_errors.is_empty())
                .then(|| serde_json::to_string(&debug_info.debug_errors).ok())
                .flatten(),
            debug_info
                .faulting_thread_backtraces
                .as_ref()
                .filter(|v| !v.is_empty())
                .and_then(|v| serde_json::to_string(v).ok()),
        )
    } else {
        (
            user.release_version.clone(),
            user.build_version.clone(),
            user.os_platform.clone(),
            user.os_version.clone(),
            user.user_locale.clone(),
            0,
            0,
            0,
            None,
            None,
        )
    };

    let upload_row = DiagnosticUpload {
        id: upload_id.clone(),
        device_id: device_id.clone(),
        thread_id,
        received_at_ms: now_ms,
        release_version: release_version.clone(),
        build_version,
        os_platform,
        os_version: os_version.clone(),
        user_locale,
        payload_count: 0,
        log_count,
        debug_error_count,
        device_count,
        diagnostics_path: Some(diagnostics_path.to_string_lossy().to_string()),
        debug_errors_json,
        faulting_backtraces_json,
    };
    app_context
        .db_client()
        .insert_diagnostic_upload(&upload_row)
        .await
        .map_err(ApiError::DatabaseError)?;

    if let Some(ref debug_info) = parsed_debug {
        let new_logs = build_diagnostic_logs(
            &upload_id,
            &device_id,
            &debug_info.logs,
            release_version.as_deref(),
            os_version.as_deref(),
            false,
        );
        if !new_logs.is_empty() {
            app_context
                .db_client()
                .insert_diagnostic_logs(&new_logs)
                .await
                .map_err(ApiError::DatabaseError)?;
        }
    }

    if app_context.discord_post_crashes()
        && let Some(tid) = thread_id
    {
        app_context
            .discord_client()
            .send_message_multiple_attachments(
                tid,
                SUPPORT_ONLY_PREFIX,
                vec![DiscordFileUpload {
                    content_type: "application/json".to_string(),
                    filename: "diagnostics.json".to_string(),
                    data: body.to_vec(),
                    paired_messages: vec![],
                }],
                None,
            )
            .await?;
    }

    Ok("OK".to_string())
}

#[derive(Serialize)]
struct UserInfoResponse {
    user: User,
    messages: Vec<DiscordMessage>,
}

async fn get_user_info(
    Query(query): Query<AfterQuery>,
    Path(user_id): Path<String>,
    State(app_context): State<AppContext>,
) -> Result<Json<UserInfoResponse>, ApiError> {
    let user = app_context
        .db_client()
        .get_user_with_id(&user_id)
        .await
        .map_err(ApiError::DatabaseError)?
        .ok_or_else(|| ApiError::NotFound(format!("User with id {user_id} not found")))?;

    let messages = if let Some(thread_id) = user.thread_id {
        app_context
            .discord_client()
            .get_messages_in_thread(thread_id, query.after)
            .await?
            .into_iter()
            .filter(|m| !m.is_hidden())
            .map(|m| m.normalize())
            .collect()
    } else {
        Vec::new()
    };

    Ok(Json(UserInfoResponse { user, messages }))
}

async fn update_user_typing(
    Path(user_id): Path<String>,
    Extension(caller): Extension<Caller>,
    State(app_context): State<AppContext>,
) -> Result<(), ApiError> {
    caller.authorize_user(&user_id)?;
    let Some(user) = app_context
        .db_client()
        .get_user_with_id(&user_id)
        .await
        .map_err(ApiError::DatabaseError)?
    else {
        tracing::info!("Trying to update typing for non-existent user {}", user_id);
        return Ok(());
    };
    if let Err(err) = app_context.notify_self_typing(&user).await {
        tracing::error!(error = ?err, "Error notifying self typing");
        return Ok(());
    };

    if let Some(thread_id) = user.thread_id {
        app_context.discord_client().send_typing(thread_id).await?;
    }

    Ok(())
}

async fn get_thread_info(
    Query(query): Query<AfterQuery>,
    Path(thread_id): Path<i64>,
    State(app_context): State<AppContext>,
) -> Result<Json<UserInfoResponse>, ApiError> {
    let user = app_context
        .db_client()
        .get_user_with_thread(thread_id)
        .await
        .map_err(ApiError::DatabaseError)?
        .ok_or_else(|| ApiError::NotFound(format!("Thread with id {thread_id} not found")))?;

    let messages = app_context
        .discord_client()
        .get_messages_in_thread(thread_id, query.after)
        .await?
        .into_iter()
        .filter(|m| !m.is_hidden())
        .map(|m| m.normalize())
        .collect();

    Ok(Json(UserInfoResponse { user, messages }))
}

// ---------------------------------------------------------------------------
// Admin and agent API (/v3/admin/*)
// ---------------------------------------------------------------------------

fn validate_iso_day(value: Option<&String>, field: &str) -> Result<Option<String>, ApiError> {
    match value {
        Some(raw) => {
            if chrono::NaiveDate::parse_from_str(raw, "%Y-%m-%d").is_err() {
                return Err(ApiError::BadRequest(format!(
                    "{field} must be YYYY-MM-DD, got {raw}"
                )));
            }
            Ok(Some(raw.clone()))
        }
        None => Ok(None),
    }
}

fn default_admin_limit() -> i64 {
    50
}

fn default_admin_logs_limit() -> i64 {
    100
}

fn default_admin_events_limit() -> i64 {
    100
}

#[derive(Debug, Deserialize)]
struct AdminUsersQuery {
    #[serde(default)]
    release_version: Option<String>,
    #[serde(default)]
    build_version: Option<String>,
    #[serde(default)]
    os_platform: Option<String>,
    #[serde(default)]
    os_version: Option<String>,
    #[serde(default)]
    active_since_ms: Option<i64>,
    #[serde(default)]
    has_thread: Option<bool>,
    #[serde(default)]
    ai_disabled: Option<bool>,
    #[serde(default)]
    developer_unlocked: Option<bool>,
    #[serde(default)]
    search: Option<String>,
    #[serde(default)]
    before_ms: Option<i64>,
    #[serde(default = "default_admin_limit")]
    limit: i64,
}

#[derive(Serialize)]
struct AdminUsersResponse {
    users: Vec<User>,
    next_before_ms: Option<i64>,
}

async fn admin_list_users(
    State(app_context): State<AppContext>,
    Query(query): Query<AdminUsersQuery>,
) -> Result<Json<AdminUsersResponse>, ApiError> {
    let limit = query.limit.clamp(1, 200);
    let has_post_filter =
        query.build_version.is_some() || query.os_version.is_some() || query.ai_disabled.is_some();

    let mut filter = UserListFilter {
        query: query.search,
        release_version: query.release_version,
        os_platform: query.os_platform,
        has_thread: query.has_thread,
        developer_unlocked: query.developer_unlocked,
        active_since_ms: query.active_since_ms,
        before_last_seen_ms: query.before_ms,
        before_device_id: None,
    };

    let users = if !has_post_filter {
        app_context
            .db_client()
            .list_users(&filter, limit)
            .await
            .map_err(ApiError::DatabaseError)?
    } else {
        let mut matched = Vec::with_capacity(limit as usize);
        let page_size = (limit * 2).clamp(50, 500);
        loop {
            let page = app_context
                .db_client()
                .list_users(&filter, page_size)
                .await
                .map_err(ApiError::DatabaseError)?;
            let page_len = page.len() as i64;
            let cursor = page
                .last()
                .map(|u| (u.last_seen_at_ms, u.device_id.clone()));

            for user in page {
                if let Some(ref bv) = query.build_version
                    && user.build_version.as_deref() != Some(bv.as_str())
                {
                    continue;
                }
                if let Some(ref ov) = query.os_version
                    && user.os_version.as_deref() != Some(ov.as_str())
                {
                    continue;
                }
                if let Some(ai) = query.ai_disabled
                    && user.ai_disabled != ai
                {
                    continue;
                }
                matched.push(user);
                if matched.len() as i64 >= limit {
                    break;
                }
            }

            if matched.len() as i64 >= limit || page_len < page_size {
                break;
            }
            let Some((last_ms, last_id)) = cursor else {
                break;
            };
            filter.before_last_seen_ms = Some(last_ms);
            filter.before_device_id = Some(last_id);
        }
        matched
    };

    let next_before_ms = (users.len() as i64 == limit)
        .then(|| users.last().map(|u| u.last_seen_at_ms))
        .flatten();

    Ok(Json(AdminUsersResponse {
        users,
        next_before_ms,
    }))
}

#[derive(Serialize)]
struct AdminUserDetailResponse {
    user: User,
    version_history: Vec<UserVersionHistoryEntry>,
    recent_activity: Vec<UserDailyActivity>,
    recent_crashes: Vec<CrashReport>,
    recent_diagnostics: Vec<DiagnosticUpload>,
    message_count: i64,
    crashes_30d: i64,
}

async fn admin_get_user_detail(
    State(app_context): State<AppContext>,
    Path(device_id): Path<String>,
) -> Result<Json<AdminUserDetailResponse>, ApiError> {
    let db = app_context.db_client();
    let user = db
        .get_user_with_id(&device_id)
        .await
        .map_err(ApiError::DatabaseError)?
        .ok_or_else(|| ApiError::NotFound(format!("User with id {device_id} not found")))?;

    let now_ms = chrono::Utc::now().timestamp_millis();
    let since_30d_ms = now_ms - 30 * 24 * 60 * 60 * 1000;

    let crash_filter = CrashReportFilter {
        device_id: Some(device_id.clone()),
        ..Default::default()
    };
    let diag_filter = DiagnosticUploadFilter {
        device_id: Some(device_id.clone()),
        ..Default::default()
    };

    let (
        version_history,
        recent_activity,
        recent_crashes,
        recent_diagnostics,
        message_count,
        crashes_30d,
    ) = tokio::try_join!(
        db.get_user_version_history(&device_id, 50),
        db.get_user_recent_activity(&device_id, 30),
        db.list_crash_reports(&crash_filter, None, 20),
        db.list_diagnostic_uploads(&diag_filter, None, 20),
        db.get_user_message_count(&device_id),
        db.get_user_crash_count_since(&device_id, since_30d_ms),
    )
    .map_err(ApiError::DatabaseError)?;

    Ok(Json(AdminUserDetailResponse {
        user,
        version_history,
        recent_activity,
        recent_crashes,
        recent_diagnostics,
        message_count,
        crashes_30d,
    }))
}

#[derive(Deserialize)]
struct AdminSetUserAiRequest {
    ai_disabled: bool,
}

async fn admin_set_user_ai(
    State(app_context): State<AppContext>,
    Path(device_id): Path<String>,
    Json(req): Json<AdminSetUserAiRequest>,
) -> Result<Json<User>, ApiError> {
    let user = app_context
        .set_user_ai_disabled(&device_id, req.ai_disabled)
        .await?;
    Ok(Json(user))
}

#[derive(Deserialize)]
struct AdminSetUserUnlockRequest {
    unlocked: bool,
    #[serde(default)]
    post_to_thread: Option<bool>,
    #[serde(default)]
    actor: Option<String>,
}

async fn admin_set_user_unlock(
    State(app_context): State<AppContext>,
    Path(device_id): Path<String>,
    Json(req): Json<AdminSetUserUnlockRequest>,
) -> Result<Json<User>, ApiError> {
    let actor = req.actor.as_deref().unwrap_or("api");
    let post_to_thread = req.post_to_thread.unwrap_or(true);
    let user = app_context
        .set_user_developer_unlocked(&device_id, req.unlocked, actor, post_to_thread)
        .await?;
    Ok(Json(user))
}

#[derive(Debug, Deserialize)]
struct AdminVersionsQuery {
    #[serde(default)]
    days: Option<i64>,
    #[serde(default)]
    since: Option<String>,
    #[serde(default)]
    os_platform: Option<String>,
}

async fn admin_version_breakdown(
    State(app_context): State<AppContext>,
    Query(query): Query<AdminVersionsQuery>,
) -> Result<Json<Vec<VersionBreakdownRow>>, ApiError> {
    let now_ms = chrono::Utc::now().timestamp_millis();
    let active_within_days = if let Some(since_str) = query.since.as_ref() {
        let since_date =
            chrono::NaiveDate::parse_from_str(since_str, "%Y-%m-%d").map_err(|_| {
                ApiError::BadRequest(format!("since must be YYYY-MM-DD, got {since_str}"))
            })?;
        let since_ms = since_date
            .and_hms_opt(0, 0, 0)
            .expect("midnight")
            .and_utc()
            .timestamp_millis();
        let diff_ms = (now_ms - since_ms).max(0);
        Some(((diff_ms + 86_399_999) / 86_400_000).max(1))
    } else {
        match query.days {
            Some(0) => None,
            Some(d) => Some(d.clamp(1, 3650)),
            None => Some(7),
        }
    };

    let mut rows = app_context
        .db_client()
        .get_version_breakdown(active_within_days, now_ms)
        .await
        .map_err(ApiError::DatabaseError)?;

    if let Some(platform) = query.os_platform.as_deref() {
        rows.retain(|r| r.os_platform.as_deref() == Some(platform));
        let total: i64 = rows.iter().map(|r| r.user_count).sum();
        for row in &mut rows {
            row.share = if total > 0 {
                row.user_count as f64 / total as f64
            } else {
                0.0
            };
        }
    }

    Ok(Json(rows))
}

#[derive(Debug, Deserialize)]
struct AdminAnalyticsOverviewQuery {
    #[serde(default)]
    #[allow(dead_code)]
    days: Option<i64>,
}

async fn admin_analytics_overview(
    State(app_context): State<AppContext>,
    Query(_query): Query<AdminAnalyticsOverviewQuery>,
) -> Result<Json<AnalyticsOverview>, ApiError> {
    let now_ms = chrono::Utc::now().timestamp_millis();
    let overview = app_context
        .db_client()
        .get_analytics_overview(now_ms)
        .await
        .map_err(ApiError::DatabaseError)?;
    Ok(Json(overview))
}

#[derive(Debug, Deserialize)]
struct AdminAnalyticsDauQuery {
    #[serde(default)]
    since: Option<String>,
    #[serde(default)]
    until: Option<String>,
    #[serde(default)]
    os_platform: Option<String>,
    #[serde(default)]
    release_version: Option<String>,
}

async fn admin_analytics_dau(
    State(app_context): State<AppContext>,
    Query(query): Query<AdminAnalyticsDauQuery>,
) -> Result<Json<Vec<DailyActiveUsersRow>>, ApiError> {
    let since = match validate_iso_day(query.since.as_ref(), "since")? {
        Some(day) => day,
        None => {
            let cutoff_ms = chrono::Utc::now().timestamp_millis() - 29 * 24 * 60 * 60 * 1000;
            crate::activity::utc_day_string(cutoff_ms)
        }
    };
    let until = validate_iso_day(query.until.as_ref(), "until")?;

    let rows = app_context
        .db_client()
        .get_daily_active_users(
            &since,
            until.as_deref(),
            query.release_version.as_deref(),
            query.os_platform.as_deref(),
        )
        .await
        .map_err(ApiError::DatabaseError)?;
    Ok(Json(rows))
}

#[derive(Debug, Deserialize)]
struct AdminAnalyticsRetentionQuery {
    #[serde(default)]
    since: Option<String>,
    #[serde(default)]
    days: Option<i64>,
    #[serde(default)]
    #[allow(dead_code)]
    os_platform: Option<String>,
    #[serde(default)]
    #[allow(dead_code)]
    release_version: Option<String>,
}

async fn admin_analytics_retention(
    State(app_context): State<AppContext>,
    Query(query): Query<AdminAnalyticsRetentionQuery>,
) -> Result<Json<Vec<CohortRetentionRow>>, ApiError> {
    let since = match validate_iso_day(query.since.as_ref(), "since")? {
        Some(day) => day,
        None => {
            let days = query.days.unwrap_or(30).clamp(1, 365);
            let cutoff_ms =
                chrono::Utc::now().timestamp_millis() - (days - 1) * 24 * 60 * 60 * 1000;
            crate::activity::utc_day_string(cutoff_ms)
        }
    };

    let rows = app_context
        .db_client()
        .get_cohort_retention(&since, None)
        .await
        .map_err(ApiError::DatabaseError)?;
    Ok(Json(rows))
}

#[derive(Debug, Deserialize)]
struct AdminAnalyticsEventsQuery {
    #[serde(default)]
    event_name: Option<String>,
    #[serde(default)]
    device_id: Option<String>,
    #[serde(default)]
    since: Option<String>,
    #[serde(default)]
    until: Option<String>,
    #[serde(default)]
    release_version: Option<String>,
    #[serde(default)]
    os_platform: Option<String>,
    #[serde(default)]
    raw: bool,
    #[serde(default)]
    before_id: Option<i64>,
    #[serde(default = "default_admin_events_limit")]
    limit: i64,
}

#[derive(Serialize)]
#[serde(untagged)]
enum AdminAnalyticsEventsResponse {
    Raw { events: Vec<AnalyticsEventRow> },
    Summary { summary: Vec<AnalyticsEventSummary> },
}

async fn admin_analytics_events(
    State(app_context): State<AppContext>,
    Query(query): Query<AdminAnalyticsEventsQuery>,
) -> Result<Json<AdminAnalyticsEventsResponse>, ApiError> {
    let since_day = validate_iso_day(query.since.as_ref(), "since")?;
    let until_day = validate_iso_day(query.until.as_ref(), "until")?;
    let limit = query.limit.clamp(1, 1000);
    let filter = AnalyticsEventFilter {
        event_name: query.event_name,
        device_id: query.device_id,
        release_version: query.release_version,
        os_platform: query.os_platform,
        since_day,
        until_day,
    };

    if query.raw {
        let events = app_context
            .db_client()
            .list_analytics_events(&filter, query.before_id, limit)
            .await
            .map_err(ApiError::DatabaseError)?;
        Ok(Json(AdminAnalyticsEventsResponse::Raw { events }))
    } else {
        let summary = app_context
            .db_client()
            .query_analytics_events(&filter, limit)
            .await
            .map_err(ApiError::DatabaseError)?;
        Ok(Json(AdminAnalyticsEventsResponse::Summary { summary }))
    }
}

#[derive(Debug, Deserialize)]
struct AdminAnalyticsAudioQuery {
    #[serde(default)]
    since: Option<String>,
    #[serde(default)]
    until: Option<String>,
    #[serde(default)]
    release_version: Option<String>,
    #[serde(default)]
    os_platform: Option<String>,
    #[serde(default)]
    transport: Option<String>,
    #[serde(default)]
    include_dev: bool,
}

async fn admin_analytics_audio(
    State(app_context): State<AppContext>,
    Query(query): Query<AdminAnalyticsAudioQuery>,
) -> Result<Json<Vec<AudioVersionReport>>, ApiError> {
    let since = validate_iso_day(query.since.as_ref(), "since")?.unwrap_or_else(|| {
        crate::activity::utc_day_string(crate::auth::now_ms() - 29 * 24 * 60 * 60 * 1000)
    });
    let until = validate_iso_day(query.until.as_ref(), "until")?;
    let platform = query.os_platform.as_deref();
    let db = app_context.db_client();
    let (rows, active_users) = tokio::try_join!(
        db.list_audio_sessions(&since, until.as_deref(), platform),
        db.get_active_users_by_version(&since, until.as_deref(), platform),
    )
    .map_err(ApiError::DatabaseError)?;
    Ok(Json(audio_report::summarize(
        rows,
        &active_users,
        query.release_version.as_deref(),
        query.transport.as_deref(),
        query.include_dev,
    )))
}

#[derive(Debug, Deserialize)]
struct AdminCrashReportsQuery {
    #[serde(default)]
    device_id: Option<String>,
    #[serde(default)]
    app_version: Option<String>,
    #[serde(default)]
    installed_version: Option<String>,
    #[serde(default)]
    matched_rule_id: Option<String>,
    #[serde(default)]
    termination_code: Option<String>,
    #[serde(default)]
    has_crashes: Option<bool>,
    #[serde(default)]
    since_ms: Option<i64>,
    #[serde(default)]
    before_ms: Option<i64>,
    #[serde(default = "default_admin_limit")]
    limit: i64,
}

#[derive(Serialize)]
struct AdminCrashReportsResponse {
    reports: Vec<CrashReport>,
    next_before_ms: Option<i64>,
}

async fn admin_list_crash_reports(
    State(app_context): State<AppContext>,
    Query(query): Query<AdminCrashReportsQuery>,
) -> Result<Json<AdminCrashReportsResponse>, ApiError> {
    let limit = query.limit.clamp(1, 200);
    let filter = CrashReportFilter {
        device_id: query.device_id,
        thread_id: None,
        app_version: query.app_version,
        installed_version: query.installed_version,
        matched_rule_id: query.matched_rule_id,
        has_crashes: query.has_crashes,
        since_ms: query.since_ms,
    };

    let reports = if let Some(ref tc) = query.termination_code {
        let mut matched = Vec::with_capacity(limit as usize);
        let page_size = (limit * 2).clamp(50, 500);
        let mut cursor = query.before_ms;
        loop {
            let page = app_context
                .db_client()
                .list_crash_reports(&filter, cursor, page_size)
                .await
                .map_err(ApiError::DatabaseError)?;
            let page_len = page.len() as i64;
            let next_cursor = page.last().map(|r| r.received_at_ms);

            for report in page {
                if report
                    .termination_code
                    .as_deref()
                    .is_some_and(|code| code.eq_ignore_ascii_case(tc))
                {
                    matched.push(report);
                    if matched.len() as i64 >= limit {
                        break;
                    }
                }
            }

            if matched.len() as i64 >= limit || page_len < page_size || next_cursor == cursor {
                break;
            }
            cursor = next_cursor;
        }
        matched
    } else {
        app_context
            .db_client()
            .list_crash_reports(&filter, query.before_ms, limit)
            .await
            .map_err(ApiError::DatabaseError)?
    };

    let next_before_ms = (reports.len() as i64 == limit)
        .then(|| reports.last().map(|r| r.received_at_ms))
        .flatten();

    Ok(Json(AdminCrashReportsResponse {
        reports,
        next_before_ms,
    }))
}

async fn admin_get_crash_report_file(
    State(app_context): State<AppContext>,
    Path(report_id): Path<String>,
) -> Result<Response, ApiError> {
    let Some(report) = app_context
        .db_client()
        .get_crash_report(&report_id)
        .await
        .map_err(ApiError::DatabaseError)?
    else {
        return Err(ApiError::NotFound(format!(
            "Crash report {report_id} not found"
        )));
    };

    let file = match tokio::fs::File::open(&report.report_path).await {
        Ok(f) => f,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Err(ApiError::NotFound(format!(
                "Crash report file for {report_id} not found on disk"
            )));
        }
        Err(err) => return Err(ApiError::SymbolicationError(anyhow::Error::from(err))),
    };

    let metadata = file
        .metadata()
        .await
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;

    let stream = ReaderStream::new(file);
    Ok((
        StatusCode::OK,
        [
            (
                header::CONTENT_TYPE,
                "text/plain; charset=utf-8".to_string(),
            ),
            (header::CONTENT_LENGTH, metadata.len().to_string()),
        ],
        Body::from_stream(stream),
    )
        .into_response())
}

#[derive(Debug, Deserialize)]
struct AdminCrashSummaryQuery {
    #[serde(default)]
    since_ms: Option<i64>,
    #[serde(default)]
    since: Option<String>,
    #[serde(default)]
    app_version: Option<String>,
    #[serde(default)]
    device_id: Option<String>,
    #[serde(default)]
    include_dev: bool,
    #[serde(default = "default_admin_limit")]
    limit: i64,
}

async fn admin_crash_summary(
    State(app_context): State<AppContext>,
    Query(query): Query<AdminCrashSummaryQuery>,
) -> Result<Json<Vec<CrashSignatureSummary>>, ApiError> {
    let since_day = if query.since.is_some() {
        validate_iso_day(query.since.as_ref(), "since")?
    } else {
        query.since_ms.map(crate::activity::utc_day_string)
    };
    let filter = crate::database::CrashRecordFilter {
        include_dev: query.include_dev,
        app_version: query.app_version,
        thread_id: None,
        device_id: query.device_id,
        since_day,
    };
    let summary = app_context
        .db_client()
        .get_crash_signature_summary(&filter, query.limit.clamp(1, 500))
        .await
        .map_err(ApiError::DatabaseError)?;
    Ok(Json(summary))
}

#[derive(Debug, Deserialize)]
struct AdminDiagnosticsQuery {
    #[serde(default)]
    device_id: Option<String>,
    #[serde(default)]
    release_version: Option<String>,
    #[serde(default)]
    since_ms: Option<i64>,
    #[serde(default)]
    before_ms: Option<i64>,
    #[serde(default = "default_admin_limit")]
    limit: i64,
}

#[derive(Serialize)]
struct AdminDiagnosticsResponse {
    uploads: Vec<DiagnosticUpload>,
    next_before_ms: Option<i64>,
}

async fn admin_list_diagnostics(
    State(app_context): State<AppContext>,
    Query(query): Query<AdminDiagnosticsQuery>,
) -> Result<Json<AdminDiagnosticsResponse>, ApiError> {
    let limit = query.limit.clamp(1, 200);
    let filter = DiagnosticUploadFilter {
        device_id: query.device_id,
        release_version: query.release_version,
        since_ms: query.since_ms,
    };
    let uploads = app_context
        .db_client()
        .list_diagnostic_uploads(&filter, query.before_ms, limit)
        .await
        .map_err(ApiError::DatabaseError)?;
    let next_before_ms = (uploads.len() as i64 == limit)
        .then(|| uploads.last().map(|u| u.received_at_ms))
        .flatten();
    Ok(Json(AdminDiagnosticsResponse {
        uploads,
        next_before_ms,
    }))
}

#[derive(Debug, Deserialize)]
struct AdminDiagnosticDetailQuery {
    #[serde(default)]
    raw: bool,
}

async fn admin_get_diagnostic_upload(
    State(app_context): State<AppContext>,
    Path(upload_id): Path<String>,
    Query(query): Query<AdminDiagnosticDetailQuery>,
) -> Result<Response, ApiError> {
    let Some(upload) = app_context
        .db_client()
        .get_diagnostic_upload(&upload_id)
        .await
        .map_err(ApiError::DatabaseError)?
    else {
        return Err(ApiError::NotFound(format!(
            "Diagnostic upload {upload_id} not found"
        )));
    };

    if !query.raw {
        return Ok(Json(upload).into_response());
    }

    let Some(path) = upload.diagnostics_path else {
        return Err(ApiError::NotFound(format!(
            "Diagnostic upload {upload_id} has no raw file stored"
        )));
    };

    let file = match tokio::fs::File::open(&path).await {
        Ok(f) => f,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Err(ApiError::NotFound(format!(
                "Diagnostic file for {upload_id} not found on disk"
            )));
        }
        Err(err) => return Err(ApiError::SymbolicationError(anyhow::Error::from(err))),
    };

    let metadata = file
        .metadata()
        .await
        .map_err(|e| ApiError::SymbolicationError(anyhow::Error::from(e)))?;

    let stream = ReaderStream::new(file);
    Ok((
        StatusCode::OK,
        [
            (header::CONTENT_TYPE, "application/json".to_string()),
            (header::CONTENT_LENGTH, metadata.len().to_string()),
        ],
        Body::from_stream(stream),
    )
        .into_response())
}

#[derive(Debug, Deserialize)]
struct AdminLogsQuery {
    #[serde(default)]
    q: Option<String>,
    #[serde(default)]
    device_id: Option<String>,
    #[serde(default)]
    upload_id: Option<String>,
    #[serde(default)]
    level: Option<String>,
    #[serde(default)]
    category: Option<String>,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    release_version: Option<String>,
    #[serde(default)]
    since_ms: Option<i64>,
    #[serde(default)]
    until_ms: Option<i64>,
    #[serde(default)]
    automated: Option<bool>,
    #[serde(default)]
    before_id: Option<i64>,
    #[serde(default = "default_admin_logs_limit")]
    limit: i64,
}

#[derive(Serialize)]
struct AdminLogsResponse {
    logs: Vec<DiagnosticLog>,
    next_before_id: Option<i64>,
}

async fn admin_search_logs(
    State(app_context): State<AppContext>,
    Query(query): Query<AdminLogsQuery>,
) -> Result<Json<AdminLogsResponse>, ApiError> {
    let limit = query.limit.clamp(1, 500);
    let filter = DiagnosticLogFilter {
        q: query.q,
        device_id: query.device_id,
        upload_id: query.upload_id,
        level: query.level,
        category: query.category,
        source: query.source,
        release_version: query.release_version,
        since_ms: query.since_ms,
        until_ms: query.until_ms,
        automated: query.automated,
    };
    let logs = app_context
        .db_client()
        .search_diagnostic_logs(&filter, query.before_id, limit)
        .await
        .map_err(ApiError::DatabaseError)?;
    let next_before_id = (logs.len() as i64 == limit)
        .then(|| logs.last().map(|l| l.id))
        .flatten();
    Ok(Json(AdminLogsResponse {
        logs,
        next_before_id,
    }))
}

mod error {
    use crate::utils::serialize_anyhow;
    use axum::{
        Json,
        body::Body,
        http::{HeaderMap, HeaderValue, StatusCode, header::WWW_AUTHENTICATE},
        response::{IntoResponse, Response},
    };
    use serde::Serialize;

    /// Why a 401 happened, as a token a client can branch on.
    ///
    /// The sentences the routes write are for a person reading a log, and a
    /// client that wants to tell "your credential is gone" from "that one
    /// request was no good" cannot match on prose without breaking the moment
    /// someone rewords it. This is the part that is promised to stay put.
    ///
    /// The distinction that matters to the app is narrow: only `KeyUnknown` and
    /// `KeyRevoked` mean the Secure Enclave key behind the credential is worth
    /// nothing now. Every other reason describes one bad request, and a client
    /// that reads them as "start over" burns an App Attest registration --
    /// which Apple rate limits -- for nothing. That is not hypothetical: a
    /// server-side signature bug once turned every assertion into
    /// `AssertionInvalid`, and clients that could not tell the difference
    /// registered a fresh key every few seconds.
    #[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
    #[serde(rename_all = "snake_case")]
    pub enum UnauthorizedReason {
        /// The backend has no record of this attestation key.
        KeyUnknown,
        /// The key is on file but has been revoked.
        KeyRevoked,
        /// A required assertion header was not sent at all.
        AssertionMissing,
        /// The assertion did not decode, or its signature did not verify.
        AssertionInvalid,
        /// The signature was good but covers a different session, method,
        /// path, or moment than the request it arrived on.
        AssertionMismatch,
        /// The assertion's counter has already been spent.
        AssertionReplayed,
        /// The challenge was never issued, is spent, or has expired.
        ChallengeInvalid,
        /// The App Attest attestation object did not verify.
        AttestationInvalid,
        /// The App Store receipt did not verify.
        ReceiptInvalid,
        /// The receipt fallback is closed on this deployment.
        FallbackClosed,
        /// The session token is unknown, expired, or malformed.
        SessionInvalid,
        /// The credential is fine; the server could not finish this one
        /// request. Retrying is the right move.
        Transient,
    }

    #[derive(Debug, thiserror::Error, Serialize)]
    pub enum ApiError {
        #[error("Discord error {0}")]
        DiscordError(#[from] crate::discord::DiscordError),
        #[error("Symbolication error {0}")]
        SymbolicationError(#[serde(serialize_with = "serialize_anyhow")] anyhow::Error),
        #[error("Unauthorized")]
        Unauthorized(String),
        /// The same 401 as `Unauthorized`, plus the machine-readable reason.
        /// It serialises to the old shape with one extra field; see
        /// `into_response`.
        #[error("Unauthorized")]
        UnauthorizedBecause(UnauthorizedReason, String),
        #[error("Bad request: {0}")]
        BadRequest(String),
        #[error("Database error {0}")]
        DatabaseError(#[serde(serialize_with = "serialize_anyhow")] anyhow::Error),
        #[error("Not found: {0}")]
        NotFound(String),
        #[error("Rate limited: {0}")]
        RateLimited(String),
    }

    impl IntoResponse for ApiError {
        fn into_response(self) -> Response<Body> {
            let headers = match &self {
                Self::Unauthorized(_) | Self::UnauthorizedBecause(..) => {
                    [(WWW_AUTHENTICATE, HeaderValue::from_static("X-API-KEY"))]
                        .into_iter()
                        .collect::<HeaderMap>()
                }
                _ => HeaderMap::default(),
            };
            match &self {
                // User errors don't get logged
                Self::Unauthorized { .. }
                | Self::UnauthorizedBecause { .. }
                | Self::RateLimited { .. } => {}
                _ => {
                    tracing::error!(error = ?self, "Request error");
                }
            }
            let status_code = self.status_code();
            match self {
                // Written by hand rather than derived, because the shape is a
                // compatibility promise. Builds already in the field read the
                // human sentence out of `Unauthorized`, so it stays exactly
                // where it was and the reason arrives beside it, in a field
                // those builds ignore. Deriving this would have nested it
                // under `UnauthorizedBecause` and broken every one of them.
                Self::UnauthorizedBecause(reason, message) => (
                    status_code,
                    headers,
                    Json(serde_json::json!({
                        "Unauthorized": message,
                        "reason": reason,
                    })),
                )
                    .into_response(),
                other => (status_code, headers, Json(other)).into_response(),
            }
        }
    }

    impl ApiError {
        /// A 401 that says why, for anything a client might reasonably act on.
        pub fn unauthorized(reason: UnauthorizedReason, message: impl Into<String>) -> Self {
            Self::UnauthorizedBecause(reason, message.into())
        }

        fn status_code(&self) -> StatusCode {
            match self {
                Self::Unauthorized(_) | Self::UnauthorizedBecause(..) => StatusCode::UNAUTHORIZED,
                Self::DatabaseError(_) => StatusCode::INTERNAL_SERVER_ERROR,
                Self::NotFound(_) => StatusCode::NOT_FOUND,
                Self::DiscordError(crate::discord::DiscordError::RateLimited { .. }) => {
                    StatusCode::TOO_MANY_REQUESTS
                }
                Self::SymbolicationError(_) => StatusCode::INTERNAL_SERVER_ERROR,
                Self::DiscordError(_) => StatusCode::INTERNAL_SERVER_ERROR,
                Self::BadRequest(_) => StatusCode::BAD_REQUEST,
                Self::RateLimited(_) => StatusCode::TOO_MANY_REQUESTS,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::to_bytes;
    use tower::ServiceExt;

    /// A throwaway P-256 key in the shape `ApnsClient` parses. Nothing signs
    /// with it; it exists so `AppContext::new` can be built in a test.
    const TEST_APNS_KEY: &str = "LS0tLS1CRUdJTiBQUklWQVRFIEtFWS0tLS0tCk1JR0hBZ0VBTUJNR0J5cUdTTTQ5QWdFR0NDcUdTTTQ5QXdFSEJHMHdhd0lCQVFRZzY0QVRVemJIcmdLMSt5RmEKYVUvUEl0Z3FHTytLY2IzRUg4Si9uVE4zeWhXaFJBTkNBQVFSR0VjcUpWS3BnTUViMGFjS3liRm1lLzk5TU02ZwpudUtoMTBRVHp5UHFqelpibjVKTStmWEpTR2F5ZWp2MFQzaVB3dkwzL3MvYlJ5QnZDbC82K2xiUwotLS0tLUVORCBQUklWQVRFIEtFWS0tLS0tCg";

    const CRASH_KEY: &str = "crash-key-for-tests";
    const LEGACY_KEY: &str = "legacy-app-key-for-tests";

    async fn test_app() -> (Router, tempfile::TempDir) {
        let (app, _context, dir) = test_app_with_context().await;
        (app, dir)
    }

    /// A placeholder map; no real key belongs in tests.
    const FAKE_ECP_KEYS: &str = r#"{"version": 3, "keys": [{"min_firmware": "14.5", "max_firmware": null, "key": "FAKE-ECP-KEY-FOR-TESTS"}]}"#;

    async fn test_app_with_context() -> (Router, AppContext, tempfile::TempDir) {
        let dir = tempfile::tempdir().expect("tempdir");
        let cli = crate::cli::RoamCli::parse_from([
            "roam-backend",
            "--backend-url",
            "http://localhost:8080",
            "--crash-api-key",
            CRASH_KEY,
            "--legacy-app-api-key",
            LEGACY_KEY,
            "--data-dir",
            dir.path().to_str().unwrap(),
            "--apns-key-id",
            "TESTKEYID1",
            "--apns-team-id",
            "TESTTEAMID",
            "--apns-bundle-id",
            "com.msdrigg.roam",
            "--apns-private-key",
            TEST_APNS_KEY,
            "--apns-disabled",
            "--ecp-auth-keys",
            FAKE_ECP_KEYS,
        ]);
        let app_context = AppContext::new(cli).await.expect("app context");
        (build_app(app_context.clone()), app_context, dir)
    }

    /// Sends one request and reports the status. Auth runs ahead of every
    /// handler, so a rejection is observable without any of the Discord or
    /// APNS machinery a 200 would need.
    async fn status(app: &Router, method: &str, path: &str, key: Option<(&str, &str)>) -> u16 {
        let mut builder = Request::builder().method(method).uri(path);
        if let Some((header, value)) = key {
            builder = builder.header(header, value);
        }
        let request = builder
            .header("content-type", "application/json")
            .body(Body::from("{}"))
            .expect("request");
        app.clone()
            .oneshot(request)
            .await
            .expect("response")
            .status()
            .as_u16()
    }

    #[tokio::test]
    async fn health_needs_no_credential() {
        let (app, _dir) = test_app().await;
        assert_eq!(status(&app, "GET", "/health", None).await, 200);
    }

    #[tokio::test]
    async fn appletv_icons_need_no_credential() {
        let (app, _dir) = test_app().await;
        let icon = "/v3/appletv-icons/com.apple.TVSettings";
        assert_eq!(status(&app, "GET", icon, None).await, 200);
        let missing = "/v3/appletv-icons/com.example.nothing";
        assert_eq!(status(&app, "GET", missing, None).await, 404);
    }

    #[tokio::test]
    async fn the_crash_zone_takes_only_the_crash_key() {
        let (app, _dir) = test_app().await;
        for path in [
            "/v2/crashes",
            "/v2/discord/threads",
            "/v2/symbolicate/lease",
            "/user-info/aaa-bbb-ccc",
        ] {
            assert_eq!(
                status(&app, "GET", path, None).await,
                401,
                "{path} unguarded"
            );
            assert_eq!(
                status(&app, "GET", path, Some(("x-api-key", LEGACY_KEY))).await,
                401,
                "{path} accepted the key older app builds ship"
            );
        }
    }

    #[tokio::test]
    async fn the_crash_key_does_not_open_the_app_zone() {
        let (app, _dir) = test_app().await;
        assert_eq!(
            status(
                &app,
                "GET",
                "/updates/aaa-bbb-ccc",
                Some(("x-api-key", CRASH_KEY))
            )
            .await,
            401
        );
    }

    #[tokio::test]
    async fn the_app_zone_refuses_an_unauthenticated_caller() {
        let (app, _dir) = test_app().await;
        for (method, path) in [
            ("GET", "/updates/aaa-bbb-ccc"),
            ("GET", "/messages/aaa-bbb-ccc"),
            ("POST", "/v2/new-message"),
            ("POST", "/new-apns"),
            ("POST", "/typing/aaa-bbb-ccc"),
        ] {
            assert_eq!(status(&app, method, path, None).await, 401, "{path}");
        }
    }

    #[tokio::test]
    async fn a_bogus_bearer_token_is_refused() {
        let (app, _dir) = test_app().await;
        assert_eq!(
            status(
                &app,
                "GET",
                "/updates/aaa-bbb-ccc",
                Some(("authorization", "Bearer not-a-real-session")),
            )
            .await,
            401
        );
    }

    #[tokio::test]
    async fn a_challenge_is_issued_without_a_credential_and_spends_once() {
        let (app, dir) = test_app().await;
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v3/attest/challenge")
                    .header("content-type", "application/json")
                    .body(Body::from("{}"))
                    .expect("request"),
            )
            .await
            .expect("response");
        assert_eq!(response.status(), 200);

        let body = to_bytes(response.into_body(), 64 * 1024)
            .await
            .expect("body");
        let issued: serde_json::Value = serde_json::from_slice(&body).expect("json");
        let challenge = issued["challenge"].as_str().expect("challenge");
        assert_eq!(challenge.len(), 64);

        // Registration is what spends it, and this attestation is nonsense, so
        // the call fails. The challenge is gone either way.
        let register = |body: String| {
            let app = app.clone();
            async move {
                app.oneshot(
                    Request::builder()
                        .method("POST")
                        .uri("/v3/attest/register")
                        .header("content-type", "application/json")
                        .body(Body::from(body))
                        .expect("request"),
                )
                .await
                .expect("response")
                .status()
                .as_u16()
            }
        };
        let payload = serde_json::json!({
            "keyId": BASE64_STANDARD.encode([0u8; 32]),
            "attestation": BASE64_STANDARD.encode(b"not an attestation"),
            "challenge": challenge,
            "userId": "aaa-bbb-ccc",
        })
        .to_string();
        assert_eq!(register(payload.clone()).await, 401);
        assert_eq!(
            register(payload).await,
            401,
            "the challenge cannot be presented a second time"
        );
        drop(dir);
    }

    /// Posts a JSON body and hands back the status and the parsed body.
    async fn post_json(
        app: &Router,
        path: &str,
        body: serde_json::Value,
    ) -> (u16, serde_json::Value) {
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(path)
                    .header("content-type", "application/json")
                    .body(Body::from(body.to_string()))
                    .expect("request"),
            )
            .await
            .expect("response");
        let status = response.status().as_u16();
        let bytes = to_bytes(response.into_body(), 64 * 1024)
            .await
            .expect("body");
        (status, serde_json::from_slice(&bytes).expect("json"))
    }

    /// The client deletes its Secure Enclave key and registers a new one only
    /// when the backend says the key itself is gone, so "which 401 is this"
    /// has to survive the trip. The human sentence stays under `Unauthorized`
    /// where releases already in the field read it.
    #[tokio::test]
    async fn a_401_names_its_reason_without_moving_the_old_message() {
        let (app, _dir) = test_app().await;

        let (status, body) = post_json(
            &app,
            "/v3/attest/session",
            serde_json::json!({
                "keyId": BASE64_STANDARD.encode([9u8; 32]),
                "assertion": BASE64_STANDARD.encode(b"not an assertion"),
                "clientData": BASE64_STANDARD.encode(b"{}"),
            }),
        )
        .await;
        assert_eq!(status, 401);
        assert_eq!(body["Unauthorized"], "Attested key is unknown");
        assert_eq!(body["reason"], "key_unknown");
    }

    /// Everything else on the same route has to read as "this one request was
    /// no good", or a server-side bug turns into a key-registration loop.
    #[tokio::test]
    async fn a_spent_challenge_is_not_a_missing_key() {
        let (app, _dir) = test_app().await;

        let (status, body) = post_json(
            &app,
            "/v3/attest/register",
            serde_json::json!({
                "keyId": BASE64_STANDARD.encode([0u8; 32]),
                "attestation": BASE64_STANDARD.encode(b"not an attestation"),
                "challenge": "never-issued",
                "userId": "aaa-bbb-ccc",
            }),
        )
        .await;
        assert_eq!(status, 401);
        assert_eq!(
            body["Unauthorized"],
            "Challenge is unknown, spent, or expired"
        );
        assert_eq!(body["reason"], "challenge_invalid");
    }

    /// The 401s that predate reason codes still serialise the way they always
    /// have, so nothing that reads them has to learn a new shape at once.
    #[tokio::test]
    async fn an_unlabelled_401_keeps_the_original_body() {
        let response = ApiError::Unauthorized("Unauthorized".to_string()).into_response();
        assert_eq!(response.status(), 401);
        let bytes = to_bytes(response.into_body(), 64 * 1024)
            .await
            .expect("body");
        let body: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(body, serde_json::json!({ "Unauthorized": "Unauthorized" }));
    }

    #[tokio::test]
    async fn a_legacy_caller_reaches_the_app_zone_but_not_the_crash_zone() {
        let (app, _dir) = test_app().await;
        // A legacy read gets past auth and into the handler, which then fails
        // reaching Discord. Anything other than 401 proves the key was taken.
        assert_ne!(
            status(
                &app,
                "GET",
                "/updates/aaa-bbb-ccc",
                Some(("x-api-key", LEGACY_KEY))
            )
            .await,
            401
        );
        assert_eq!(
            status(&app, "GET", "/v2/crashes", Some(("x-api-key", LEGACY_KEY))).await,
            401
        );
    }

    const BUNDLE_ID: &str = "com.msdrigg.roam";

    /// An attested key and a session minted from it, as `/v3/attest/session`
    /// would leave them. Returns the bearer token and the session id.
    async fn attested_session(app_context: &AppContext) -> (String, String) {
        let (_, public_key) = crate::attest::tests::sign_assertion(BUNDLE_ID, 0, b"");
        let key = crate::database::AttestKey {
            key_id: "test-key".to_string(),
            public_key,
            user_id: "aaa-bbb-ccc".to_string(),
            bundle_id: BUNDLE_ID.to_string(),
            environment: "production".to_string(),
            sign_count: 0,
            replay_window: 0,
            revoked_at_ms: None,
        };
        app_context
            .db_client()
            .register_attest_key(&key, b"", crate::auth::now_ms())
            .await
            .expect("key registers");
        let (token, session) = crate::auth::mint_session(
            app_context,
            "aaa-bbb-ccc",
            Some(key.key_id.clone()),
            Some(BUNDLE_ID.to_string()),
            true,
        )
        .await
        .expect("session mints");
        (token, session.session_id)
    }

    async fn get_ecp_keys(app: &Router, headers: &[(&str, String)]) -> (u16, Vec<u8>) {
        let mut builder = Request::builder()
            .method("GET")
            .uri(crate::auth::ECP_AUTH_KEYS_PATH);
        for (name, value) in headers {
            builder = builder.header(*name, value);
        }
        let response = app
            .clone()
            .oneshot(builder.body(Body::empty()).expect("request"))
            .await
            .expect("response");
        let status = response.status().as_u16();
        let body = to_bytes(response.into_body(), 64 * 1024)
            .await
            .expect("body");
        (status, body.to_vec())
    }

    fn real_map() -> serde_json::Value {
        serde_json::json!({
            "version": 3,
            "keys": [{"min_firmware": "14.5", "max_firmware": null, "key": "FAKE-ECP-KEY-FOR-TESTS"}],
        })
    }

    /// A decoy has the real map's version and ranges and a GUID-shaped key
    /// that is not the real one.
    fn assert_decoy(body: &[u8]) -> String {
        let body: serde_json::Value = serde_json::from_slice(body).expect("json");
        assert_ne!(body, real_map());
        assert_eq!(body["version"], 3);
        let keys = body["keys"].as_array().expect("keys");
        assert_eq!(keys.len(), 1);
        assert_eq!(keys[0]["min_firmware"], "14.5");
        assert!(keys[0]["max_firmware"].is_null());
        let key = keys[0]["key"].as_str().expect("key").to_string();
        assert_eq!(
            key.split('-').map(str::len).collect::<Vec<_>>(),
            [8, 4, 4, 4, 12]
        );
        assert!(!key.contains("FAKE-ECP-KEY"));
        key
    }

    fn signed_headers(token: &str, session_id: &str, counter: u32) -> Vec<(&'static str, String)> {
        let client_data = serde_json::json!({
            "s": session_id,
            "m": "GET",
            "p": crate::auth::ECP_AUTH_KEYS_PATH,
            "t": crate::auth::now_ms(),
        })
        .to_string();
        let (assertion, _) =
            crate::attest::tests::sign_assertion(BUNDLE_ID, counter, client_data.as_bytes());
        vec![
            ("authorization", format!("Bearer {token}")),
            ("x-roam-client-data", BASE64_STANDARD.encode(&client_data)),
            ("x-roam-assertion", BASE64_STANDARD.encode(&assertion)),
        ]
    }

    #[tokio::test]
    async fn an_attested_session_with_an_assertion_gets_the_key_map() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let (token, session_id) = attested_session(&app_context).await;
        let (status, body) = get_ecp_keys(&app, &signed_headers(&token, &session_id, 1)).await;
        assert_eq!(status, 200);
        let body: serde_json::Value = serde_json::from_slice(&body).expect("json");
        assert_eq!(body, real_map());
    }

    #[tokio::test]
    async fn an_attested_bearer_without_an_assertion_gets_a_stable_decoy() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let (token, _) = attested_session(&app_context).await;
        let headers = [("authorization", format!("Bearer {token}"))];
        let (status, body) = get_ecp_keys(&app, &headers).await;
        assert_eq!(status, 200);
        let first = assert_decoy(&body);
        let (_, body) = get_ecp_keys(&app, &headers).await;
        assert_eq!(assert_decoy(&body), first);
    }

    #[tokio::test]
    async fn an_assertion_that_fails_verification_gets_a_decoy() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let (token, _) = attested_session(&app_context).await;
        let (status, body) =
            get_ecp_keys(&app, &signed_headers(&token, "another-session", 1)).await;
        assert_eq!(status, 200);
        assert_decoy(&body);
    }

    #[tokio::test]
    async fn an_unattested_session_gets_a_stable_decoy_per_install() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let mut decoys = Vec::new();
        for user in ["aaa-bbb-ccc", "aaa-bbb-ccc", "ddd-eee-fff"] {
            let (token, _) = crate::auth::mint_session(&app_context, user, None, None, false)
                .await
                .expect("session mints");
            let (status, body) =
                get_ecp_keys(&app, &[("authorization", format!("Bearer {token}"))]).await;
            assert_eq!(status, 200);
            decoys.push(assert_decoy(&body));
        }
        assert_eq!(decoys[0], decoys[1], "same install, same decoy");
        assert_ne!(decoys[0], decoys[2], "another install, another decoy");
    }

    #[tokio::test]
    async fn the_legacy_key_gets_a_stable_decoy() {
        let (app, _dir) = test_app().await;
        let headers = [("x-api-key", LEGACY_KEY.to_string())];
        let (status, body) = get_ecp_keys(&app, &headers).await;
        assert_eq!(status, 200);
        let first = assert_decoy(&body);
        let (_, body) = get_ecp_keys(&app, &headers).await;
        assert_eq!(assert_decoy(&body), first);
    }

    #[tokio::test]
    async fn an_auth_report_is_accepted_from_an_app_session() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let (token, _) = crate::auth::mint_session(&app_context, "aaa-bbb-ccc", None, None, false)
            .await
            .expect("session mints");
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v3/ecp/auth-report")
                    .header("authorization", format!("Bearer {token}"))
                    .header("content-type", "application/json")
                    .body(Body::from(
                        serde_json::json!({
                            "firmware": "16.0.4",
                            "model": "3941X",
                            "offeredMethods": ["jwt"],
                        })
                        .to_string(),
                    ))
                    .expect("request"),
            )
            .await
            .expect("response");
        assert_eq!(response.status(), 204);
        assert_eq!(status(&app, "POST", "/v3/ecp/auth-report", None).await, 401);
    }

    #[tokio::test]
    async fn no_usable_credential_still_gets_a_401() {
        let (app, _dir) = test_app().await;
        assert_eq!(get_ecp_keys(&app, &[]).await.0, 401);
        assert_eq!(
            get_ecp_keys(&app, &[("x-api-key", CRASH_KEY.to_string())])
                .await
                .0,
            401
        );
        assert_eq!(
            get_ecp_keys(&app, &[("authorization", "Bearer nope".to_string())])
                .await
                .0,
            401
        );
    }

    async fn send_req(
        app: &Router,
        method: &str,
        uri: &str,
        headers: &[(&str, String)],
        body: Option<serde_json::Value>,
    ) -> (u16, Vec<u8>) {
        let mut builder = Request::builder().method(method).uri(uri);
        for (name, value) in headers {
            builder = builder.header(*name, value);
        }
        let request = if let Some(json) = body {
            builder
                .header("content-type", "application/json")
                .body(Body::from(json.to_string()))
                .expect("request")
        } else {
            builder.body(Body::empty()).expect("request")
        };
        let response = app.clone().oneshot(request).await.expect("response");
        let status = response.status().as_u16();
        let bytes = to_bytes(response.into_body(), 1024 * 1024)
            .await
            .expect("body");
        (status, bytes.to_vec())
    }

    fn signed_post_headers(
        token: &str,
        session_id: &str,
        path: &str,
        counter: u32,
    ) -> Vec<(&'static str, String)> {
        let client_data = serde_json::json!({
            "s": session_id,
            "m": "POST",
            "p": path,
            "t": crate::auth::now_ms(),
        })
        .to_string();
        let (assertion, _) =
            crate::attest::tests::sign_assertion(BUNDLE_ID, counter, client_data.as_bytes());
        vec![
            ("authorization", format!("Bearer {token}")),
            ("x-roam-client-data", BASE64_STANDARD.encode(&client_data)),
            ("x-roam-assertion", BASE64_STANDARD.encode(&assertion)),
        ]
    }

    #[tokio::test]
    async fn updates_returns_empty_without_discord_calls_when_user_has_no_thread() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let (token, _) = crate::auth::mint_session(&app_context, "aaa-bbb-ccc", None, None, false)
            .await
            .expect("session");
        let headers = [("authorization", format!("Bearer {token}"))];

        let (code, bytes) = send_req(&app, "GET", "/updates/aaa-bbb-ccc", &headers, None).await;
        assert_eq!(code, 200);
        let body: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(body["messages"].as_array().unwrap().len(), 0);
        assert!(body["presence"].is_object());
        assert_eq!(body["has_more"], false);
        assert!(body["oldest_id"].is_null());
        assert_eq!(body["developer_unlocked"], false);

        // With ?after= on a user record that exists without a thread, still no Discord call.
        app_context
            .ensure_user_record(&"aaa-bbb-ccc".to_string(), &UserUpdate::default())
            .await
            .expect("user");
        app_context
            .set_user_developer_unlocked("aaa-bbb-ccc", true, "test", false)
            .await
            .expect("unlock");
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/updates/aaa-bbb-ccc?after=1000",
            &headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let body: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(body["messages"].as_array().unwrap().len(), 0);
        assert_eq!(body["has_more"], false);
        assert_eq!(body["developer_unlocked"], true);
    }

    #[tokio::test]
    async fn automated_logs_are_stored_only_while_collection_is_on() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let (token, _) = crate::auth::mint_session(&app_context, "aaa-bbb-ccc", None, None, false)
            .await
            .expect("session");
        let headers = [("authorization", format!("Bearer {token}"))];
        app_context
            .ensure_user_record(&"aaa-bbb-ccc".to_string(), &UserUpdate::default())
            .await
            .expect("user");

        let now = chrono::Utc::now();
        let payload = serde_json::json!({
            "userId": "aaa-bbb-ccc",
            "installationInfo": { "releaseVersion": "1.70", "osVersion": "26.1" },
            "logs": [
                { "message": "fresh line", "timestamp": now.to_rfc3339(), "level": "Notice",
                  "category": "Backend", "subsystem": null, "source": "file-log" },
                { "message": "stale line",
                  "timestamp": (now - chrono::Duration::days(30)).to_rfc3339(),
                  "level": "Notice", "category": "Backend", "subsystem": null },
            ],
        });

        let (code, bytes) =
            send_req(&app, "POST", "/v3/logs", &headers, Some(payload.clone())).await;
        assert_eq!(code, 200);
        let body: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(body["log_collection_enabled"], false);
        assert_eq!(body["accepted"], 0);

        app_context
            .set_user_log_collection_enabled("aaa-bbb-ccc", true)
            .await
            .expect("enable");
        let (code, bytes) = send_req(&app, "GET", "/updates/aaa-bbb-ccc", &headers, None).await;
        assert_eq!(code, 200);
        let body: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(body["log_collection_enabled"], true);

        let (code, bytes) = send_req(&app, "POST", "/v3/logs", &headers, Some(payload)).await;
        assert_eq!(code, 200);
        let body: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(body["log_collection_enabled"], true);
        assert_eq!(body["accepted"], 1);

        let stored = app_context
            .db_client()
            .search_diagnostic_logs(
                &DiagnosticLogFilter {
                    device_id: Some("aaa-bbb-ccc".to_string()),
                    ..Default::default()
                },
                None,
                10,
            )
            .await
            .expect("search");
        assert_eq!(stored.len(), 1);
        assert!(stored[0].automated);
        assert_eq!(stored[0].message, "fresh line");
        assert_eq!(stored[0].release_version.as_deref(), Some("1.70"));

        let other = serde_json::json!({ "userId": "xxx-yyy-zzz", "logs": [] });
        let (code, _) = send_req(&app, "POST", "/v3/logs", &headers, Some(other)).await;
        assert_eq!(code, 401);
    }

    #[tokio::test]
    async fn scrollback_pagination_and_v3_messages_serve_chronologically_from_cache() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let device_id = "pag-usr-001".to_string();
        let thread_id = 9_999_001_i64;
        let now_ms = crate::auth::now_ms();

        app_context
            .db_client()
            .ensure_user_row(
                &device_id,
                &UserUpdate {
                    thread_id: Some(thread_id),
                    ..Default::default()
                },
                now_ms,
            )
            .await
            .expect("user");
        app_context
            .db_client()
            .mark_user_messages_synced(&device_id, now_ms)
            .await
            .expect("synced");
        app_context
            .db_client()
            .mark_user_history_exhausted(&device_id, true)
            .await
            .expect("exhausted");

        let attachment_json = serde_json::to_string(&vec![crate::discord::MessageAttachment {
            id: 555_001,
            filename: "photo.png".to_string(),
            content_type: Some("image/png".to_string()),
            url: "https://cdn.discordapp.com/attachments/1/2/photo.png".to_string(),
        }])
        .unwrap();

        let cached: Vec<crate::database::CachedMessage> = (1..=5_i64)
            .map(|idx| crate::database::CachedMessage {
                id: 1000 + idx,
                thread_id,
                device_id: device_id.clone(),
                author_id: 42,
                message_type: 0,
                content: format!("msg {idx}"),
                nonce: None,
                ai_message: idx == 2,
                human_support_message: idx == 3,
                is_hidden: false,
                attachments_json: if idx == 5 {
                    attachment_json.clone()
                } else {
                    "[]".to_string()
                },
                created_at_ms: now_ms + idx,
            })
            .collect();
        app_context
            .db_client()
            .upsert_cached_messages(&cached)
            .await
            .expect("seed cache");

        let (token, _) = crate::auth::mint_session(&app_context, &device_id, None, None, false)
            .await
            .expect("session");
        let headers = [("authorization", format!("Bearer {token}"))];

        // Initial page via /v3/messages/{id}?limit=2 (include_attachment_data defaults to false)
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/messages/pag-usr-001?limit=2",
            &headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let page1: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        let ids1: Vec<&str> = page1["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["id"].as_str().unwrap())
            .collect();
        assert_eq!(ids1, vec!["1004", "1005"]);
        assert_eq!(page1["has_more"], true);
        assert_eq!(page1["oldest_id"], "1004");
        // Attachment metadata present, bytes empty (not downloaded from Discord CDN)
        let att = &page1["messages"][1]["attachments"][0];
        assert_eq!(att["filename"], "photo.png");
        assert_eq!(att["data"], "");

        // Next older page via /updates/{id}?before=1004&limit=2&include_attachment_data=false
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/updates/pag-usr-001?before=1004&limit=2&include_attachment_data=false",
            &headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let page2: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        let ids2: Vec<&str> = page2["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["id"].as_str().unwrap())
            .collect();
        assert_eq!(ids2, vec!["1002", "1003"]);
        assert_eq!(page2["has_more"], true);
        assert_eq!(page2["oldest_id"], "1002");
        assert_eq!(page2["messages"][0]["ai_message"], true);
        assert_eq!(page2["messages"][1]["human_support_message"], true);

        // Final older page reaches start of exhausted history
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/messages/pag-usr-001?before=1002&limit=2",
            &headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let page3: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        let ids3: Vec<&str> = page3["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["id"].as_str().unwrap())
            .collect();
        assert_eq!(ids3, vec!["1001"]);
        assert_eq!(page3["has_more"], false);
        assert_eq!(page3["oldest_id"], "1001");

        // Forward poll via ?after=1003
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/messages/pag-usr-001?after=1003",
            &headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let fwd: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        let ids_fwd: Vec<&str> = fwd["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["id"].as_str().unwrap())
            .collect();
        assert_eq!(ids_fwd, vec!["1004", "1005"]);
        assert_eq!(fwd["has_more"], true);
    }

    #[tokio::test]
    async fn new_apns_updates_db_without_creating_discord_thread() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let (token, session_id) = attested_session(&app_context).await;
        let headers = signed_post_headers(&token, &session_id, "/new-apns", 1);

        let (code, bytes) = send_req(
            &app,
            "POST",
            "/new-apns",
            &headers,
            Some(serde_json::json!({
                "userId": "aaa-bbb-ccc",
                "apnsToken": "deadbeef0123456789",
                "installationInfo": {
                    "releaseVersion": "2.1.0",
                    "buildVersion": "20261208.1",
                    "osPlatform": "iOS",
                    "osVersion": "26.1",
                    "userLocale": "en_US"
                }
            })),
        )
        .await;
        assert_eq!(code, 200);
        assert_eq!(String::from_utf8_lossy(&bytes), "OK");

        let user = app_context
            .db_client()
            .get_user_with_id(&"aaa-bbb-ccc".to_string())
            .await
            .expect("db")
            .expect("user exists");
        assert_eq!(user.apns_token.as_deref(), Some("deadbeef0123456789"));
        assert_eq!(user.thread_id, None);
        assert_eq!(user.release_version.as_deref(), Some("2.1.0"));
    }

    #[tokio::test]
    async fn analytics_events_endpoint_records_events_and_activity() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let (token, _) = crate::auth::mint_session(&app_context, "evt-usr-001", None, None, false)
            .await
            .expect("session");
        let app_headers = [("authorization", format!("Bearer {token}"))];
        let crash_headers = [("x-api-key", CRASH_KEY.to_string())];

        let (code, _) = send_req(
            &app,
            "POST",
            "/v3/analytics/events",
            &app_headers,
            Some(serde_json::json!({
                "userId": "evt-usr-001",
                "installationInfo": {
                    "releaseVersion": "2.2.0",
                    "buildVersion": "20261208.2",
                    "osPlatform": "macOS",
                    "osVersion": "15.2",
                    "userLocale": "en_US"
                },
                "events": [
                    { "name": "remote.button_press", "properties": { "key": "home" } },
                    { "name": "remote.button_press", "properties": { "key": "back" } },
                    { "name": "   " }
                ]
            })),
        )
        .await;
        assert_eq!(code, 204);

        let user = app_context
            .db_client()
            .get_user_with_id(&"evt-usr-001".to_string())
            .await
            .expect("db")
            .expect("user");
        assert_eq!(user.release_version.as_deref(), Some("2.2.0"));
        assert_eq!(user.os_platform.as_deref(), Some("macOS"));

        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/analytics/events?device_id=evt-usr-001",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let summary: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(summary["summary"][0]["event_name"], "remote.button_press");
        assert_eq!(summary["summary"][0]["count"], 2);

        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/analytics/events?device_id=evt-usr-001&raw=true",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let raw: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(raw["events"].as_array().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn audio_sessions_are_reported_per_version() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let (token, _) = crate::auth::mint_session(&app_context, "aud-usr-001", None, None, false)
            .await
            .expect("session");
        // The upload comes from 1.73, after an update; the session played on 1.72.
        let (code, _) = send_req(
            &app,
            "POST",
            "/v3/analytics/events",
            &[("authorization", format!("Bearer {token}"))],
            Some(serde_json::json!({
                "userId": "aud-usr-001",
                "installationInfo": {
                    "releaseVersion": "1.73", "buildVersion": "1", "osPlatform": "iOS",
                    "osVersion": "27.2", "userLocale": "en"
                },
                "events": [{ "name": "audio_session", "properties": {
                    "session": "s1", "app_version": "1.72", "transport": "mobile-sas",
                    "outcome": "stopped", "first_audio_ms": "700", "duration_ms": "60000",
                    "listened_ms": "59000", "windows": "12", "choppy_windows": "0"
                }}]
            })),
        )
        .await;
        assert_eq!(code, 204);

        let get = async |path: &str, key: &str| {
            send_req(&app, "GET", path, &[("x-api-key", key.to_string())], None).await
        };
        let path = "/v3/admin/analytics/audio?os_platform=iOS";
        let (code, bytes) = get(path, CRASH_KEY).await;
        assert_eq!(code, 200);
        let report: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(report.as_array().unwrap().len(), 1);
        assert_eq!(report[0]["release_version"], "1.72");
        assert_eq!(report[0]["healthy"], 1);

        let (_, bytes) = get("/v3/admin/analytics/audio?os_platform=macOS", CRASH_KEY).await;
        assert_eq!(bytes, b"[]"[..]);
        assert_eq!(get(path, "wrong").await.0, 401);
    }

    #[tokio::test]
    async fn diagnostics_and_symbolication_store_locally_without_discord() {
        let (app, app_context, _dir) = test_app_with_context().await;
        assert!(!app_context.discord_post_crashes());

        let (token, session_id) = attested_session(&app_context).await;
        let upload_headers = signed_post_headers(&token, &session_id, "/v2/upload-diagnostics", 1);
        let crash_headers = [("x-api-key", CRASH_KEY.to_string())];

        let (code, _) = send_req(
            &app,
            "POST",
            "/v2/upload-diagnostics",
            &upload_headers,
            Some(serde_json::json!({
                "userId": "aaa-bbb-ccc",
                "metricsPayloads": ["{\"timeStampBegin\":\"2026-12-08 00:00:00 +0000\"}"],
                "installationInfo": {
                    "userId": "aaa-bbb-ccc",
                    "releaseVersion": "2.3.0",
                    "buildVersion": "20261208.3",
                    "osPlatform": "iOS",
                    "osVersion": "26.2",
                    "userLocale": "en_US"
                },
                "diagnostics": {
                    "installationInfo": {
                        "userId": "aaa-bbb-ccc",
                        "releaseVersion": "2.3.0",
                        "buildVersion": "20261208.3",
                        "osPlatform": "iOS",
                        "osVersion": "26.2",
                        "userLocale": "en_US"
                    },
                    "userDefaults": {},
                    "spaceOnDevice": 1000000,
                    "devices": [],
                    "appLinks": [],
                    "interfaces": [],
                    "logs": [
                        {
                            "message": "ECP websocket handshake failed with timeout 504",
                            "timestamp": "2026-12-08T01:02:03Z",
                            "level": "error",
                            "category": "network",
                            "subsystem": "com.msdrigg.roam",
                            "source": "previous-run"
                        }
                    ],
                    "debugErrors": ["ecp-timeout"],
                    "language": {
                        "deviceLanguageCode": "en",
                        "translatedLanguageCode": "en"
                    }
                }
            })),
        )
        .await;
        assert_eq!(code, 200);

        // User was created without a Discord thread.
        let user = app_context
            .db_client()
            .get_user_with_id(&"aaa-bbb-ccc".to_string())
            .await
            .expect("db")
            .expect("user");
        assert_eq!(user.thread_id, None);

        // Verify diagnostics list + detail + raw JSON stream.
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/diagnostics?device_id=aaa-bbb-ccc",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let diag_list: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(diag_list["uploads"].as_array().unwrap().len(), 1);
        let upload_id = diag_list["uploads"][0]["id"].as_str().unwrap().to_string();

        let (code, bytes) = send_req(
            &app,
            "GET",
            &format!("/v3/admin/diagnostics/{upload_id}"),
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let diag_meta: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(diag_meta["log_count"], 1);
        assert_eq!(diag_meta["debug_error_count"], 1);

        let (code, bytes) = send_req(
            &app,
            "GET",
            &format!("/v3/admin/diagnostics/{upload_id}?raw=true"),
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let diag_raw: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(diag_raw["debugErrors"][0], "ecp-timeout");

        // Verify FTS5 log search finds the indexed log.
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/logs?q=handshake+timeout&device_id=aaa-bbb-ccc",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let logs_resp: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(logs_resp["logs"].as_array().unwrap().len(), 1);
        assert_eq!(logs_resp["logs"][0]["category"], "network");

        // Lease the pending symbolication and verify threadId serializes as "0".
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v2/symbolicate/lease?n=5",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let leased: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(leased["payloads"].as_array().unwrap().len(), 1);
        assert_eq!(leased["payloads"][0]["threadId"], "0");
        let report_id = leased["payloads"][0]["id"].as_str().unwrap().to_string();

        // Submit symbolication result; stored locally with zero Discord calls.
        let symbolicated_text = "Roam MetricKit Crash Diagnostics
================================

Payload window: 2026-12-08 01:00:00 -> 2026-12-08 02:00:00
Install: user_id=aaa-bbb-ccc build=20261208.3 release=2.3.0 platform=iOS os=26.2 locale=en_US
Diagnostics: logs=1 debug_errors=1 devices=0

Crash 1 (version 1.0.0)
Diagnosis: EXC_CRASH (10) / code 0 / SIGKILL (9)
Metadata:
  appBuildVersion: 20261208.3
  appVersion: 2.3.0
  deviceType: iPhone17,5
  exceptionType: 10
  osVersion: iPhone OS 26.2 (23G90)
  signal: 9
  terminationReason: Namespace SPRINGBOARD, Code 0x8badf00d
Threads (frame 0 is innermost):
Thread 0 (attributed - this is the thread that crashed):
  0   libsystem_kernel.dylib       +0x11e0      pread samples=1
";

        let (code, _) = send_req(
            &app,
            "POST",
            "/v2/symbolicate/result",
            &crash_headers,
            Some(serde_json::json!({
                "id": report_id,
                "symbolicatedText": symbolicated_text
            })),
        )
        .await;
        assert_eq!(code, 200);

        // Verify crash reports list + streaming the local symbolicated.txt file.
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/crashes/reports?device_id=aaa-bbb-ccc&termination_code=0x8badf00d",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let reports_resp: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(reports_resp["reports"].as_array().unwrap().len(), 1);
        assert_eq!(reports_resp["reports"][0]["id"], report_id);
        assert_eq!(reports_resp["reports"][0]["has_crashes"], true);

        let (code, bytes) = send_req(
            &app,
            "GET",
            &format!("/v3/admin/crashes/reports/{report_id}"),
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        assert_eq!(String::from_utf8_lossy(&bytes), symbolicated_text);

        // Verify crash review works by device_id (no Discord thread!).
        let (code, bytes) =
            send_req(&app, "GET", "/v2/crashes/aaa-bbb-ccc", &crash_headers, None).await;
        assert_eq!(code, 200);
        let review: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(review["device_id"], "aaa-bbb-ccc");
        assert!(review["thread_id"].is_null());
        assert!(review["reviewed_at_ms"].is_null());

        let (code, bytes) = send_req(
            &app,
            "POST",
            "/v2/crashes/aaa-bbb-ccc/review",
            &crash_headers,
            Some(serde_json::json!({
                "reviewed_by": "triage-agent",
                "note": "Investigated locally"
            })),
        )
        .await;
        assert_eq!(code, 200);
        let reviewed: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(reviewed["reviewed_by"], "triage-agent");
        assert_eq!(reviewed["review_note"], "Investigated locally");

        // Verify crash signature summary includes the recorded crash.
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/crashes/summary?app_version=2.3.0",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let summary: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(summary.as_array().unwrap().len(), 1);
        assert_eq!(summary[0]["crash_count"], 1);
        assert_eq!(summary[0]["termination_code"], "0x8badf00d");
    }

    #[tokio::test]
    async fn admin_endpoints_and_auth_isolation_work_end_to_end() {
        let (app, app_context, _dir) = test_app_with_context().await;
        let crash_headers = [("x-api-key", CRASH_KEY.to_string())];

        // Seed two users with activity and version metadata.
        let now_ms = crate::auth::now_ms();
        let day = crate::activity::utc_day_string(now_ms);
        let info = DeviceInfo {
            user_id: Some("adm-usr-001".to_string()),
            release_version: Some("2.4.0".to_string()),
            build_version: Some("20261208.4".to_string()),
            os_platform: Some("iOS".to_string()),
            os_version: Some("26.3".to_string()),
            user_locale: Some("en_US".to_string()),
        };
        app_context
            .db_client()
            .upsert_user_activity("adm-usr-001", Some(&info), &day, now_ms, now_ms, 3)
            .await
            .expect("activity");

        // Auth isolation: app bearer token cannot access /v3/admin/* or another user's /v3/messages.
        let (token, _) = crate::auth::mint_session(&app_context, "adm-usr-001", None, None, false)
            .await
            .expect("session");
        let app_headers = [("authorization", format!("Bearer {token}"))];

        for path in [
            "/v3/admin/users",
            "/v3/admin/users/adm-usr-001",
            "/v3/admin/versions",
            "/v3/admin/analytics/overview",
            "/v3/admin/analytics/dau",
            "/v3/admin/analytics/retention",
            "/v3/admin/analytics/events",
            "/v3/admin/crashes/reports",
            "/v3/admin/crashes/summary",
            "/v3/admin/diagnostics",
            "/v3/admin/logs",
        ] {
            let (code, _) = send_req(&app, "GET", path, &app_headers, None).await;
            assert_eq!(code, 401, "{path} must reject app bearer token");
        }
        let (code, _) = send_req(
            &app,
            "GET",
            "/v3/messages/other-user-999",
            &app_headers,
            None,
        )
        .await;
        assert_eq!(code, 401, "cross-user /v3/messages must be rejected");

        // Admin user listing & detail.
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/users?release_version=2.4.0&os_platform=iOS",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let list: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(list["users"].as_array().unwrap().len(), 1);
        assert_eq!(list["users"][0]["device_id"], "adm-usr-001");

        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/users/adm-usr-001",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let detail: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(detail["user"]["device_id"], "adm-usr-001");
        assert_eq!(detail["version_history"].as_array().unwrap().len(), 1);
        assert_eq!(detail["recent_activity"].as_array().unwrap().len(), 1);
        assert_eq!(detail["message_count"], 0);
        assert_eq!(detail["crashes_30d"], 0);

        // Toggle AI disabled and developer unlock (post_to_thread: false).
        let (code, _) = send_req(
            &app,
            "POST",
            "/v3/admin/users/adm-usr-001/ai",
            &crash_headers,
            Some(serde_json::json!({ "ai_disabled": true })),
        )
        .await;
        assert_eq!(code, 200);
        let updated = app_context
            .db_client()
            .get_user_with_id(&"adm-usr-001".to_string())
            .await
            .expect("db")
            .expect("user");
        assert!(updated.ai_disabled);

        let (code, bytes) = send_req(
            &app,
            "POST",
            "/v3/admin/users/adm-usr-001/unlock",
            &crash_headers,
            Some(serde_json::json!({
                "unlocked": true,
                "post_to_thread": false,
                "actor": "admin-test"
            })),
        )
        .await;
        assert_eq!(code, 200);
        let unlocked: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(unlocked["developer_unlocked"], true);
        assert_eq!(unlocked["unlocked_by"], "admin-test");

        // Versions, overview, DAU, retention.
        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/versions?days=7&os_platform=iOS",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let versions: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(versions[0]["release_version"], "2.4.0");
        assert_eq!(versions[0]["user_count"], 1);

        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/analytics/overview?days=30",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let overview: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert!(overview["total_users"].as_i64().unwrap() >= 1);
        assert_eq!(overview["new_users_today"], 1);
        assert_eq!(overview["developer_unlocked_users"], 1);
        assert_eq!(overview["dau"], 1);

        let (code, bytes) = send_req(
            &app,
            "GET",
            &format!("/v3/admin/analytics/dau?since={day}&os_platform=iOS"),
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let dau: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(dau[0]["day"], day);
        assert_eq!(dau[0]["active_users"], 1);

        let (code, bytes) = send_req(
            &app,
            "GET",
            "/v3/admin/analytics/retention?days=30",
            &crash_headers,
            None,
        )
        .await;
        assert_eq!(code, 200);
        let retention: serde_json::Value = serde_json::from_slice(&bytes).expect("json");
        assert_eq!(retention[0]["cohort_day"], day);
        assert_eq!(retention[0]["cohort_size"], 1);
    }

    /// Records every request a `DiscordClient` makes and answers thread and
    /// message creation the way Discord does.
    async fn fake_discord() -> (
        String,
        std::sync::Arc<std::sync::Mutex<Vec<(String, serde_json::Value)>>>,
    ) {
        use axum::{extract::OriginalUri, routing::any};
        let requests = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let recorded = requests.clone();
        let router =
            Router::new().fallback(any(move |uri: OriginalUri, body: axum::body::Bytes| {
                let recorded = recorded.clone();
                async move {
                    let path = uri.0.path().to_string();
                    let body: serde_json::Value =
                        serde_json::from_slice(&body).unwrap_or(serde_json::Value::Null);
                    let mut requests = recorded.lock().unwrap();
                    requests.push((path.clone(), body.clone()));
                    if path.ends_with("/threads") {
                        return axum::Json(serde_json::json!({ "id": "777000" }));
                    }
                    axum::Json(serde_json::json!({
                        "id": (900_000 + requests.len()).to_string(),
                        "content": body["content"],
                        "nonce": body["nonce"],
                        "author": { "id": "1" },
                        "type": 0,
                        "attachments": [],
                    }))
                }
            }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        tokio::spawn(async move { axum::serve(listener, router).await });
        (format!("http://{addr}"), requests)
    }

    #[tokio::test]
    async fn first_message_in_new_thread_posts_device_info_once() {
        let (_, mut app_context, _dir) = test_app_with_context().await;
        let (discord_url, requests) = fake_discord().await;
        app_context.discord_client = crate::discord::DiscordClient::new("token".to_string(), 1, 2)
            .with_base_url(&discord_url);
        let app = build_app(app_context.clone());
        let (token, session_id) = attested_session(&app_context).await;
        let body = |content: &str| {
            serde_json::json!({
                "userId": "aaa-bbb-ccc",
                "content": content,
                "installationInfo": {
                    "userId": "aaa-bbb-ccc",
                    "releaseVersion": "1.69",
                    "buildVersion": "1.69.123",
                    "osPlatform": "iOS",
                    "osVersion": "26.1",
                    "userLocale": "en_US"
                }
            })
        };

        let headers = signed_post_headers(&token, &session_id, "/v2/new-message", 1);
        let (code, _) = send_req(
            &app,
            "POST",
            "/v2/new-message",
            &headers,
            Some(body("hello")),
        )
        .await;
        assert_eq!(code, 200);
        {
            let requests = requests.lock().unwrap();
            let paths: Vec<&str> = requests.iter().map(|(p, _)| p.as_str()).collect();
            assert_eq!(
                paths,
                vec![
                    "/channels/1/threads",
                    "/channels/777000/messages",
                    "/channels/777000/messages",
                ]
            );
            assert_eq!(
                requests[1].1["content"],
                ":ninja:\n\n### Device info\n\n- **User ID**: aaa-bbb-ccc\n- **Build version**: 1.69.123\n- **Release version**: 1.69\n- **OS platform**: iOS\n- **OS version**: 26.1\n- **User Locale**: en_US\n- **APNS Token**: --"
            );
            assert_eq!(requests[2].1["content"], "hello");
        }

        let headers = signed_post_headers(&token, &session_id, "/v2/new-message", 2);
        let (code, _) = send_req(
            &app,
            "POST",
            "/v2/new-message",
            &headers,
            Some(body("again")),
        )
        .await;
        assert_eq!(code, 200);
        let requests = requests.lock().unwrap();
        assert_eq!(requests.len(), 4);
        assert_eq!(requests[3].0, "/channels/777000/messages");
        assert_eq!(requests[3].1["content"], "again");
    }
}
