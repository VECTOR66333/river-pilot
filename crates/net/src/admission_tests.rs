use std::{
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    sync::Arc,
};

use iroh::SecretKey;
use parking_lot::Mutex;

use crate::admission::{
    COOL_OFF, PAIRED_HANDSHAKES, PairedHandshake, PairedHandshakes, Pool, PoolPlace, Pools,
    SOURCE_HANDSHAKES, STRANGERS, STRIKE_TABLE, STRIKES, Source, SourcePlace, Sources,
    TEAM_CONNECTIONS, TEAM_CONNECTIONS_PER_ID, TEAM_HANDSHAKES, TEAM_HANDSHAKES_PER_ID,
    TEAM_UNWELCOMED, TEAM_UNWELCOMED_PER_ID, TeamConnection, TeamHandshake, TeamHandshakes,
    UNWELCOMED_PER_ID,
};

fn v4(last: u8) -> Source {
    Source::of(IpAddr::V4(Ipv4Addr::new(192, 0, 2, last)))
}

#[test]
fn a_source_is_an_ipv4_address_or_an_ipv6_slash_64() {
    let mapped: Ipv6Addr = "::ffff:192.0.2.7".parse().unwrap();
    assert_eq!(Source::of(IpAddr::V6(mapped)), v4(7));
    let a: Ipv6Addr = "2001:db8:1:2::1".parse().unwrap();
    let b: Ipv6Addr = "2001:db8:1:2:ffff::9".parse().unwrap();
    let c: Ipv6Addr = "2001:db8:1:3::1".parse().unwrap();
    assert_eq!(Source::of(IpAddr::V6(a)), Source::of(IpAddr::V6(b)));
    assert_ne!(Source::of(IpAddr::V6(a)), Source::of(IpAddr::V6(c)));
    assert_ne!(v4(1), v4(2));
}

#[tokio::test(start_paused = true)]
async fn one_source_holds_at_most_four_places_at_once() {
    let sources = Arc::new(Mutex::new(Sources::default()));
    let places: Vec<SourcePlace> = (0..SOURCE_HANDSHAKES)
        .map(|_| SourcePlace::take(&sources, v4(1)).expect("a place"))
        .collect();
    assert!(
        SourcePlace::take(&sources, v4(1)).is_none(),
        "a fifth at once is refused"
    );
    assert!(
        SourcePlace::take(&sources, v4(2)).is_some(),
        "another source is not affected"
    );
    let mut places = places.into_iter();
    places.next().unwrap().welcomed();
    assert_eq!(sources.lock().strikes(v4(1)), 0, "a welcome is no failure");
    let again = SourcePlace::take(&sources, v4(1)).expect("a place given back is free");
    again.no_room();
    assert_eq!(sources.lock().strikes(v4(1)), 0, "no room is no failure");
    drop(places);
    assert_eq!(sources.lock().waiting(v4(1)), 0);
    assert_eq!(
        sources.lock().strikes(v4(1)),
        3,
        "a place dropped unwelcomed is a failure"
    );
}

#[tokio::test(start_paused = true)]
async fn eight_failures_send_a_source_away_for_sixty_seconds() {
    let sources = Arc::new(Mutex::new(Sources::default()));
    for _ in 0..STRIKES {
        drop(SourcePlace::take(&sources, v4(1)).expect("a place before the strikes"));
    }
    assert_eq!(sources.lock().waiting(v4(1)), 0);
    assert!(
        SourcePlace::take(&sources, v4(1)).is_none(),
        "turned away with nothing waiting"
    );
    assert!(SourcePlace::take(&sources, v4(2)).is_some());
    tokio::time::advance(COOL_OFF - std::time::Duration::from_secs(1)).await;
    assert!(SourcePlace::take(&sources, v4(1)).is_none(), "still away");
    tokio::time::advance(std::time::Duration::from_secs(1)).await;
    let place = SourcePlace::take(&sources, v4(1)).expect("back after the cool-off");
    assert_eq!(
        sources.lock().strikes(v4(1)),
        0,
        "its strikes are forgotten"
    );
    place.welcomed();
}

