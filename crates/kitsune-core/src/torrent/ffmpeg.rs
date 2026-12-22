use std::io;
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use axum::body::{Body, Bytes};
use futures_util::stream;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::process::{Child, Command};

use super::http_bridge::{stream_url_for, with_start_param};

const PROBE_TIMEOUT: Duration = Duration::from_secs(20);
const SUBTITLE_EXTRACT_TIMEOUT: Duration = Duration::from_secs(600);
const COPY_BUF_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum SubtitleSource {
    Embedded,
    External,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EmbeddedAudio {
    pub stream_index: usize,
    pub codec: String,
    pub language: Option<String>,
    pub title: Option<String>,
    pub channels: Option<u32>,
    pub default: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EmbeddedSubtitle {
    pub stream_index: usize,
    pub codec: String,
    pub language: Option<String>,
    pub title: Option<String>,
    pub default: bool,
    pub forced: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SubtitleTrack {
    pub id: String,
    pub label: String,
    pub language: Option<String>,
    pub source: SubtitleSource,
    pub stream_index: Option<usize>,
    pub file_idx: Option<usize>,
    pub default: bool,
    pub forced: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioTrack {
    pub id: String,
    pub label: String,
    pub language: Option<String>,
    pub stream_index: usize,
    pub codec: String,
    pub channels: Option<u32>,
    pub default: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaTracks {
    pub audio: Vec<AudioTrack>,
    pub subtitles: Vec<SubtitleTrack>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AudioSelection {
    Auto,
    Embedded { stream_index: usize },
}

impl AudioSelection {
    pub fn parse(value: &str) -> Result<Self> {
        let value = value.trim().to_ascii_lowercase();
        match value.as_str() {
            "" | "auto" | "default" => Ok(Self::Auto),
            _ => {
                if let Some(stream) = value.strip_prefix("embedded:") {
                    return Ok(Self::Embedded {
                        stream_index: stream
                            .parse()
                            .with_context(|| format!("invalid embedded audio id {value:?}"))?,
                    });
                }
                bail!("unknown audio selection {value:?}")
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SubtitleSelection {
    Auto,
    Off,
    Embedded { stream_index: usize },
    External { file_idx: usize },
}

impl SubtitleSelection {
    pub fn parse(value: &str) -> Result<Self> {
        let value = value.trim().to_ascii_lowercase();
        match value.as_str() {
            "" | "off" | "none" => Ok(Self::Off),
            "auto" => Ok(Self::Auto),
            _ => {
                if let Some(stream) = value.strip_prefix("embedded:") {
                    return Ok(Self::Embedded {
                        stream_index: stream
                            .parse()
                            .with_context(|| format!("invalid embedded subtitle id {value:?}"))?,
                    });
                }
                if let Some(file) = value.strip_prefix("external:") {
                    return Ok(Self::External {
                        file_idx: file
                            .parse()
                            .with_context(|| format!("invalid external subtitle id {value:?}"))?,
                    });
                }
                bail!("unknown subtitle selection {value:?}")
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MediaProbe {
    pub format_name: String,
    pub duration_secs: Option<u64>,
    pub video_codec: Option<String>,
    pub audio_codec: Option<String>,
    pub audio_streams: Vec<EmbeddedAudio>,
    pub has_text_subtitle: bool,
    pub subtitle_streams: Vec<EmbeddedSubtitle>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChromecastMode {
    Direct,
    Remux,
}

#[derive(Debug, Deserialize)]
struct ProbeOutput {
    #[serde(default)]
    streams: Vec<ProbeStream>,
    format: Option<ProbeFormat>,
}

#[derive(Debug, Deserialize)]
struct ProbeStream {
    #[serde(default)]
    index: usize,
    #[serde(default)]
    codec_type: String,
    codec_name: Option<String>,
    channels: Option<u32>,
    #[serde(default)]
    tags: ProbeTags,
    #[serde(default)]
    disposition: ProbeDisposition,
}

#[derive(Debug, Default, Deserialize)]
struct ProbeTags {
    language: Option<String>,
    title: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
struct ProbeDisposition {
    #[serde(default, rename = "default")]
    is_default: u8,
    #[serde(default)]
    forced: u8,
}

#[derive(Debug, Deserialize)]
struct ProbeFormat {
    #[serde(default)]
    format_name: String,
    duration: Option<String>,
}

pub fn parse_probe_json(json: &str) -> Result<MediaProbe> {
    let output: ProbeOutput = serde_json::from_str(json).context("invalid ffprobe JSON")?;
    let format = output.format.unwrap_or(ProbeFormat {
        format_name: String::new(),
        duration: None,
    });
    let video_codec = output
        .streams
        .iter()
        .find(|stream| stream.codec_type == "video")
        .and_then(|stream| stream.codec_name.clone());
    let audio_streams = output
        .streams
        .iter()
        .filter_map(|stream| {
            if stream.codec_type != "audio" {
                return None;
            }
            Some(EmbeddedAudio {
                stream_index: stream.index,
                codec: stream.codec_name.clone().unwrap_or_default(),
                language: stream
                    .tags
                    .language
                    .clone()
                    .filter(|value| !value.trim().is_empty()),
                title: stream
                    .tags
                    .title
                    .clone()
                    .filter(|value| !value.trim().is_empty()),
                channels: stream.channels,
                default: stream.disposition.is_default != 0,
            })
        })
        .collect::<Vec<_>>();
    let audio_codec = audio_streams.first().map(|stream| stream.codec.clone());
    let subtitle_streams = output
        .streams
        .iter()
        .filter_map(|stream| {
            if stream.codec_type != "subtitle" {
                return None;
            }
            let codec = stream.codec_name.as_deref()?;
            if !is_text_subtitle_codec(codec) {
                return None;
            }
            Some(EmbeddedSubtitle {
                stream_index: stream.index,
                codec: codec.to_string(),
                language: stream
                    .tags
                    .language
                    .clone()
                    .filter(|value| !value.trim().is_empty()),
                title: stream
                    .tags
                    .title
                    .clone()
                    .filter(|value| !value.trim().is_empty()),
                default: stream.disposition.is_default != 0,
                forced: stream.disposition.forced != 0,
            })
        })
        .collect::<Vec<_>>();
    let has_text_subtitle = !subtitle_streams.is_empty();

    Ok(MediaProbe {
        format_name: format.format_name,
        duration_secs: format
            .duration
            .and_then(|value| value.parse::<f64>().ok())
            .filter(|value| value.is_finite() && *value > 0.0)
            .map(|value| value.round() as u64),
        video_codec,
        audio_codec,
        audio_streams,
        has_text_subtitle,
        subtitle_streams,
    })
}

fn is_text_subtitle_codec(codec: &str) -> bool {
    matches!(
        codec,
        "subrip" | "srt" | "ass" | "ssa" | "webvtt" | "mov_text" | "text"
    )
}

fn format_contains(format_name: &str, wanted: &str) -> bool {
    format_name
        .split(',')
        .any(|part| part.eq_ignore_ascii_case(wanted))
}

fn extension(name: &str) -> String {
    Path::new(name)
        .extension()
        .and_then(|extension| extension.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase()
}

pub fn is_direct_playable(probe: &MediaProbe, filename: &str) -> bool {
    is_direct_playable_with_audio(probe, filename, None)
}

pub fn is_direct_playable_with_audio(
    probe: &MediaProbe,
    filename: &str,
    audio: Option<&AudioTrack>,
) -> bool {
    let extension = extension(filename);
    let mp4_container =
        format_contains(&probe.format_name, "mp4") && matches!(extension.as_str(), "mp4" | "m4v");
    let h264 = probe.video_codec.as_deref() == Some("h264");
    let audio_ok = match audio {
        Some(track) => track.codec == "aac",
        None => matches!(probe.audio_codec.as_deref(), None | Some("aac")),
    };
    mp4_container && h264 && audio_ok
}

pub fn chromecast_mode(probe: &MediaProbe, filename: &str) -> Result<ChromecastMode> {
    chromecast_mode_with_audio(probe, filename, None)
}

pub fn chromecast_mode_with_audio(
    probe: &MediaProbe,
    filename: &str,
    audio: Option<&AudioTrack>,
) -> Result<ChromecastMode> {
    let Some(video_codec) = probe.video_codec.as_deref() else {
        bail!("no video stream found");
    };

    if !matches!(video_codec, "h264" | "hevc" | "av1") {
        bail!("Chromecast cannot play the {video_codec} video codec");
    }

    if is_direct_playable_with_audio(probe, filename, audio) {
        Ok(ChromecastMode::Direct)
    } else {
        Ok(ChromecastMode::Remux)
    }
}

pub async fn probe_url(url: &str) -> Result<MediaProbe> {
    let output = tokio::time::timeout(
        PROBE_TIMEOUT,
        Command::new("ffprobe")
            .args([
                "-v",
                "error",
                "-show_entries",
                "stream=index,codec_type,codec_name,channels:stream_tags=language,title:stream_disposition=default,forced:format=format_name,duration",
                "-of",
                "json",
                url,
            ])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .context("ffprobe timed out")?
    .context("failed to run ffprobe; install ffmpeg")?;

    if !output.status.success() {
        bail!(
            "ffprobe failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }

    parse_probe_json(&String::from_utf8_lossy(&output.stdout))
}

/// Find the latest video keyframe at or before `at_secs`, rounded up to a whole
/// second so ffmpeg's input seek lands on that same keyframe. `None` means the
/// source has no usable keyframe information.
pub async fn keyframe_start_before(url: &str, at_secs: u64) -> Result<Option<u64>> {
    if at_secs == 0 {
        return Ok(Some(0));
    }
    let output = tokio::time::timeout(
        PROBE_TIMEOUT,
        Command::new("ffprobe")
            .args([
                "-v",
                "error",
                "-select_streams",
                "v:0",
                "-skip_frame",
                "nokey",
                "-read_intervals",
                &format!("{at_secs}%+#1"),
                "-show_entries",
                "frame=pts_time",
                "-of",
                "default=nw=1:nk=1",
                url,
            ])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .context("ffprobe keyframe lookup timed out")?
    .context("failed to run ffprobe; install ffmpeg")?;

    if !output.status.success() {
        bail!(
            "ffprobe keyframe lookup failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }

    let Some(pts) = String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .and_then(|line| line.parse::<f64>().ok())
    else {
        return Ok(None);
    };
    if !pts.is_finite() || pts < 0.0 {
        return Ok(None);
    }
    let aligned = pts.ceil() as u64;
    Ok(Some(aligned.min(at_secs)))
}

pub fn remux_args(source_url: &str, start_secs: u64) -> Vec<String> {
    remux_args_for_audio(source_url, start_secs, None)
}

pub fn remux_args_for_audio(
    source_url: &str,
    start_secs: u64,
    audio_stream_index: Option<usize>,
) -> Vec<String> {
    let mut args = vec!["-nostdin".into(), "-hide_banner".into(), "-loglevel".into()];
    args.push("error".into());
    if start_secs > 0 {
        args.push("-seek_timestamp".into());
        args.push("1".into());
        args.push("-ss".into());
        args.push(start_secs.to_string());
        // Video is copied, so it can only start on a keyframe. Without this
        // the audio is trimmed to the exact second instead, leaving a gap
        // that the Chromecast plays straight through: audio ahead of video.
        args.push("-noaccurate_seek".into());
    }
    let audio_map = audio_stream_index
        .map(|stream_index| format!("0:{stream_index}"))
        .unwrap_or_else(|| "0:a:0?".to_string());
    args.extend([
        "-i".into(),
        source_url.to_string(),
        "-map".into(),
        "0:v:0".into(),
        "-map".into(),
        audio_map,
        "-c:v".into(),
        "copy".into(),
        "-c:a".into(),
        "aac".into(),
        "-b:a".into(),
        "192k".into(),
        "-ac".into(),
        "2".into(),
        "-movflags".into(),
        "frag_keyframe+empty_moov+default_base_moof".into(),
        "-f".into(),
        "mp4".into(),
        "pipe:1".into(),
    ]);
    args
}

/// Where a copied video stream really starts when asked to start at
/// `start_secs`: the timestamp of the keyframe at or before it. Subtitles
/// must be cut at this same point to line up with the video. Falls back to
/// `start_secs` if it cannot be read.
pub async fn keyframe_before(video_url: &str, start_secs: u64) -> f64 {
    let requested = start_secs as f64;
    if start_secs == 0 {
        return requested;
    }
    let probe = Command::new("ffprobe")
        .args(["-v", "error", "-select_streams", "v:0", "-read_intervals"])
        .arg(format!("{start_secs}%+#1"))
        .args(["-show_entries", "packet=pts_time", "-of", "csv=p=0"])
        .arg(video_url)
        .kill_on_drop(true)
        .output();
    let Ok(Ok(output)) = tokio::time::timeout(SUBTITLE_EXTRACT_TIMEOUT, probe).await else {
        return requested;
    };
    String::from_utf8_lossy(&output.stdout)
        .split([',', '\n', '\r'])
        .find_map(|field| field.parse::<f64>().ok())
        .filter(|keyframe| *keyframe >= 0.0 && *keyframe <= requested)
        .unwrap_or(requested)
}

pub fn subtitle_args(source_url: &str, stream_index: usize, start_secs: f64) -> Vec<String> {
    let mut args = vec!["-nostdin".into(), "-hide_banner".into(), "-loglevel".into()];
    args.push("error".into());
    if start_secs > 0.0 {
        args.push("-seek_timestamp".into());
        args.push("1".into());
        args.push("-ss".into());
        args.push(start_secs.to_string());
    }
    args.extend(["-i".into(), source_url.to_string()]);
    if start_secs > 0.0 {
        // The input seek can still hand over a line from before the start.
        // ffmpeg would then shift every cue later to keep that one at zero or
        // above; dropping it on the output side keeps the timing true.
        args.push("-ss".into());
        args.push("0".into());
    }
    args.extend([
        "-map".into(),
        format!("0:{stream_index}"),
        "-c:s".into(),
        "webvtt".into(),
        // Hand each cue over as it is read, not when a 32 KiB buffer fills.
        "-flush_packets".into(),
        "1".into(),
        "-f".into(),
        "webvtt".into(),
        "pipe:1".into(),
    ]);
    args
}

pub fn find_external_subtitle(
    files: &[(usize, String, u64)],
    video_file_idx: usize,
    video_name: &str,
) -> Option<(usize, String)> {
    find_external_subtitles(files, video_file_idx, video_name)
        .into_iter()
        .next()
}

pub fn find_external_subtitles(
    files: &[(usize, String, u64)],
    video_file_idx: usize,
    video_name: &str,
) -> Vec<(usize, String)> {
    let video_stem = Path::new(video_name)
        .file_stem()
        .and_then(|stem| stem.to_str())
        .unwrap_or(video_name)
        .to_ascii_lowercase();

    files
        .iter()
        .filter(|(idx, name, _)| *idx != video_file_idx && is_subtitle_file(name))
        .filter(|(_, name, _)| {
            let Some(stem) = Path::new(name)
                .file_stem()
                .and_then(|stem| stem.to_str())
                .map(str::to_ascii_lowercase)
            else {
                return false;
            };
            stem == video_stem
                || stem.strip_prefix(&video_stem).is_some_and(|rest| {
                    rest.starts_with('.')
                        || rest.starts_with('_')
                        || rest.starts_with('-')
                        || rest.starts_with(' ')
                })
        })
        .map(|(idx, name, _)| (*idx, name.clone()))
        .collect()
}

pub fn collect_audio_tracks(probe: &MediaProbe) -> Vec<AudioTrack> {
    probe
        .audio_streams
        .iter()
        .enumerate()
        .map(|(ordinal, audio)| {
            let language = audio
                .language
                .as_deref()
                .map(bcp47_language)
                .filter(|value| !value.is_empty());
            let name = audio
                .title
                .clone()
                .or_else(|| language.as_deref().map(language_display))
                .unwrap_or_else(|| format!("Audio {}", ordinal + 1));
            let mut label = format!("{name} · {}", audio.codec.to_ascii_uppercase());
            if let Some(channels) = audio.channels {
                label.push_str(&format!(" · {channels}ch"));
            }
            if audio.default {
                label.push_str(" · default");
            }
            AudioTrack {
                id: format!("embedded:{}", audio.stream_index),
                label,
                language,
                stream_index: audio.stream_index,
                codec: audio.codec.clone(),
                channels: audio.channels,
                default: audio.default,
            }
        })
        .collect()
}

pub fn default_audio_track(tracks: &[AudioTrack]) -> Option<&AudioTrack> {
    tracks
        .iter()
        .find(|track| track.default)
        .or_else(|| tracks.first())
}

pub fn resolve_audio_selection(
    selection: AudioSelection,
    tracks: &[AudioTrack],
) -> Result<Option<AudioTrack>> {
    match selection {
        AudioSelection::Auto => Ok(default_audio_track(tracks).cloned()),
        AudioSelection::Embedded { stream_index } => {
            let found = tracks
                .iter()
                .find(|track| track.stream_index == stream_index)
                .cloned();
            if found.is_none() {
                bail!("embedded audio stream {stream_index} is not available");
            }
            Ok(found)
        }
    }
}

pub fn collect_subtitle_tracks(
    probe: &MediaProbe,
    files: &[(usize, String, u64)],
    video_file_idx: usize,
    video_name: &str,
) -> Vec<SubtitleTrack> {
    let mut tracks = Vec::new();

    for (ordinal, subtitle) in probe.subtitle_streams.iter().enumerate() {
        let language = subtitle
            .language
            .as_deref()
            .map(bcp47_language)
            .filter(|value| !value.is_empty());
        let name = subtitle
            .title
            .clone()
            .or_else(|| language.as_deref().map(language_display))
            .unwrap_or_else(|| format!("Subtitle {}", ordinal + 1));
        let mut label = format!("{name} · {}", subtitle.codec.to_ascii_uppercase());
        if subtitle.default {
            label.push_str(" · default");
        }
        if subtitle.forced {
            label.push_str(" · forced");
        }
        tracks.push(SubtitleTrack {
            id: format!("embedded:{}", subtitle.stream_index),
            label,
            language,
            source: SubtitleSource::Embedded,
            stream_index: Some(subtitle.stream_index),
            file_idx: None,
            default: subtitle.default,
            forced: subtitle.forced,
        });
    }

    let external = find_external_subtitles(files, video_file_idx, video_name);
    let external_count = external.len();
    for (file_idx, name) in external {
        let language = external_language(&name);
        let display = language
            .as_deref()
            .map(language_display)
            .unwrap_or_else(|| {
                Path::new(&name)
                    .file_name()
                    .and_then(|value| value.to_str())
                    .unwrap_or(&name)
                    .to_string()
            });
        let label = if language.is_some() {
            format!("{display} · external · sidecar")
        } else {
            format!("{display} · external")
        };
        tracks.push(SubtitleTrack {
            id: format!("external:{file_idx}"),
            label,
            language,
            source: SubtitleSource::External,
            stream_index: None,
            file_idx: Some(file_idx),
            default: tracks.is_empty() && external_count > 0,
            forced: false,
        });
    }

    tracks
}

pub fn default_subtitle_track(tracks: &[SubtitleTrack]) -> Option<&SubtitleTrack> {
    tracks
        .iter()
        .find(|track| track.default)
        .or_else(|| tracks.first())
}

pub fn resolve_subtitle_selection(
    selection: SubtitleSelection,
    tracks: &[SubtitleTrack],
) -> Result<Option<SubtitleTrack>> {
    match selection {
        SubtitleSelection::Auto => Ok(default_subtitle_track(tracks).cloned()),
        SubtitleSelection::Off => Ok(None),
        SubtitleSelection::Embedded { stream_index } => {
            let found = tracks
                .iter()
                .find(|track| {
                    track.source == SubtitleSource::Embedded
                        && track.stream_index == Some(stream_index)
                })
                .cloned();
            if found.is_none() {
                bail!("embedded subtitle stream {stream_index} is not available");
            }
            Ok(found)
        }
        SubtitleSelection::External { file_idx } => {
            let found = tracks
                .iter()
                .find(|track| {
                    track.source == SubtitleSource::External && track.file_idx == Some(file_idx)
                })
                .cloned();
            if found.is_none() {
                bail!("external subtitle file {file_idx} is not available");
            }
            Ok(found)
        }
    }
}

fn bcp47_language(code: &str) -> String {
    match code.trim().to_ascii_lowercase().as_str() {
        "eng" | "en" => "en",
        "jpn" | "ja" => "ja",
        "fre" | "fra" | "fr" => "fr",
        "ger" | "deu" | "de" => "de",
        "spa" | "es" => "es",
        "por" | "pt" => "pt",
        "ita" | "it" => "it",
        "rus" | "ru" => "ru",
        "chi" | "zho" | "zh" => "zh",
        "kor" | "ko" => "ko",
        "ara" | "ar" => "ar",
        "hin" | "hi" => "hi",
        "und" => "und",
        other => other,
    }
    .to_string()
}

fn language_display(code: &str) -> String {
    match code {
        "en" => "English",
        "ja" => "Japanese",
        "fr" => "French",
        "de" => "German",
        "es" => "Spanish",
        "pt" => "Portuguese",
        "it" => "Italian",
        "ru" => "Russian",
        "zh" => "Chinese",
        "ko" => "Korean",
        "ar" => "Arabic",
        "hi" => "Hindi",
        "und" => "Unknown",
        other => other,
    }
    .to_string()
}

fn external_language(name: &str) -> Option<String> {
    let stem = Path::new(name).file_stem()?.to_str()?;
    let suffix = stem.rsplit(['.', '_', '-']).next()?;
    if (2..=3).contains(&suffix.len()) && suffix.chars().all(|ch| ch.is_ascii_alphabetic()) {
        let code = bcp47_language(suffix);
        Some(code).filter(|code| !code.is_empty())
    } else {
        None
    }
}

pub fn is_subtitle_file(name: &str) -> bool {
    matches!(
        extension(name).as_str(),
        "srt" | "vtt" | "ass" | "ssa" | "sub"
    )
}

pub fn source_url(port: u16, torrent_id: usize, file_idx: usize) -> String {
    stream_url_for("127.0.0.1", port, torrent_id, file_idx, None)
}

fn spawn_process(mut command: Command, what: &str) -> Result<Body> {
    let mut child = command
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .with_context(|| format!("failed to start {what}; install ffmpeg"))?;
    let stdout = child
        .stdout
        .take()
        .context("ffmpeg stdout was not captured")?;
    if let Some(stderr) = child.stderr.take() {
        let process = what.to_string();
        tokio::spawn(async move {
            let mut lines = BufReader::new(stderr).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                if !line.trim().is_empty() {
                    tracing::warn!(process = %process, "media process: {line}");
                }
            }
        });
    }
    Ok(process_body(child, stdout, what))
}

fn process_body(child: Child, stdout: tokio::process::ChildStdout, what: &str) -> Body {
    let process = what.to_string();
    let stream = stream::unfold(
        (child, stdout, process),
        |(mut child, mut stdout, process)| async move {
            let mut buffer = vec![0u8; COPY_BUF_BYTES];
            match stdout.read(&mut buffer).await {
                Ok(0) => {
                    match child.wait().await {
                        Ok(status) if !status.success() => {
                            tracing::warn!(process = %process, "media process exited with {status}");
                        }
                        Ok(_) => {}
                        Err(err) => {
                            tracing::warn!(process = %process, "media process wait failed: {err}");
                        }
                    }
                    None
                }
                Ok(read) => {
                    buffer.truncate(read);
                    Some((Ok(Bytes::from(buffer)), (child, stdout, process)))
                }
                Err(err) => {
                    let _ = child.start_kill();
                    let _ = child.wait().await;
                    Some((Err(err), (child, stdout, process)))
                }
            }
        },
    );
    Body::from_stream(stream)
}

pub fn remux_body(source_url: &str, start_secs: u64) -> Result<Body> {
    remux_body_for_audio(source_url, start_secs, None)
}

pub fn remux_body_for_audio(
    source_url: &str,
    start_secs: u64,
    audio_stream_index: Option<usize>,
) -> Result<Body> {
    let mut command = Command::new("ffmpeg");
    command.args(remux_args_for_audio(
        source_url,
        start_secs,
        audio_stream_index,
    ));
    spawn_process(command, "ffmpeg")
}

pub fn subtitle_body(source_url: &str, stream_index: usize, start_secs: f64) -> Result<Body> {
    let mut command = Command::new("ffmpeg");
    command.args(subtitle_args(source_url, stream_index, start_secs));
    spawn_process(command, "ffmpeg")
}

pub async fn extract_subtitle(
    source_url: &str,
    stream_index: usize,
    start_secs: f64,
) -> Result<Vec<u8>> {
    let output = tokio::time::timeout(
        SUBTITLE_EXTRACT_TIMEOUT,
        Command::new("ffmpeg")
            .args(subtitle_args(source_url, stream_index, start_secs))
            .kill_on_drop(true)
            .output(),
    )
    .await
    .context("subtitle extraction timed out")?
    .context("failed to run ffmpeg; install ffmpeg")?;

    if !output.status.success() {
        bail!(
            "subtitle extraction failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }
    if !String::from_utf8_lossy(&output.stdout)
        .trim_start()
        .starts_with("WEBVTT")
    {
        bail!("subtitle extraction did not produce WebVTT");
    }

    Ok(output.stdout)
}

pub fn remux_url(source_url: &str, start_secs: u64) -> String {
    with_start_param(source_url, start_secs)
}

pub fn io_error(message: impl Into<String>) -> io::Error {
    io::Error::other(message.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    const PROBE: &str = r#"{
        "streams": [
            {"codec_type":"video","codec_name":"h264"},
            {"codec_type":"audio","codec_name":"aac"},
            {"codec_type":"subtitle","codec_name":"subrip"}
        ],
        "format": {"format_name":"mov,mp4,m4a,3gp,3g2,mj2","duration":"123.45"}
    }"#;

    const MULTI_AUDIO_PROBE: &str = r#"{
        "streams": [
            {"index":0,"codec_type":"video","codec_name":"h264"},
            {"index":1,"codec_type":"audio","codec_name":"aac","channels":2,
             "tags":{"language":"eng","title":"English Stereo"}},
            {"index":2,"codec_type":"audio","codec_name":"ac3","channels":6,
             "tags":{"language":"jpn"},"disposition":{"default":1}},
            {"index":3,"codec_type":"audio","codec_name":"aac","channels":2,
             "tags":{"language":"fre"}}
        ],
        "format": {"format_name":"matroska,webm","duration":"123.45"}
    }"#;

    #[test]
    fn parses_probe_streams_and_duration() {
        let probe = parse_probe_json(PROBE).unwrap();
        assert_eq!(probe.video_codec.as_deref(), Some("h264"));
        assert_eq!(probe.audio_codec.as_deref(), Some("aac"));
        assert_eq!(probe.duration_secs, Some(123));
        assert!(probe.has_text_subtitle);
        assert_eq!(probe.audio_streams.len(), 1);
    }

    #[test]
    fn collects_audio_tracks_and_resolves_default() {
        let probe = parse_probe_json(MULTI_AUDIO_PROBE).unwrap();
        let tracks = collect_audio_tracks(&probe);
        assert_eq!(tracks.len(), 3);
        assert_eq!(tracks[0].id, "embedded:1");
        assert_eq!(tracks[0].label, "English Stereo · AAC · 2ch");
        assert_eq!(tracks[1].id, "embedded:2");
        assert_eq!(tracks[1].label, "Japanese · AC3 · 6ch · default");
        assert_eq!(tracks[2].language.as_deref(), Some("fr"));

        let default = resolve_audio_selection(AudioSelection::Auto, &tracks)
            .unwrap()
            .unwrap();
        assert_eq!(default.stream_index, 2);

        let selected =
            resolve_audio_selection(AudioSelection::Embedded { stream_index: 3 }, &tracks)
                .unwrap()
                .unwrap();
        assert_eq!(selected.stream_index, 3);
        assert!(
            resolve_audio_selection(AudioSelection::Embedded { stream_index: 9 }, &tracks,)
                .is_err()
        );
    }

    #[test]
    fn parses_audio_selection_ids() {
        assert_eq!(AudioSelection::parse("auto").unwrap(), AudioSelection::Auto);
        assert_eq!(
            AudioSelection::parse("embedded:2").unwrap(),
            AudioSelection::Embedded { stream_index: 2 }
        );
        assert!(AudioSelection::parse("0:a:1").is_err());
    }

    #[test]
    fn bitmap_subtitles_are_not_offered_as_webvtt() {
        let probe = parse_probe_json(
            r#"{"streams":[{"codec_type":"video","codec_name":"h264"},{"codec_type":"subtitle","codec_name":"hdmv_pgs_subtitle"}],"format":{"format_name":"matroska,webm"}}"#,
        )
        .unwrap();
        assert!(!probe.has_text_subtitle);
    }

    #[test]
    fn direct_play_requires_mp4_h264_and_aac() {
        let probe = parse_probe_json(PROBE).unwrap();
        assert!(is_direct_playable(&probe, "episode.mp4"));
        assert!(!is_direct_playable(&probe, "episode.mkv"));
    }

    #[test]
    fn direct_play_checks_selected_audio_codec() {
        let mut probe = parse_probe_json(MULTI_AUDIO_PROBE).unwrap();
        probe.format_name = "mp4".to_string();
        let tracks = collect_audio_tracks(&probe);
        assert!(is_direct_playable_with_audio(
            &probe,
            "episode.mp4",
            Some(&tracks[0])
        ));
        assert!(!is_direct_playable_with_audio(
            &probe,
            "episode.mp4",
            Some(&tracks[1])
        ));
    }

    #[test]
    fn direct_play_accepts_missing_audio() {
        let probe = parse_probe_json(
            r#"{"streams":[{"codec_type":"video","codec_name":"h264"}],"format":{"format_name":"mp4"}}"#,
        )
        .unwrap();
        assert!(is_direct_playable(&probe, "episode.mp4"));
    }

    #[test]
    fn remux_maps_selected_audio_stream() {
        let mapped = remux_args_for_audio("http://127.0.0.1/media", 90, Some(3));
        let video_map = mapped.iter().position(|arg| arg == "-map").unwrap();
        let audio_map = mapped.iter().rposition(|arg| arg == "-map").unwrap();
        assert_eq!(mapped[video_map + 1], "0:v:0");
        assert_eq!(mapped[audio_map + 1], "0:3");
        let seek = mapped.iter().position(|arg| arg == "-ss").unwrap();
        assert_eq!(mapped[seek + 1], "90");

        let default = remux_args_for_audio("http://127.0.0.1/media", 0, None);
        assert!(default.iter().any(|arg| arg == "0:a:0?"));
    }

    #[test]
    fn remuxes_supported_non_mp4_codecs() {
        for codec in ["h264", "hevc", "av1"] {
            let probe = parse_probe_json(&format!(
                r#"{{"streams":[{{"codec_type":"video","codec_name":"{codec}"}}],"format":{{"format_name":"matroska,webm"}}}}"#
            ))
            .unwrap();
            assert_eq!(
                chromecast_mode(&probe, "episode.mkv").unwrap(),
                ChromecastMode::Remux
            );
        }
    }

    #[test]
    fn rejects_unsupported_video_codecs() {
        let probe = parse_probe_json(
            r#"{"streams":[{"codec_type":"video","codec_name":"mpeg4"}],"format":{"format_name":"avi"}}"#,
        )
        .unwrap();
        assert!(chromecast_mode(&probe, "episode.avi").is_err());
    }

    #[test]
    fn remux_args_seek_before_input_and_copy_video() {
        let args = remux_args("http://127.0.0.1:1/a", 42);
        let joined = args.join(" ");
        assert!(
            joined.contains("-seek_timestamp 1 -ss 42 -noaccurate_seek -i http://127.0.0.1:1/a")
        );
        assert!(joined.contains("-c:v copy"));
        assert!(joined.contains("-c:a aac"));
        assert!(joined.contains("-f mp4 pipe:1"));
    }

    #[test]
    fn subtitle_args_map_the_requested_stream() {
        let args = subtitle_args("http://127.0.0.1:1/a", 3, 42.0);
        let joined = args.join(" ");
        assert!(joined.contains("-seek_timestamp 1 -ss 42 -i http://127.0.0.1:1/a -ss 0"));
        assert!(joined.contains("-map 0:3"));
        assert!(joined.contains("-f webvtt pipe:1"));
    }

    #[test]
    fn parses_embedded_subtitle_metadata_and_collects_tracks() {
        let probe = parse_probe_json(
            r#"{
                "streams": [
                    {"index":0,"codec_type":"video","codec_name":"h264"},
                    {"index":2,"codec_type":"subtitle","codec_name":"subrip","tags":{"language":"eng","title":"English Signs"},"disposition":{"default":1}},
                    {"index":3,"codec_type":"subtitle","codec_name":"hdmv_pgs_subtitle","tags":{"language":"jpn"}}
                ],
                "format": {"format_name":"matroska,webm","duration":"60.0"}
            }"#,
        )
        .unwrap();
        assert_eq!(probe.subtitle_streams.len(), 1);
        assert_eq!(probe.subtitle_streams[0].stream_index, 2);
        let files = vec![
            (0, "Show/Episode 01.mkv".into(), 100),
            (1, "Show/Episode 01.en.srt".into(), 10),
        ];
        let tracks = collect_subtitle_tracks(&probe, &files, 0, "Show/Episode 01.mkv");
        assert_eq!(tracks.len(), 2);
        assert_eq!(tracks[0].id, "embedded:2");
        assert_eq!(tracks[0].language.as_deref(), Some("en"));
        assert!(tracks[0].default);
        assert_eq!(tracks[1].id, "external:1");
        assert_eq!(
            resolve_subtitle_selection(SubtitleSelection::Embedded { stream_index: 2 }, &tracks)
                .unwrap()
                .unwrap()
                .id,
            "embedded:2"
        );
        assert!(resolve_subtitle_selection(
            SubtitleSelection::Embedded { stream_index: 99 },
            &tracks
        )
        .is_err());
        assert!(resolve_subtitle_selection(SubtitleSelection::Off, &tracks)
            .unwrap()
            .is_none());
    }

    #[test]
    fn finds_matching_external_subtitle() {
        let files = vec![
            (0, "Show/Episode 01.mkv".into(), 1),
            (1, "Show/Episode 01.en.srt".into(), 2),
            (2, "Show/Other.srt".into(), 3),
        ];
        let found = find_external_subtitle(&files, 0, "Show/Episode 01.mkv");
        assert_eq!(found, Some((1, "Show/Episode 01.en.srt".into())));
    }

    #[test]
    fn appends_start_without_duplicating_it() {
        assert_eq!(
            remux_url("http://127.0.0.1:1/a.mp4?start=10&x=1", 20),
            "http://127.0.0.1:1/a.mp4?x=1&start=20"
        );
    }
}
