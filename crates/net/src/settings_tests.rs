use std::net::IpAddr;

use crate::settings::{
    Connections, HostedRelayPreset, Listen, Lookup, PUBLISH_ALSO_ENV, RELAYS_ENV, Relays,
};

fn parse(text: &str) -> Result<Connections, String> {
    toml::from_str(text).map_err(|error| error.to_string())
}

#[test]
fn an_empty_file_is_a_fresh_install() {
    let fresh = parse("").unwrap();
    assert_eq!(fresh, Connections::default());
    assert!(!fresh.phones_enabled(), "phones are off by default");
    assert_eq!(fresh.phones, None, "phones are unset by default");
    assert_eq!(fresh.relays, Relays::Public);
    assert_eq!(fresh.lookup(), Lookup::Public);
    assert_eq!(fresh.listen, Listen::All);
    assert_eq!(fresh.port, 0);
}

#[test]
fn every_form_reads_and_writes_back_unchanged() {
    for text in [
        "phones = true\nrelays = \"public\"\nlookup = \"public\"\nlisten = \"all\"\nport = 0\n",
        "phones = true\nrelays = \"none\"\nlisten = [\"100.101.102.103\", \"fd7a:115c:a1e0::1\"]\nport = 8722\n",
        "phones = false\nrelays = [\"https://relay.example.com/\", \"https://relay2.example.com/\"]\nlookup = \"https://dns.example.com/pkarr\"\nlisten = \"all\"\nport = 4433\n",
    ] {
        let parsed = parse(text).unwrap();
        let written = toml::to_string(&parsed).unwrap();
        assert_eq!(parse(&written).unwrap(), parsed, "{written}");
    }
}

#[test]
fn lookup_follows_the_relays_unless_it_is_set() {
    let with = |text: &str| parse(text).unwrap().lookup();
    assert_eq!(with("relays = \"public\""), Lookup::Public);
    assert_eq!(with("relays = \"none\""), Lookup::None);
    assert_eq!(
        with("relays = [\"https://relay.example.com\"]"),
        Lookup::None
    );
    assert_eq!(
        with("relays = \"none\"\nlookup = \"public\""),
        Lookup::Public
    );
    assert_eq!(with("relays = \"public\"\nlookup = \"none\""), Lookup::None);
    assert_eq!(
        with("lookup = \"https://dns.example.com/pkarr\"")
            .pkarr_url()
            .unwrap()
            .as_str(),
        "https://dns.example.com/pkarr"
    );
    assert!(parse("").unwrap().lookup.is_none(), "unset stays unset");
    let written = toml::to_string(&parse("relays = \"none\"").unwrap()).unwrap();
    assert!(!written.contains("lookup"), "{written}");
}

#[test]
fn public_relays_and_lookup_are_n0s_production_services() {
    let urls: Vec<String> = Relays::Public
        .urls()
        .iter()
        .map(ToString::to_string)
        .collect();
    assert_eq!(urls.len(), 4, "{urls:?}");
    for url in &urls {
        assert!(url.starts_with("https://"), "{url}");
        assert!(url.contains(".relay.n0.iroh.link"), "{url}");
        assert!(!url.contains("staging"), "{url}");
    }
    assert_eq!(
        Lookup::Public.pkarr_url().unwrap().as_str(),
        "https://dns.iroh.link/pkarr"
    );
    assert!(Relays::None.map().is_none());
    assert!(Lookup::None.pkarr_url().is_none());
}

#[test]
fn the_endpoint_never_takes_irohs_environment_dependent_defaults() {
    // iroh's own defaults switch to n0's staging services whenever
    // IROH_FORCE_STAGING_RELAYS is set, and its N0 preset brings them.
    for (file, source) in [
        ("settings.rs", include_str!("settings.rs")),
        ("endpoint.rs", include_str!("endpoint.rs")),
    ] {
        for forbidden in [
            "default_relay_mode",
            "n0_dns()",
            "presets::N0",
            "RelayMode::Default",
            "RelayMode::Staging",
        ] {
            assert!(!source.contains(forbidden), "{file} uses {forbidden}");
        }
    }
}

