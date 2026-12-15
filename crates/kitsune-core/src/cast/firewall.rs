//! Platform-specific help for allowing a renderer to reach the cast bridge.
//!
//! We do not try to change the firewall ourselves: every OS exposes a
//! different privileged mechanism, and a failed probe is more useful than a
//! silent elevation prompt. Instead the app reports the exact port and URL it
//! is serving and gives copyable commands for the current platform.

use std::net::Ipv4Addr;
use std::path::Path;

use serde::Serialize;

/// One copyable firewall command, with enough context to know when it fits.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FirewallCommand {
    /// The firewall or platform feature this command targets.
    pub label: String,
    /// A command the reader can paste into a terminal.
    pub command: String,
    /// Caveats, e.g. which interface or profile the rule belongs to.
    pub note: String,
}

/// Everything the UI needs to explain why a cast may not have connected.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FirewallHelp {
    /// `std::env::consts::OS` for the running platform.
    pub os: String,
    /// One-sentence summary of what to do.
    pub summary: String,
    /// Commands for the running platform, already scoped to this port.
    pub commands: Vec<FirewallCommand>,
    /// A URL the reader can open from the renderer's network to test reachability.
    pub test_url: String,
}

/// The network information a frontend shows after starting a cast.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CastNetworkInfo {
    pub lan_ip: String,
    pub interface: Option<String>,
    pub port: u16,
    pub test_url: String,
    pub help: FirewallHelp,
}

/// Help shown before a cast starts, when discovery may have found nothing.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CastHelpInfo {
    pub lan_ip: Option<String>,
    pub interface: Option<String>,
    pub port_start: u16,
    pub port_end: u16,
    pub help: FirewallHelp,
}

/// Build pre-cast help for the configured fixed port range.
pub fn cast_help_info(
    start_port: u16,
    count: u16,
    lan_ip: Option<Ipv4Addr>,
    interface: Option<String>,
) -> CastHelpInfo {
    let port_end = if start_port == 0 {
        0
    } else {
        start_port.saturating_add(count.saturating_sub(1))
    };
    CastHelpInfo {
        lan_ip: lan_ip.map(|ip| ip.to_string()),
        interface: interface.clone(),
        port_start: start_port,
        port_end,
        help: firewall_help_range(
            start_port,
            port_end,
            None,
            interface.as_deref(),
            executable_hint().as_deref(),
        ),
    }
}

/// Build reachability information for a live cast bridge.
pub fn network_info(port: u16, lan_ip: Ipv4Addr, interface: Option<String>) -> CastNetworkInfo {
    let test_url = format!("http://{lan_ip}:{port}/");
    CastNetworkInfo {
        lan_ip: lan_ip.to_string(),
        interface: interface.clone(),
        port,
        test_url: test_url.clone(),
        help: firewall_help(
            port,
            lan_ip,
            interface.as_deref(),
            executable_hint().as_deref(),
        ),
    }
}

/// Help for the running platform.
pub fn firewall_help(
    port: u16,
    lan_ip: Ipv4Addr,
    interface: Option<&str>,
    executable: Option<&str>,
) -> FirewallHelp {
    firewall_help_for(std::env::consts::OS, port, lan_ip, interface, executable)
}

/// Help for a specific platform, so all branches can be tested on one host.
pub fn firewall_help_for(
    os: &str,
    port: u16,
    lan_ip: Ipv4Addr,
    interface: Option<&str>,
    executable: Option<&str>,
) -> FirewallHelp {
    firewall_help_range_for(os, port, port, Some(lan_ip), interface, executable, false)
}

/// Help for a port range, for the pre-cast discovery dialog.
pub fn firewall_help_range(
    start: u16,
    end: u16,
    lan_ip: Option<Ipv4Addr>,
    interface: Option<&str>,
    executable: Option<&str>,
) -> FirewallHelp {
    firewall_help_range_for(
        std::env::consts::OS,
        start,
        end,
        lan_ip,
        interface,
        executable,
        true,
    )
}

/// Help for a specific platform and port range.
pub fn firewall_help_range_for(
    os: &str,
    start: u16,
    end: u16,
    lan_ip: Option<Ipv4Addr>,
    interface: Option<&str>,
    executable: Option<&str>,
    include_discovery: bool,
) -> FirewallHelp {
    let test_url = lan_ip
        .map(|ip| format!("http://{ip}:{start}/"))
        .unwrap_or_default();
    let summary = match os {
        "linux" => "Allow inbound TCP traffic to Kitsune's cast ports on the same Wi-Fi or LAN.",
        "windows" => "Allow Kitsune through Windows Defender Firewall on private networks.",
        "macos" => "Allow Kitsune through the macOS application firewall.",
        _ => "Allow inbound TCP traffic to Kitsune's cast ports from your local network.",
    }
    .to_string();

    let mut commands = if start == 0 {
        temporary_port_commands(interface)
    } else {
        match os {
            "linux" => linux_commands(start, end, interface),
            "windows" => windows_commands(start, end, executable),
            "macos" => macos_commands(executable),
            _ => generic_commands(start, end, interface),
        }
    };
    if include_discovery {
        commands.extend(ssdp_commands(os, interface, executable));
        commands.extend(mdns_commands(os, interface, executable));
    }

    FirewallHelp {
        os: os.to_string(),
        summary,
        commands,
        test_url,
    }
}

