//! Runs the real Nyaa extension against a mock feed and checks it returns what
//! the built-in indexer returns. Needs the module built first:
//!
//!     (cd extensions/nyaa && cargo build --release --target wasm32-unknown-unknown)
//!     cargo test -p kitsune-core --test wasm_extension -- --ignored

use kitsune_core::indexer::{Indexer, NyaaIndexer, WasmIndexer};
use kitsune_ext_api::{Manifest, API_VERSION};
use wiremock::{matchers::method, Mock, MockServer, ResponseTemplate};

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
