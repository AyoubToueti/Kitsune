use std::path::Path;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use kitsune_core::cast::{
    format_hms, parse_hms, CastLoadOptions, CastManager, CastProtocol, MediaDetails,
};
use kitsune_core::torrent::{
    api_for, chromecast_embedded_subtitle_url_for, chromecast_mode_with_audio,
    chromecast_stream_url_for_audio, chromecast_subtitle_url_for, collect_audio_tracks,
    collect_subtitle_tracks, default_audio_track, extract_subtitle, local_lan_interface,
    mime_type_for_filename, probe_url, resolve_audio_selection, resolve_subtitle_selection,
    stream_url_for, AudioSelection, ChromecastMode, EngineConfig, HttpBridge, SubtitleCacheKey,
    SubtitleSelection, SubtitleSource, TorrentEngine,
};
use kitsune_core::torrent_files::is_playable;
use tokio::io::{AsyncBufReadExt, BufReader};

#[tokio::main(flavor = "multi_thread", worker_threads = 4)]
async fn main() -> Result<()> {
    let _ = tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("librqbit=warn")),
        )
        .with_target(false)
        .try_init();

    let source = std::env::args()
        .nth(1)
        .context("usage: cast_cli <torrent file | magnet URI>")?;

    let download_dir = std::env::temp_dir().join("kitsune-cast-cli");
    std::fs::create_dir_all(&download_dir)?;

    let engine = TorrentEngine::start(EngineConfig::new(&download_dir))
        .await
        .context("torrent engine failed to start")?;

    let id = if source.starts_with("magnet:") {
        engine.add_magnet(&source).await?
    } else {
        engine.add_torrent_file(Path::new(&source)).await?
    };

    let files = wait_for_files(&engine, id).await?;
    let mut stdin = BufReader::new(tokio::io::stdin());

    println!("Files:");
    for (index, (file_idx, name, len)) in files.iter().enumerate() {
        let kind = if is_playable(name) { "video" } else { "other" };
        println!("  [{index}] {name} ({kind}, {len} bytes, idx {file_idx})");
    }

    let file_choice = prompt(&mut stdin, "File [0]: ").await?;
    let (file_idx, name, file_len) = files[choose(&file_choice, files.len())?].clone();

    let title = prompt(&mut stdin, "Title: ").await?;
    let title = if title.is_empty() {
        Path::new(&name)
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or(&name)
            .to_string()
    } else {
        title
    };

    println!("Searching for cast devices...");
    let devices = CastManager::new()
        .discover_devices(Duration::from_secs(5))
        .await?;
    if devices.is_empty() {
        bail!("no cast devices found");
    }

    println!("Renderers:");
    for (index, device) in devices.iter().enumerate() {
        println!(
            "  [{index}] {} [{}] ({}) at {}",
            device.friendly_name,
            device.protocol.as_str(),
            device.device_type,
            device.location
        );
    }

    let device_choice = prompt(&mut stdin, "Renderer [0]: ").await?;
    let device = &devices[choose(&device_choice, devices.len())?];

    let bridge = HttpBridge::start_lan(api_for(engine.session()), 0)
        .await
        .context("LAN stream bridge failed to start")?;
    let mime_type = mime_type_for_filename(&name);
    let local_url = stream_url_for("127.0.0.1", bridge.port(), id, file_idx, Some(&name));

    println!("Probing media...");
    let (stream_url, subtitle_url, subtitle_name, subtitle_language, remux, duration_secs) =
        match device.protocol {
            CastProtocol::Dlna => {
                let duration_secs = probe_url(&local_url)
                    .await
                    .ok()
                    .and_then(|probe| probe.duration_secs);
                (
                    bridge.lan_url_for(id, file_idx, Some(&name))?,
                    None,
                    None,
                    None,
                    false,
                    duration_secs,
                )
            }
            CastProtocol::Chromecast => {
                let (_, lan_ip) =
                    local_lan_interface().context("failed to determine the LAN address")?;
                let host = lan_ip.to_string();
                let probe = probe_url(&local_url).await.context("ffprobe failed")?;
                let audio_tracks = collect_audio_tracks(&probe);
                let audio_selection = if audio_tracks.is_empty() {
                    AudioSelection::Auto
                } else {
                    println!("Audio tracks:");
                    for track in &audio_tracks {
                        println!("  {}  ({})", track.id, track.label);
                    }
                    println!("  auto");
                    let choice = prompt(&mut stdin, "Audio [auto]: ").await?;
                    let choice = if choice.trim().is_empty() {
                        "auto"
                    } else {
                        choice.trim()
                    };
                    AudioSelection::parse(choice)?
                };
                let selected_audio = resolve_audio_selection(audio_selection, &audio_tracks)?;
                let audio_needs_remux = selected_audio
                    .as_ref()
                    .zip(default_audio_track(&audio_tracks))
                    .is_some_and(|(selected, default)| {
                        selected.stream_index != default.stream_index
                    });
                let mode = chromecast_mode_with_audio(&probe, &name, selected_audio.as_ref())
                    .context("media is not Cast-compatible")?;
                let mode = if audio_needs_remux {
                    ChromecastMode::Remux
                } else {
                    mode
                };
                if let Some(track) = &selected_audio {
                    println!("Audio: {}", track.label);
                }
                let tracks = collect_subtitle_tracks(&probe, &files, file_idx, &name);
                let selection = if tracks.is_empty() {
                    SubtitleSelection::Off
                } else {
                    println!("Subtitle tracks:");
                    for track in &tracks {
                        println!("  {}  ({})", track.id, track.label);
                    }
                    println!("  off");
                    let choice = prompt(&mut stdin, "Subtitle [auto]: ").await?;
                    let choice = if choice.trim().is_empty() {
                        "auto"
                    } else {
                        choice.trim()
                    };
                    SubtitleSelection::parse(choice)?
                };
                let selected = resolve_subtitle_selection(selection, &tracks)?;
                let mut subtitle_url = None;
                let mut subtitle_name = None;
                let mut subtitle_language = None;
                if let Some(track) = selected {
                    let url = match track.source {
                        SubtitleSource::Embedded => {
                            let stream_index = track
                                .stream_index
                                .context("embedded subtitle has no stream index")?;
                            println!("Subtitle will be converted on demand: {}", track.label);
                            chromecast_embedded_subtitle_url_for(
                                &host,
                                bridge.port(),
                                id,
                                file_idx,
                                0,
                                stream_index,
                            )
                        }
                        SubtitleSource::External => {
                            let subtitle_file_idx = track
                                .file_idx
                                .context("external subtitle has no file index")?;
                            let cache_key = SubtitleCacheKey::External {
                                torrent_id: id,
                                video_file_id: file_idx,
                                subtitle_file_idx,
                                start_secs: 0,
                            };
                            let source = stream_url_for(
                                "127.0.0.1",
                                bridge.port(),
                                id,
                                subtitle_file_idx,
                                None,
                            );
                            println!("Extracting {}...", track.label);
                            let bytes = extract_subtitle(&source, 0, 0.0).await?;
                            bridge.subtitle_cache().insert(cache_key, bytes);
                            chromecast_subtitle_url_for(
                                &host,
                                bridge.port(),
                                id,
                                file_idx,
                                0,
                                subtitle_file_idx,
                            )
                        }
                    };
                    subtitle_url = Some(url);
                    subtitle_name = Some(track.label);
                    subtitle_language = track.language;
                }
                let audio_stream_index = if mode == ChromecastMode::Remux {
                    selected_audio.as_ref().map(|track| track.stream_index)
                } else {
                    None
                };
                (
                    chromecast_stream_url_for_audio(
                        &host,
                        bridge.port(),
                        id,
                        file_idx,
                        0,
                        audio_stream_index,
                    ),
                    subtitle_url,
                    subtitle_name,
                    subtitle_language,
                    mode == ChromecastMode::Remux,
                    probe.duration_secs,
                )
            }
        };

    let details = MediaDetails {
        duration_secs,
        size_bytes: Some(file_len),
        bitrate_bps: None,
    };

    let session = CastManager::new()
        .cast_url_with_options(
            device,
            &stream_url,
            &title,
            mime_type,
            &details,
            CastLoadOptions {
                start_position_secs: 0,
                subtitle_url: subtitle_url.clone(),
                subtitle_name: subtitle_name.clone(),
                subtitle_language: subtitle_language.clone(),
                remux,
            },
        )
        .await
        .context("failed to start casting")?;

    println!(
        "Casting {title} to {} [{}] ({mime_type}, duration {}, {})",
        device.friendly_name,
        device.protocol.as_str(),
        duration_secs
            .map(format_hms)
            .unwrap_or_else(|| "unknown".to_string()),
        if remux { "remuxed" } else { "direct" }
    );
    println!("URL: {stream_url}");
    if let Some(subtitle_url) = &subtitle_url {
        println!("Subtitles: {subtitle_url}");
    }
    println!("Commands: [enter] status, p pause, r resume, s seek, q stop");

    loop {
        let command = prompt(&mut stdin, "> ").await?;
        match command.as_str() {
            "" => match session.get_position_info().await {
                Ok(info) => {
                    let state = session
                        .get_transport_info()
                        .await
                        .map(|info| info.state)
                        .unwrap_or_else(|_| "unknown".to_string());
                    println!(
                        "[{state}] {} / {} (track {})",
                        info.rel_time,
                        info.duration_secs
                            .map(format_hms)
                            .unwrap_or_else(|| "unknown".to_string()),
                        info.track
                    );
                }
                Err(err) => println!("position unavailable: {err:#}"),
            },
            "p" => {
                session.pause().await?;
                println!("paused");
            }
            "r" => {
                session.play().await?;
                println!("playing");
            }
            "s" => {
                let value = prompt(&mut stdin, "Position (seconds or HH:MM:SS): ").await?;
                let seconds = parse_hms(&value)
                    .or_else(|| value.parse::<u64>().ok())
                    .context("invalid position")?;
                session.seek(seconds).await?;
                println!("seeked to {}", format_hms(seconds));
            }
            "q" => {
                session.stop().await?;
                break;
            }
            _ => println!("unknown command"),
        }
    }

    bridge.shutdown();
    engine.stop().await;
    Ok(())
}

async fn wait_for_files(engine: &TorrentEngine, id: usize) -> Result<Vec<(usize, String, u64)>> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(120);

    loop {
        let files = engine.torrent_files(id);
        if !files.is_empty() {
            return Ok(files);
        }
        if tokio::time::Instant::now() >= deadline {
            bail!("torrent metadata did not resolve");
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

async fn prompt(stdin: &mut BufReader<tokio::io::Stdin>, label: &str) -> Result<String> {
    use std::io::Write as _;

    print!("{label}");
    std::io::stdout().flush()?;

    let mut line = String::new();
    if stdin.read_line(&mut line).await? == 0 {
        bail!("input closed");
    }

    Ok(line.trim().to_string())
}

fn choose(input: &str, len: usize) -> Result<usize> {
    if input.is_empty() {
        return Ok(0);
    }

    let choice = input.parse::<usize>().context("expected a number")?;
    anyhow::ensure!(choice < len, "choice out of range");
    Ok(choice)
}
