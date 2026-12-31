//! Runs the real Nyaa extension against a mock feed and checks it returns what
//! the built-in indexer returns. Needs the module built first:
//!
//!     (cd extensions/nyaa && cargo build --release --target wasm32-unknown-unknown)
//!     cargo test -p kitsune-core --test wasm_extension -- --ignored

use kitsune_core::indexer::{Indexer, NyaaIndexer, WasmIndexer};
use kitsune_ext_api::{Manifest, API_VERSION};
use wiremock::{matchers::method, matchers::query_param, Mock, MockServer, ResponseTemplate};

const FEED: &str = r#"<?xml version="1.0"?>
<rss xmlns:nyaa="https://nyaa.si/xmlns/nyaa"><channel><title>Nyaa</title>
<item>
  <title>[Group] Show - 05 [1080p] &amp; extras</title>
  <link>https://nyaa.si/download/1.torrent</link>
  <pubDate>Tue, 13 Oct 2026 20:13:27 -0000</pubDate>
  <nyaa:seeders>42</nyaa:seeders>
  <nyaa:leechers>3</nyaa:leechers>
  <nyaa:infoHash>CAB507494D02EBB1178B38F2E9D7BE299C86B862</nyaa:infoHash>
  <nyaa:size>1.4 GiB</nyaa:size>
  <nyaa:trusted>Yes</nyaa:trusted>
</item>
<item><title>No hash</title></item>
</channel></rss>"#;

#[tokio::test]
#[ignore = "needs the extension built for wasm32"]
async fn nyaa_extension_matches_the_built_in_indexer() {
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../extensions/nyaa/target/wasm32-unknown-unknown/release/kitsune_ext_nyaa.wasm"
    );
    let wasm = std::fs::read(path).expect("build the extension first");

    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(200).set_body_string(FEED))
        .mount(&server)
        .await;

    let extension = WasmIndexer::for_testing(
        Manifest {
            id: "nyaa".into(),
            name: "Nyaa".into(),
            version: "1.0.0".into(),
            api_version: API_VERSION,
            allowed_hosts: vec!["127.0.0.1".into(), "nyaa.si".into()],
            config: [("endpoint".to_string(), server.uri())].into(),
        },
        wasm,
    )
    .expect("load");

    let from_wasm = extension.search("Show 05").await.expect("extension search");
    let built_in = NyaaIndexer::with_endpoint(server.uri())
        .search("Show 05")
        .await
        .expect("built-in search");

    assert_eq!(from_wasm.len(), 1);
    assert_eq!(from_wasm, built_in);
}

/// Load a built extension, pointed at `server`.
fn extension(id: &str, host: &str, server: &MockServer) -> WasmIndexer {
    let path = format!(
        "{}/../../extensions/{id}/target/wasm32-unknown-unknown/release/kitsune_ext_{id}.wasm",
        env!("CARGO_MANIFEST_DIR")
    );
    WasmIndexer::for_testing(
        Manifest {
            id: id.into(),
            name: id.into(),
            version: "1.0.0".into(),
            api_version: API_VERSION,
            allowed_hosts: vec!["127.0.0.1".into(), host.into()],
            config: [("endpoint".to_string(), server.uri())].into(),
        },
        std::fs::read(path).expect("build the extension first"),
    )
    .expect("load")
}

/// Answer `param=value` with `body`, and everything else with `empty`.
async fn site(param: &str, value: &str, body: &str, empty: &str) -> MockServer {
    let server = MockServer::start().await;
    Mock::given(query_param(param, value))
        .respond_with(ResponseTemplate::new(200).set_body_string(body))
        .with_priority(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(200).set_body_string(empty))
        .mount(&server)
        .await;
    server
}

// The fixtures follow each site's documented response. They are not captures.
#[tokio::test]
#[ignore = "needs the extension built for wasm32"]
async fn nekobt_maps_its_json_and_retries_without_the_episode() {
    let body = r#"{"error":false,"data":{"results":[
        {"title":"[G] Show - 05 [1080p]","magnet":"magnet:?xt=urn:btih:CAB507494D02EBB1178B38F2E9D7BE299C86B862&tr=udp%3A%2F%2Ft.test%3A80%2Fa",
         "filesize":"1500000000","seeders":"42","leechers":"3","uploaded_at":"1790000000000"},
        {"title":"[G] Gone - 05","magnet":"magnet:?xt=urn:btih:1111111111111111111111111111111111111111","deleted":true}
    ],"more":false}}"#;
    let server = site(
        "query",
        "Show",
        body,
        r#"{"error":false,"data":{"results":[]}}"#,
    )
    .await;

    let found = extension("nekobt", "nekobt.to", &server)
        .search("Show S01E05")
        .await
        .expect("search");

    assert_eq!(found.len(), 1);
    let release = &found[0];
    assert_eq!(release.indexer, "nekobt");
    assert_eq!(
        release.magnet_uri,
        "magnet:?xt=urn:btih:cab507494d02ebb1178b38f2e9d7be299c86b862&tr=udp://t.test:80/a"
    );
    assert_eq!(release.size_bytes, Some(1_500_000_000));
    assert_eq!(release.seeders, Some(42));
    assert_eq!(release.published_at, Some(1_790_000_000));
}

#[tokio::test]
#[ignore = "needs the extension built for wasm32"]
async fn subsplease_lists_each_resolution_and_reads_base32_hashes() {
    let body = r#"{"Show - 05":{"show":"Show","episode":"05",
        "release_date":"Fri, 06 Jan 2023 14:25:53 +0000",
        "downloads":[
          {"res":"720","magnet":"magnet:?xt=urn:btih:MFRGGZDFMZTWQ2LKNNWG23TPOBYXE43U&dn=%5BSubsPlease%5D%20Show%20-%2005%20%28720p%29.mkv&xl=700"},
          {"res":"1080","magnet":"magnet:?xt=urn:btih:ZK2QOSKNALV3CF4LHDZOTV567AUZZBXB&dn=%5BSubsPlease%5D%20Show%20-%2005%20%281080p%29.mkv&xl=1400"}
        ]}}"#;
    let server = site("s", "Show 05", body, "[]").await;
    let extension = extension("subsplease", "subsplease.org", &server);

    let found = extension.search("Show 05").await.expect("search");

    assert_eq!(found.len(), 2);
    assert_eq!(found[0].title, "[SubsPlease] Show - 05 (720p).mkv");
    assert_eq!(
        found[0].info_hash.as_deref(),
        Some("6162636465666768696a6b6c6d6e6f7071727374")
    );
    assert_eq!(found[1].size_bytes, Some(1400));
    assert_eq!(found[1].seeders, None);
    assert_eq!(found[1].published_at, Some(1_673_015_153));
    // Nothing matches, with or without the episode.
    assert!(extension
        .search("Other 05")
        .await
        .expect("empty")
        .is_empty());
}