fn linux_commands(start: u16, end: u16, interface: Option<&str>) -> Vec<FirewallCommand> {
    let ufw_ports = if end > start {
        format!("{start}:{end}")
    } else {
        start.to_string()
    };
    let ports = if end > start {
        format!("{start}-{end}")
    } else {
        start.to_string()
    };
    let mut commands = Vec::new();

    if let Some(interface) = interface {
        commands.push(FirewallCommand {
            label: "ufw".to_string(),
            command: format!("sudo ufw allow in on {interface} to any port {ufw_ports} proto tcp"),
            note: format!("Limits the rule to {interface}. Remove 'in on {interface}' to allow every interface."),
        });
    } else {
        commands.push(FirewallCommand {
            label: "ufw".to_string(),
            command: format!("sudo ufw allow {ufw_ports}/tcp"),
            note:
                "Allows the cast ports on every interface. Check 'ip addr' if you want to scope them."
                    .to_string(),
        });
    }

    commands.push(FirewallCommand {
        label: "firewalld".to_string(),
        command: format!(
            "sudo firewall-cmd --permanent --add-port={ports}/tcp && sudo firewall-cmd --reload"
        ),
        note: "For Fedora, RHEL, and other firewalld systems.".to_string(),
    });

    commands.push(FirewallCommand {
        label: "nftables".to_string(),
        command: format!("sudo nft add rule inet filter input tcp dport {ports} accept"),
        note: "For systems without ufw or firewalld; the rule disappears on reboot unless you persist it.".to_string(),
    });

    let nixos = if end > start {
        format!("networking.firewall.allowedTCPPortRanges = [ {{ from = {start}; to = {end}; }} ];")
    } else {
        format!("networking.firewall.allowedTCPPorts = [ {start} ];")
    };
    commands.push(FirewallCommand {
        label: "NixOS".to_string(),
        command: nixos,
        note: "Add to configuration.nix, then run 'sudo nixos-rebuild switch'.".to_string(),
    });

    commands
}

fn windows_commands(start: u16, end: u16, executable: Option<&str>) -> Vec<FirewallCommand> {
    let program = executable
        .map(|path| format!(" -Program \"{path}\""))
        .unwrap_or_default();
    let ports = if end > start {
        format!("{start}-{end}")
    } else {
        start.to_string()
    };
    vec![
        FirewallCommand {
            label: "Windows Defender Firewall".to_string(),
            command: format!(
                "New-NetFirewallRule -DisplayName \"Kitsune Casting\" -Direction Inbound{program} -Protocol TCP -LocalPort {ports} -Profile Private -Action Allow"
            ),
            note: "Run PowerShell as Administrator. The Private profile matches home and office Wi-Fi.".to_string(),
        },
        FirewallCommand {
            label: "Remove the rule".to_string(),
            command: "Remove-NetFirewallRule -DisplayName \"Kitsune Casting\"".to_string(),
            note: "Useful if the app moves or you no longer need casting.".to_string(),
        },
    ]
}

fn generic_commands(start: u16, end: u16, interface: Option<&str>) -> Vec<FirewallCommand> {
    let scope = interface
        .map(|interface| format!(" on {interface}"))
        .unwrap_or_default();
    let ports = if end > start {
        format!("{start}-{end}")
    } else {
        start.to_string()
    };
    vec![FirewallCommand {
        label: "Firewall".to_string(),
        command: format!("Allow inbound TCP ports {ports}{scope} from the local network."),
        note: "Use your firewall's management UI or command line.".to_string(),
    }]
}

fn temporary_port_commands(interface: Option<&str>) -> Vec<FirewallCommand> {
    let scope = interface
        .map(|interface| format!(" on {interface}"))
        .unwrap_or_default();
    vec![FirewallCommand {
        label: "Temporary cast port".to_string(),
        command: format!(
            "Start a cast and allow the TCP port shown under Bridge in the Cast menu{scope}."
        ),
        note: "The configured start port is 0, so Kitsune asks the OS for a temporary port."
            .to_string(),
    }]
}

