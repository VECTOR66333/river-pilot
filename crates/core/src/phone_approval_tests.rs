use std::time::Duration;

use anyhow::Result;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use river_pilot_net::close::token::{DENIED, EXPIRED, LEAKED, REVOKED, UNKNOWN, USED};
use river_pilot_relay_protocol::{direct::Platform, phone::DeviceInfo};

use crate::{
    phone_approval::{AllowError, AttemptInfo, Claimed, Decision, Transports, revoke},
    phone_pairing::{OfferState, Offers, PairedPhone, Refusal},
    phone_pairing_tests::Phone,
    store::Store,
};

fn store() -> Result<(tempfile::TempDir, Store)> {
    let root = tempfile::tempdir()?;
    let store = Store::open(root.path())?;
    Ok((root, store))
}

fn attempt(phone: &Phone, digits: &str, transport: &str) -> AttemptInfo {
    AttemptInfo {
        device: phone.id(),
        public_key: phone.public_key().to_vec(),
        name: "Ada's\u{202E} iPhone".into(),
        platform: Platform::Ios,
        info: DeviceInfo {
            model: "iPhone 17 Pro".into(),
            os: "iOS 27.1".into(),
            app_version: "1.4".into(),
            reported_ip: None,
        },
        digits: digits.into(),
        transport: transport.into(),
    }
}

fn waiting(claimed: Claimed) -> (String, tokio::sync::oneshot::Receiver<Decision>) {
    match claimed {
        Claimed::Waiting { attempt, decision } => (attempt, decision),
        Claimed::Paired(phone) => panic!("expected to wait, but {} was welcomed", phone.id),
    }
}

fn refused(decision: &mut tokio::sync::oneshot::Receiver<Decision>) -> Refusal {
    match decision.try_recv() {
        Ok(Decision::Refused(refusal)) => refusal,
        Ok(Decision::Allowed(phone)) => panic!("expected a refusal, but {} was allowed", phone.id),
        Err(error) => panic!("expected a refusal, but {error:?}"),
    }
}

fn token(refusal: &Refusal) -> (u16, &str) {
    (refusal.code, refusal.reason.as_str())
}

#[test]
fn a_presented_code_waits_for_the_allow_that_names_its_attempt() -> Result<()> {
    let (_root, store) = store()?;
    let offers = Offers::default();
    let transports = Transports::default();
    let offer = offers.open()?;
    let phone = Phone::new()?;
    let (attempt_id, mut decision) = waiting(
        offers
            .claim(&store, &offer.code, attempt(&phone, "418207", "t1"))
            .unwrap(),
    );
    assert!(decision.try_recv().is_err(), "nothing decided yet");
    match offers.state(&offer.id) {
        OfferState::AwaitingApproval {
            attempt,
            name,
            digits,
            model,
            remaining,
            ..
        } => {
            assert_eq!(attempt, attempt_id);
            assert_eq!(name, "Ada's iPhone", "the bidi override is gone");
            assert_eq!(digits, "418207");
            assert_eq!(model, "iPhone 17 Pro");
            assert!((590..=600).contains(&remaining), "{remaining}");
        }
        other => panic!("expected awaiting approval, got {other:?}"),
    }
    assert!(
        store.paired_phone(&phone.id())?.is_none(),
        "not paired before Allow"
    );
    assert!(
        offers.take(&URL_SAFE_NO_PAD.decode(&offer.code)?).is_none(),
        "the wss path cannot spend a code that waits"
    );

    let paired = offers.allow(&store, &transports, &attempt_id).unwrap();
    match decision.try_recv() {
        Ok(Decision::Allowed(phone)) => assert_eq!(*phone, paired),
        other => panic!("expected the allow, got {other:?}"),
    }
    let row = store.paired_phone(&phone.id())?.expect("paired");
    assert_eq!(row.transport_id.as_deref(), Some("t1"));
    assert!(row.pairing.is_some(), "each Iroh pairing gets its own id");
    assert_eq!(row.generation(), row.pairing.as_deref().unwrap());
    assert_eq!(row.model.as_deref(), Some("iPhone 17 Pro"));
    assert_eq!(row.os.as_deref(), Some("iOS 27.1"));
    assert_eq!(row.app_version.as_deref(), Some("1.4"));
    assert!(row.last_active_at.is_some());
    assert!(transports.knows("t1"));
    assert!(matches!(offers.state(&offer.id), OfferState::Paired { .. }));
    assert!(
        matches!(
            offers.allow(&store, &transports, &attempt_id),
            Err(AllowError::Stale)
        ),
        "a second Allow does nothing"
    );
    Ok(())
}

#[test]
fn the_allowed_phone_is_welcomed_again_with_its_code_and_any_other_is_told_used() -> Result<()> {
    let (_root, store) = store()?;
    let offers = Offers::default();
    let transports = Transports::default();
    let offer = offers.open()?;
    let phone = Phone::new()?;
    let (attempt_id, _decision) = waiting(
        offers
            .claim(&store, &offer.code, attempt(&phone, "111111", "t1"))
            .unwrap(),
    );
    offers.allow(&store, &transports, &attempt_id).unwrap();
    // The welcome was lost: the phone presents its code again.
    match offers
        .claim(&store, &offer.code, attempt(&phone, "222222", "t2"))
        .unwrap()
    {
        Claimed::Paired(row) => assert_eq!(row.id, phone.id()),
        Claimed::Waiting { .. } => panic!("an allowed code does not wait again"),
    }
    let other = Phone::new()?;
    let refusal = offers
        .claim(&store, &offer.code, attempt(&other, "333333", "t3"))
        .unwrap_err();
    assert_eq!(token(&refusal), (4002, USED));
    // Nor does a phone paired in its own right get in on this code.
    let own_offer = offers.open()?;
    let (own_attempt, _own_decision) = waiting(
        offers
            .claim(&store, &own_offer.code, attempt(&other, "444444", "t4"))
            .unwrap(),
    );
    offers.allow(&store, &transports, &own_attempt).unwrap();
    let refusal = offers
        .claim(&store, &offer.code, attempt(&other, "555555", "t5"))
        .unwrap_err();
    assert_eq!(
        token(&refusal),
        (4002, USED),
        "another paired phone is told the code was used"
    );
    Ok(())
}

