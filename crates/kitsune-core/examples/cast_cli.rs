use std::path::Path;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use kitsune_core::cast::{format_hms, parse_hms, CastManager, MediaDetails};
use kitsune_core::torrent::{
    api_for, mime_type_for_filename, EngineConfig, HttpBridge, TorrentEngine,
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

    println!("Searching for DLNA renderers...");
    let devices = CastManager::new()
        .discover_devices(Duration::from_secs(5))
        .await?;
    if devices.is_empty() {
        bail!("no DLNA media renderers found");
    }

    println!("Renderers:");
    for (index, device) in devices.iter().enumerate() {
        println!(
            "  [{index}] {} ({}) at {}",
            device.friendly_name, device.device_type, device.location
        );
    }

    let device_choice = prompt(&mut stdin, "Renderer [0]: ").await?;
    let device = &devices[choose(&device_choice, devices.len())?];

    let bridge = HttpBridge::start_lan(api_for(engine.session()), 0)
        .await
        .context("LAN stream bridge failed to start")?;
    let stream_url = bridge.lan_url_for(id, file_idx, Some(&name))?;
    let mime_type = mime_type_for_filename(&name);

    println!("Probing media duration...");
    let duration_secs = probe_duration_secs(&stream_url).await;
    let details = MediaDetails {
        duration_secs,
        size_bytes: Some(file_len),
        bitrate_bps: None,
    };

    let session = CastManager::new()
        .cast_url(device, &stream_url, &title, mime_type, &details)
        .await
        .context("failed to start casting")?;

    println!(
        "Casting {title} to {} ({mime_type}, duration {})",
        device.friendly_name,
        duration_secs
            .map(format_hms)
            .unwrap_or_else(|| "unknown".to_string())
    );
    println!("URL: {stream_url}");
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

async fn probe_duration_secs(url: &str) -> Option<u64> {
    let output = tokio::time::timeout(
        Duration::from_secs(20),
        tokio::process::Command::new("ffprobe")
            .args([
                "-v",
                "error",
                "-show_entries",
                "format=duration",
                "-of",
                "default=nw=1:nk=1",
                url,
            ])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .ok()?
    .ok()?;

    if !output.status.success() {
        return None;
    }

    String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse::<f64>()
        .ok()
        .map(|secs| secs.round() as u64)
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
