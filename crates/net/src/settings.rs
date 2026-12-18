//! `connections.toml`: whether phones may connect, which relays and lookup
//! service the endpoint uses, and where it listens. The daemon keeps the
//! file beside its other settings and hands the parsed value to
//! [`crate::Endpoint::bind`].
//!
//! ```toml
//! phones = true
//! relays = "public"        # "public", "none", or ["https://relay.example.com"]
//! lookup = "public"        # "public", "none", or "https://dns.example.com/pkarr"
//! listen = "all"           # "all", or addresses such as ["100.101.102.103"]
//! port = 0                 # UDP; 0 picks one at the first start, saved here
//! portMapping = false      # absent: off; set true to ask the router to forward the port with listen = "all"
//! ```
//!
//! Every value is checked as it is read, so an endpoint is only ever built
//! from settings it can honour: a relay or lookup URL is `https`, and a
//! listen address is a concrete IP address.

use std::{fmt, net::IpAddr, str::FromStr};

use iroh::{RelayConfig, RelayMap, RelayUrl, address_lookup::pkarr::N0_DNS_PKARR_RELAY_PROD};
use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use url::Url;

/// Optional build-time hosted Iroh relay URLs (comma-separated `https://`
/// regional endpoints, e.g. US-West, EU, APAC). Empty/unset keeps the default
/// [`Relays::Public`] unchanged until explicitly flipped.
const BUILTIN_HOSTED_RELAYS: Option<&str> = option_env!("RIVER_PILOT_HOSTED_IROH_RELAYS");
/// Optional build-time hosted pkarr lookup URL (`https://<dns-host>/pkarr`).
const BUILTIN_HOSTED_LOOKUP: Option<&str> = option_env!("RIVER_PILOT_HOSTED_IROH_LOOKUP");

/// Runtime environment override for `connections.toml`'s `relays` setting:
/// `"public"`, `"none"`, `"hosted"` (the build-time [`HostedRelayPreset`]), or
/// a comma-separated list of `https://` relay URLs. Primary `lookup` always
/// stays on `connections.toml`'s saved/default value so rolling back the
/// daemon binary to a pre-feature N-1 release never strands paired phones.
pub const RELAYS_ENV: &str = "RIVER_PILOT_IROH_RELAYS";
/// Optional secondary pkarr publisher URL (`"hosted"`, `"public"`, `"none"`, or
/// `https://...`). When `RIVER_PILOT_IROH_RELAYS=hosted` is set, the hosted
/// preset's pkarr server is automatically added as a secondary publisher so it
/// receives live home-relay announcements while primary lookup remains
/// N-1-compatible; set to `"none"` to suppress automatic dual-publishing.
pub const PUBLISH_ALSO_ENV: &str = "RIVER_PILOT_IROH_PUBLISH_ALSO";

/// Effective relay and address-lookup configuration resolved for an endpoint
/// after applying optional runtime environment overrides.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ResolvedConnections {
    pub relays: Relays,
    pub lookup: Lookup,
    /// Additional pkarr servers to publish this host's home relay to alongside
    /// the primary lookup server.
    pub extra_pkarr_publishers: Vec<Url>,
}

impl ResolvedConnections {
    /// Builds a direct (unoverridden) resolution from saved [`Connections`].
    pub fn from_connections(connections: &Connections) -> Self {
        Self {
            relays: connections.relays.clone(),
            lookup: connections.lookup(),
            extra_pkarr_publishers: Vec::new(),
        }
    }

    /// DNS address-lookup origin to register alongside pkarr when available
    /// (iroh's public origin for [`Lookup::Public`]).
    pub fn dns_origin(&self) -> Option<&str> {
        match &self.lookup {
            Lookup::Public => Some(iroh::address_lookup::dns::N0_DNS_ENDPOINT_ORIGIN_PROD),
            Lookup::Custom(_) | Lookup::None => None,
        }
    }
}

