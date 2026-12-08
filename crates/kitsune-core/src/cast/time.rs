pub fn format_hms(seconds: u64) -> String {
    let hours = seconds / 3600;
    let minutes = (seconds % 3600) / 60;
    let seconds = seconds % 60;

    format!("{hours:02}:{minutes:02}:{seconds:02}")
}

pub fn parse_hms(value: &str) -> Option<u64> {
    let value = value.trim();
    if value.is_empty() || value.eq_ignore_ascii_case("NOT_IMPLEMENTED") {
        return None;
    }

    let whole = value
        .split_once('.')
        .map(|(whole, _)| whole)
        .unwrap_or(value);
    let mut parts = whole.split(':').rev();

    let seconds = parts.next()?.parse::<u64>().ok()?;
    let minutes = parts.next().unwrap_or("0").parse::<u64>().ok()?;
    let hours = parts.next().unwrap_or("0").parse::<u64>().ok()?;

    if parts.next().is_some() || minutes >= 60 || seconds >= 60 {
        return None;
    }

    Some(hours * 3600 + minutes * 60 + seconds)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_seconds_as_dlna_time() {
        assert_eq!(format_hms(0), "00:00:00");
        assert_eq!(format_hms(5), "00:00:05");
        assert_eq!(format_hms(65), "00:01:05");
        assert_eq!(format_hms(3723), "01:02:03");
    }

    #[test]
    fn parses_full_dlna_time() {
        assert_eq!(parse_hms("00:00:00"), Some(0));
        assert_eq!(parse_hms("01:02:03"), Some(3723));
        assert_eq!(parse_hms("01:02:03.500"), Some(3723));
    }

    #[test]
    fn parses_short_dlna_time() {
        assert_eq!(parse_hms("02:03"), Some(123));
        assert_eq!(parse_hms("03"), Some(3));
    }

    #[test]
    fn rejects_placeholder_and_malformed_values() {
        assert_eq!(parse_hms("NOT_IMPLEMENTED"), None);
        assert_eq!(parse_hms(""), None);
        assert_eq!(parse_hms("aa:bb:cc"), None);
        assert_eq!(parse_hms("00:61:00"), None);
        assert_eq!(parse_hms("00:00:61"), None);
        assert_eq!(parse_hms("1:2:3:4"), None);
    }
}