#[test]
fn a_second_key_on_a_waiting_code_ends_both_attempts_and_closes_the_code() -> Result<()> {
    let (_root, store) = store()?;
    let offers = Offers::default();
    let transports = Transports::default();
    let offer = offers.open()?;
    let first = Phone::new()?;
    let second = Phone::new()?;
    let (attempt_id, mut decision) = waiting(
        offers
            .claim(&store, &offer.code, attempt(&first, "111111", "t1"))
            .unwrap(),
    );
    let refusal = offers
        .claim(&store, &offer.code, attempt(&second, "222222", "t2"))
        .unwrap_err();
    assert_eq!(token(&refusal), (4005, LEAKED));
    assert_eq!(token(&refused(&mut decision)), (4005, LEAKED));
    assert_eq!(offers.state(&offer.id), OfferState::Leaked);
    assert!(matches!(
        offers.allow(&store, &transports, &attempt_id),
        Err(AllowError::Stale)
    ));
    for phone in [&first, &second] {
        let again = offers
            .claim(&store, &offer.code, attempt(phone, "333333", "t3"))
            .unwrap_err();
        assert_eq!(token(&again), (4005, LEAKED), "the code stays closed");
        assert!(store.paired_phone(&phone.id())?.is_none());
    }
    Ok(())
}

#[test]
fn the_same_key_reattaching_gets_a_new_attempt_and_a_stale_allow_does_nothing() -> Result<()> {
    let (_root, store) = store()?;
    let offers = Offers::default();
    let transports = Transports::default();
    let offer = offers.open()?;
    let phone = Phone::new()?;
    let (stale, mut old_decision) = waiting(
        offers
            .claim(&store, &offer.code, attempt(&phone, "111111", "t1"))
            .unwrap(),
    );
    let (fresh, mut decision) = waiting(
        offers
            .claim(&store, &offer.code, attempt(&phone, "222222", "t2"))
            .unwrap(),
    );
    assert_ne!(stale, fresh);
    assert_eq!(
        refused(&mut old_decision).code,
        1011,
        "the old connection is let go"
    );
    match offers.state(&offer.id) {
        OfferState::AwaitingApproval {
            attempt, digits, ..
        } => {
            assert_eq!(attempt, fresh);
            assert_eq!(
                digits, "222222",
                "the prompt shows the new connection's digits"
            );
        }
        other => panic!("expected awaiting approval, got {other:?}"),
    }
    assert!(matches!(
        offers.allow(&store, &transports, &stale),
        Err(AllowError::Stale)
    ));
    assert!(!offers.deny(&stale), "a stale Deny does nothing either");
    assert!(decision.try_recv().is_err());
    offers.allow(&store, &transports, &fresh).unwrap();
    assert!(matches!(decision.try_recv(), Ok(Decision::Allowed(_))));
    assert_eq!(
        store
            .paired_phone(&phone.id())?
            .unwrap()
            .transport_id
            .as_deref(),
        Some("t2"),
        "the transport key is the one on the allowed connection"
    );
    Ok(())
}

#[test]
fn deny_and_closing_the_sheet_refuse_the_phone_and_close_the_code() -> Result<()> {
    let (_root, store) = store()?;
    let offers = Offers::default();
    let phone = Phone::new()?;
    let offer = offers.open()?;
    let (attempt_id, mut decision) = waiting(
        offers
            .claim(&store, &offer.code, attempt(&phone, "111111", "t1"))
            .unwrap(),
    );
    assert!(offers.deny(&attempt_id));
    assert_eq!(token(&refused(&mut decision)), (4005, DENIED));
    assert_eq!(offers.state(&offer.id), OfferState::Denied);
    let again = offers
        .claim(&store, &offer.code, attempt(&phone, "111111", "t1"))
        .unwrap_err();
    assert_eq!(token(&again), (4005, DENIED));

    let sheet = offers.open()?;
    let (_, mut decision) = waiting(
        offers
            .claim(&store, &sheet.code, attempt(&phone, "111111", "t1"))
            .unwrap(),
    );
    offers.cancel(&sheet.id);
    assert_eq!(token(&refused(&mut decision)), (4005, DENIED));
    assert_eq!(
        offers.state(&sheet.id),
        OfferState::Closed,
        "closed here, not a phone denied"
    );
    assert!(store.paired_phone(&phone.id())?.is_none());
    Ok(())
}