/// Validated self-hosted Iroh relay and pkarr preset (for example a
/// multi-region relay fleet spanning US-West, EU, and APAC). Strictly opt-in:
/// [`Connections::default`] remains [`Relays::Public`] until explicitly applied.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HostedRelayPreset {
    pub relays: Vec<RelayUrl>,
    pub lookup: Lookup,
}

impl HostedRelayPreset {
    /// Builds a validated preset from one or more `https://` relay URLs and a
    /// required pkarr lookup (`"public"` or `https://...`, never `"none"` so
    /// switching to the hosted preset cannot drop discovery).
    pub fn new<S: AsRef<str>>(relays: &[S], lookup: Option<&str>) -> Result<Self, Invalid> {
        let Relays::Custom(relays) = Relays::custom(relays)? else {
            unreachable!("Relays::custom always returns Relays::Custom");
        };
        let lookup: Lookup = match lookup.map(str::trim).filter(|s| !s.is_empty()) {
            Some(text) => text.parse()?,
            None => {
                return Err(Invalid(
                    "hosted relay preset requires a pkarr lookup URL (RIVER_PILOT_HOSTED_IROH_LOOKUP)"
                        .into(),
                ));
            }
        };
        if lookup.pkarr_url().is_none() {
            return Err(Invalid(
                "hosted relay preset lookup must resolve to a pkarr URL, not \"none\"".into(),
            ));
        }
        Ok(Self { relays, lookup })
    }

    /// Reads the optional build-time hosted relay preset
    /// (`RIVER_PILOT_HOSTED_IROH_RELAYS`, `RIVER_PILOT_HOSTED_IROH_LOOKUP`).
    /// Returns `None` when unset.
    pub fn from_build_env() -> Option<Result<Self, Invalid>> {
        Self::parse_env_values(BUILTIN_HOSTED_RELAYS, BUILTIN_HOSTED_LOOKUP)
    }

    /// Parses optional environment-style values (comma-separated relay URLs and
    /// lookup URL/word). Returns `None` when `relays` is unset or blank.
    pub fn parse_env_values(
        relays: Option<&str>,
        lookup: Option<&str>,
    ) -> Option<Result<Self, Invalid>> {
        let raw_relays = relays.map(str::trim).filter(|s| !s.is_empty())?;
        let list: Vec<&str> = raw_relays
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .collect();
        Some(Self::new(&list, lookup))
    }
}

/// Whether a fresh install with `portMapping` absent asks the router to
/// forward its UDP port while listening on every interface.
///
/// Off by default so router port mapping is explicit opt-in
/// (`portMapping = true`) on both fresh and migrated installs.
pub const DEFAULT_PORT_MAPPING: bool = false;

/// `connections.toml`. Its defaults are a fresh install's: phones off,
/// n0's public relays and lookup once they are turned on, every interface,
/// a port picked at the first start, and router port mapping off until
/// opted in.
#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(default, deny_unknown_fields)]
pub struct Connections {
    /// Whether phones may connect. Absent (`None`) means unset: phones stay
    /// off on an unlinked computer, and a directly linked personal computer
    /// may enable them on demand for direct phone pairing. Explicit `false`
    /// (`Some(false)`) keeps phones off until turned on locally.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phones: Option<bool>,
    pub relays: Relays,
    /// Absent: [`Lookup::Public`] with public relays, [`Lookup::None`]
    /// otherwise ([`Connections::lookup`]).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lookup: Option<Lookup>,
    pub listen: Listen,
    /// The UDP port every listen address binds. 0 lets the first start pick
    /// one, which the daemon then saves here ([`Connections::port_to_save`]),
    /// so phones that dial addresses directly, and firewall rules, keep
    /// working across restarts.
    pub port: u16,
    /// Whether the endpoint may ask the router to forward its port while
    /// it listens on every interface (UPnP, NAT-PMP, PCP). Absent: off by
    /// default ([`DEFAULT_PORT_MAPPING`]), matching migrated installs,
    /// until the user opts in with `portMapping = true`.
    #[serde(rename = "portMapping", skip_serializing_if = "Option::is_none")]
    pub port_mapping: Option<bool>,
}

