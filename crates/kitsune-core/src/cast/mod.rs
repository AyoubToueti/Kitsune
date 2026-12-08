use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use anyhow::{Context, Result};
use futures_util::StreamExt;
use rupnp::ssdp::{SearchTarget, URN};
use rupnp::{Device, Service};

pub mod didl;
pub mod time;

pub use didl::{build_didl_metadata, build_set_av_transport_uri_args, xml_escape, MediaDetails};
pub use time::{format_hms, parse_hms};

const AV_TRANSPORT: URN = URN::service("schemas-upnp-org", "AVTransport", 1);
const MEDIA_RENDERER: URN = URN::device("schemas-upnp-org", "MediaRenderer", 1);

#[derive(Debug, Clone)]
pub struct CastDevice {
    pub friendly_name: String,
    pub udn: String,
    pub location: String,
    pub device_type: String,
    device: Device,
    service: Service,
}

impl CastDevice {
    async fn action(&self, action: &str, payload: &str) -> Result<HashMap<String, String>> {
        self.service
            .action(self.device.url(), action, payload)
            .await
            .with_context(|| format!("UPnP action {action} failed on {}", self.friendly_name))
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PositionInfo {
    pub track: String,
    pub duration_secs: Option<u64>,
    pub position_secs: Option<u64>,
    pub rel_time: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TransportInfo {
    pub state: String,
    pub status: String,
    pub speed: String,
}

#[derive(Debug)]
pub struct CastSession {
    device: CastDevice,
    paused: AtomicBool,
}

impl CastSession {
    pub fn device(&self) -> &CastDevice {
        &self.device
    }

    pub fn is_paused(&self) -> bool {
        self.paused.load(Ordering::Relaxed)
    }

    pub async fn play(&self) -> Result<()> {
        self.device
            .action("Play", "<InstanceID>0</InstanceID><Speed>1</Speed>")
            .await?;
        self.paused.store(false, Ordering::Relaxed);
        Ok(())
    }

    pub async fn pause(&self) -> Result<()> {
        self.device
            .action("Pause", "<InstanceID>0</InstanceID>")
            .await?;
        self.paused.store(true, Ordering::Relaxed);
        Ok(())
    }

    pub async fn toggle_pause(&self) -> Result<bool> {
        if self.is_paused() {
            self.play().await?;
            Ok(false)
        } else {
            self.pause().await?;
            Ok(true)
        }
    }

    pub async fn stop(&self) -> Result<()> {
        self.device
            .action("Stop", "<InstanceID>0</InstanceID>")
            .await?;
        self.paused.store(false, Ordering::Relaxed);
        Ok(())
    }

    pub async fn seek(&self, position_secs: u64) -> Result<()> {
        let target = format_hms(position_secs);
        self.device
            .action(
                "Seek",
                &format!(
                    "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>{target}</Target>"
                ),
            )
            .await?;
        Ok(())
    }

    pub async fn get_transport_info(&self) -> Result<TransportInfo> {
        let response = self
            .device
            .action("GetTransportInfo", "<InstanceID>0</InstanceID>")
            .await?;

        Ok(TransportInfo {
            state: response
                .get("CurrentTransportState")
                .cloned()
                .unwrap_or_default(),
            status: response
                .get("CurrentTransportStatus")
                .cloned()
                .unwrap_or_default(),
            speed: response.get("CurrentSpeed").cloned().unwrap_or_default(),
        })
    }

    pub async fn get_position_info(&self) -> Result<PositionInfo> {
        let response = self
            .device
            .action("GetPositionInfo", "<InstanceID>0</InstanceID>")
            .await?;

        Ok(PositionInfo {
            track: response.get("Track").cloned().unwrap_or_default(),
            duration_secs: response
                .get("TrackDuration")
                .and_then(|value| parse_hms(value)),
            position_secs: response.get("RelTime").and_then(|value| parse_hms(value)),
            rel_time: response.get("RelTime").cloned().unwrap_or_default(),
        })
    }
}

#[derive(Debug, Default, Clone, Copy)]
pub struct CastManager;

impl CastManager {
    pub fn new() -> Self {
        Self
    }

    pub async fn discover_devices(&self, timeout: Duration) -> Result<Vec<CastDevice>> {
        discover_devices(timeout).await
    }

    pub async fn device_from_location(&self, location: &str) -> Result<CastDevice> {
        device_from_location(location).await
    }

    pub fn connect(&self, device: &CastDevice) -> CastSession {
        CastSession {
            device: device.clone(),
            paused: AtomicBool::new(false),
        }
    }

    pub async fn cast_url(
        &self,
        device: &CastDevice,
        stream_url: &str,
        title: &str,
        mime_type: &str,
        details: &MediaDetails,
    ) -> Result<CastSession> {
        let args = build_set_av_transport_uri_args(stream_url, title, mime_type, details);
        device.action("SetAVTransportURI", &args).await?;

        let session = self.connect(device);
        session.play().await?;
        Ok(session)
    }
}

pub async fn discover_devices(timeout: Duration) -> Result<Vec<CastDevice>> {
    let mut devices = discover_target(&SearchTarget::URN(AV_TRANSPORT.clone()), timeout).await?;

    if devices.is_empty() {
        devices = discover_target(&SearchTarget::URN(MEDIA_RENDERER.clone()), timeout).await?;
    }

    Ok(devices)
}

pub async fn device_from_location(location: &str) -> Result<CastDevice> {
    let uri = location
        .parse::<rupnp::http::Uri>()
        .with_context(|| format!("invalid renderer location {location:?}"))?;
    let device = Device::from_url_and_properties(uri, &["UDN"])
        .await
        .with_context(|| format!("failed to read renderer description from {location}"))?;

    cast_device_from_device(device)
        .with_context(|| format!("{location} exposes no AVTransport service"))
}

fn cast_device_from_device(device: Device) -> Option<CastDevice> {
    let service = device.find_service(&AV_TRANSPORT).cloned()?;

    let udn = device
        .get_extra_property("UDN")
        .map(str::to_string)
        .filter(|udn| !udn.is_empty())
        .unwrap_or_else(|| device.url().to_string());

    let friendly_name = if device.friendly_name().is_empty() {
        device.url().to_string()
    } else {
        device.friendly_name().to_string()
    };

    Some(CastDevice {
        friendly_name,
        udn,
        location: device.url().to_string(),
        device_type: device.device_type().to_string(),
        device,
        service,
    })
}

async fn discover_target(
    search_target: &SearchTarget,
    timeout: Duration,
) -> Result<Vec<CastDevice>> {
    const EXTRA_KEYS: &[&str] = &["UDN"];

    let stream = rupnp::discover_with_properties(search_target, timeout, None, EXTRA_KEYS)
        .await
        .context("SSDP discovery failed")?;
    let mut stream = std::pin::pin!(stream);
    let mut seen = HashSet::new();
    let mut devices = Vec::new();

    while let Some(result) = stream.next().await {
        let device = match result {
            Ok(device) => device,
            Err(err) => {
                tracing::debug!("skipping UPnP device: {err:#}");
                continue;
            }
        };

        let Some(device) = cast_device_from_device(device) else {
            continue;
        };

        if !seen.insert(device.udn.clone()) {
            continue;
        }

        devices.push(device);
    }

    Ok(devices)
}
