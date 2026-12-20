//! Bounded, content-free local observability counters for `river-pilot/team/1`.
//!
//! No thread, user, or peer identifiers are stored or emitted, and no outbound telemetry
//! is sent (`apps/river-pilot/AGENTS.md` Telemetry). Counters are scoped per daemon data
//! root and read locally via [`shared_metrics`] / [`TeamMetrics::snapshot`].

use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{
        Arc, LazyLock,
        atomic::{AtomicU64, Ordering},
    },
};

use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

use super::peers_config::PairAttemptError;

static METRICS: LazyLock<Mutex<HashMap<PathBuf, Arc<TeamMetrics>>>> =
    LazyLock::new(Default::default);

pub fn shared_metrics(root: &Path) -> Arc<TeamMetrics> {
    METRICS
        .lock()
        .entry(root.to_path_buf())
        .or_default()
        .clone()
}

#[cfg(test)]
pub fn reset_metrics(root: &Path) {
    METRICS.lock().remove(root);
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrameRejectReason {
    Empty,
    Oversized,
    Truncated,
    Decode,
    Timeout,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnRefuseReason {
    TeamOff,
    BadHello,
    UnsupportedVersion,
    Revoked,
    Busy,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RevokeRecheckPoint {
    BeforeWelcome,
    AfterInsert,
    OnRpc,
}

macro_rules! team_counters {
    ($($field:ident),* $(,)?) => {
        #[derive(Default)]
        pub struct TeamMetrics { $(pub(crate) $field: AtomicU64,)* }

        #[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
        #[serde(rename_all = "camelCase")]
        pub struct TeamMetricsSnapshot { $(pub $field: u64,)* }

        impl TeamMetrics {
            pub fn snapshot(&self) -> TeamMetricsSnapshot {
                TeamMetricsSnapshot { $($field: self.$field.load(Ordering::Relaxed),)* }
            }
        }
    };
}

team_counters!(
    pairing_attempts,
    pairing_succeeded,
    pairing_failed_no_offer,
    pairing_failed_expired,
    pairing_failed_rate_limited,
    pairing_failed_invalid_code,
    pairing_failed_invalid_request,
    pairing_failed_busy,
    pairing_failed_denied,
    pairing_failed_disconnected,
    pairing_failed_save,
    connections_welcomed,
    connections_refused_team_off,
    connections_refused_bad_hello,
    connections_refused_unsupported_version,
    connections_refused_revoked,
    connections_refused_busy,
    revocation_recheck_before_welcome,
    revocation_recheck_after_insert,
    revocation_recheck_on_rpc,
    frame_rejected_empty,
    frame_rejected_oversized,
    frame_rejected_truncated,
    frame_rejected_decode,
    frame_rejected_timeout,
    deliver_result_delivered,
    deliver_result_idempotent_replay,
    deliver_result_rejected_size,
    deliver_result_rejected_auth,
    outbound_dials_ok,
    outbound_dials_failed,
    outbound_pool_evictions,
    directory_sync_ok,
    directory_sync_err,
    attestation_verified,
    attestation_rejected,
);

pub(crate) fn inc(c: &AtomicU64) {
    c.fetch_add(1, Ordering::Relaxed);
}

impl TeamMetrics {
    pub fn record_directory_sync(&self, ok: bool) {
        inc(if ok {
            &self.directory_sync_ok
        } else {
            &self.directory_sync_err
        });
    }

    pub fn record_pairing_error(&self, err: &PairAttemptError) {
        use PairAttemptError::*;
        inc(match err {
            NoOffer => &self.pairing_failed_no_offer,
            Expired => &self.pairing_failed_expired,
            RateLimited => &self.pairing_failed_rate_limited,
            InvalidCode => &self.pairing_failed_invalid_code,
            InvalidRequest => &self.pairing_failed_invalid_request,
            Busy => &self.pairing_failed_busy,
        });
    }

    pub fn record_connection_refused(&self, r: ConnRefuseReason) {
        use ConnRefuseReason::*;
        inc(match r {
            TeamOff => &self.connections_refused_team_off,
            BadHello => &self.connections_refused_bad_hello,
            UnsupportedVersion => &self.connections_refused_unsupported_version,
            Revoked => &self.connections_refused_revoked,
            Busy => &self.connections_refused_busy,
        });
    }

    pub fn record_revocation_recheck(&self, p: RevokeRecheckPoint) {
        use RevokeRecheckPoint::*;
        inc(match p {
            BeforeWelcome => &self.revocation_recheck_before_welcome,
            AfterInsert => &self.revocation_recheck_after_insert,
            OnRpc => &self.revocation_recheck_on_rpc,
        });
    }

    pub fn record_frame_rejected(&self, r: FrameRejectReason) {
        use FrameRejectReason::*;
        inc(match r {
            Empty => &self.frame_rejected_empty,
            Oversized => &self.frame_rejected_oversized,
            Truncated => &self.frame_rejected_truncated,
            Decode => &self.frame_rejected_decode,
            Timeout => &self.frame_rejected_timeout,
        });
    }
}
