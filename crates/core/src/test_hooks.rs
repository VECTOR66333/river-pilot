use std::{
    borrow::Borrow,
    collections::HashMap,
    future::Future,
    hash::Hash,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};

use parking_lot::Mutex;

struct HookEntry<F> {
    id: u64,
    completed: Arc<AtomicBool>,
    hook: F,
}

/// Process-global test hook table keyed by host or `(host, thread_id)` so
/// concurrent tests in a single-process `cargo test` binary never steal or
/// overwrite each other's mid-transaction or pre-read hooks.
pub(crate) struct ScopedHooks<K, F> {
    next_id: AtomicU64,
    entries: Mutex<HashMap<K, HookEntry<F>>>,
}

impl<K, F> Default for ScopedHooks<K, F> {
    fn default() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            entries: Mutex::new(HashMap::new()),
        }
    }
}

#[must_use]
pub(crate) struct ScopedHookGuard<K: Eq + Hash + 'static, F: 'static> {
    table: &'static ScopedHooks<K, F>,
    key: K,
    id: u64,
    completed: Arc<AtomicBool>,
}

impl<K: Eq + Hash + 'static, F: 'static> ScopedHookGuard<K, F> {
    pub(crate) fn is_pending(&self) -> bool {
        self.table
            .entries
            .lock()
            .get(&self.key)
            .is_some_and(|entry| entry.id == self.id)
    }

    pub(crate) fn completed(&self) -> bool {
        self.completed.load(Ordering::Acquire)
    }
}

impl<K: Eq + Hash + 'static, F: 'static> Drop for ScopedHookGuard<K, F> {
    fn drop(&mut self) {
        let mut entries = self.table.entries.lock();
        if entries
            .get(&self.key)
            .is_some_and(|entry| entry.id == self.id)
        {
            entries.remove(&self.key);
        }
    }
}

impl<K: Clone + Eq + Hash + 'static, F: 'static> ScopedHooks<K, F> {
    pub(crate) fn set(&'static self, key: K, hook: F) -> ScopedHookGuard<K, F> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let completed = Arc::new(AtomicBool::new(false));
        let prev = self.entries.lock().insert(
            key.clone(),
            HookEntry {
                id,
                completed: completed.clone(),
                hook,
            },
        );
        assert!(prev.is_none(), "test hook already armed for this key");
        ScopedHookGuard {
            table: self,
            key,
            id,
            completed,
        }
    }

    pub(crate) fn run<Q>(&self, key: &Q)
    where
        K: Borrow<Q>,
        Q: Hash + Eq + ?Sized,
        F: FnOnce(),
    {
        let taken = {
            let mut entries = self.entries.lock();
            if entries.is_empty() {
                return;
            }
            entries.remove(key)
        };
        if let Some(entry) = taken {
            (entry.hook)();
            entry.completed.store(true, Ordering::Release);
        }
    }

    pub(crate) fn run_with(&self, make_key: impl FnOnce() -> K)
    where
        F: FnOnce(),
    {
        let taken = {
            let mut entries = self.entries.lock();
            if entries.is_empty() {
                return;
            }
            entries.remove(&make_key())
        };
        if let Some(entry) = taken {
            (entry.hook)();
            entry.completed.store(true, Ordering::Release);
        }
    }

    pub(crate) async fn run_async_with<Fut>(&self, make_key: impl FnOnce() -> K)
    where
        F: FnOnce() -> Fut,
        Fut: Future<Output = ()>,
    {
        let taken = {
            let mut entries = self.entries.lock();
            if entries.is_empty() {
                return;
            }
            entries.remove(&make_key())
        };
        if let Some(entry) = taken {
            (entry.hook)().await;
            entry.completed.store(true, Ordering::Release);
        }
    }
}
