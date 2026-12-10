use std::net::{IpAddr, Ipv4Addr};

use anyhow::{anyhow, Result};

pub fn is_usable_lan_ipv4(ip: Ipv4Addr) -> bool {
    !ip.is_loopback()
        && !ip.is_unspecified()
        && !ip.is_link_local()
        && !ip.is_multicast()
        && !ip.is_broadcast()
}

pub fn select_lan_ipv4<I>(ips: I) -> Option<Ipv4Addr>
where
    I: IntoIterator<Item = IpAddr>,
{
    let mut fallback = None;

    for ip in ips {
        let IpAddr::V4(ip) = ip else {
            continue;
        };
        if !is_usable_lan_ipv4(ip) {
            continue;
        }
        if ip.is_private() {
            return Some(ip);
        }
        if fallback.is_none() {
            fallback = Some(ip);
        }
    }

    fallback
}

/// The LAN address and the interface name that owns it, when the OS reports one.
///
/// The name matters for firewall instructions: on Linux a rule scoped to the
/// Wi-Fi interface is less surprising than opening the port on a VPN or a
/// Docker bridge.
pub fn local_lan_interface() -> Result<(Option<String>, Ipv4Addr)> {
    let direct = local_ip_address::local_ip().ok();
    let interfaces = local_ip_address::list_afinet_netifas().unwrap_or_default();

    let ip = select_lan_ipv4(
        direct
            .into_iter()
            .chain(interfaces.iter().map(|(_, ip)| *ip)),
    )
    .ok_or_else(|| anyhow!("no usable LAN IPv4 address found"))?;

    let name = interfaces
        .iter()
        .find(|(_, candidate)| *candidate == IpAddr::V4(ip))
        .map(|(name, _)| name.clone());

    Ok((name, ip))
}

pub fn local_lan_ipv4() -> Result<Ipv4Addr> {
    local_lan_interface().map(|(_, ip)| ip)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v4(a: u8, b: u8, c: u8, d: u8) -> IpAddr {
        IpAddr::V4(Ipv4Addr::new(a, b, c, d))
    }

    #[test]
    fn rejects_special_purpose_addresses() {
        for ip in [
            Ipv4Addr::LOCALHOST,
            Ipv4Addr::UNSPECIFIED,
            Ipv4Addr::new(169, 254, 1, 2),
            Ipv4Addr::new(224, 0, 0, 1),
            Ipv4Addr::BROADCAST,
        ] {
            assert!(!is_usable_lan_ipv4(ip), "{ip} must not be a LAN address");
        }
    }

    #[test]
    fn accepts_private_and_public_addresses() {
        assert!(is_usable_lan_ipv4(Ipv4Addr::new(192, 168, 1, 50)));
        assert!(is_usable_lan_ipv4(Ipv4Addr::new(10, 0, 0, 5)));
        assert!(is_usable_lan_ipv4(Ipv4Addr::new(203, 0, 113, 9)));
    }

    #[test]
    fn selects_the_first_private_address() {
        let selected = select_lan_ipv4([
            v4(127, 0, 0, 1),
            v4(169, 254, 10, 1),
            v4(8, 8, 8, 8),
            v4(192, 168, 1, 50),
            v4(10, 0, 0, 7),
        ]);

        assert_eq!(selected, Some(Ipv4Addr::new(192, 168, 1, 50)));
    }

    #[test]
    fn falls_back_to_a_public_address() {
        let selected = select_lan_ipv4([v4(127, 0, 0, 1), v4(203, 0, 113, 9)]);

        assert_eq!(selected, Some(Ipv4Addr::new(203, 0, 113, 9)));
    }

    #[test]
    fn returns_none_without_a_usable_address() {
        let selected = select_lan_ipv4([
            v4(127, 0, 0, 1),
            v4(0, 0, 0, 0),
            v4(169, 254, 1, 1),
            IpAddr::V6("::1".parse().unwrap()),
        ]);

        assert_eq!(selected, None);
    }

    #[test]
    fn resolved_address_is_usable_when_available() {
        if let Ok(ip) = local_lan_ipv4() {
            assert!(is_usable_lan_ipv4(ip));
        }
    }
}