#[test]
fn an_allow_after_the_code_expired_is_refused_as_expired() -> Result<()> {
    let (_root, store) = store()?;
    let lifetime = Duration::from_millis(200);
    let offers = Offers::with_lifetime(lifetime);
    let transports = Transports::default();
    let phone = Phone::new()?;
    let offer = offers.open()?;
    let (attempt_id, mut decision) = waiting(
        offers
            .claim(&store, &offer.code, attempt(&phone, "111111", "t1"))
            .unwrap(),
    );
    // Expiry is a matter of time passing: nothing else here waits.
    std::thread::sleep(lifetime);
    assert!(
        matches!(offers.state(&offer.id), OfferState::AwaitingApproval { .. }),
        "a waiting pairing outlives its code's lifetime until Allow is clicked"
    );
    assert!(
        !offers.is_open(&offer.id) && !offers.any_open(),
        "it can pair nothing any more, so it keeps nothing running"
    );
    assert!(matches!(
        offers.allow(&store, &transports, &attempt_id),
        Err(AllowError::Expired)
    ));
    assert_eq!(token(&refused(&mut decision)), (4002, EXPIRED));
    assert_eq!(offers.state(&offer.id), OfferState::Expired);
    assert!(store.paired_phone(&phone.id())?.is_none());
    assert!(!transports.knows("t1"));

    let late = offers.open()?;
    std::thread::sleep(lifetime);
    let refusal = offers
        .claim(&store, &late.code, attempt(&phone, "111111", "t1"))
        .unwrap_err();
    assert_eq!(
        token(&refusal),
        (4002, EXPIRED),
        "presented after it expired"
    );
    Ok(())
}

#[test]
fn an_unknown_or_malformed_code_is_refused_as_unknown() -> Result<()> {
    let (_root, store) = store()?;
    let offers = Offers::default();
    let phone = Phone::new()?;
    for code in [
        URL_SAFE_NO_PAD.encode([5u8; 32]),
        "not base64!".into(),
        URL_SAFE_NO_PAD.encode([5u8; 31]),
    ] {
        let refusal = offers
            .claim(&store, &code, attempt(&phone, "111111", "t1"))
            .unwrap_err();
        assert_eq!(token(&refusal), (4002, UNKNOWN));
    }
    Ok(())
}

#[test]
fn turning_phones_off_ends_every_attempt() -> Result<()> {
    let (_root, store) = store()?;
    let offers = Offers::default();
    let phone = Phone::new()?;
    let offer = offers.open()?;
    let (_, mut decision) = waiting(
        offers
            .claim(&store, &offer.code, attempt(&phone, "111111", "t1"))
            .unwrap(),
    );
    offers.clear();
    assert_eq!(refused(&mut decision).code, 4004);
    assert_eq!(offers.state(&offer.id), OfferState::Closed);
    Ok(())
}

#[test]
fn revoking_one_phone_leaves_the_other_untouched_and_ends_its_attempts() -> Result<()> {
    let (_root, store) = store()?;
    let offers = Offers::default();
    let transports = Transports::default();
    let (kept, gone) = (Phone::new()?, Phone::new()?);
    for (phone, transport) in [(&kept, "t-kept"), (&gone, "t-gone")] {
        let offer = offers.open()?;
        let (attempt_id, _) = waiting(
            offers
                .claim(&store, &offer.code, attempt(phone, "111111", transport))
                .unwrap(),
        );
        offers.allow(&store, &transports, &attempt_id).unwrap();
    }
    let kept_row = store.paired_phone(&kept.id())?.unwrap();
    // The revoked phone also waits on a new code, as a re-pairing would.
    let offer = offers.open()?;
    let (_, mut decision) = waiting(
        offers
            .claim(&store, &offer.code, attempt(&gone, "222222", "t-new"))
            .unwrap(),
    );

    assert!(revoke(&store, &offers, &transports, &gone.id())?);
    assert!(store.paired_phone(&gone.id())?.is_none(), "its row is gone");
    assert!(
        !transports.knows("t-gone"),
        "its transport key is forgotten"
    );
    assert_eq!(
        token(&refused(&mut decision)),
        (4001, REVOKED),
        "its attempt ended"
    );
    assert_eq!(
        store.paired_phone(&kept.id())?,
        Some(kept_row),
        "the other row is untouched"
    );
    assert!(transports.knows("t-kept"));
    assert!(
        !revoke(&store, &offers, &transports, &gone.id())?,
        "already gone"
    );
    Ok(())
}

#[test]
fn the_transport_index_loads_from_the_rows_and_follows_registration() -> Result<()> {
    let (_root, store) = store()?;
    let phone = Phone::new()?;
    store.pair_phone(&PairedPhone {
        id: phone.id(),
        name: "Ada's iPhone".into(),
        public_key: URL_SAFE_NO_PAD.encode(phone.public_key()),
        paired_at: "2026-11-30T00:00:00.000Z".into(),
        transport_id: Some("t-old".into()),
        ..PairedPhone::default()
    })?;
    let transports = Transports::load(&store)?;
    assert!(transports.knows("t-old"));
    assert_eq!(transports.device("t-old"), Some(phone.id()));
    let generation = "2026-11-30T00:00:00.000Z";
    assert!(store.phone_transport(&phone.id(), generation, "t-new")?);
    assert_eq!(transports.register(&phone.id(), "t-new"), None);
    assert!(!transports.knows("t-old"), "one transport key per phone");
    assert!(transports.knows("t-new"));
    assert!(!store.phone_transport("no-such-phone", generation, "t-x")?);
    // Another device that proves the same transport key takes it, and says
    // from whom.
    assert_eq!(
        transports.register("other-device", "t-new"),
        Some(phone.id())
    );
    assert_eq!(transports.device("t-new"), Some("other-device".into()));
    Ok(())
}

