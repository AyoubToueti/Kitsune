//! End-to-end cast test: a real DLNA renderer fetches a streamed torrent from
//! the LAN bridge, then accepts transport controls.
//!
//! This is the regression test the normal suite cannot provide. It catches the
//! failures that only appear once a renderer is in the loop: a description URL
//! that does not parse, DIDL metadata a renderer rejects, a bridge URL the
//! renderer never fetches, or a missing firewall allowance on a dev machine.
//!
//! It spawns `gmediarender` with fake GStreamer sinks, so it needs:
//! `gmediarender`, `ffmpeg`, and the GStreamer `base`/`good`/`bad`/`libav`
//! plugins. Ignored by default; CI runs it explicitly.
//!
//! ```text
//! cargo test --test cast_e2e -- --ignored --nocapture
//! ```

use std::net::{SocketAddr, TcpListener};
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use anyhow::{ensure, Context, Result};
use kitsune_core::cast::{CastLoadOptions, CastManager, CastSession, MediaDetails};
use kitsune_core::torrent::{
    api_for, local_lan_interface, stream_url_for, EngineConfig, HttpBridge, TorrentEngine,
};

const TITLE: &str = "Kitsune cast e2e.mp4";
const DURATION_SECS: u64 = 12;

struct RendererProcess(Child);