#[tokio::test(start_paused = true)]
async fn the_strike_table_drops_its_oldest_source_when_full() {
    let sources = Arc::new(Mutex::new(Sources::default()));
    let source = |n: usize| Source::of(IpAddr::V4(Ipv4Addr::from(0x0a00_0000 + n as u32)));
    for n in 0..=STRIKE_TABLE {
        drop(SourcePlace::take(&sources, source(n)).unwrap());
        tokio::time::advance(std::time::Duration::from_millis(1)).await;
    }
    let guard = sources.lock();
    assert_eq!(guard.tracked(), STRIKE_TABLE);
    assert_eq!(guard.strikes(source(0)), 0, "the oldest went first");
    assert_eq!(guard.strikes(source(STRIKE_TABLE)), 1);
}

#[test]
fn a_paired_id_waits_in_its_own_pool_four_at_a_time() {
    let pools = Arc::new(Mutex::new(Pools::default()));
    let phone = SecretKey::generate().public();
    let other = SecretKey::generate().public();
    let held: Vec<PoolPlace> = (0..UNWELCOMED_PER_ID)
        .map(|_| PoolPlace::take(&pools, Pool::Paired, phone).expect("a place"))
        .collect();
    assert!(
        PoolPlace::take(&pools, Pool::Paired, phone).is_none(),
        "a fifth from one id is refused"
    );
    let other_place =
        PoolPlace::take(&pools, Pool::Paired, other).expect("other ids are not affected");
    assert_eq!(pools.lock().counts(), (UNWELCOMED_PER_ID + 1, 0));
    drop(held);
    drop(other_place);
    assert_eq!(pools.lock().counts(), (0, 0));
    assert!(PoolPlace::take(&pools, Pool::Paired, phone).is_some());
}

#[test]
fn strangers_share_sixteen_places_and_never_take_a_paired_one() {
    let pools = Arc::new(Mutex::new(Pools::default()));
    let strangers: Vec<PoolPlace> = (0..STRANGERS)
        .map(|_| {
            PoolPlace::take(&pools, Pool::Stranger, SecretKey::generate().public())
                .expect("a place")
        })
        .collect();
    assert!(
        PoolPlace::take(&pools, Pool::Stranger, SecretKey::generate().public()).is_none(),
        "the seventeenth stranger is refused"
    );
    let phone = PoolPlace::take(&pools, Pool::Paired, SecretKey::generate().public())
        .expect("a paired phone still gets in");
    assert_eq!(phone.pool(), Pool::Paired);
    drop(strangers);
    assert_eq!(pools.lock().counts(), (1, 0));
}

#[test]
fn team_handshakes_enforce_global_and_per_id_caps_independently_of_paired() {
    let team = Arc::new(Mutex::new(TeamHandshakes::default()));
    let paired = Arc::new(Mutex::new(PairedHandshakes::default()));
    let first = SecretKey::generate().public();
    let mut held: Vec<TeamHandshake> = (0..TEAM_HANDSHAKES_PER_ID)
        .map(|_| TeamHandshake::take(&team, first).expect("a per-id team handshake place"))
        .collect();
    assert!(
        TeamHandshake::take(&team, first).is_none(),
        "a peer past TEAM_HANDSHAKES_PER_ID is refused"
    );
    assert_eq!(team.lock().of(&first), TEAM_HANDSHAKES_PER_ID);

    while held.len() < TEAM_HANDSHAKES {
        let peer = SecretKey::generate().public();
        held.push(TeamHandshake::take(&team, peer).expect("a global team handshake place"));
    }
    assert_eq!(team.lock().total(), TEAM_HANDSHAKES);
    let extra = SecretKey::generate().public();
    assert!(
        TeamHandshake::take(&team, extra).is_none(),
        "a peer past TEAM_HANDSHAKES is refused"
    );
    assert_eq!(
        team.lock().of(&extra),
        0,
        "rejected peer leaks no map entry"
    );

    // Paired handshakes stay completely unaffected when team handshakes are full.
    let phone = SecretKey::generate().public();
    let paired_places: Vec<PairedHandshake> = (0..PAIRED_HANDSHAKES)
        .map(|_| PairedHandshake::take(&paired, phone).expect("paired handshake unaffected"))
        .collect();
    assert_eq!(paired.lock().of(&phone), PAIRED_HANDSHAKES);

    drop(held);
    drop(paired_places);
    assert_eq!(team.lock().total(), 0);
    assert_eq!(team.lock().of(&first), 0);
    assert!(TeamHandshake::take(&team, first).is_some());
}

