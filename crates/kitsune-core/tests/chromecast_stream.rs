//! Proves the Chromecast bridge routes: fragmented-MP4 remuxing, selected audio
//! mapping, embedded and external WebVTT conversion, HEAD handling and
//! `?start=` seek reloads. No Cast device is needed; ffmpeg and the torrent
//! bridge are enough.
//!
//! ```text
//! cargo test --test chromecast_stream -- --ignored --nocapture
//! ```

use std::net::SocketAddr;
use std::process::Command;
use std::time::Duration;

use anyhow::{ensure, Context, Result};
use kitsune_core::torrent::{
    api_for, chromecast_embedded_subtitle_url_for, chromecast_stream_url_for,
    chromecast_stream_url_for_audio, chromecast_subtitle_url_for, collect_audio_tracks,
    collect_subtitle_tracks, extract_subtitle, keyframe_start_before, probe_url, stream_url_for,
    EngineConfig, HttpBridge, SubtitleSource, TorrentEngine,
};

const TITLE: &str = "Kitsune chromecast test.mkv";

fn generate_media(dir: &std::path::Path) -> Result<()> {
    let subtitle = dir.join(std::path::Path::new(TITLE).with_extension("srt"));
    std::fs::write(
        &subtitle,
        "1\n00:00:00,000 --> 00:00:01,500\nHello from Kitsune\n\n\
         2\n00:00:02,000 --> 00:00:03,500\nSecond cue\n\n\
         3\n00:00:04,000 --> 00:00:05,500\nThird cue\n",
    )?;
    let output = dir.join(TITLE);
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
            "-f",
            "lavfi",
            "-i",
            "sine=frequency=880:sample_rate=24000",
            "-i",
        ])
        .arg(&subtitle)
        .args([
            "-t",
            "6",
            "-map",
            "0:v:0",
            "-map",
            "1:a:0",
            "-map",
            "2:a:0",
            "-map",
            "3:s:0",
            "-c:v",
            "libx264",
            "-preset",
            "ultrafast",
            "-g",
            "20",
            "-keyint_min",
            "20",
            "-sc_threshold",
            "0",
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            "-c:s",
            "srt",
            "-metadata:s:a:0",
            "language=eng",
            "-metadata:s:a:0",
            "title=English",
            "-metadata:s:a:1",
            "language=jpn",
            "-metadata:s:a:1",
            "title=Japanese",
            "-disposition:a:0",
            "default",
            "-disposition:a:1",
            "0",
        ])
        .arg(&output)
        .status()
        .context("ffmpeg is required for the Chromecast bridge test")?;
    ensure!(status.success(), "ffmpeg failed to generate the test media");
    Ok(())
}