#[test]
fn device_bound_offer_pool_enforces_caps_dedup_and_isolates_qr_pool() -> Result<()> {
    use crate::phone_pairing::ValidatedP256Key;
    let (_root, store) = store()?;
    let offers = Offers::default();
    let qr_offers: Vec<_> = (0..crate::phone_pairing::OPEN_OFFERS)
        .map(|_| offers.open())
        .collect::<Result<_>>()?;
    for qr in &qr_offers {
        assert!(matches!(offers.state(&qr.id), OfferState::Open { .. }));
    }

    // Malformed and off-curve keys are rejected before touching the pool.
    assert!(ValidatedP256Key::from_bytes(vec![]).is_err());
    assert!(
        ValidatedP256Key::from_bytes(vec![4; 65]).is_err(),
        "off-curve 65-byte point must be rejected"
    );
    let sample = Phone::new()?;
    let sample_key = ValidatedP256Key::from_bytes(sample.public_key().to_vec()).unwrap();
    assert!(
        offers
            .open_for_device("", "Hub".into(), sample_key)
            .is_err()
    );

    // Fill per-calling-peer cap (4 distinct phones) and verify 5th is refused.
    let mut h1_phones = Vec::new();
    let mut h1_codes = Vec::new();
    for _ in 0..crate::phone_pairing::DEVICE_OFFERS_PER_PEER {
        let p = Phone::new()?;
        let k = ValidatedP256Key::from_bytes(p.public_key().to_vec()).unwrap();
        let o = offers.open_for_device("h1", "Hub 1".into(), k)?;
        assert!(
            !format!("{o:?}").contains(&o.code),
            "NewOffer Debug must redact code"
        );
        h1_codes.push(o.code);
        h1_phones.push(p);
    }
    let extra = Phone::new()?;
    assert!(
        offers
            .open_for_device(
                "h1",
                "Hub 1".into(),
                ValidatedP256Key::from_bytes(extra.public_key().to_vec()).unwrap(),
            )
            .is_err(),
        "5th distinct key from same peer must hit per-peer cap"
    );

    // Retry for the same (from_host, public_key) replaces the old offer without exhausting the cap,
    // and the replaced code closes with DENIED (4005), matching QR OfferState::Replaced.
    let retried = offers.open_for_device(
        "h1",
        "Hub 1".into(),
        ValidatedP256Key::from_bytes(h1_phones[0].public_key().to_vec()).unwrap(),
    )?;
    assert_ne!(retried.code, h1_codes[0]);
    let old_refused = offers
        .claim(&store, &h1_codes[0], attempt(&h1_phones[0], "111111", "t0"))
        .unwrap_err();
    assert_eq!(
        token(&old_refused),
        (4005, DENIED),
        "replaced code matches QR Replaced wire token"
    );
    // Legacy wss:// Offers::take must never spend a key-bound Iroh offer.
    assert!(
        offers
            .take(&URL_SAFE_NO_PAD.decode(&retried.code)?)
            .is_none()
    );

    // Fill global cap (16 total across 4 peers), then verify 17th is refused without evicting others.
    for peer_idx in 2..=4 {
        let host = format!("h{peer_idx}");
        for _ in 0..crate::phone_pairing::DEVICE_OFFERS_PER_PEER {
            let p = Phone::new()?;
            let k = ValidatedP256Key::from_bytes(p.public_key().to_vec()).unwrap();
            offers.open_for_device(&host, format!("Hub {peer_idx}"), k)?;
        }
    }
    let overflow = Phone::new()?;
    assert!(
        offers
            .open_for_device(
                "h5",
                "Hub 5".into(),
                ValidatedP256Key::from_bytes(overflow.public_key().to_vec()).unwrap(),
            )
            .is_err(),
        "17th active offer across peers must hit global cap"
    );

    // Interactive QR pool (OPEN_OFFERS = 4) is completely untouched.
    for qr in &qr_offers {
        assert!(
            matches!(offers.state(&qr.id), OfferState::Open { .. }),
            "background key-bound offers must never evict interactive QR offers"
        );
    }
    Ok(())
}

#[test]
fn device_bound_offer_key_mismatch_permanently_closes_as_leaked() -> Result<()> {
    use crate::phone_pairing::ValidatedP256Key;
    let (_root, store) = store()?;
    let offers = Offers::default();
    let transports = Transports::default();
    let rightful = Phone::new()?;
    let attacker = Phone::new()?;
    let offer = offers.open_for_device(
        "hub-1",
        "Laptop".into(),
        ValidatedP256Key::from_bytes(rightful.public_key().to_vec()).unwrap(),
    )?;

    let mismatch = offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer.code,
            attempt(&attacker, "111111", "t-bad"),
        )
        .unwrap_err();
    assert_eq!(token(&mismatch), (4005, LEAKED));
    assert!(store.paired_phone(&attacker.id())?.is_none());

    // Even the rightful key cannot redeem the leaked code afterwards.
    let rightful_after = offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer.code,
            attempt(&rightful, "222222", "t-good"),
        )
        .unwrap_err();
    assert_eq!(token(&rightful_after), (4005, LEAKED));
    assert!(store.paired_phone(&rightful.id())?.is_none());
    Ok(())
}