impl Connections {
    /// Whether phones are currently allowed to connect (`phones = true`).
    pub fn phones_enabled(&self) -> bool {
        self.phones == Some(true)
    }

    /// The lookup service in effect: the one set, or the default that goes
    /// with the relays.
    pub fn lookup(&self) -> Lookup {
        self.lookup.clone().unwrap_or(match self.relays {
            Relays::Public => Lookup::Public,
            Relays::None | Relays::Custom(_) => Lookup::None,
        })
    }

    /// The port to write back to `connections.toml` after the endpoint
    /// bound `bound`: only when the settings left the choice to the first
    /// start. A saved port is never changed here, even when it was taken.
    pub fn port_to_save(&self, bound: u16) -> Option<u16> {
        (self.port == 0 && bound != 0).then_some(bound)
    }

    /// Checks what parsing checks, for settings built in code rather than
    /// read: relay and lookup URLs are https, listen addresses concrete and
    /// listed once.
    pub fn validate(&self) -> Result<(), Invalid> {
        if let Relays::Custom(urls) = &self.relays {
            let texts: Vec<String> = urls.iter().map(ToString::to_string).collect();
            Relays::custom(&texts)?;
        }
        if let Some(Lookup::Custom(url)) = &self.lookup {
            https(url.as_str(), "lookup")?;
        }
        if let Listen::Addresses(addresses) = &self.listen {
            let texts: Vec<String> = addresses.iter().map(ToString::to_string).collect();
            Listen::addresses(&texts)?;
        }
        Ok(())
    }

    /// Whether the endpoint asks the router to forward its port (UPnP,
    /// NAT-PMP, PCP): only while it listens on every interface and port
    /// mapping is enabled (`portMapping = true`, or [`DEFAULT_PORT_MAPPING`]
    /// when absent). An endpoint limited to chosen addresses keeps its port
    /// off the router too.
    pub fn maps_router_port(&self) -> bool {
        matches!(self.listen, Listen::All) && self.port_mapping.unwrap_or(DEFAULT_PORT_MAPPING)
    }

    /// Resolves the effective relay and pkarr publisher settings for endpoint
    /// startup, applying optional runtime environment overrides ([`RELAYS_ENV`],
    /// [`PUBLISH_ALSO_ENV`]). Leaves saved settings completely unchanged
    /// (defaulting to [`Relays::Public`] and [`Lookup::Public`]) when no
    /// override variable is set, preserves primary `lookup` across N-1 binary
    /// rollbacks, and parses the optional build-time hosted preset lazily only
    /// when `hosted` is requested.
    pub fn resolve_env(&self) -> Result<ResolvedConnections, Invalid> {
        self.resolve_env_with(
            |key| std::env::var(key).ok(),
            HostedRelayPreset::from_build_env,
        )
    }

    /// Like [`Self::resolve_env`], reading overrides from `get` and an explicit
    /// optional `hosted_preset` instead of the process and build environment.
    pub fn resolve_env_from<F>(
        &self,
        get: F,
        hosted_preset: Option<&HostedRelayPreset>,
    ) -> Result<ResolvedConnections, Invalid>
    where
        F: Fn(&str) -> Option<String>,
    {
        self.resolve_env_with(get, || hosted_preset.cloned().map(Ok))
    }

