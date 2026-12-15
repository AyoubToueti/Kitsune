//! Optional smoke test against a real DLNA renderer or Chromecast.
//!
//! It only runs when a renderer is reachable and `KITSUNE_CAST_DEVICE` names
//! it (friendly name, UDN, location or a direct description URL). Set
//! `KITSUNE_CAST_STREAM_URL` to also exercise SetAVTransportURI + Play against
//! a known sample, and `KITSUNE_CAST_MIME` to override its content type.
//! `KITSUNE_CAST_DURATION` and `KITSUNE_CAST_SIZE` add `res` metadata so the
//! renderer does not have to guess the duration.
//!
//! ```text
//! KITSUNE_CAST_DEVICE=LivingRoom \
//!   cargo test --test cast_smoke -- --ignored --nocapture
//! ```

use std::time::Duration;

use anyhow::{Context, Result};
use kitsune_core::cast::{CastManager, MediaDetails};

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "needs a real DLNA renderer; set KITSUNE_CAST_DEVICE"]
async fn discovers_and_queries_a_real_renderer() -> Result<()> {
    let _ = tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("librqbit=warn")),
        )
        .with_target(false)
        .try_init();

    let Some(wanted) = std::env::var("KITSUNE_CAST_DEVICE")
        .ok()
        .filter(|name| !name.trim().is_empty())
    else {
        println!("KITSUNE_CAST_DEVICE is not set; skipping");
        return Ok(());
    };

    let manager = CastManager::new();
    let device = if wanted.starts_with("http://")
        || wanted.starts_with("https://")
        || wanted.starts_with("chromecast://")
        || wanted.starts_with("cast://")
    {
        manager.device_from_location(&wanted).await?
    } else {
        let devices = manager.discover_devices(Duration::from_secs(5)).await?;
        let names = devices
            .iter()
            .map(|device| {
                format!(
                    "{} [{}] ({})",
                    device.friendly_name,
                    device.protocol.as_str(),
                    device.location
                )
            })
            .collect::<Vec<_>>();
        println!("renderers: {names:?}");

        devices
            .into_iter()
            .find(|device| {
                device.friendly_name == wanted || device.udn == wanted || device.location == wanted
            })
            .with_context(|| format!("renderer {wanted:?} not found among {names:?}"))?
    };

    let session = manager.connect(&device).await?;
    let info = session.get_position_info().await?;
    println!(
        "{}: track={} rel_time={} duration={:?}",
        device.friendly_name, info.track, info.rel_time, info.duration_secs
    );

    if let Ok(stream_url) = std::env::var("KITSUNE_CAST_STREAM_URL") {
        if !stream_url.trim().is_empty() {
            let mime_type = std::env::var("KITSUNE_CAST_MIME")
                .unwrap_or_else(|_| "video/x-matroska".to_string());
            let duration_secs = std::env::var("KITSUNE_CAST_DURATION")
                .ok()
                .and_then(|value| value.parse::<u64>().ok());
            let size_bytes = std::env::var("KITSUNE_CAST_SIZE")
                .ok()
                .and_then(|value| value.parse::<u64>().ok());
            let details = MediaDetails {
                duration_secs,
                size_bytes,
                bitrate_bps: None,
            };
            let session = manager
                .cast_url(
                    &device,
                    &stream_url,
                    "Kitsune cast smoke test",
                    &mime_type,
                    &details,
                )
                .await?;
            let info = session.get_position_info().await?;
            println!(
                "casting: rel_time={} duration={:?}",
                info.rel_time, info.duration_secs
            );
            session.stop().await?;
        }
    }

    Ok(())
}