#[test]
fn device_bound_offer_expiry_reuse_revocation_and_idempotent_retry() -> Result<()> {
    use crate::phone_pairing::ValidatedP256Key;
    let (_root, store) = store()?;
    let short = Offers::with_lifetime(Duration::ZERO);
    let phone = Phone::new()?;
    let other = Phone::new()?;
    let phone_key = ValidatedP256Key::from_bytes(phone.public_key().to_vec()).unwrap();
    let other_key = ValidatedP256Key::from_bytes(other.public_key().to_vec()).unwrap();
    let expiring = short.open_for_device("hub-1", "Laptop".into(), phone_key.clone())?;
    let expired_err = short
        .claim(&store, &expiring.code, attempt(&phone, "111111", "t1"))
        .unwrap_err();
    assert_eq!(token(&expired_err), (4002, EXPIRED));

    let offers = Offers::default();
    let transports = Transports::default();
    let offer = offers.open_for_device("hub-1", "Laptop".into(), phone_key.clone())?;
    let (claimed, newly_paired) = offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer.code,
            attempt(&phone, "111111", "t1"),
        )
        .unwrap();
    assert!(newly_paired, "first redemption creates a new pairing");
    let Claimed::Paired(paired) = claimed else {
        panic!("matching key-bound offer must immediately pair without AwaitingApproval");
    };
    assert_eq!(paired.id, phone.id());
    assert_eq!(paired.paired_via_host.as_deref(), Some("hub-1"));
    assert_eq!(paired.paired_via_name.as_deref(), Some("Laptop"));
    assert!(transports.knows("t1"));

    // Second key attempting to reuse a redeemed code gets USED — even if
    // that second phone is already paired in its own right!
    let other_offer = offers.open_for_device("hub-1", "Laptop".into(), other_key)?;
    offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &other_offer.code,
            attempt(&other, "222220", "t2"),
        )
        .unwrap();
    let reuse = offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer.code,
            attempt(&other, "222222", "t2"),
        )
        .unwrap_err();
    assert_eq!(token(&reuse), (4002, USED));

    // Idempotent retry by the same rightful phone within TTL succeeds (Welcome dropped).
    let (retry, retry_new) = offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer.code,
            attempt(&phone, "333333", "t1"),
        )
        .unwrap();
    assert!(!retry_new);
    assert!(matches!(retry, Claimed::Paired(row) if row.id == phone.id()));

    // Revoking clears both allowed replay and any pending device_open offers for that phone,
    // recording DENIED on cleared device_open offers (matching QR close semantics).
    let pending = offers.open_for_device("hub-1", "Laptop".into(), phone_key)?;
    assert!(revoke(&store, &offers, &transports, &phone.id())?);
    assert_eq!(
        token(
            &offers
                .claim(&store, &offer.code, attempt(&phone, "444444", "t3"))
                .unwrap_err()
        ),
        (4002, UNKNOWN)
    );
    assert_eq!(
        token(
            &offers
                .claim(&store, &pending.code, attempt(&phone, "555555", "t4"))
                .unwrap_err()
        ),
        (4005, DENIED)
    );

    // Clearing all offers (phones turned off) drops pending device_open offers too.
    let fresh = Phone::new()?;
    let fresh_key = ValidatedP256Key::from_bytes(fresh.public_key().to_vec()).unwrap();
    let cleared = offers.open_for_device("hub-1", "Laptop".into(), fresh_key)?;
    offers.clear();
    assert_eq!(
        token(
            &offers
                .claim(&store, &cleared.code, attempt(&fresh, "666666", "t5"))
                .unwrap_err()
        ),
        (4002, UNKNOWN)
    );
    Ok(())
}