#[test]
fn custom_relays_are_https_listed_once_and_at_least_one() {
    let relays = parse("relays = [\"https://relay.example.com\"]")
        .unwrap()
        .relays;
    assert_eq!(relays.urls().len(), 1);
    assert!(relays.map().unwrap().contains(&relays.urls()[0]));
    for (text, says) in [
        ("relays = [\"http://relay.example.com\"]", "https"),
        ("relays = [\"relay.example.com\"]", "relay"),
        ("relays = []", "none"),
        (
            "relays = [\"https://a.example.com\", \"https://a.example.com\"]",
            "twice",
        ),
        ("relays = \"staging\"", "public"),
        ("relays = 3", "relays"),
    ] {
        let error = parse(text).unwrap_err();
        assert!(error.contains(says), "{text}: {error}");
    }
}

#[test]
fn custom_lookup_is_https() {
    for text in [
        "lookup = \"http://dns.example.com/pkarr\"",
        "lookup = \"dns.example.com\"",
        "lookup = \"n0\"",
    ] {
        assert!(parse(text).is_err(), "{text}");
    }
}

#[test]
fn listen_addresses_are_concrete_ip_addresses() {
    let listen = parse("listen = [\"127.0.0.1\", \"::1\"]").unwrap().listen;
    assert_eq!(
        listen,
        Listen::Addresses(vec![
            "127.0.0.1".parse::<IpAddr>().unwrap(),
            "::1".parse().unwrap()
        ])
    );
    for (text, says) in [
        ("listen = [\"0.0.0.0\"]", "all"),
        ("listen = [\"::\"]", "all"),
        ("listen = []", "all"),
        ("listen = [\"my-mac.tailnet.ts.net\"]", "not an IP address"),
        ("listen = [\"224.0.0.1\"]", "multicast"),
        ("listen = [\"10.0.0.1\", \"10.0.0.1\"]", "twice"),
        ("listen = \"everywhere\"", "all"),
    ] {
        let error = parse(text).unwrap_err();
        assert!(error.contains(says), "{text}: {error}");
    }
}

#[test]
fn an_unknown_setting_is_refused() {
    assert!(parse("relay = \"public\"").is_err());
}

#[test]
fn the_first_start_saves_the_port_it_bound_and_never_changes_a_saved_one() {
    let fresh = Connections::default();
    assert_eq!(fresh.port_to_save(51_820), Some(51_820));
    assert_eq!(fresh.port_to_save(0), None);
    let saved = Connections {
        port: 8722,
        ..Connections::default()
    };
    assert_eq!(saved.port_to_save(51_820), None);
}

#[test]
fn router_port_mapping_only_while_listening_everywhere() {
    assert!(
        !Connections::default().maps_router_port(),
        "a fresh install leaves router port mapping off until opted in"
    );
    let chosen = parse("listen = [\"100.101.102.103\"]").unwrap();
    assert!(!chosen.maps_router_port());
    let off = parse("portMapping = false").unwrap();
    assert_eq!(off.port_mapping, Some(false));
    assert!(
        !off.maps_router_port(),
        "turned off, even on every interface"
    );
    let on = parse("portMapping = true\nlisten = [\"100.101.102.103\"]").unwrap();
    assert!(!on.maps_router_port(), "never past the chosen addresses");
    assert!(parse("portMapping = true").unwrap().maps_router_port());
    assert!(
        !toml::to_string(&Connections::default())
            .unwrap()
            .contains("portMapping"),
        "absent stays absent"
    );
}

#[test]
fn phones_tri_state_stays_distinct_across_load_and_save() {
    let unset = parse("relays = \"none\"\nlisten = [\"127.0.0.1\"]\nport = 0\n").unwrap();
    assert_eq!(unset.phones, None);
    assert!(!unset.phones_enabled());
    let unset_written = toml::to_string(&unset).unwrap();
    assert!(
        !unset_written.contains("phones"),
        "unset phones must stay omitted when saved: {unset_written}"
    );
    assert_eq!(parse(&unset_written).unwrap().phones, None);

    let explicit_off =
        parse("phones = false\nrelays = \"none\"\nlisten = [\"127.0.0.1\"]\nport = 0\n").unwrap();
    assert_eq!(explicit_off.phones, Some(false));
    assert!(!explicit_off.phones_enabled());
    let off_written = toml::to_string(&explicit_off).unwrap();
    assert!(
        off_written.contains("phones = false"),
        "explicit phones = false must stay explicit when saved: {off_written}"
    );
    assert_eq!(parse(&off_written).unwrap().phones, Some(false));
    assert_ne!(unset, explicit_off);

    let on =
        parse("phones = true\nrelays = \"none\"\nlisten = [\"127.0.0.1\"]\nport = 0\n").unwrap();
    assert_eq!(on.phones, Some(true));
    assert!(on.phones_enabled());
    let on_written = toml::to_string(&on).unwrap();
    assert!(on_written.contains("phones = true"), "{on_written}");
    assert_eq!(parse(&on_written).unwrap().phones, Some(true));
}