#[test]
fn team_pool_bounds_unwelcomed_and_concurrent_connections_without_affecting_paired_or_strangers() {
    let pools = Arc::new(Mutex::new(Pools::default()));
    let peer_a = SecretKey::generate().public();

    // Per-peer unwelcomed cap (strictly below TEAM_CONNECTIONS_PER_ID, so it
    // triggers on its own while active slots for peer_a are still available).
    const {
        assert!(TEAM_UNWELCOMED_PER_ID < TEAM_CONNECTIONS_PER_ID);
    }
    let per_id: Vec<PoolPlace> = (0..TEAM_UNWELCOMED_PER_ID)
        .map(|_| PoolPlace::take(&pools, Pool::Team, peer_a).expect("a team unwelcomed place"))
        .collect();
    assert!(
        PoolPlace::take(&pools, Pool::Team, peer_a).is_none(),
        "past TEAM_UNWELCOMED_PER_ID is refused before hitting TEAM_CONNECTIONS_PER_ID"
    );
    assert_eq!(
        pools.lock().team_counts(),
        (TEAM_UNWELCOMED_PER_ID, TEAM_UNWELCOMED_PER_ID)
    );
    // Welcoming frees unwelcomed slots so peer_a can reach TEAM_CONNECTIONS_PER_ID.
    let mut peer_a_active: Vec<TeamConnection> = per_id
        .into_iter()
        .map(|place| place.welcome().expect("team place yields active guard"))
        .collect();
    assert_eq!(pools.lock().team_counts(), (0, TEAM_UNWELCOMED_PER_ID));
    for _ in TEAM_UNWELCOMED_PER_ID..TEAM_CONNECTIONS_PER_ID {
        let place = PoolPlace::take(&pools, Pool::Team, peer_a)
            .expect("peer_a can take remaining active slots once prior ones are welcomed");
        peer_a_active.push(place.welcome().expect("active guard"));
    }
    assert_eq!(pools.lock().team_counts(), (0, TEAM_CONNECTIONS_PER_ID));
    assert!(
        PoolPlace::take(&pools, Pool::Team, peer_a).is_none(),
        "past TEAM_CONNECTIONS_PER_ID is refused even with zero unwelcomed"
    );
    drop(peer_a_active);
    assert_eq!(pools.lock().team_counts(), (0, 0));

    // Global unwelcomed cap across distinct peers.
    let peers: Vec<_> = (0..TEAM_UNWELCOMED)
        .map(|_| SecretKey::generate().public())
        .collect();
    let unwelcomed: Vec<PoolPlace> = peers
        .iter()
        .map(|&id| PoolPlace::take(&pools, Pool::Team, id).expect("global team unwelcomed place"))
        .collect();
    assert_eq!(
        pools.lock().team_counts(),
        (TEAM_UNWELCOMED, TEAM_UNWELCOMED)
    );
    assert!(
        PoolPlace::take(&pools, Pool::Team, SecretKey::generate().public()).is_none(),
        "past TEAM_UNWELCOMED is refused"
    );

    // Welcoming frees unwelcomed slots while retaining active TeamConnection slots.
    let mut active: Vec<TeamConnection> = unwelcomed
        .into_iter()
        .map(|place| place.welcome().expect("team place yields active guard"))
        .collect();
    assert_eq!(pools.lock().team_counts(), (0, TEAM_UNWELCOMED));

    // Fill each of the 16 peers up to TEAM_CONNECTIONS_PER_ID (and globally to TEAM_CONNECTIONS).
    for &id in &peers {
        for _ in 1..TEAM_CONNECTIONS_PER_ID {
            let place = PoolPlace::take(&pools, Pool::Team, id).expect("peer active slot");
            active.push(place.welcome().expect("active guard"));
        }
        assert_eq!(pools.lock().team_active_of(&id), TEAM_CONNECTIONS_PER_ID);
        assert!(
            PoolPlace::take(&pools, Pool::Team, id).is_none(),
            "past TEAM_CONNECTIONS_PER_ID is refused"
        );
    }
    assert_eq!(active.len(), TEAM_CONNECTIONS);
    assert_eq!(pools.lock().team_counts(), (0, TEAM_CONNECTIONS));
    assert!(
        PoolPlace::take(&pools, Pool::Team, SecretKey::generate().public()).is_none(),
        "past TEAM_CONNECTIONS is refused even with zero unwelcomed"
    );

    // Pool::Paired and Pool::Stranger remain completely unaffected.
    let paired = PoolPlace::take(&pools, Pool::Paired, SecretKey::generate().public())
        .expect("paired pool unaffected by saturated team pool");
    assert_eq!(paired.pool(), Pool::Paired);
    let stranger = PoolPlace::take(&pools, Pool::Stranger, SecretKey::generate().public())
        .expect("stranger pool unaffected by saturated team pool");
    assert_eq!(stranger.pool(), Pool::Stranger);
    assert_eq!(pools.lock().counts(), (1, 1));
    assert!(paired.welcome().is_none());
    assert!(stranger.welcome().is_none());

    // Dropping active guards returns all team counts to zero.
    drop(active);
    assert_eq!(pools.lock().team_counts(), (0, 0));
    assert_eq!(pools.lock().team_active_of(&peers[0]), 0);
    assert_eq!(pools.lock().team_unwelcomed_of(&peers[0]), 0);
    assert!(PoolPlace::take(&pools, Pool::Team, peers[0]).is_some());
}

