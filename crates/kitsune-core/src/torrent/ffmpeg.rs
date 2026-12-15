use std::io;
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use axum::body::{Body, Bytes};
use futures_util::stream;
use serde::Deserialize;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::process::{Child, Command};

use super::http_bridge::{stream_url_for, with_start_param};

const PROBE_TIMEOUT: Duration = Duration::from_secs(20);
const COPY_BUF_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MediaProbe {
    pub format_name: String,
    pub duration_secs: Option<u64>,
    pub video_codec: Option<String>,
    pub audio_codec: Option<String>,
    pub has_text_subtitle: bool,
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
    codec_type: String,
    codec_name: Option<String>,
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
    let audio_codec = output
        .streams
        .iter()
        .find(|stream| stream.codec_type == "audio")
        .and_then(|stream| stream.codec_name.clone());
    let first_subtitle = output
        .streams
        .iter()
        .find(|stream| stream.codec_type == "subtitle");
    let has_text_subtitle = first_subtitle.is_some_and(|stream| {
        matches!(
            stream.codec_name.as_deref(),
            Some("subrip" | "srt" | "ass" | "ssa" | "webvtt" | "mov_text" | "text")
        )
    });

    Ok(MediaProbe {
        format_name: format.format_name,
        duration_secs: format
            .duration
            .and_then(|value| value.parse::<f64>().ok())
            .filter(|value| value.is_finite() && *value > 0.0)
            .map(|value| value.round() as u64),
        video_codec,
        audio_codec,
        has_text_subtitle,
    })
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
    let extension = extension(filename);
    let mp4_container =
        format_contains(&probe.format_name, "mp4") && matches!(extension.as_str(), "mp4" | "m4v");
    let h264 = probe.video_codec.as_deref() == Some("h264");
    let audio_ok = matches!(probe.audio_codec.as_deref(), None | Some("aac"));
    mp4_container && h264 && audio_ok
}

pub fn chromecast_mode(probe: &MediaProbe, filename: &str) -> Result<ChromecastMode> {
    let Some(video_codec) = probe.video_codec.as_deref() else {
        bail!("no video stream found");
    };

    if !matches!(video_codec, "h264" | "hevc" | "av1") {
        bail!("Chromecast cannot play the {video_codec} video codec");
    }

    if is_direct_playable(probe, filename) {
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
                "stream=codec_type,codec_name:format=format_name,duration",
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

pub fn remux_args(source_url: &str, start_secs: u64) -> Vec<String> {
    let mut args = vec!["-nostdin".into(), "-hide_banner".into(), "-loglevel".into()];
    args.push("error".into());
    if start_secs > 0 {
        args.push("-ss".into());
        args.push(start_secs.to_string());
    }
    args.extend([
        "-i".into(),
        source_url.to_string(),
        "-map".into(),
        "0:v:0".into(),
        "-map".into(),
        "0:a:0?".into(),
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

pub fn subtitle_args(source_url: &str, start_secs: u64) -> Vec<String> {
    let mut args = vec!["-nostdin".into(), "-hide_banner".into(), "-loglevel".into()];
    args.push("error".into());
    if start_secs > 0 {
        args.push("-ss".into());
        args.push(start_secs.to_string());
    }
    args.extend([
        "-i".into(),
        source_url.to_string(),
        "-map".into(),
        "0:s:0".into(),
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
    let video_stem = Path::new(video_name)
        .file_stem()
        .and_then(|stem| stem.to_str())
        .unwrap_or(video_name)
        .to_ascii_lowercase();

    files
        .iter()
        .filter(|(idx, name, _)| *idx != video_file_idx && is_subtitle_file(name))
        .find(|(_, name, _)| {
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
    let mut command = Command::new("ffmpeg");
    command.args(remux_args(source_url, start_secs));
    spawn_process(command, "ffmpeg")
}

pub fn subtitle_body(source_url: &str, start_secs: u64) -> Result<Body> {
    let mut command = Command::new("ffmpeg");
    command.args(subtitle_args(source_url, start_secs));
    spawn_process(command, "ffmpeg")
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

    #[test]
    fn parses_probe_streams_and_duration() {
        let probe = parse_probe_json(PROBE).unwrap();
        assert_eq!(probe.video_codec.as_deref(), Some("h264"));
        assert_eq!(probe.audio_codec.as_deref(), Some("aac"));
        assert_eq!(probe.duration_secs, Some(123));
        assert!(probe.has_text_subtitle);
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
    fn direct_play_accepts_missing_audio() {
        let probe = parse_probe_json(
            r#"{"streams":[{"codec_type":"video","codec_name":"h264"}],"format":{"format_name":"mp4"}}"#,
        )
        .unwrap();
        assert!(is_direct_playable(&probe, "episode.mp4"));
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
        assert!(joined.contains("-ss 42 -i http://127.0.0.1:1/a"));
        assert!(joined.contains("-c:v copy"));
        assert!(joined.contains("-c:a aac"));
        assert!(joined.contains("-f mp4 pipe:1"));
    }

    #[test]
    fn subtitle_args_map_the_first_subtitle_stream() {
        let args = subtitle_args("http://127.0.0.1:1/a", 0);
        let joined = args.join(" ");
        assert!(joined.contains("-map 0:s:0"));
        assert!(joined.contains("-f webvtt pipe:1"));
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