#[test]
fn hosted_relay_preset_is_opt_in_and_supports_multi_region_fleet() {
    // Default connections stay strictly on Relays::Public when unset.
    assert_eq!(Connections::default().relays, Relays::Public);
    assert_eq!(Connections::default().lookup(), Lookup::Public);
    assert!(HostedRelayPreset::parse_env_values(None, None).is_none());
    assert!(HostedRelayPreset::parse_env_values(Some("   "), None).is_none());

    let preset = HostedRelayPreset::parse_env_values(
        Some(
            "https://us-west.relay.example.com, https://eu.relay.example.com, https://apac.relay.example.com",
        ),
        Some("https://dns.example.com/pkarr"),
    )
    .unwrap()
    .unwrap();
    assert_eq!(preset.relays.len(), 3);
    assert_eq!(
        preset.lookup.pkarr_url().unwrap().as_str(),
        "https://dns.example.com/pkarr"
    );

    // Even when a build carries a hosted preset, defaults stay on Public until opted in.
    let default_resolved = Connections::default()
        .resolve_env_from(|_| None, Some(&preset))
        .unwrap();
    assert_eq!(default_resolved.relays, Relays::Public);
    assert_eq!(default_resolved.lookup, Lookup::Public);
    assert!(default_resolved.extra_pkarr_publishers.is_empty());
    assert_eq!(
        default_resolved.dns_origin(),
        Some(iroh::address_lookup::dns::N0_DNS_ENDPOINT_ORIGIN_PROD)
    );

    // Opting in via `RIVER_PILOT_IROH_RELAYS=hosted` activates the 3-region
    // relay fleet while keeping primary lookup on Public (100% compatible with
    // N-1 pre-feature binary rollback) and dual-publishing to the hosted pkarr
    // server in parallel.
    let hosted_resolved = Connections::default()
        .resolve_env_from(
            |key| match key {
                RELAYS_ENV => Some("hosted".to_owned()),
                _ => None,
            },
            Some(&preset),
        )
        .unwrap();
    assert_eq!(hosted_resolved.relays.urls(), preset.relays);
    assert_eq!(hosted_resolved.lookup, Lookup::Public);
    assert_eq!(
        hosted_resolved.dns_origin(),
        Some(iroh::address_lookup::dns::N0_DNS_ENDPOINT_ORIGIN_PROD)
    );
    assert_eq!(
        hosted_resolved.extra_pkarr_publishers,
        vec![preset.lookup.pkarr_url().unwrap()]
    );

    // Explicit `RIVER_PILOT_IROH_PUBLISH_ALSO=hosted` dual-publishes on Public relays too.
    let dual_on_public = Connections::default()
        .resolve_env_from(
            |key| match key {
                PUBLISH_ALSO_ENV => Some("hosted".to_owned()),
                _ => None,
            },
            Some(&preset),
        )
        .unwrap();
    assert_eq!(dual_on_public.relays, Relays::Public);
    assert_eq!(dual_on_public.lookup, Lookup::Public);
    assert_eq!(
        dual_on_public.extra_pkarr_publishers,
        vec![preset.lookup.pkarr_url().unwrap()]
    );

    // Explicit `RIVER_PILOT_IROH_PUBLISH_ALSO=none` suppresses automatic dual-publish,
    // and saved `lookup = "none"` or `RELAYS_ENV=none` never leaks extra publishers.
    let suppressed = Connections::default()
        .resolve_env_from(
            |key| match key {
                RELAYS_ENV => Some("hosted".to_owned()),
                PUBLISH_ALSO_ENV => Some("none".to_owned()),
                _ => None,
            },
            Some(&preset),
        )
        .unwrap();
    assert!(suppressed.extra_pkarr_publishers.is_empty());

    // Replacing relays when address lookup is disabled (`lookup = "none"` or
    // custom relays with omitted lookup) is refused so existing paired phones
    // without a lookup service cannot be stranded across override or rollback.
    assert!(
        parse("lookup = \"none\"")
            .unwrap()
            .resolve_env_from(
                |key| match key {
                    RELAYS_ENV => Some("hosted".to_owned()),
                    _ => None,
                },
                Some(&preset),
            )
            .is_err()
    );
    assert!(
        parse("relays = [\"https://old.relay.example.com\"]")
            .unwrap()
            .resolve_env_from(
                |key| match key {
                    RELAYS_ENV => Some("hosted".to_owned()),
                    _ => None,
                },
                Some(&preset),
            )
            .is_err()
    );
    // An explicit custom pkarr lookup in `connections.toml` keeps discovery alive,
    // so replacing relays with `hosted` succeeds and preserves that lookup.
    let custom_with_lookup = parse(
        "relays = [\"https://old.relay.example.com\"]\nlookup = \"https://old-dns.example.com/pkarr\"",
    )
    .unwrap()
    .resolve_env_from(
        |key| match key {
            RELAYS_ENV => Some("hosted".to_owned()),
            _ => None,
        },
        Some(&preset),
    )
    .unwrap();
    assert_eq!(custom_with_lookup.relays.urls(), preset.relays);
    assert_eq!(
        custom_with_lookup.lookup.pkarr_url().unwrap().as_str(),
        "https://old-dns.example.com/pkarr"
    );
    assert_eq!(
        custom_with_lookup.extra_pkarr_publishers,
        vec![preset.lookup.pkarr_url().unwrap()]
    );

    assert!(
        Connections::default()
            .resolve_env_from(
                |key| match key {
                    RELAYS_ENV => Some("none".to_owned()),
                    PUBLISH_ALSO_ENV => Some("hosted".to_owned()),
                    _ => None,
                },
                Some(&preset),
            )
            .is_err()
    );

    // Requesting `hosted` without a configured build preset fails cleanly.
    assert!(
        Connections::default()
            .resolve_env_from(
                |key| match key {
                    RELAYS_ENV => Some("hosted".to_owned()),
                    _ => None,
                },
                None,
            )
            .is_err()
    );

    // Invalid relay URL or missing/"none" lookup are refused.
    assert!(
        HostedRelayPreset::new(
            &["http://us-west.relay.example.com"],
            Some("https://dns.example.com/pkarr"),
        )
        .is_err()
    );
    assert!(
        HostedRelayPreset::new(&["https://us-west.relay.example.com"], None).is_err(),
        "hosted preset without pkarr lookup would drop discovery for existing pairings"
    );
    assert!(HostedRelayPreset::new(&["https://us-west.relay.example.com"], Some("none")).is_err());
}

