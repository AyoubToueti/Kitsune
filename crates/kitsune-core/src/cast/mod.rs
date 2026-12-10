use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use futures_util::StreamExt;
use rupnp::ssdp::{SearchTarget, URN};
use rupnp::{Device, Service};

pub mod didl;
pub mod firewall;
pub mod time;

pub use didl::{build_didl_metadata, build_set_av_transport_uri_args, xml_escape, MediaDetails};
pub use firewall::{
    cast_help_info, firewall_help, firewall_help_for, firewall_help_range, firewall_help_range_for,
    network_info, CastHelpInfo, CastNetworkInfo, FirewallHelp,
};
pub use time::{format_hms, parse_hms};

const AV_TRANSPORT: URN = URN::service("schemas-upnp-org", "AVTransport", 1);
const RENDERING_CONTROL: URN = URN::service("schemas-upnp-org", "RenderingControl", 1);
const MEDIA_RENDERER: URN = URN::device("schemas-upnp-org", "MediaRenderer", 1);
const ACTION_TIMEOUT: Duration = Duration::from_secs(4);
const SEEK_READY_TIMEOUT: Duration = Duration::from_secs(4);

#[derive(Debug, Clone)]
pub struct CastDevice {
    pub friendly_name: String,
    pub udn: String,
    pub location: String,
    pub device_type: String,
    device: Device,
    service: Service,
    rendering_control: Option<Service>,
}

impl CastDevice {
    async fn action(&self, action: &str, payload: &str) -> Result<HashMap<String, String>> {
        let response = tokio::time::timeout(
            ACTION_TIMEOUT,
            self.service.action(self.device.url(), action, payload),
        )
        .await
        .with_context(|| {
            format!(
                "UPnP action {action} timed out after {}s on {}",
                ACTION_TIMEOUT.as_secs(),
                self.friendly_name
            )
        })?;
        response.with_context(|| format!("UPnP action {action} failed on {}", self.friendly_name))
    }

    async fn rendering_action(
        &self,
        action: &str,
        payload: &str,
    ) -> Result<HashMap<String, String>> {
        let service = self.rendering_control.as_ref().with_context(|| {
            format!("{} exposes no RenderingControl service", self.friendly_name)
        })?;
        let response = tokio::time::timeout(
            ACTION_TIMEOUT,
            service.action(self.device.url(), action, payload),
        )
        .await
        .with_context(|| {
            format!(
                "UPnP rendering action {action} timed out after {}s on {}",
                ACTION_TIMEOUT.as_secs(),
                self.friendly_name
            )
        })?;
        response.with_context(|| {
            format!(
                "UPnP rendering action {action} failed on {}",
                self.friendly_name
            )
        })
    }

    pub fn supports_volume(&self) -> bool {
        self.rendering_control.is_some()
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
    last_position_secs: AtomicU64,
    last_duration_secs: AtomicU64,
    io: Arc<tokio::sync::Mutex<()>>,
}

#[derive(Debug, Clone, Default)]
pub struct CastSnapshot {
    pub position_secs: Option<u64>,
    pub duration_secs: Option<u64>,
    pub rel_time: String,
    pub state: String,
    pub status: String,
    pub speed: String,
    pub last_known_position_secs: u64,
}

impl CastSession {
    pub fn device(&self) -> &CastDevice {
        &self.device
    }

    pub fn is_paused(&self) -> bool {
        self.paused.load(Ordering::Relaxed)
    }

    pub fn last_known_position_secs(&self) -> u64 {
        self.last_position_secs.load(Ordering::Relaxed)
    }

    pub fn last_known_duration_secs(&self) -> u64 {
        self.last_duration_secs.load(Ordering::Relaxed)
    }

    fn remember_position(&self, position_secs: u64) {
        self.last_position_secs
            .store(position_secs, Ordering::Relaxed);
    }