/// The longest stretch between two consecutive audio packets, in seconds.
fn largest_audio_gap(path: &std::path::Path) -> Result<f64> {
    let output = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-select_streams",
            "a:0",
            "-show_entries",
            "packet=pts_time",
            "-of",
            "csv=p=0",
        ])
        .arg(path)
        .output()
        .context("ffprobe is required for the Chromecast bridge test")?;
    ensure!(
        output.status.success(),
        "ffprobe failed to list audio packets"
    );
    let times: Vec<f64> = String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| line.trim_end_matches(',').parse().ok())
        .collect();
    ensure!(times.len() > 1, "remux produced no audio");
    Ok(times.windows(2).map(|w| w[1] - w[0]).fold(0.0, f64::max))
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

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "binds loopback sockets and spawns ffmpeg; run explicitly"]
async fn chromecast_remux_and_subtitle_routes_serve_media() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let seed_dir = tmp.path().join("seed");
    let media_dir = seed_dir.join("media");
    let leech_dir = tmp.path().join("leech");
    std::fs::create_dir_all(&media_dir)?;
    std::fs::create_dir_all(&leech_dir)?;

    generate_media(&media_dir)?;

    let spawner = librqbit::spawn_utils::BlockingSpawner::new(4);
    let created = librqbit::create_torrent(
        &media_dir,
        librqbit::CreateTorrentOptions {
            name: None,
            trackers: Vec::new(),
            piece_length: Some(64 * 1024),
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
                output_folder: Some(media_dir.display().to_string()),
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

    let files = engine.torrent_files(id);
    let video_idx = files
        .iter()
        .find(|(_, name, _)| name.ends_with(TITLE))
        .map(|(idx, _, _)| *idx)
        .context("test torrent has no video file")?;
    let subtitle_idx = files
        .iter()
        .find(|(_, name, _)| name.ends_with(".srt"))
        .map(|(idx, _, _)| *idx)
        .context("test torrent has no external subtitle file")?;

    let bridge = HttpBridge::start_on(
        api_for(engine.session()),
        SocketAddr::from(([127, 0, 0, 1], 0)),
    )
    .await?;
    let client = reqwest::Client::new();
    let stream_url = chromecast_stream_url_for("127.0.0.1", bridge.port(), id, video_idx, 0);

    let head = client.head(&stream_url).send().await?;
    ensure!(head.status() == 200, "HEAD must answer 200");
    ensure!(
        head.headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            == Some("video/mp4"),
        "HEAD must report video/mp4"
    );
    ensure!(head.bytes().await?.is_empty(), "HEAD must have no body");

    let body = client.get(&stream_url).send().await?;
    ensure!(body.status() == 200, "remuxed GET must answer 200");
    ensure!(
        body.headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            == Some("video/mp4"),
        "remuxed GET must report video/mp4"
    );
    let bytes = body.bytes().await?;
    ensure!(bytes.len() > 1024, "remuxed body is unexpectedly small");

    let seek_url = chromecast_stream_url_for("127.0.0.1", bridge.port(), id, video_idx, 2);
    let seek = client.get(&seek_url).send().await?;
    ensure!(seek.status() == 200, "seeked GET must answer 200");
    let seek_bytes = seek.bytes().await?;
    ensure!(!seek_bytes.is_empty(), "seeked remux must produce bytes");
    let seek_path = tmp.path().join("seeked.mp4");
    std::fs::write(&seek_path, &seek_bytes)?;
    let seeked_probe = probe_url(seek_path.to_str().context("non-UTF8 temp path")?).await?;
    ensure!(
        seeked_probe.duration_secs == Some(4),
        "seeked remux duration was {:?}, expected 4s",
        seeked_probe.duration_secs
    );

    let subtitle_url =
        chromecast_subtitle_url_for("127.0.0.1", bridge.port(), id, video_idx, 0, subtitle_idx);
    let subtitle = client.get(&subtitle_url).send().await?;
    ensure!(subtitle.status() == 200, "subtitle GET must answer 200");
    ensure!(
        subtitle
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            == Some("text/vtt; charset=utf-8"),
        "subtitle content type must be WebVTT"
    );
    ensure!(
        subtitle
            .headers()
            .get(reqwest::header::ACCESS_CONTROL_ALLOW_ORIGIN)
            .and_then(|value| value.to_str().ok())
            == Some("*"),
        "subtitle route must allow cross-origin fetches"
    );
    let vtt = subtitle.text().await?;
    ensure!(
        vtt.trim_start().starts_with("WEBVTT"),
        "subtitle route did not produce WebVTT: {vtt:?}"
    );

    let malformed_url = format!(
        "http://127.0.0.1:{}/cast/chromecast/{id}/{video_idx}/subs.vtt",
        bridge.port()
    );
    let malformed = client.get(&malformed_url).send().await?;
    ensure!(
        malformed.status() == 400,
        "subtitle requests without ?file= or ?stream= must be rejected"
    );

    let local_stream = stream_url_for("127.0.0.1", bridge.port(), id, video_idx, Some(TITLE));
    ensure!(
        keyframe_start_before(&local_stream, 1).await? == Some(0),
        "keyframe before 1s should be 0s"
    );
    ensure!(
        keyframe_start_before(&local_stream, 3).await? == Some(2),
        "keyframe before 3s should be 2s"
    );
    let probe = probe_url(&local_stream).await?;
    let audio_tracks = collect_audio_tracks(&probe);
    ensure!(
        audio_tracks.len() >= 2,
        "test media must expose multiple audio tracks"
    );
    let selected_audio = audio_tracks
        .iter()
        .find(|track| !track.default)
        .or_else(|| audio_tracks.get(1))
        .context("test media has no selectable non-default audio track")?;
    let audio_url = chromecast_stream_url_for_audio(
        "127.0.0.1",
        bridge.port(),
        id,
        video_idx,
        0,
        Some(selected_audio.stream_index),
    );
    let audio = client.get(&audio_url).send().await?;
    ensure!(
        audio.status() == 200,
        "selected-audio remux must answer 200"
    );
    let audio_bytes = audio.bytes().await?;
    ensure!(
        audio_bytes.len() > 1024,
        "selected-audio remux is unexpectedly small"
    );
    let audio_path = tmp.path().join("selected-audio.mp4");
    std::fs::write(&audio_path, &audio_bytes)?;
    let remuxed = probe_url(audio_path.to_str().context("non-UTF8 temp path")?).await?;
    ensure!(
        remuxed.audio_streams.len() == 1,
        "selected-audio remux must contain one audio stream, got {}",
        remuxed.audio_streams.len()
    );
    let sample_rate = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-select_streams",
            "a:0",
            "-show_entries",
            "stream=sample_rate",
            "-of",
            "csv=p=0",
        ])
        .arg(&audio_path)
        .output()
        .context("ffprobe is required for the Chromecast bridge test")?;
    ensure!(
        sample_rate.status.success(),
        "ffprobe failed to inspect the selected-audio remux"
    );
    let sample_rate = String::from_utf8_lossy(&sample_rate.stdout);
    ensure!(
        sample_rate.trim() == "24000",
        "selected-audio remux used sample rate {}, expected 24000",
        sample_rate.trim()
    );

    let tracks = collect_subtitle_tracks(&probe, &engine.torrent_files(id), video_idx, TITLE);
    let embedded_track = tracks
        .iter()
        .find(|track| track.source == SubtitleSource::Embedded)
        .context("test media has no embedded text subtitle track")?;
    let embedded_index = embedded_track
        .stream_index
        .context("embedded subtitle track has no stream index")?;
    let embedded_url = chromecast_embedded_subtitle_url_for(
        "127.0.0.1",
        bridge.port(),
        id,
        video_idx,
        0,
        embedded_index,
    );
    let embedded = client.get(&embedded_url).send().await?;
    ensure!(
        embedded.status() == 200,
        "embedded subtitle GET must answer 200"
    );
    ensure!(
        embedded
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            == Some("text/vtt; charset=utf-8"),
        "embedded subtitle content type must be WebVTT"
    );
    let embedded_vtt = embedded.text().await?;
    ensure!(
        embedded_vtt.trim_start().starts_with("WEBVTT"),
        "embedded subtitle route did not produce WebVTT: {embedded_vtt:?}"
    );
    ensure!(
        embedded_vtt.contains("Hello from Kitsune"),
        "embedded subtitle route did not convert the subtitle text: {embedded_vtt:?}"
    );

    let seek_subtitle_url =
        chromecast_subtitle_url_for("127.0.0.1", bridge.port(), id, video_idx, 2, subtitle_idx);
    let seek_subtitle = client.get(&seek_subtitle_url).send().await?;
    ensure!(
        seek_subtitle.status() == 200,
        "seeked subtitle GET must answer 200"
    );
    let seek_vtt = seek_subtitle.text().await?;
    ensure!(
        seek_vtt.trim_start().starts_with("WEBVTT"),
        "seeked subtitle route did not produce WebVTT: {seek_vtt:?}"
    );
    ensure!(
        !seek_vtt.contains("Hello from Kitsune"),
        "seeked subtitle still contains a cue before the offset: {seek_vtt:?}"
    );
    ensure!(
        seek_vtt.contains("Second cue"),
        "seeked subtitle dropped the cue at the offset: {seek_vtt:?}"
    );

    let seek_embedded_url = chromecast_embedded_subtitle_url_for(
        "127.0.0.1",
        bridge.port(),
        id,
        video_idx,
        2,
        embedded_index,
    );
    let seek_embedded = client.get(&seek_embedded_url).send().await?;
    ensure!(
        seek_embedded.status() == 200,
        "seeked embedded subtitle GET must answer 200"
    );
    let seek_embedded_vtt = seek_embedded.text().await?;
    ensure!(
        !seek_embedded_vtt.contains("Hello from Kitsune"),
        "seeked embedded subtitle still contains an early cue: {seek_embedded_vtt:?}"
    );
    ensure!(
        seek_embedded_vtt.contains("Second cue"),
        "seeked embedded subtitle dropped the cue at the offset: {seek_embedded_vtt:?}"
    );

    // Mid-episode cast from between two keyframes (they fall every 2 s).
    // Audio must start with the video and continue without a hole.
    let mid_url = chromecast_stream_url_for("127.0.0.1", bridge.port(), id, video_idx, 3);
    let mid = client.get(&mid_url).send().await?;
    ensure!(mid.status() == 200, "mid-GOP GET must answer 200");
    let mid_path = tmp.path().join("mid-gop.mp4");
    std::fs::write(&mid_path, mid.bytes().await?)?;
    let gap = largest_audio_gap(&mid_path)?;
    ensure!(gap < 0.2, "mid-GOP remux has a {gap:.3}s hole in its audio");

    // Subtitles must be cut where the video really starts (2 s, not 3 s), so
    // the cue at 4 s of the episode shows at 2 s of the cast.
    for url in [
        chromecast_embedded_subtitle_url_for(
            "127.0.0.1",
            bridge.port(),
            id,
            video_idx,
            3,
            embedded_index,
        ),
        chromecast_subtitle_url_for("127.0.0.1", bridge.port(), id, video_idx, 3, subtitle_idx),
    ] {
        let vtt = client.get(&url).send().await?.text().await?;
        ensure!(
            vtt.contains("00:02.000 --> 00:03.500\nThird cue"),
            "mid-GOP subtitles are out of step with the video: {vtt:?}"
        );
    }

    bridge.shutdown();
    engine.stop().await;
    Ok(())
}

/// Seeking into the middle of a line must not push the later ones back.
#[tokio::test]
#[ignore = "spawns ffmpeg; run explicitly"]
async fn seeked_subtitles_keep_their_timing() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let path = tmp.path().join("cues.srt");
    std::fs::write(
        &path,
        "1\n00:00:02,000 --> 00:00:03,500\nSpanning\n\n\
         2\n00:00:04,000 --> 00:00:05,500\nLater\n",
    )?;
    let vtt = extract_subtitle(path.to_str().context("non-UTF8 temp path")?, 0, 3.0).await?;
    let vtt = String::from_utf8(vtt)?.replace('\r', "");
    ensure!(
        vtt.contains("00:01.000 --> 00:02.500\nLater"),
        "cue timing shifted after a seek: {vtt:?}"
    );
    Ok(())
}
