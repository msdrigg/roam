//! Home-screen tiles for Apple's built-in tvOS apps. They have no App Store
//! listing to borrow artwork from, so the app asks here before falling back to
//! a generated placeholder. Each PNG is a 400x240 tile, embedded at build time.

use axum::{
    extract::Path,
    http::{StatusCode, header},
    response::{IntoResponse, Response},
};

const MAX_BUNDLE_ID_LEN: usize = 155;

/// Keep in step with `backend/assets/appletv-icons/`; a test compares the two.
static ICONS: &[(&str, &[u8])] = &[
    (
        "com.apple.Arcade",
        include_bytes!("../assets/appletv-icons/com.apple.Arcade.png"),
    ),
    (
        "com.apple.Fitness",
        include_bytes!("../assets/appletv-icons/com.apple.Fitness.png"),
    ),
    (
        "com.apple.Sing",
        include_bytes!("../assets/appletv-icons/com.apple.Sing.png"),
    ),
    (
        "com.apple.TVAppStore",
        include_bytes!("../assets/appletv-icons/com.apple.TVAppStore.png"),
    ),
    (
        "com.apple.TVHomeSharing",
        include_bytes!("../assets/appletv-icons/com.apple.TVHomeSharing.png"),
    ),
    (
        "com.apple.TVMusic",
        include_bytes!("../assets/appletv-icons/com.apple.TVMusic.png"),
    ),
    (
        "com.apple.TVPhotos",
        include_bytes!("../assets/appletv-icons/com.apple.TVPhotos.png"),
    ),
    (
        "com.apple.TVSearch",
        include_bytes!("../assets/appletv-icons/com.apple.TVSearch.png"),
    ),
    (
        "com.apple.TVSettings",
        include_bytes!("../assets/appletv-icons/com.apple.TVSettings.png"),
    ),
    (
        "com.apple.TVWatchList",
        include_bytes!("../assets/appletv-icons/com.apple.TVWatchList.png"),
    ),
    (
        "com.apple.facetime",
        include_bytes!("../assets/appletv-icons/com.apple.facetime.png"),
    ),
    (
        "com.apple.podcasts",
        include_bytes!("../assets/appletv-icons/com.apple.podcasts.png"),
    ),
];

fn is_valid_bundle_id(bundle_id: &str) -> bool {
    !bundle_id.is_empty()
        && bundle_id.len() <= MAX_BUNDLE_ID_LEN
        && bundle_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
}

pub fn icon_png(bundle_id: &str) -> Option<&'static [u8]> {
    if !is_valid_bundle_id(bundle_id) {
        return None;
    }
    ICONS
        .iter()
        .find(|(id, _)| *id == bundle_id)
        .map(|(_, png)| *png)
}

pub async fn get_appletv_icon(Path(bundle_id): Path<String>) -> Response {
    if !is_valid_bundle_id(&bundle_id) {
        return StatusCode::BAD_REQUEST.into_response();
    }
    match icon_png(&bundle_id) {
        Some(png) => (
            [
                (header::CONTENT_TYPE, "image/png"),
                (header::CACHE_CONTROL, "public, max-age=604800"),
            ],
            png,
        )
            .into_response(),
        None => StatusCode::NOT_FOUND.into_response(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{Router, body::Body, http::Request, routing::get};
    use tower::ServiceExt;

    fn app() -> Router {
        Router::new().route("/v3/appletv-icons/{bundle_id}", get(get_appletv_icon))
    }

    async fn fetch(path: &str) -> Response {
        let request = Request::builder().uri(path).body(Body::empty()).unwrap();
        app().oneshot(request).await.unwrap()
    }

    #[test]
    fn the_table_matches_the_asset_directory() {
        let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/assets/appletv-icons");
        let mut on_disk: Vec<String> = std::fs::read_dir(dir)
            .unwrap()
            .filter_map(|entry| {
                let name = entry.unwrap().file_name().into_string().unwrap();
                name.strip_suffix(".png").map(str::to_owned)
            })
            .collect();
        on_disk.sort();
        let mut table: Vec<String> = ICONS.iter().map(|(id, _)| id.to_string()).collect();
        table.sort();
        assert_eq!(on_disk, table);
        for (id, png) in ICONS {
            assert!(is_valid_bundle_id(id), "{id}");
            assert_eq!(&png[..8], b"\x89PNG\r\n\x1a\n", "{id} is not a PNG");
            assert_eq!(
                &png[16..24],
                &[0, 0, 1, 144, 0, 0, 0, 240],
                "{id} is not 400x240"
            );
        }
    }

    #[tokio::test]
    async fn a_known_bundle_id_serves_its_png() {
        let response = fetch("/v3/appletv-icons/com.apple.TVSettings").await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()[header::CONTENT_TYPE], "image/png");
        assert_eq!(
            response.headers()[header::CACHE_CONTROL],
            "public, max-age=604800"
        );
        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        assert_eq!(&body[..], icon_png("com.apple.TVSettings").unwrap());
    }

    #[tokio::test]
    async fn an_unknown_bundle_id_is_not_found() {
        let response = fetch("/v3/appletv-icons/com.example.nothing").await;
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn malformed_and_traversal_ids_are_refused() {
        let long = format!("/v3/appletv-icons/{}", "a".repeat(MAX_BUNDLE_ID_LEN + 1));
        for path in [
            "/v3/appletv-icons/..%2F..%2FCargo.toml",
            "/v3/appletv-icons/..",
            "/v3/appletv-icons/com.apple.TVSettings%00",
            "/v3/appletv-icons/com.apple.TVSettings.png%2F",
            "/v3/appletv-icons/com%20apple",
            "/v3/appletv-icons/com_apple_tv",
            long.as_str(),
        ] {
            let status = fetch(path).await.status();
            assert!(
                status == StatusCode::BAD_REQUEST || status == StatusCode::NOT_FOUND,
                "{path} gave {status}"
            );
        }
        assert_eq!(
            fetch("/v3/appletv-icons/..%2F..%2FCargo.toml")
                .await
                .status(),
            StatusCode::BAD_REQUEST
        );
        assert!(icon_png("../com.apple.TVSettings").is_none());
        assert!(icon_png("").is_none());
    }
}
