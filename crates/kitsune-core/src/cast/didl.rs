use super::time::format_hms;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct MediaDetails {
    pub duration_secs: Option<u64>,
    pub size_bytes: Option<u64>,
    pub bitrate_bps: Option<u64>,
}

pub fn xml_escape(input: &str) -> String {
    let mut escaped = String::with_capacity(input.len());

    for ch in input.chars() {
        match ch {
            '&' => escaped.push_str("&amp;"),
            '<' => escaped.push_str("&lt;"),
            '>' => escaped.push_str("&gt;"),
            '"' => escaped.push_str("&quot;"),
            '\'' => escaped.push_str("&apos;"),
            _ => escaped.push(ch),
        }
    }

    escaped
}

pub fn build_didl_metadata(
    title: &str,
    stream_url: &str,
    mime_type: &str,
    details: &MediaDetails,
) -> String {
    let title = xml_escape(title);
    let stream_url = xml_escape(stream_url);
    let mime_type = xml_escape(mime_type);

    let duration = details
        .duration_secs
        .map(|secs| format!(r#" duration="{}.000""#, format_hms(secs)))
        .unwrap_or_default();
    let size = details
        .size_bytes
        .map(|bytes| format!(r#" size="{bytes}""#))
        .unwrap_or_default();
    let bitrate = details
        .bitrate_bps
        .map(|bps| format!(r#" bitrate="{bps}""#))
        .unwrap_or_default();

    format!(
        r#"<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="0" parentID="-1" restricted="1"><dc:title>{title}</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo="http-get:*:{mime_type}:DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"{duration}{size}{bitrate}>{stream_url}</res></item></DIDL-Lite>"#
    )
}

pub fn build_set_av_transport_uri_args(
    stream_url: &str,
    title: &str,
    mime_type: &str,
    details: &MediaDetails,
) -> String {
    let metadata = build_didl_metadata(title, stream_url, mime_type, details);

    format!(
        "<InstanceID>0</InstanceID><CurrentURI>{}</CurrentURI><CurrentURIMetaData>{}</CurrentURIMetaData>",
        xml_escape(stream_url),
        xml_escape(&metadata)
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escapes_every_xml_special_character() {
        assert_eq!(
            xml_escape("A & B <tag> \"quoted\" 'apostrophe'"),
            "A &amp; B &lt;tag&gt; &quot;quoted&quot; &apos;apostrophe&apos;"
        );
    }

    #[test]
    fn escapes_ampersands_once_per_call() {
        assert_eq!(xml_escape("A &amp; B"), "A &amp;amp; B");
    }

    #[test]
    fn didl_escapes_the_title_and_url() {
        let didl = build_didl_metadata(
            "[SubsPlease] Show & Movie <01>",
            "http://192.168.1.50:3030/torrents/1/stream/0/Show.mkv?a=1&b=2",
            "video/x-matroska",
            &MediaDetails::default(),
        );

        assert!(didl.contains("<dc:title>[SubsPlease] Show &amp; Movie &lt;01&gt;</dc:title>"));
        assert!(didl.contains("a=1&amp;b=2"));
        assert!(didl.contains("object.item.videoItem"));
        assert!(didl.contains("http-get:*:video/x-matroska:DLNA.ORG_OP=01"));
    }

    #[test]
    fn didl_includes_renderer_friendly_media_details() {
        let didl = build_didl_metadata(
            "Episode 3",
            "http://10.0.0.2:3030/torrents/1/stream/0/episode.mkv",
            "video/x-matroska",
            &MediaDetails {
                duration_secs: Some(4890),
                size_bytes: Some(1_694_441_995),
                bitrate_bps: Some(2_771_848),
            },
        );

        assert!(didl.contains(r#"duration="01:21:30.000""#));
        assert!(didl.contains(r#"size="1694441995""#));
        assert!(didl.contains(r#"bitrate="2771848""#));
    }

    #[test]
    fn soap_args_escape_the_didl_payload() {
        let args = build_set_av_transport_uri_args(
            "http://10.0.0.2:3030/torrents/1/stream/0/a%20b.mkv",
            "A & B",
            "video/mp4",
            &MediaDetails::default(),
        );

        assert!(args.contains("&lt;DIDL-Lite"));
        assert!(args.contains("&lt;dc:title&gt;A &amp;amp; B&lt;/dc:title&gt;"));
        assert!(args.contains("&lt;/DIDL-Lite&gt;"));
    }
}