fn ssdp_commands(
    os: &str,
    interface: Option<&str>,
    executable: Option<&str>,
) -> Vec<FirewallCommand> {
    let note =
        "Only needed when discovery finds no renderers. SSDP uses multicast 239.255.255.250:1900.";
    match os {
        "linux" => {
            let ufw = match interface {
                Some(interface) => {
                    format!("sudo ufw allow in on {interface} to any port 1900 proto udp")
                }
                None => "sudo ufw allow 1900/udp".to_string(),
            };
            vec![
                FirewallCommand {
                    label: "ufw (SSDP)".to_string(),
                    command: ufw,
                    note: note.to_string(),
                },
                FirewallCommand {
                    label: "firewalld (SSDP)".to_string(),
                    command: "sudo firewall-cmd --permanent --add-port=1900/udp && sudo firewall-cmd --reload".to_string(),
                    note: note.to_string(),
                },
                FirewallCommand {
                    label: "nftables (SSDP)".to_string(),
                    command: "sudo nft add rule inet filter input udp dport 1900 accept".to_string(),
                    note: note.to_string(),
                },
                FirewallCommand {
                    label: "NixOS (SSDP)".to_string(),
                    command: "networking.firewall.allowedUDPPorts = [ 1900 ];".to_string(),
                    note: note.to_string(),
                },
            ]
        }
        "windows" => {
            let program = executable
                .map(|path| format!(" -Program \"{path}\""))
                .unwrap_or_default();
            vec![FirewallCommand {
                label: "Windows Defender Firewall (SSDP)".to_string(),
                command: format!(
                    "New-NetFirewallRule -DisplayName \"Kitsune SSDP Discovery\" -Direction Inbound{program} -Protocol UDP -LocalPort 1900 -Profile Private -Action Allow"
                ),
                note: note.to_string(),
            }]
        }
        _ => Vec::new(),
    }
}

fn mdns_commands(
    os: &str,
    interface: Option<&str>,
    executable: Option<&str>,
) -> Vec<FirewallCommand> {
    let note = "Only needed when Chromecast discovery finds no devices. mDNS uses multicast 224.0.0.251:5353; Cast control then connects to the TV on TCP 8009.";
    match os {
        "linux" => {
            let ufw = match interface {
                Some(interface) => {
                    format!("sudo ufw allow in on {interface} to any port 5353 proto udp")
                }
                None => "sudo ufw allow 5353/udp".to_string(),
            };
            vec![
                FirewallCommand {
                    label: "ufw (mDNS)".to_string(),
                    command: ufw,
                    note: note.to_string(),
                },
                FirewallCommand {
                    label: "firewalld (mDNS)".to_string(),
                    command: "sudo firewall-cmd --permanent --add-port=5353/udp && sudo firewall-cmd --reload".to_string(),
                    note: note.to_string(),
                },
                FirewallCommand {
                    label: "nftables (mDNS)".to_string(),
                    command: "sudo nft add rule inet filter input udp dport 5353 accept".to_string(),
                    note: note.to_string(),
                },
                FirewallCommand {
                    label: "NixOS (mDNS)".to_string(),
                    command: "networking.firewall.allowedUDPPorts = [ 5353 ];".to_string(),
                    note: note.to_string(),
                },
            ]
        }
        "windows" => {
            let program = executable
                .map(|path| format!(" -Program \"{path}\""))
                .unwrap_or_default();
            vec![FirewallCommand {
                label: "Windows Defender Firewall (mDNS)".to_string(),
                command: format!(
                    "New-NetFirewallRule -DisplayName \"Kitsune mDNS Discovery\" -Direction Inbound{program} -Protocol UDP -LocalPort 5353 -Profile Private -Action Allow"
                ),
                note: note.to_string(),
            }]
        }
        _ => Vec::new(),
    }
}

fn macos_commands(executable: Option<&str>) -> Vec<FirewallCommand> {
    let app = executable.unwrap_or("/Applications/Kitsune.app");
    vec![
        FirewallCommand {
            label: "Application firewall".to_string(),
            command: format!(
                "sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add \"{app}\""
            ),
            note: "Registers the app. Then run the next command to allow incoming connections."
                .to_string(),
        },
        FirewallCommand {
            label: "Allow incoming connections".to_string(),
            command: format!(
                "sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp \"{app}\""
            ),
            note: "If macOS asks whether to accept incoming connections, choose Allow.".to_string(),
        },
    ]
}

fn executable_hint() -> Option<String> {
    std::env::current_exe()
        .ok()
        .and_then(|path| executable_path(&path))
}