#[tokio::test(start_paused = true)]
async fn rfc1918_direct_sources_follow_the_same_per_source_limits_and_strikes() {
    let sources = Arc::new(Mutex::new(Sources::default()));
    for ip in [
        Ipv4Addr::new(10, 0, 0, 5),
        Ipv4Addr::new(172, 16, 0, 5),
        Ipv4Addr::new(192, 168, 1, 5),
    ] {
        let src = Source::of(IpAddr::V4(ip));
        let held: Vec<SourcePlace> = (0..SOURCE_HANDSHAKES)
            .map(|_| SourcePlace::take(&sources, src).expect("within per-source limit"))
            .collect();
        assert!(
            SourcePlace::take(&sources, src).is_none(),
            "RFC1918 address {ip} is not exempt from SOURCE_HANDSHAKES"
        );
        drop(held);
        for _ in SOURCE_HANDSHAKES as u32..STRIKES {
            drop(SourcePlace::take(&sources, src).expect("before STRIKES"));
        }
        assert!(
            SourcePlace::take(&sources, src).is_none(),
            "RFC1918 address {ip} is cooled off after STRIKES failures"
        );
    }
}

#[tokio::test(start_paused = true)]
async fn a_strike_after_cool_off_resets_instead_of_adding_to_expired_strikes() {
    let sources = Arc::new(Mutex::new(Sources::default()));
    let slow = SourcePlace::take(&sources, v4(9)).expect("in-flight place");
    for _ in 0..(STRIKES - 1) {
        drop(SourcePlace::take(&sources, v4(9)).expect("a place"));
    }
    assert_eq!(sources.lock().strikes(v4(9)), STRIKES - 1);

    tokio::time::advance(COOL_OFF + std::time::Duration::from_secs(1)).await;
    drop(slow);
    assert_eq!(
        sources.lock().strikes(v4(9)),
        1,
        "expired strikes must reset instead of combining with a post-cool-off failure"
    );
    assert!(
        SourcePlace::take(&sources, v4(9)).is_some(),
        "source must not be cooled off by expired strikes"
    );
}