    fn remember_duration(&self, duration_secs: u64) {
        if duration_secs > 0 {
            self.last_duration_secs
                .store(duration_secs, Ordering::Relaxed);
        }
    }

    async fn av_action_locked(
        &self,
        action: &str,
        payload: &str,
    ) -> Result<HashMap<String, String>> {
        self.device.action(action, payload).await
    }

    async fn play_locked(&self) -> Result<()> {
        self.av_action_locked("Play", "<InstanceID>0</InstanceID><Speed>1</Speed>")
            .await?;
        self.paused.store(false, Ordering::Relaxed);
        Ok(())
    }

    async fn pause_locked(&self) -> Result<()> {
        self.av_action_locked("Pause", "<InstanceID>0</InstanceID>")
            .await?;
        self.paused.store(true, Ordering::Relaxed);
        Ok(())
    }

    pub async fn play(&self) -> Result<()> {
        let _guard = self.io.lock().await;
        self.play_locked().await
    }

    pub async fn pause(&self) -> Result<()> {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);

        let last_error = loop {
            let result = {
                let _guard = self.io.lock().await;
                self.pause_locked().await
            };

            match result {
                Ok(()) => return Ok(()),
                Err(err) => {
                    if tokio::time::Instant::now() >= deadline {
                        break err;
                    }

                    // Renderers may advertise PLAYING a moment before Pause
                    // becomes legal. Retry only while the renderer still says
                    // it is playing.
                    match self.get_transport_info().await {
                        Ok(info) if info.state.contains("PLAYING") => {}
                        _ => break err,
                    }
                    tokio::time::sleep(Duration::from_millis(200)).await;
                }
            }
        };

        Err(last_error).context("renderer did not accept Pause")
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
        let _guard = self.io.lock().await;
        self.stop_locked().await
    }

    async fn stop_locked(&self) -> Result<()> {
        self.av_action_locked("Stop", "<InstanceID>0</InstanceID>")
            .await?;
        self.paused.store(false, Ordering::Relaxed);
        Ok(())
    }

    pub async fn seek(&self, position_secs: u64) -> Result<()> {
        let _guard = self.io.lock().await;
        self.seek_locked(position_secs).await
    }

    async fn seek_locked(&self, position_secs: u64) -> Result<()> {
        let target = format_hms(position_secs);
        self.av_action_locked(
            "Seek",
            &format!("<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>{target}</Target>"),
        )
        .await?;
        self.remember_position(position_secs);
        Ok(())
    }