#[test]
fn device_bound_offer_revocation_block_is_durable_uncapped_and_cleared_only_by_manual_qr_allow()
-> Result<()> {
    use crate::phone_approval::revoke_all;
    use crate::phone_pairing::ValidatedP256Key;

    let (root, store) = store()?;
    let db_file = store.conn.path().expect("sqlite file path").to_owned();
    let offers = Offers::default();
    let transports = Transports::default();
    let phone = Phone::new()?;
    let phone_key = ValidatedP256Key::from_bytes(phone.public_key().to_vec()).unwrap();

    // Verify table is local-only (never synced / never in peer snapshots).
    assert!(crate::log::LOCAL.contains(&"phone_direct_revocations"));

    // 1. Pair via direct offer, then revoke on P.
    let offer = offers.open_for_device("hub-1", "Laptop".into(), phone_key.clone())?;
    offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer.code,
            attempt(&phone, "111111", "t1"),
        )
        .unwrap();
    assert!(revoke(&store, &offers, &transports, &phone.id())?);
    assert!(store.is_direct_pair_revoked(&phone.id())?);

    // 2. Restart daemon (drop store + fresh Offers): revocation MUST still hold!
    let version_before: i64 = store
        .conn
        .query_row("PRAGMA user_version", [], |row| row.get(0))?;
    drop(store);
    let restarted_store = Store::open(root.path())?;
    let restarted_offers = Offers::default();
    let restarted_transports = Transports::load(&restarted_store)?;
    assert!(
        restarted_store.is_direct_pair_revoked(&phone.id())?,
        "direct-pair revocation must survive daemon restart"
    );
    // Even if a raced offer is presented after restart, claim_for_iroh refuses with (4001, REVOKED).
    let post_restart_offer =
        restarted_offers.open_for_device("hub-1", "Laptop".into(), phone_key.clone())?;
    let post_restart_err = restarted_offers
        .claim_for_iroh(
            &restarted_store,
            Some(&restarted_transports),
            &post_restart_offer.code,
            attempt(&phone, "222222", "t2"),
        )
        .unwrap_err();
    assert_eq!(token(&post_restart_err), (4001, REVOKED));
    assert!(restarted_store.paired_phone(&phone.id())?.is_none());

    // 3. More than 256 revocations (300 phones): oldest (#0) AND `phone` MUST still be refused!
    let oldest_id = "revoked-phone-000";
    for i in 0..300usize {
        let dev_id = format!("revoked-phone-{i:03}");
        restarted_store.pair_phone(&PairedPhone {
            id: dev_id.clone(),
            name: format!("Phone {i}"),
            platform: Platform::Ios,
            public_key: URL_SAFE_NO_PAD.encode(phone.public_key()),
            paired_at: "2026-12-12T00:00:00.000Z".into(),
            ..PairedPhone::default()
        })?;
        assert!(restarted_store.revoke_phone(&dev_id)?);
    }
    assert!(
        restarted_store.is_direct_pair_revoked(oldest_id)?,
        "oldest of >256 revocations must never be evicted"
    );
    assert!(
        restarted_store.is_direct_pair_revoked(&phone.id())?,
        "earlier revoked phone must never be evicted after >256 other revocations"
    );
    assert!(restarted_store.is_direct_pair_revoked("revoked-phone-299")?);

    // 4. Manual interactive QR Allow atomically clears the durable revocation for `phone`
    //    (and leaves other revoked phones untouched).
    let qr = restarted_offers.open()?;
    let (attempt_id, _decision) = waiting(
        restarted_offers
            .claim(&restarted_store, &qr.code, attempt(&phone, "333333", "t3"))
            .unwrap(),
    );
    restarted_offers
        .allow(&restarted_store, &restarted_transports, &attempt_id)
        .unwrap();
    assert!(
        !restarted_store.is_direct_pair_revoked(&phone.id())?,
        "manual QR Allow must clear durable revocation for that device"
    );
    assert!(
        restarted_store.is_direct_pair_revoked(oldest_id)?,
        "manual QR Allow for one phone must not clear another phone's revocation"
    );

    // revoke_all also durably blocks all previously paired devices atomically.
    assert_eq!(
        revoke_all(
            &restarted_store,
            &restarted_offers,
            &restarted_transports,
            REVOKED
        )?,
        1
    );
    assert!(restarted_store.is_direct_pair_revoked(&phone.id())?);

    // 5. Rollback -> old binary opening the DB -> re-upgrade:
    //    - `PRAGMA user_version` is NOT bumped.
    //    - An older binary unaware of `phone_direct_revocations` opens the exact DB,
    //      reads/writes `paired_phones` cleanly, and ignores the additive table.
    //    - Re-upgrading (reopening `Store::open`) preserves the durable revocation.
    drop(restarted_store);
    {
        let old_binary_conn = rusqlite::Connection::open(&db_file)?;
        let old_ver: i64 =
            old_binary_conn.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        assert_eq!(old_ver, version_before, "user_version must not bump");
        let count: i64 =
            old_binary_conn
                .query_row("SELECT count(*) FROM paired_phones", [], |row| row.get(0))?;
        assert_eq!(count, 0);
        // Simulate older binary pairing another phone during rollback.
        old_binary_conn.execute(
            "INSERT INTO paired_phones(id, body) VALUES(?1, ?2)",
            rusqlite::params![
                "rollback-phone",
                serde_json::to_string(&PairedPhone {
                    id: "rollback-phone".into(),
                    name: "Rollback Phone".into(),
                    platform: Platform::Ios,
                    public_key: URL_SAFE_NO_PAD.encode(phone.public_key()),
                    paired_at: "2026-12-12T00:00:00.000Z".into(),
                    ..PairedPhone::default()
                })?
            ],
        )?;
    }
    let reupgraded_store = Store::open(root.path())?;
    assert!(
        reupgraded_store.paired_phone("rollback-phone")?.is_some(),
        "pairing written by older binary during rollback must survive re-upgrade"
    );
    assert!(
        reupgraded_store.is_direct_pair_revoked(&phone.id())?,
        "durable revocation must survive rollback and re-upgrade"
    );
    assert!(reupgraded_store.is_direct_pair_revoked(oldest_id)?);
    Ok(())
}

#[test]
fn device_bound_offer_redemption_preserves_already_paired_row() -> Result<()> {
    use crate::phone_pairing::ValidatedP256Key;

    let (_root, store) = store()?;
    let offers = Offers::default();
    let transports = Transports::default();
    let phone = Phone::new()?;
    let other = Phone::new()?;
    let phone_key = ValidatedP256Key::from_bytes(phone.public_key().to_vec()).unwrap();

    // 1. Mint a key-bound offer first (simulating a race with manual QR pairing).
    let raced = offers.open_for_device("hub-1", "Laptop".into(), phone_key)?;

    // 2. Pair the phone manually via interactive QR, then rename it.
    let qr = offers.open()?;
    let (attempt_id, _) = waiting(
        offers
            .claim(&store, &qr.code, attempt(&phone, "111111", "t-qr"))
            .unwrap(),
    );
    offers.allow(&store, &transports, &attempt_id).unwrap();
    assert!(store.rename_phone(&phone.id(), "My Custom Name")?);
    let before = store.paired_phone(&phone.id())?.expect("paired");
    assert!(before.paired_via_host.is_none());
    assert!(before.paired_via_name.is_none());

    // 3. Redeeming the raced key-bound offer preserves the existing row verbatim
    //    and returns newly_paired == false (so live sessions are never hung up).
    let mut raced_attempt = attempt(&phone, "222222", "t-raced");
    raced_attempt.name = "Attempted Overwrite".into();
    let (claimed, newly_paired) = offers
        .claim_for_iroh(&store, Some(&transports), &raced.code, raced_attempt)
        .unwrap();
    assert!(
        !newly_paired,
        "already-paired redemption must not bump generation or hang up live sessions"
    );
    let Claimed::Paired(returned) = claimed else {
        panic!("expected idempotent Paired");
    };
    let after = store.paired_phone(&phone.id())?.expect("still paired");
    assert_eq!(after, before, "existing paired row must stay untouched");
    assert_eq!(*returned, before);
    assert_eq!(after.name, "My Custom Name");
    assert_eq!(after.generation(), before.generation());
    assert!(after.paired_via_host.is_none());
    assert!(after.paired_via_name.is_none());

    // Consumed offer still refuses a second phone as USED.
    let reuse = offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &raced.code,
            attempt(&other, "333333", "t-other"),
        )
        .unwrap_err();
    assert_eq!(token(&reuse), (4002, USED));
    Ok(())
}