#[tokio::test(start_paused = true)]
async fn seeded_admission_chaos_preserves_all_caps_and_zero_leak_invariants() {
    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
            let mut z = self.0;
            z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
            z ^ (z >> 31)
        }
        fn below(&mut self, n: usize) -> usize {
            (self.next() % n as u64) as usize
        }
    }
    let mut rng = Rng(0xad31_5510_c4a0);
    let sources = Arc::new(Mutex::new(Sources::default()));
    let pools = Arc::new(Mutex::new(Pools::default()));
    let paired_hs = Arc::new(Mutex::new(PairedHandshakes::default()));
    let team_hs = Arc::new(Mutex::new(TeamHandshakes::default()));

    let peer_ids: Vec<_> = (0..24).map(|_| SecretKey::generate().public()).collect();
    let mut held_sources: Vec<SourcePlace> = Vec::new();
    let mut held_pools: Vec<PoolPlace> = Vec::new();
    let mut held_team_active: Vec<TeamConnection> = Vec::new();
    let mut held_paired_hs: Vec<PairedHandshake> = Vec::new();
    let mut held_team_hs: Vec<TeamHandshake> = Vec::new();

    for _ in 0..2_000 {
        match rng.below(10) {
            0..=1 => {
                let src = v4((rng.below(40) + 1) as u8);
                if let Some(place) = SourcePlace::take(&sources, src) {
                    held_sources.push(place);
                }
            }
            2 => {
                if !held_sources.is_empty() {
                    let place = held_sources.swap_remove(rng.below(held_sources.len()));
                    match rng.below(3) {
                        0 => place.welcomed(),
                        1 => place.no_room(),
                        _ => drop(place),
                    }
                }
            }
            3..=4 => {
                let id = peer_ids[rng.below(peer_ids.len())];
                let pool = [Pool::Paired, Pool::Team, Pool::Stranger][rng.below(3)];
                if let Some(place) = PoolPlace::take(&pools, pool, id) {
                    held_pools.push(place);
                }
            }
            5 => {
                if !held_pools.is_empty() {
                    let place = held_pools.swap_remove(rng.below(held_pools.len()));
                    if rng.below(2) == 0 {
                        if let Some(active) = place.welcome() {
                            held_team_active.push(active);
                        }
                    } else {
                        drop(place);
                    }
                }
            }
            6 => {
                if !held_team_active.is_empty() {
                    held_team_active.swap_remove(rng.below(held_team_active.len()));
                }
            }
            7 => {
                let id = peer_ids[rng.below(peer_ids.len())];
                if rng.below(2) == 0 {
                    if let Some(h) = PairedHandshake::take(&paired_hs, id) {
                        held_paired_hs.push(h);
                    }
                } else if let Some(h) = TeamHandshake::take(&team_hs, id) {
                    held_team_hs.push(h);
                }
            }
            8 => {
                if !held_paired_hs.is_empty() {
                    held_paired_hs.swap_remove(rng.below(held_paired_hs.len()));
                }
                if !held_team_hs.is_empty() {
                    held_team_hs.swap_remove(rng.below(held_team_hs.len()));
                }
            }
            _ => {
                tokio::time::advance(std::time::Duration::from_secs(rng.below(25) as u64)).await;
            }
        }

        assert!(sources.lock().tracked() <= STRIKE_TABLE);
        let (_, strangers) = pools.lock().counts();
        assert!(strangers <= STRANGERS);
        let (team_unwelcomed, team_active) = pools.lock().team_counts();
        assert!(team_unwelcomed <= TEAM_UNWELCOMED);
        assert!(team_active <= TEAM_CONNECTIONS);
        assert!(team_hs.lock().total() <= TEAM_HANDSHAKES);
    }

    drop(held_sources);
    drop(held_pools);
    drop(held_team_active);
    drop(held_paired_hs);
    drop(held_team_hs);
    assert_eq!(sources.lock().waiting_anywhere(), 0);
    assert_eq!(pools.lock().counts(), (0, 0));
    assert_eq!(pools.lock().team_counts(), (0, 0));
    assert_eq!(team_hs.lock().total(), 0);
    for id in &peer_ids {
        assert_eq!(paired_hs.lock().of(id), 0);
        assert_eq!(team_hs.lock().of(id), 0);
        assert_eq!(pools.lock().team_active_of(id), 0);
        assert_eq!(pools.lock().team_unwelcomed_of(id), 0);
    }
}