    /// Renderers usually reject `Seek` while the new URI is still
    /// `TRANSITIONING`. Wait for a transport state that accepts a seek, then
    /// retry briefly instead of silently leaving playback at 00:00.
    ///
    /// Some renderers (notably BubbleUPnP's local renderer) stop playback if
    /// `Seek` arrives while paused. Resume, seek, and pause again in that
    /// case so a paused seek keeps both the position and the paused state.
    pub async fn seek_when_ready(&self, position_secs: u64) -> Result<()> {
        let deadline = tokio::time::Instant::now() + SEEK_READY_TIMEOUT;
        let mut last_error = None;

        loop {
            let state = match self.get_transport_info().await {
                Ok(info) => info.state,
                Err(err) => {
                    last_error = Some(err);
                    if tokio::time::Instant::now() >= deadline {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(250)).await;
                    continue;
                }
            };

            tracing::debug!(
                "seek_when_ready: target={position_secs}s state={state} paused={}",
                state.contains("PAUSED")
            );

            if state.contains("PAUSED") {
                return self.seek_while_paused(position_secs).await;
            }

            if state.contains("PLAYING") || state.contains("STOPPED") {
                match self.seek(position_secs).await {
                    Ok(()) => return Ok(()),
                    Err(err) => last_error = Some(err),
                }
            }

            if tokio::time::Instant::now() >= deadline {
                break;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        }

        if let Some(err) = last_error {
            return Err(err)
                .with_context(|| format!("renderer did not accept a seek to {position_secs}s"));
        }
        bail!("renderer was not ready for a seek to {position_secs}s")
    }

    async fn seek_while_paused(&self, position_secs: u64) -> Result<()> {
        self.play()
            .await
            .context("renderer did not resume for a paused seek")?;

        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        loop {
            let state = self.get_transport_info().await?.state;
            if state.contains("PLAYING") {
                break;
            }
            if tokio::time::Instant::now() >= deadline {
                bail!("renderer did not start playing before a paused seek (state {state})");
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }

        self.seek(position_secs).await.with_context(|| {
            format!("renderer did not accept a paused seek to {position_secs}s")
        })?;

        // Give the player a moment to apply the seek before pausing again.
        tokio::time::sleep(Duration::from_millis(300)).await;
        self.pause()
            .await
            .context("renderer did not pause after a paused seek")?;
        Ok(())
    }

    pub async fn get_transport_info(&self) -> Result<TransportInfo> {
        let _guard = self.io.lock().await;
        self.get_transport_info_locked().await
    }

    async fn get_transport_info_locked(&self) -> Result<TransportInfo> {
        let response = self
            .av_action_locked("GetTransportInfo", "<InstanceID>0</InstanceID>")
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
        let _guard = self.io.lock().await;
        self.get_position_info_locked().await
    }

    async fn get_position_info_locked(&self) -> Result<PositionInfo> {
        let response = self
            .av_action_locked("GetPositionInfo", "<InstanceID>0</InstanceID>")
            .await?;

        let info = PositionInfo {
            track: response.get("Track").cloned().unwrap_or_default(),
            duration_secs: response
                .get("TrackDuration")
                .and_then(|value| parse_hms(value)),
            position_secs: response.get("RelTime").and_then(|value| parse_hms(value)),
            rel_time: response.get("RelTime").cloned().unwrap_or_default(),
        };

        if let Some(position_secs) = info.position_secs {
            // A renderer resets RelTime to zero on Stop. Do not let that
            // overwrite the last real clock while the cast is still active;
            // an explicit seek to zero records zero itself.
            if position_secs > 0 || self.last_known_position_secs() == 0 {
                self.remember_position(position_secs);
            }
        }
        if let Some(duration_secs) = info.duration_secs {
            self.remember_duration(duration_secs);
        }

        Ok(info)
    }

    /// One serialized poll for the HUD. Position and transport are read back
    /// to back so a control action cannot slip between them.
    pub async fn snapshot(&self) -> CastSnapshot {
        let _guard = self.io.lock().await;
        let position = self.get_position_info_locked().await;
        let transport = self.get_transport_info_locked().await;

        if let Err(err) = &position {
            tracing::debug!("cast position poll failed: {err:#}");
        }
        if let Err(err) = &transport {
            tracing::debug!("cast transport poll failed: {err:#}");
        }

        CastSnapshot {
            position_secs: position.as_ref().ok().and_then(|info| info.position_secs),
            duration_secs: position.as_ref().ok().and_then(|info| info.duration_secs),
            rel_time: position
                .as_ref()
                .map(|info| info.rel_time.clone())
                .unwrap_or_default(),
            state: transport
                .as_ref()
                .map(|info| info.state.clone())
                .unwrap_or_default(),
            status: transport
                .as_ref()
                .map(|info| info.status.clone())
                .unwrap_or_default(),
            speed: transport
                .as_ref()
                .map(|info| info.speed.clone())
                .unwrap_or_default(),
            last_known_position_secs: self.last_known_position_secs(),
        }
    }

    /// Read the renderer clock and send Stop in the same critical section.
    /// If the final read is unavailable or reset to zero, hand back the last
    /// position cached during polling or seeking.
    pub async fn stop_and_report(&self) -> Result<u64> {
        let _guard = self.io.lock().await;
        let fresh = self
            .get_position_info_locked()
            .await
            .ok()
            .and_then(|info| info.position_secs);
        let position = handback_position(fresh, self.last_known_position_secs());
        self.stop_locked().await?;
        Ok(position)
    }

    pub fn supports_volume(&self) -> bool {
        self.device.supports_volume()
    }

    pub async fn get_volume(&self) -> Result<Option<u8>> {
        if !self.supports_volume() {
            return Ok(None);
        }
        let _guard = self.io.lock().await;
        let response = self
            .device
            .rendering_action(
                "GetVolume",
                "<InstanceID>0</InstanceID><Channel>Master</Channel>",
            )
            .await?;
        Ok(response
            .get("CurrentVolume")
            .and_then(|value| value.trim().parse::<u8>().ok()))
    }

    pub async fn set_volume(&self, volume: u8) -> Result<()> {
        if !self.supports_volume() {
            return Ok(());
        }
        let volume = volume.min(100);
        let _guard = self.io.lock().await;
        self.device
            .rendering_action(
                "SetVolume",
                &format!(
                    "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>{volume}</DesiredVolume>"
                ),
            )
            .await?;
        Ok(())
    }

    pub async fn get_mute(&self) -> Result<Option<bool>> {
        if !self.supports_volume() {
            return Ok(None);
        }
        let _guard = self.io.lock().await;
        let response = self
            .device
            .rendering_action(
                "GetMute",
                "<InstanceID>0</InstanceID><Channel>Master</Channel>",
            )
            .await?;
        Ok(response
            .get("CurrentMute")
            .and_then(|value| parse_upnp_bool(value)))
    }

    pub async fn set_mute(&self, muted: bool) -> Result<()> {
        if !self.supports_volume() {
            return Ok(());
        }
        let desired = u8::from(muted);
        let _guard = self.io.lock().await;
        self.device
            .rendering_action(
                "SetMute",
                &format!(
                    "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredMute>{desired}</DesiredMute>"
                ),
            )
            .await?;
        Ok(())
    }
}

fn handback_position(fresh: Option<u64>, cached: u64) -> u64 {
    match fresh {
        Some(position) if position > 0 => position,
        _ if cached > 0 => cached,
        Some(position) => position,
        None => cached,
    }
}

fn parse_upnp_bool(value: &str) -> Option<bool> {
    match value.trim().to_ascii_lowercase().as_str() {
        "1" | "true" | "yes" => Some(true),
        "0" | "false" | "no" => Some(false),
        _ => None,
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
            last_position_secs: AtomicU64::new(0),
            last_duration_secs: AtomicU64::new(0),
            io: Arc::new(tokio::sync::Mutex::new(())),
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
    let rendering_control = device.find_service(&RENDERING_CONTROL).cloned();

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
        rendering_control,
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

#[cfg(test)]
mod tests {
    use super::{handback_position, parse_upnp_bool};

    #[test]
    fn upnp_bool_accepts_common_spellings() {
        assert_eq!(parse_upnp_bool("1"), Some(true));
        assert_eq!(parse_upnp_bool("true"), Some(true));
        assert_eq!(parse_upnp_bool(" YES "), Some(true));
        assert_eq!(parse_upnp_bool("0"), Some(false));
        assert_eq!(parse_upnp_bool("false"), Some(false));
        assert_eq!(parse_upnp_bool("No\n"), Some(false));
        assert_eq!(parse_upnp_bool(""), None);
        assert_eq!(parse_upnp_bool("2"), None);
    }

    #[test]
    fn stop_handback_keeps_the_last_real_position() {
        assert_eq!(handback_position(Some(321), 120), 321);
        assert_eq!(handback_position(Some(0), 120), 120);
        assert_eq!(handback_position(None, 120), 120);
        assert_eq!(handback_position(Some(0), 0), 0);
        assert_eq!(handback_position(None, 0), 0);
    }
}
