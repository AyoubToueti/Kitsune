//! Proves the DLNA-aware LAN stream server: exact bytes, HEAD, Range and the
//! headers renderers use to decide whether a URL is directly playable.
//!
//! Binds loopback sockets, so it is ignored like the other bridge tests:
//!
//! ```text
//! cargo test --test dlna_stream -- --ignored --nocapture
//! ```

use std::net::SocketAddr;

use anyhow::{ensure, Context, Result};
use kitsune_core::torrent::{api_for, stream_url_for, EngineConfig, HttpBridge, TorrentEngine};

const SOURCE_BYTES: usize = 4 * 1024 * 1024;
const PIECE_LEN: u32 = 256 * 1024;
const TITLE: &str = "Show - 01 [1080p].mkv";
const DLNA_FEATURES: &str =
    "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000";

fn source_bytes() -> Vec<u8> {
    (0..SOURCE_BYTES)
        .map(|i| (i.wrapping_mul(31) ^ (i >> 8)) as u8)
        .collect()
}

async fn wait_until_seeded(handle: &librqbit::ManagedTorrent) -> Result<()> {
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(30);
    while !handle.stats().finished {
        ensure!(
            tokio::time::Instant::now() < deadline,
            "seeder never finished checking its file"
        );
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
    Ok(())
}

async fn wait_for_metadata(engine: &TorrentEngine, id: usize) -> Result<()> {
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(30);
    while engine.torrent_files(id).is_empty() {
        ensure!(
            tokio::time::Instant::now() < deadline,
            "torrent metadata did not resolve"
        );
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    Ok(())
}

fn assert_dlna_headers(headers: &reqwest::header::HeaderMap) -> Result<()> {
    let value = |name: &str| {
        headers
            .get(name)
            .and_then(|value| value.to_str().ok())
            .unwrap_or_default()
    };

    ensure!(
        value("transferMode.dlna.org") == "Streaming",
        "missing transferMode.dlna.org"
    );
    ensure!(
        value("contentFeatures.dlna.org") == DLNA_FEATURES,
        "missing contentFeatures.dlna.org"
    );
    ensure!(value("accept-ranges") == "bytes", "missing accept-ranges");
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "binds loopback sockets; run explicitly"]
async fn dlna_stream_serves_head_ranges_and_headers() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let seed_dir = tmp.path().join("seed");
    let leech_dir = tmp.path().join("leech");
    std::fs::create_dir_all(&seed_dir)?;
    std::fs::create_dir_all(&leech_dir)?;

    let source = source_bytes();
    let source_len = SOURCE_BYTES.to_string();
    let source_path = seed_dir.join(TITLE);
    std::fs::write(&source_path, &source)?;

    let spawner = librqbit::spawn_utils::BlockingSpawner::new(4);
    let created = librqbit::create_torrent(
        &source_path,
        librqbit::CreateTorrentOptions {
            name: None,
            trackers: Vec::new(),
            piece_length: Some(PIECE_LEN),
        },
        &spawner,
    )
    .await
    .context("failed to create the test torrent")?;
    let torrent_bytes = created
        .as_bytes()
        .context("failed to serialise the test torrent")?;
    let torrent_path = tmp.path().join("test.torrent");
    std::fs::write(&torrent_path, &torrent_bytes)?;

    let seed_session = librqbit::Session::new_with_opts(
        seed_dir.clone(),
        librqbit::SessionOptions {
            dht: None,
            disable_trackers: true,
            listen: Some(librqbit::ListenerOptions {
                listen_addr: SocketAddr::from(([127, 0, 0, 1], 0)),
                ..Default::default()
            }),
            ..Default::default()
        },
    )
    .await
    .context("seeder session failed to start")?;
    let seeder_addr = seed_session
        .listen_addr()
        .context("seeder did not report a listen address")?;

    let seed_handle = seed_session
        .add_torrent(
            librqbit::AddTorrent::from_bytes(torrent_bytes.clone()),
            Some(librqbit::AddTorrentOptions {
                overwrite: true,
                output_folder: Some(seed_dir.display().to_string()),
                ..Default::default()
            }),
        )
        .await
        .context("failed to add the torrent to the seeder")?
        .into_handle()
        .context("seeder got no torrent handle")?;
    wait_until_seeded(&seed_handle).await?;

    let engine = TorrentEngine::start(
        EngineConfig::new(&leech_dir)
            .with_initial_peers(vec![seeder_addr])
            .without_dht(),
    )
    .await
    .context("leecher engine failed to start")?;
    let id = engine
        .add_torrent_file(&torrent_path)
        .await
        .context("failed to add the torrent")?;
    wait_for_metadata(&engine, id).await?;

    let bridge = HttpBridge::start_on(
        api_for(engine.session()),
        SocketAddr::from(([127, 0, 0, 1], 0)),
    )
    .await?;
    let url = stream_url_for("127.0.0.1", bridge.port(), id, 0, Some(TITLE));
    let client = reqwest::Client::new();

    let full = client.get(&url).send().await?;
    ensure!(full.status() == 200, "full GET must answer 200");
    ensure!(
        full.headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            == Some("video/x-matroska"),
        "filename extension must drive the content type"
    );
    ensure!(
        full.headers()
            .get(reqwest::header::CONTENT_LENGTH)
            .and_then(|value| value.to_str().ok())
            == Some(source_len.as_str()),
        "full GET must report the file length"
    );
    assert_dlna_headers(full.headers())?;
    ensure!(
        full.bytes().await?.as_ref() == source.as_slice(),
        "full bytes"
    );

    let head = client.head(&url).send().await?;
    ensure!(head.status() == 200, "HEAD must answer 200");
    ensure!(
        head.headers()
            .get(reqwest::header::CONTENT_LENGTH)
            .and_then(|value| value.to_str().ok())
            == Some(source_len.as_str()),
        "HEAD must report the file length"
    );
    assert_dlna_headers(head.headers())?;
    ensure!(head.bytes().await?.is_empty(), "HEAD must have no body");

    let range = client
        .get(&url)
        .header(reqwest::header::RANGE, "bytes=100-1999")
        .send()
        .await?;
    ensure!(range.status() == 206, "Range must answer 206");
    ensure!(
        range
            .headers()
            .get(reqwest::header::CONTENT_RANGE)
            .and_then(|value| value.to_str().ok())
            == Some(format!("bytes 100-1999/{SOURCE_BYTES}").as_str()),
        "wrong content-range"
    );
    ensure!(
        range
            .headers()
            .get(reqwest::header::CONTENT_LENGTH)
            .and_then(|value| value.to_str().ok())
            == Some("1900"),
        "wrong range content-length"
    );
    assert_dlna_headers(range.headers())?;
    ensure!(
        range.bytes().await?.as_ref() == &source[100..2000],
        "range bytes"
    );

    let suffix = client
        .get(&url)
        .header(reqwest::header::RANGE, "bytes=-2048")
        .send()
        .await?;
    ensure!(suffix.status() == 206, "suffix Range must answer 206");
    assert_dlna_headers(suffix.headers())?;
    ensure!(
        suffix.bytes().await?.as_ref() == &source[SOURCE_BYTES - 2048..],
        "suffix range bytes"
    );

    let invalid = client
        .get(&url)
        .header(reqwest::header::RANGE, "bytes=99999999-")
        .send()
        .await?;
    ensure!(
        invalid.status() == 416,
        "unsatisfiable Range must answer 416"
    );

    let root = client
        .get(format!("http://127.0.0.1:{}/", bridge.port()))
        .send()
        .await?;
    ensure!(root.status() == 200, "root endpoint must answer 200");
    ensure!(
        root.text().await?.contains("kitsune"),
        "root endpoint should identify the server"
    );

    engine.remove_torrent(id).await?;
    bridge.shutdown();
    engine.stop().await;
    seed_session.stop().await;
    Ok(())
}