impl Drop for RendererProcess {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn free_port() -> Result<u16> {
    // gmediarender only accepts libupnp's 49152..=65535 range. Avoid the
    // bridge's 49200-49209 range so the two servers cannot collide.
    for port in 50000..=59999 {
        if let Ok(listener) = TcpListener::bind(("0.0.0.0", port)) {
            return Ok(listener.local_addr()?.port());
        }
    }
    anyhow::bail!("no free renderer port in 50000..=59999")
}

fn renderer_supports(flag: &str) -> bool {
    Command::new("gmediarender")
        .arg("--help-gstout")
        .output()
        .map(|output| {
            let mut text = String::from_utf8_lossy(&output.stdout).into_owned();
            text.push_str(&String::from_utf8_lossy(&output.stderr));
            text.contains(flag)
        })
        .unwrap_or(false)
}

fn generate_video(path: &std::path::Path) -> Result<()> {
    let status = Command::new("ffmpeg")
        .args([
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "testsrc=size=160x120:rate=10",
            "-f",
            "lavfi",
            "-i",
            "sine=frequency=440:sample_rate=48000",
            "-t",
            &DURATION_SECS.to_string(),
            "-c:v",
            "mpeg4",
            "-q:v",
            "5",
            "-c:a",
            "aac",
            "-movflags",
            "+faststart",
        ])
        .arg(path)
        .status()
        .context("ffmpeg is required for the cast e2e test")?;
    ensure!(status.success(), "ffmpeg failed to generate the test video");
    Ok(())
}

async fn wait_until_seeded(handle: &librqbit::ManagedTorrent) -> Result<()> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    while !handle.stats().finished {
        ensure!(
            tokio::time::Instant::now() < deadline,
            "seeder never finished checking its file"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    Ok(())
}

async fn wait_for_metadata(engine: &TorrentEngine, id: usize) -> Result<()> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    while engine.torrent_files(id).is_empty() {
        ensure!(
            tokio::time::Instant::now() < deadline,
            "torrent metadata did not resolve"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Ok(())
}

async fn wait_for_description(host: &str, port: u16) -> Result<()> {
    let url = format!("http://{host}:{port}/description.xml");
    let client = reqwest::Client::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    let mut last_error = None;
    while tokio::time::Instant::now() < deadline {
        match client.get(&url).send().await {
            Ok(response) if response.status().is_success() => return Ok(()),
            Ok(response) => {
                last_error = Some(format!("description returned {}", response.status()))
            }
            Err(err) => last_error = Some(err.to_string()),
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    anyhow::bail!("renderer description never appeared: {last_error:?}")
}

async fn wait_for_transport(
    session: &CastSession,
    accepted: &[&str],
    timeout: Duration,
) -> Result<String> {
    let deadline = tokio::time::Instant::now() + timeout;
    let mut last = String::new();
    while tokio::time::Instant::now() < deadline {
        last = session.get_transport_info().await?.state;
        if accepted.iter().any(|state| last.contains(state)) {
            return Ok(last);
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    anyhow::bail!("transport never reached {accepted:?}; last state {last:?}")
}

async fn wait_for_position(
    session: &CastSession,
    minimum_secs: u64,
    timeout: Duration,
) -> Result<u64> {
    let deadline = tokio::time::Instant::now() + timeout;
    let mut last = 0;
    while tokio::time::Instant::now() < deadline {
        last = session
            .get_position_info()
            .await?
            .position_secs
            .unwrap_or(0);
        if last >= minimum_secs {
            return Ok(last);
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    anyhow::bail!("position never reached {minimum_secs}s; last position {last}s")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "spawns gmediarender; run explicitly"]
async fn a_real_renderer_plays_a_torrent_stream_and_accepts_controls() -> Result<()> {
    let _ = tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("librqbit=warn")),
        )
        .with_target(false)
        .try_init();

    let tmp = tempfile::tempdir()?;
    let seed_dir = tmp.path().join("seed");
    let leech_dir = tmp.path().join("leech");
    std::fs::create_dir_all(&seed_dir)?;
    std::fs::create_dir_all(&leech_dir)?;

    let source_path = seed_dir.join(TITLE);
    generate_video(&source_path)?;
    let source_len = std::fs::metadata(&source_path)?.len();

    let spawner = librqbit::spawn_utils::BlockingSpawner::new(4);
    let created = librqbit::create_torrent(
        &source_path,
        librqbit::CreateTorrentOptions {
            name: None,
            trackers: Vec::new(),
            piece_length: Some(256 * 1024),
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

    let (interface, lan_ip) =
        local_lan_interface().context("the e2e renderer needs a LAN interface to bind")?;
    let host = std::env::var("KITSUNE_CAST_E2E_HOST").unwrap_or_else(|_| lan_ip.to_string());

    let renderer_port = free_port()?;
    let mut renderer_command = Command::new("gmediarender");
    if let Some(interface) = interface {
        renderer_command.args(["--interface-name", &interface]);
    }
    renderer_command.args([
        "--friendly-name",
        "Kitsune CI Renderer",
        "--port",
        &renderer_port.to_string(),
        "--gstout-audiopipe",
        "fakesink sync=true",
    ]);
    if renderer_supports("--gstout-videopipe") {
        renderer_command.args(["--gstout-videopipe", "fakesink sync=true"]);
    }
    let renderer = renderer_command
        .stdin(Stdio::null())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit())
        .spawn()
        .context("gmediarender is required for the cast e2e test")?;
    let _renderer = RendererProcess(renderer);
    wait_for_description(&host, renderer_port).await?;

    let bridge = HttpBridge::start_lan_range(api_for(engine.session()), 49200, 10).await?;
    let stream_url = stream_url_for(&host, bridge.port(), id, 0, Some(TITLE));
    ensure!(
        bridge.stats().stream_requests() == 0,
        "no renderer should have fetched before the cast"
    );

    let manager = CastManager::new();
    let location = format!("http://{host}:{renderer_port}/description.xml");
    let device = manager
        .device_from_location(&location)
        .await
        .context("renderer description did not parse")?;
    let details = MediaDetails {
        duration_secs: Some(DURATION_SECS),
        size_bytes: Some(source_len),
        bitrate_bps: None,
    };
    let session = manager
        .cast_url_with_options(
            &device,
            &stream_url,
            "Kitsune cast e2e",
            "video/mp4",
            &details,
            CastLoadOptions {
                start_position_secs: 6,
                ..CastLoadOptions::default()
            },
        )
        .await
        .context("SetAVTransportURI/Play failed")?;
    ensure!(
        session.take_start_warning().is_none(),
        "renderer rejected the initial start position"
    );

    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    while bridge.stats().stream_requests() == 0 {
        ensure!(
            tokio::time::Instant::now() < deadline,
            "renderer never fetched {stream_url} (firewall or wrong LAN address?)"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    let state = wait_for_transport(
        &session,
        &["PLAYING", "PAUSED_PLAYBACK"],
        Duration::from_secs(30),
    )
    .await?;
    ensure!(
        state.contains("PLAYING"),
        "renderer did not start playing: {state}"
    );
    wait_for_position(&session, 5, Duration::from_secs(8)).await?;

    session.pause().await?;
    wait_for_transport(&session, &["PAUSED_PLAYBACK"], Duration::from_secs(10)).await?;

    session.seek_when_ready(1).await?;
    wait_for_transport(&session, &["PAUSED"], Duration::from_secs(10)).await?;
    session.play().await?;
    wait_for_transport(&session, &["PLAYING"], Duration::from_secs(10)).await?;
    let played_position = wait_for_position(&session, 1, Duration::from_secs(10)).await?;

    session.pause().await?;
    wait_for_transport(&session, &["PAUSED_PLAYBACK"], Duration::from_secs(10)).await?;
    session.play().await?;
    wait_for_transport(&session, &["PLAYING"], Duration::from_secs(10)).await?;

    let handback_position = session.stop_and_report().await?;
    ensure!(
        handback_position >= played_position,
        "handback position {handback_position}s went backwards from {played_position}s"
    );
    bridge.shutdown();
    engine.remove_torrent(id).await?;
    engine.stop().await;
    seed_session.stop().await;
    Ok(())
}