#[test]
fn revoke_all_deletes_corrupt_rows_and_blocks_all_removed_ids_without_parsing_json() -> Result<()> {
    use crate::phone_approval::revoke_all;
    use crate::phone_pairing::ValidatedP256Key;
    use river_pilot_net::close::token::RESET;

    let (_root, store) = store()?;
    let offers = Offers::default();
    let transports = Transports::default();
    let phone = Phone::new()?;
    let phone_key = ValidatedP256Key::from_bytes(phone.public_key().to_vec()).unwrap();

    // Pair one valid phone and insert one corrupt/future-version row directly.
    let offer = offers.open_for_device("hub-host", "Hub Mac".into(), phone_key.clone())?;
    offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer.code,
            attempt(&phone, "111111", "t1"),
        )
        .unwrap();
    store.conn.execute(
        "INSERT INTO paired_phones (id, body) VALUES (?1, ?2)",
        rusqlite::params![
            "corrupt-device-id",
            "{\"platform\":\"future_os_v99\",\"bad\":true}"
        ],
    )?;
    // Confirm paired_phones() itself would fail to parse this corrupt row.
    assert!(store.paired_phones().is_err());

    // revoke_all must still succeed in one transaction, delete both rows, and durably block both IDs.
    let removed = revoke_all(&store, &offers, &transports, RESET)?;
    assert_eq!(removed, 2);
    assert!(store.paired_phones()?.is_empty());
    assert!(
        store.is_direct_pair_revoked(&phone.id())?,
        "valid device removed alongside corrupt row must be durably revoked"
    );
    assert!(
        store.is_direct_pair_revoked("corrupt-device-id")?,
        "corrupt row's device ID must also be durably revoked"
    );
    let raced = offers.open_for_device("hub-host", "Hub Mac".into(), phone_key)?;
    let err = offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &raced.code,
            attempt(&phone, "222222", "t2"),
        )
        .unwrap_err();
    assert_eq!(token(&err), (4001, REVOKED));
    Ok(())
}

#[test]
fn entering_shared_mode_invalidates_pending_direct_offers_and_refuses_mid_transition_redemption()
-> Result<()> {
    use crate::phone_pairing::ValidatedP256Key;
    use river_pilot_net::close::token::DENIED;

    let (_root, store) = store()?;
    let offers = Offers::default();
    let transports = Transports::default();
    let phone = Phone::new()?;
    let phone_key = ValidatedP256Key::from_bytes(phone.public_key().to_vec()).unwrap();

    // 1. Mint while personal, then disable via shared-mode transition (`phones::configure`).
    let offer1 = offers.open_for_device("hub-host", "Hub Mac".into(), phone_key.clone())?;
    offers.set_direct_offers_enabled(false);
    // Issuance fails while disabled.
    assert!(
        offers
            .open_for_device("hub-host", "Hub Mac".into(), phone_key.clone())
            .is_err()
    );
    // Redemption fails as DENIED and creates no pairing.
    let err1 = offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer1.code,
            attempt(&phone, "111111", "t1"),
        )
        .unwrap_err();
    assert_eq!(token(&err1), (4005, DENIED));
    assert!(store.paired_phones()?.is_empty());

    // Turning shared mode back off does NOT resurrect the invalidated offer.
    offers.set_direct_offers_enabled(true);
    let err_after_reenable = offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer1.code,
            attempt(&phone, "222222", "t2"),
        )
        .unwrap_err();
    assert_eq!(token(&err_after_reenable), (4005, DENIED));
    assert!(store.paired_phones()?.is_empty());

    // 2. Mid-transition race: offer minted before `configure` runs, policy flips to false.
    let offer2 = offers.open_for_device("hub-host", "Hub Mac".into(), phone_key.clone())?;
    let offer_other_hub =
        offers.open_for_device("hub-2", "Second Hub".into(), phone_key.clone())?;
    let err2 = offers
        .claim_for_iroh_with_policy(
            &store,
            Some(&transports),
            &offer2.code,
            attempt(&phone, "333333", "t3"),
            |from_host| from_host != "hub-host",
        )
        .unwrap_err();
    assert_eq!(token(&err2), (4005, DENIED));
    assert!(store.paired_phones()?.is_empty());
    // And the raced offer is permanently closed (cannot redeem even if policy later returns true).
    let err2_retry = offers
        .claim_for_iroh_with_policy(
            &store,
            Some(&transports),
            &offer2.code,
            attempt(&phone, "444444", "t4"),
            |_| true,
        )
        .unwrap_err();
    assert_eq!(token(&err2_retry), (4005, DENIED));
    // Unlinking `hub-host` does not cancel an unrelated linked personal hub's offer.
    let (claimed_other, newly_paired) = offers
        .claim_for_iroh_with_policy(
            &store,
            Some(&transports),
            &offer_other_hub.code,
            attempt(&phone, "555555", "t5"),
            |from_host| from_host == "hub-2",
        )
        .unwrap();
    assert!(newly_paired);
    assert!(matches!(claimed_other, Claimed::Paired(_)));

    // Concurrent issuance race before `configure` runs also refuses when policy returns false.
    assert!(
        offers
            .open_for_device_if("hub-host", "Hub Mac".into(), phone_key, || false)
            .is_err()
    );
    Ok(())
}