    /// Like [`Self::resolve_env`], reading overrides from `get` and loading
    /// the hosted preset lazily via `load_hosted` only when `"hosted"` is asked.
    pub fn resolve_env_with<F, H>(
        &self,
        get: F,
        load_hosted: H,
    ) -> Result<ResolvedConnections, Invalid>
    where
        F: Fn(&str) -> Option<String>,
        H: FnOnce() -> Option<Result<HostedRelayPreset, Invalid>>,
    {
        let mut relays = self.relays.clone();
        // Primary `lookup` always comes from `connections.toml` (`self.lookup()`)
        // across every runtime `RIVER_PILOT_IROH_RELAYS` override (`hosted`,
        // `public`, `none`, or explicit URLs) so paired phones never lose
        // discovery when an override is added, removed, or rolled back to an
        // N-1 daemon binary.
        let resolved_lookup = self.lookup();
        let mut extra_pkarr_publishers: Vec<Url> = Vec::new();
        let mut warm_hosted_pkarr: Option<Url> = None;
        let mut load_hosted = Some(load_hosted);
        let mut cached_preset: Option<HostedRelayPreset> = None;

        let mut require_hosted = |env_name: &str| -> Result<HostedRelayPreset, Invalid> {
            if cached_preset.is_none() {
                let loaded = load_hosted
                    .take()
                    .and_then(|loader| loader())
                    .ok_or_else(|| {
                        Invalid(format!(
                            "{env_name}=hosted requested, but this build has no hosted relay preset configured"
                        ))
                    })??;
                cached_preset = Some(loaded);
            }
            Ok(cached_preset.clone().expect("preset populated above"))
        };

        if let Some(raw) = get(RELAYS_ENV).filter(|s| !s.trim().is_empty()) {
            let trimmed = raw.trim();
            if trimmed == "hosted" {
                let preset = require_hosted(RELAYS_ENV)?;
                relays = Relays::Custom(preset.relays.clone());
                warm_hosted_pkarr = preset.lookup.pkarr_url();
            } else if matches!(trimmed, "public" | "none") {
                relays = trimmed.parse()?;
            } else {
                let urls: Vec<&str> = trimmed
                    .split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .collect();
                relays = Relays::custom(&urls)?;
            }
            if relays != self.relays && resolved_lookup.pkarr_url().is_none() {
                return Err(Invalid(format!(
                    "{RELAYS_ENV} cannot replace saved relays when address lookup is disabled; configure a pkarr lookup in connections.toml first"
                )));
            }
        }
        let primary_pkarr = resolved_lookup.pkarr_url();
        let publish_also = get(PUBLISH_ALSO_ENV)
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty());
        let suppress_auto_dual_publish = publish_also.as_deref() == Some("none");
        let mut push_extra_pkarr = |url: Url| {
            if primary_pkarr.as_ref() != Some(&url) && !extra_pkarr_publishers.contains(&url) {
                extra_pkarr_publishers.push(url);
            }
        };
        if !suppress_auto_dual_publish
            && primary_pkarr.is_some()
            && !matches!(relays, Relays::None)
            && let Some(hosted_pkarr) = warm_hosted_pkarr
        {
            push_extra_pkarr(hosted_pkarr);
        }
        if let Some(trimmed) = publish_also.as_deref().filter(|s| *s != "none") {
            let extra_lookup: Lookup = if trimmed == "hosted" {
                require_hosted(PUBLISH_ALSO_ENV)?.lookup
            } else {
                trimmed.parse()?
            };
            if let Some(url) = extra_lookup.pkarr_url() {
                if primary_pkarr.is_none() || matches!(relays, Relays::None) {
                    return Err(Invalid(format!(
                        "{PUBLISH_ALSO_ENV} requires active relays and primary lookup"
                    )));
                }
                push_extra_pkarr(url);
            }
        }
        Ok(ResolvedConnections {
            relays,
            lookup: resolved_lookup,
            extra_pkarr_publishers,
        })
    }
}