fn executable_path(path: &Path) -> Option<String> {
    let path = path.to_string_lossy();
    (!path.trim().is_empty()).then(|| path.into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip() -> Ipv4Addr {
        Ipv4Addr::new(192, 168, 1, 16)
    }

    #[test]
    fn every_platform_mentions_the_actual_port_and_test_url() {
        for os in ["linux", "windows", "macos", "freebsd"] {
            let help = firewall_help_for(os, 49200, ip(), Some("wlan0"), Some("/opt/kitsune"));
            assert_eq!(help.os, os);
            assert_eq!(help.test_url, "http://192.168.1.16:49200/");
            assert!(!help.commands.is_empty(), "{os} needs at least one command");
            if os != "macos" {
                // macOS allows the application rather than a port; the test
                // URL still names the actual port.
                assert!(
                    help.commands
                        .iter()
                        .any(|command| command.command.contains("49200")),
                    "{os} commands should name the port: {help:?}"
                );
            }
        }
    }

    #[test]
    fn linux_scopes_ufw_to_the_selected_interface() {
        let help = firewall_help_for("linux", 49200, ip(), Some("wlp4s0"), None);
        let ufw = help
            .commands
            .iter()
            .find(|command| command.label == "ufw")
            .expect("ufw command");
        assert!(ufw.command.contains("in on wlp4s0"));
        assert!(ufw.command.contains("49200"));
    }

    #[test]
    fn linux_without_an_interface_still_allows_the_port() {
        let help = firewall_help_for("linux", 49200, ip(), None, None);
        let ufw = help
            .commands
            .iter()
            .find(|command| command.label == "ufw")
            .expect("ufw command");
        assert_eq!(ufw.command, "sudo ufw allow 49200/tcp");
    }

    #[test]
    fn windows_includes_the_program_when_known() {
        let help = firewall_help_for(
            "windows",
            49200,
            ip(),
            None,
            Some(r"C:\Program Files\Kitsune\kitsune.exe"),
        );
        let rule = &help.commands[0];
        assert!(rule
            .command
            .contains(r#"-Program "C:\Program Files\Kitsune\kitsune.exe""#));
        assert!(rule.command.contains("-Profile Private"));
        assert!(rule.command.contains("-LocalPort 49200"));
    }

    #[test]
    fn macos_uses_the_app_bundle() {
        let help = firewall_help_for(
            "macos",
            49200,
            ip(),
            None,
            Some("/Applications/Kitsune.app"),
        );
        assert!(help.commands[0]
            .command
            .contains("--add \"/Applications/Kitsune.app\""));
        assert!(help.commands[1].command.contains("--unblockapp"));
    }

    #[test]
    fn linux_range_help_covers_the_whole_port_range_and_ssdp() {
        let help = firewall_help_range_for(
            "linux",
            49200,
            49209,
            Some(ip()),
            Some("wlp4s0"),
            None,
            true,
        );
        let ufw = help
            .commands
            .iter()
            .find(|command| command.label == "ufw")
            .expect("ufw command");
        assert!(ufw.command.contains("49200:49209"));
        let firewalld = help
            .commands
            .iter()
            .find(|command| command.label == "firewalld")
            .expect("firewalld command");
        assert!(firewalld.command.contains("49200-49209/tcp"));
        let nixos = help
            .commands
            .iter()
            .find(|command| command.label == "NixOS")
            .expect("NixOS command");
        assert!(nixos.command.contains("allowedTCPPortRanges"));
        assert!(help
            .commands
            .iter()
            .any(|command| command.command.contains("1900")));
        assert!(help
            .commands
            .iter()
            .any(|command| command.command.contains("5353")));
    }

    #[test]
    fn windows_range_help_uses_the_dash_range() {
        let help = firewall_help_range_for(
            "windows",
            49200,
            49209,
            None,
            None,
            Some(r"C:\Program Files\Kitsune\kitsune.exe"),
            true,
        );
        assert!(help.commands[0].command.contains("-LocalPort 49200-49209"));
        assert!(help
            .commands
            .iter()
            .any(|command| command.command.contains("-Protocol UDP -LocalPort 1900")));
    }

    #[test]
    fn pre_cast_help_has_a_range_but_no_live_test_url() {
        let info = cast_help_info(49200, 10, Some(ip()), Some("wlp4s0".to_string()));
        assert_eq!(info.lan_ip.as_deref(), Some("192.168.1.16"));
        assert_eq!(info.port_start, 49200);
        assert_eq!(info.port_end, 49209);
        assert!(info.help.test_url.is_empty());
        let expected_range = if cfg!(windows) {
            "49200-49209"
        } else if cfg!(target_os = "linux") {
            "49200:49209"
        } else {
            ""
        };
        if expected_range.is_empty() {
            assert!(!info.help.commands.is_empty());
        } else {
            assert!(
                info.help
                    .commands
                    .iter()
                    .any(|command| command.command.contains(expected_range)),
                "{expected_range} missing from {:?}",
                info.help.commands
            );
        }
    }

    #[test]
    fn pre_cast_help_handles_an_unknown_lan_address() {
        let info = cast_help_info(49200, 10, None, None);
        assert!(info.lan_ip.is_none());
        assert!(info.help.test_url.is_empty());
        assert!(!info.help.commands.is_empty());
    }
}
