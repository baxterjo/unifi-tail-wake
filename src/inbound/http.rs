use std::time::Duration;

use axum::{
    Json, Router,
    body::to_bytes,
    extract::{Request, State},
    http::{HeaderMap, HeaderName, HeaderValue, StatusCode, header},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use serde::Serialize;

use crate::domain::{
    models::{Caller, WakeError, valid_alias},
    ports::WakeService,
};

/// Exposes liveness and wake routes backed by `service`.
pub fn router<S: WakeService>(service: S) -> Router {
    Router::new()
        .route("/healthz", get(|| async { StatusCode::NO_CONTENT }))
        .route("/v1/wake/{alias}", post(wake::<S>))
        .with_state(service)
}

/// Returns the `key` value from `headers` only if exactly one is present.
fn only_header<'a>(headers: &'a HeaderMap, key: &'static str) -> Option<&'a HeaderValue> {
    let all = headers.get_all(HeaderName::from_static(key));
    let mut values = all.iter();
    let first = values.next()?;
    values.next().is_none().then_some(first)
}

#[derive(Serialize)]
struct Sent<'a> {
    status: &'static str,
    alias: &'a str,
}

/// Validates `request`, delegates to `service`, and maps its outcome to HTTP.
async fn wake<S: WakeService>(State(service): State<S>, request: Request) -> Response {
    // Reject malformed requests before invoking the wake service.
    let (parts, body) = request.into_parts();
    let alias = parts
        .uri
        .path()
        .strip_prefix("/v1/wake/")
        .unwrap_or_default();
    if !valid_alias(alias)
        || parts.uri.query().is_some()
        || only_header(&parts.headers, "x-wake").is_none_or(|value| value != "1")
        || !matches!(
            tokio::time::timeout(Duration::from_secs(2), to_bytes(body, 0)).await,
            Ok(Ok(_))
        )
    {
        return (StatusCode::BAD_REQUEST, "invalid wake request").into_response();
    }
    // Interpret only the identity header injected by Serve.
    let login =
        only_header(&parts.headers, "tailscale-user-login").and_then(|header| header.to_str().ok());
    let caller = login.map_or(Caller::Unidentified, Caller::User);
    match service.wake(alias, caller) {
        Ok(()) => {
            tracing::info!(alias, outcome = "sent");
            Json(Sent {
                status: "sent",
                alias,
            })
            .into_response()
        }
        Err(error) => {
            tracing::info!(alias, outcome = "rejected", reason = %error);
            if let WakeError::Delivery(cause) = &error {
                tracing::warn!(alias, error = %cause, "LAN send failed");
            }
            WakeRejection(error).into_response()
        }
    }
}

struct WakeRejection(WakeError);

impl IntoResponse for WakeRejection {
    /// Maps a wake rejection to an empty HTTP response and optional retry delay.
    fn into_response(self) -> Response {
        match self.0 {
            WakeError::UnknownHost => StatusCode::NOT_FOUND.into_response(),
            WakeError::Forbidden => StatusCode::FORBIDDEN.into_response(),
            WakeError::Limited(delay) => {
                let seconds = delay.as_secs() + u64::from(delay.subsec_nanos() != 0);
                (
                    StatusCode::TOO_MANY_REQUESTS,
                    [(header::RETRY_AFTER, seconds.to_string())],
                )
                    .into_response()
            }
            WakeError::Delivery(_) => StatusCode::SERVICE_UNAVAILABLE.into_response(),
        }
    }
}