/// Which relays the endpoint uses.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Relays {
    /// n0.computer's public relays, named here rather than taken from
    /// iroh's own default, which switches to n0's staging relays whenever
    /// `IROH_FORCE_STAGING_RELAYS` is set.
    #[default]
    Public,
    /// No relay: phones reach the endpoint only on a path they can dial
    /// directly (the same network, or a VPN).
    None,
    /// The user's own `iroh-relay` servers, at least one.
    Custom(Vec<RelayUrl>),
}

impl Relays {
    /// The relay map the endpoint uses, or `None` for no relay.
    pub fn map(&self) -> Option<RelayMap> {
        match self {
            Self::Public => Some(iroh::defaults::prod::default_relay_map()),
            Self::None => None,
            Self::Custom(urls) => Some(RelayMap::from_iter(
                urls.iter().cloned().map(RelayConfig::from),
            )),
        }
    }

    /// The relay URLs: custom ones in the order the settings name them.
    pub fn urls(&self) -> Vec<RelayUrl> {
        match self {
            Self::Public => iroh::defaults::prod::default_relay_map().urls(),
            Self::None => Vec::new(),
            Self::Custom(urls) => urls.clone(),
        }
    }
}

/// Where the endpoint publishes its home relay, and where it looks other
/// endpoints up.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Lookup {
    /// n0's DNS service (pkarr), at its production address.
    Public,
    /// No lookup: peers dial the relays and addresses they were given.
    None,
    /// The user's own `iroh-dns-server`, by its pkarr URL.
    Custom(Url),
}

impl Lookup {
    /// The pkarr relay this lookup publishes to and resolves from, if any.
    pub fn pkarr_url(&self) -> Option<Url> {
        match self {
            Self::Public => Some(
                N0_DNS_PKARR_RELAY_PROD
                    .parse()
                    .expect("iroh's pkarr address is a URL"),
            ),
            Self::None => None,
            Self::Custom(url) => Some(url.clone()),
        }
    }
}

/// Where the endpoint listens.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Listen {
    /// Every interface (`0.0.0.0` and `::`).
    #[default]
    All,
    /// Only these addresses, such as this machine's Tailscale address, so
    /// the port stays off networks the user does not want it on. Relays
    /// keep working whatever this says.
    Addresses(Vec<IpAddr>),
}

/// Why a value in `connections.toml` is refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Invalid(String);

impl fmt::Display for Invalid {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Invalid {}

fn https(text: &str, what: &str) -> Result<Url, Invalid> {
    let url = Url::parse(text).map_err(|error| Invalid(format!("{what} {text:?}: {error}")))?;
    if url.scheme() != "https" || url.host().is_none() {
        return Err(Invalid(format!("{what} {text:?} must be an https URL")));
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err(Invalid(format!(
            "{what} URL must not include embedded credentials"
        )));
    }
    Ok(url)
}

impl FromStr for Relays {
    type Err = Invalid;

    fn from_str(word: &str) -> Result<Self, Invalid> {
        match word {
            "public" => Ok(Self::Public),
            "none" => Ok(Self::None),
            other => Err(Invalid(format!(
                "relays must be \"public\", \"none\" or a list of https URLs, not {other:?}"
            ))),
        }
    }
}

impl Relays {
    /// Custom relays from their URLs: at least one, each `https`, none
    /// twice.
    pub fn custom<S: AsRef<str>>(urls: &[S]) -> Result<Self, Invalid> {
        if urls.is_empty() {
            return Err(Invalid(
                "relays lists no relay; use \"none\" for no relay".into(),
            ));
        }
        let mut relays: Vec<RelayUrl> = Vec::with_capacity(urls.len());
        for text in urls {
            let url = RelayUrl::from(https(text.as_ref(), "relay")?);
            if relays.contains(&url) {
                return Err(Invalid(format!("relay {url} is listed twice")));
            }
            relays.push(url);
        }
        Ok(Self::Custom(relays))
    }
}

impl FromStr for Lookup {
    type Err = Invalid;