#[test]
fn env_overrides_leave_defaults_untouched_when_unset_and_validate_values() {
    let base = Connections::default();
    let unchanged = base.resolve_env_from(|_| None, None).unwrap();
    assert_eq!(unchanged.relays, Relays::Public);
    assert_eq!(unchanged.lookup, Lookup::Public);

    // Enabling an explicit relay URL override preserves the saved/default
    // primary lookup so existing paired phones keep discovery both when
    // enabling the override and when removing it; saved `lookup = "none"`
    // still disables lookup for private deployments.
    let overridden = base
        .resolve_env_from(
            |key| match key {
                RELAYS_ENV => Some(
                    "https://us-west.relay.example.com,https://eu.relay.example.com,https://apac.relay.example.com"
                        .to_owned(),
                ),
                PUBLISH_ALSO_ENV => Some("https://dns.example.com/pkarr".to_owned()),
                _ => None,
            },
            None,
        )
        .unwrap();
    assert_eq!(overridden.relays.urls().len(), 3);
    assert_eq!(overridden.lookup, Lookup::Public);
    assert_eq!(
        overridden.extra_pkarr_publishers[0].as_str(),
        "https://dns.example.com/pkarr"
    );

    let reverted = base.resolve_env_from(|_| None, None).unwrap();
    assert_eq!(reverted.relays, Relays::Public);
    assert_eq!(reverted.lookup, Lookup::Public);
    assert!(reverted.extra_pkarr_publishers.is_empty());

    // Replacing relays with explicit URLs or `public` when address lookup is
    // disabled is also refused; a no-op override matching saved relays still works.
    assert!(
        parse("lookup = \"none\"")
            .unwrap()
            .resolve_env_from(
                |key| match key {
                    RELAYS_ENV => Some("https://private.relay.example.com".to_owned()),
                    _ => None,
                },
                None,
            )
            .is_err()
    );
    assert!(
        parse("relays = [\"https://private.relay.example.com\"]")
            .unwrap()
            .resolve_env_from(
                |key| match key {
                    RELAYS_ENV => Some("public".to_owned()),
                    _ => None,
                },
                None,
            )
            .is_err()
    );
    let noop_none = parse("relays = \"none\"")
        .unwrap()
        .resolve_env_from(
            |key| match key {
                RELAYS_ENV => Some("none".to_owned()),
                _ => None,
            },
            None,
        )
        .unwrap();
    assert_eq!(noop_none.relays, Relays::None);
    assert_eq!(noop_none.lookup, Lookup::None);

    // Disabling relays at runtime (`RELAYS_ENV=none`) on a default install
    // preserves `Lookup::Public` so phones connecting locally keep their saved
    // discovery across override removal or N-1 binary rollback.
    let disabled = base
        .resolve_env_from(
            |key| match key {
                RELAYS_ENV => Some("none".to_owned()),
                _ => None,
            },
            None,
        )
        .unwrap();
    assert_eq!(disabled.relays, Relays::None);
    assert_eq!(disabled.lookup, Lookup::Public);
    assert!(disabled.extra_pkarr_publishers.is_empty());

    assert!(
        base.resolve_env_from(
            |key| match key {
                RELAYS_ENV => Some("http://insecure.example.com".to_owned()),
                _ => None,
            },
            None,
        )
        .is_err()
    );

    // Explicit `lookup` paired with `relays = "none"` is preserved unchanged when
    // no env override is set (matching `Connections::lookup`).
    let direct_with_public_lookup = parse("relays = \"none\"\nlookup = \"public\"").unwrap();
    let preserved = direct_with_public_lookup
        .resolve_env_from(|_| None, None)
        .unwrap();
    assert_eq!(preserved.relays, Relays::None);
    assert_eq!(preserved.lookup, Lookup::Public);

    // A malformed unused build-time hosted preset must never break default public endpoints.
    let bad_preset_unused = Connections::default()
        .resolve_env_with(
            |_| None,
            || HostedRelayPreset::parse_env_values(Some("http://bad-scheme.example.com"), None),
        )
        .unwrap();
    assert_eq!(bad_preset_unused.relays, Relays::Public);
    assert_eq!(bad_preset_unused.lookup, Lookup::Public);
    assert!(
        Connections::default()
            .resolve_env_with(
                |key| (key == RELAYS_ENV).then(|| "hosted".to_owned()),
                || HostedRelayPreset::parse_env_values(Some("http://bad-scheme.example.com"), None),
            )
            .is_err()
    );
}