#[test]
fn rollback_trigger_catches_old_binary_delete_and_preserves_revocation_on_reupgrade() -> Result<()>
{
    use crate::phone_pairing::ValidatedP256Key;

    let (root, store) = store()?;
    let db_file = store.conn.path().expect("sqlite file path").to_owned();
    let offers = Offers::default();
    let transports = Transports::default();
    let phone = Phone::new()?;
    let phone_key = ValidatedP256Key::from_bytes(phone.public_key().to_vec()).unwrap();

    // 1. Pair a phone on the new daemon.
    let offer = offers.open_for_device("hub-1", "Laptop".into(), phone_key.clone())?;
    offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer.code,
            attempt(&phone, "111111", "t1"),
        )
        .unwrap();
    drop(store);

    // 2. Roll back to an older binary that only runs raw `DELETE FROM paired_phones`.
    {
        let old_conn = rusqlite::Connection::open(&db_file)?;
        let deleted = old_conn.execute("DELETE FROM paired_phones WHERE id=?1", [&phone.id()])?;
        assert_eq!(deleted, 1);
    }

    // 3. Re-upgrade: trigger populated `phone_direct_revocations`, so direct-pair
    //    redemption is refused as REVOKED.
    let reupgraded = Store::open(root.path())?;
    assert!(
        reupgraded.is_direct_pair_revoked(&phone.id())?,
        "AFTER DELETE trigger must record old-binary revocation across re-upgrade"
    );
    let after_offer = offers.open_for_device("hub-1", "Laptop".into(), phone_key)?;
    let err = offers
        .claim_for_iroh(
            &reupgraded,
            Some(&transports),
            &after_offer.code,
            attempt(&phone, "222222", "t2"),
        )
        .unwrap_err();
    assert_eq!(token(&err), (4001, REVOKED));
    Ok(())
}

#[test]
fn phone_initiated_unpair_does_not_revoke_and_qr_allow_clears_only_that_device() -> Result<()> {
    use crate::phone_approval::unpair;
    use crate::phone_pairing::ValidatedP256Key;

    let (root, store) = store()?;
    let offers = Offers::default();
    let transports = Transports::default();
    let phone = Phone::new()?;
    let other_phone = Phone::new()?;
    let phone_key = ValidatedP256Key::from_bytes(phone.public_key().to_vec()).unwrap();
    let other_key = ValidatedP256Key::from_bytes(other_phone.public_key().to_vec()).unwrap();

    // 1. Pair directly, then run phone-initiated `unpair` (`revoke_pairing`).
    let offer = offers.open_for_device("hub-1", "Laptop".into(), phone_key.clone())?;
    offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer.code,
            attempt(&phone, "111111", "t1"),
        )
        .unwrap();
    let generation = store
        .paired_phone(&phone.id())?
        .expect("paired row")
        .generation()
        .to_owned();
    assert!(unpair(&store, &transports, &phone.id(), &generation)?);
    assert!(store.paired_phone(&phone.id())?.is_none());
    assert!(
        !store.is_direct_pair_revoked(&phone.id())?,
        "phone-initiated unpair on new binary must stay non-revoking"
    );

    // Direct pairing still works after phone-initiated unpair.
    let offer2 = offers.open_for_device("hub-1", "Laptop".into(), phone_key)?;
    offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &offer2.code,
            attempt(&phone, "222222", "t2"),
        )
        .unwrap();

    // 2. Pair and revoke a second phone too; QR Allow of `phone` clears ONLY `phone`'s
    //    revocation and leaves `other_phone` revoked across restart.
    let other_offer = offers.open_for_device("hub-1", "Laptop".into(), other_key)?;
    offers
        .claim_for_iroh(
            &store,
            Some(&transports),
            &other_offer.code,
            attempt(&other_phone, "333333", "t3"),
        )
        .unwrap();
    assert!(revoke(&store, &offers, &transports, &phone.id())?);
    assert!(revoke(&store, &offers, &transports, &other_phone.id())?);
    assert!(store.is_direct_pair_revoked(&phone.id())?);
    assert!(store.is_direct_pair_revoked(&other_phone.id())?);

    let qr = offers.open()?;
    let (attempt_id, _decision) = waiting(
        offers
            .claim(&store, &qr.code, attempt(&phone, "444444", "t4"))
            .unwrap(),
    );
    offers.allow(&store, &transports, &attempt_id).unwrap();
    assert!(
        !store.is_direct_pair_revoked(&phone.id())?,
        "manual QR Allow must clear that phone's revocation"
    );
    assert!(
        store.is_direct_pair_revoked(&other_phone.id())?,
        "manual QR Allow of one phone must leave other revoked phones blocked"
    );
    drop(store);

    let reopened = Store::open(root.path())?;
    assert!(!reopened.is_direct_pair_revoked(&phone.id())?);
    assert!(reopened.is_direct_pair_revoked(&other_phone.id())?);
    Ok(())
}