    fn from_str(text: &str) -> Result<Self, Invalid> {
        match text {
            "public" => Ok(Self::Public),
            "none" => Ok(Self::None),
            url => https(url, "lookup").map(Self::Custom),
        }
    }
}

impl FromStr for Listen {
    type Err = Invalid;

    fn from_str(word: &str) -> Result<Self, Invalid> {
        match word {
            "all" => Ok(Self::All),
            other => Err(Invalid(format!(
                "listen must be \"all\" or a list of addresses, not {other:?}"
            ))),
        }
    }
}

impl Listen {
    /// Chosen addresses: at least one, each a concrete IP address, none
    /// twice. "Every interface" is spelled `"all"`, never `0.0.0.0`, so
    /// that router port mapping follows one setting.
    pub fn addresses<S: AsRef<str>>(addresses: &[S]) -> Result<Self, Invalid> {
        if addresses.is_empty() {
            return Err(Invalid(
                "listen lists no address; use \"all\" for every interface".into(),
            ));
        }
        let mut parsed: Vec<IpAddr> = Vec::with_capacity(addresses.len());
        let mut canonical_seen: Vec<IpAddr> = Vec::with_capacity(addresses.len());
        for text in addresses {
            let text = text.as_ref();
            let address: IpAddr = text
                .parse()
                .map_err(|_| Invalid(format!("listen address {text:?} is not an IP address")))?;
            let canonical = match address {
                IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(address, IpAddr::V4),
                v4 => v4,
            };
            if canonical.is_unspecified() {
                return Err(Invalid(format!(
                    "listen address {text:?} means every interface; use \"all\""
                )));
            }
            if canonical.is_multicast() {
                return Err(Invalid(format!(
                    "listen address {text:?} is a multicast address"
                )));
            }
            if matches!(canonical, IpAddr::V4(v4) if v4.is_broadcast()) {
                return Err(Invalid(format!(
                    "listen address {text:?} is a broadcast address"
                )));
            }
            if canonical_seen.contains(&canonical) {
                return Err(Invalid(format!("listen address {text:?} is listed twice")));
            }
            canonical_seen.push(canonical);
            parsed.push(address);
        }
        Ok(Self::Addresses(parsed))
    }
}

/// A word, or a list of strings: how `relays` and `listen` are written.
#[derive(Deserialize)]
#[serde(untagged)]
enum WordOrList {
    Word(String),
    List(Vec<String>),
}

impl<'de> Deserialize<'de> for Relays {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        match WordOrList::deserialize(deserializer)
            .map_err(|_| de::Error::custom("relays must be a word or a list of URLs"))?
        {
            WordOrList::Word(word) => word.parse(),
            WordOrList::List(urls) => Self::custom(&urls),
        }
        .map_err(de::Error::custom)
    }
}

impl Serialize for Relays {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Public => serializer.serialize_str("public"),
            Self::None => serializer.serialize_str("none"),
            Self::Custom(urls) => serializer.collect_seq(urls.iter().map(ToString::to_string)),
        }
    }
}

impl<'de> Deserialize<'de> for Lookup {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        String::deserialize(deserializer)?
            .parse()
            .map_err(de::Error::custom)
    }
}

impl Serialize for Lookup {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Public => serializer.serialize_str("public"),
            Self::None => serializer.serialize_str("none"),
            Self::Custom(url) => serializer.serialize_str(url.as_str()),
        }
    }
}

impl<'de> Deserialize<'de> for Listen {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        match WordOrList::deserialize(deserializer)
            .map_err(|_| de::Error::custom("listen must be a word or a list of addresses"))?
        {
            WordOrList::Word(word) => word.parse(),
            WordOrList::List(addresses) => Self::addresses(&addresses),
        }
        .map_err(de::Error::custom)
    }
}

impl Serialize for Listen {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::All => serializer.serialize_str("all"),
            Self::Addresses(addresses) => {
                serializer.collect_seq(addresses.iter().map(ToString::to_string))
            }
        }
    }
}