#[test]
fn urls_with_embedded_credentials_and_mapped_special_listen_ips_are_refused() {
    for (text, says) in [
        (
            "relays = [\"https://user:pass@relay.example.com\"]",
            "credentials",
        ),
        (
            "relays = [\"https://user@relay.example.com\"]",
            "credentials",
        ),
        (
            "lookup = \"https://user:secret@dns.example.com/pkarr\"",
            "credentials",
        ),
        ("listen = [\"::ffff:0.0.0.0\"]", "all"),
        ("listen = [\"::ffff:224.0.0.1\"]", "multicast"),
        ("listen = [\"255.255.255.255\"]", "broadcast"),
        ("listen = [\"::ffff:255.255.255.255\"]", "broadcast"),
        ("listen = [\"127.0.0.1\", \"::ffff:127.0.0.1\"]", "twice"),
    ] {
        let error = parse(text).unwrap_err();
        assert!(error.contains(says), "{text}: {error}");
    }
}

#[test]
fn seeded_fuzz_settings_parser_and_env_resolution_never_panic() {
    let mut state = 0x5e77_1a95_f00du64;
    let mut next = || {
        state = state.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = state;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    };
    const TOKENS: &[&str] = &[
        "public",
        "none",
        "hosted",
        "all",
        "https://relay.example.com",
        "http://relay.example.com",
        "https://u:p@relay.example.com",
        "0.0.0.0",
        "::ffff:0.0.0.0",
        "255.255.255.255",
        "127.0.0.1",
        "::1",
        "not-an-ip",
        ",",
        " ",
        "\"\"",
    ];
    for _ in 0..250 {
        let t1 = TOKENS[(next() as usize) % TOKENS.len()];
        let t2 = TOKENS[(next() as usize) % TOKENS.len()];
        let raw_toml = format!("relays = \"{t1}\"\nlookup = \"{t2}\"\n");
        if let Ok(parsed) = parse(&raw_toml) {
            assert!(parsed.validate().is_ok());
            let written = toml::to_string(&parsed).unwrap();
            assert_eq!(parse(&written).unwrap(), parsed);
        }
        let _ = Connections::default().resolve_env_from(
            |key| match key {
                RELAYS_ENV => Some(format!("{t1},{t2}")),
                PUBLISH_ALSO_ENV => Some(t2.to_owned()),
                _ => None,
            },
            None,
        );
    }
}
