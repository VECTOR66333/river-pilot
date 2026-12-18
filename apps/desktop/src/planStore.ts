import { useEffect, useLayoutEffect, useMemo, useRef, useSyncExternalStore } from 'react';
import { listen } from '@tauri-apps/api/event';
import { isLinkError, workflow } from './api';
import { cachedBriefSearchBody } from './briefHtml';
import { hostsSnapshot } from './hosts';
import { LinkError } from './linkError';
import { rowsStore } from './rows';
import { readJsonObject } from './storageJson';
import type { Artifact, PlanSummary, Thread, Warp } from './types';

export interface PlanIndex {
  plans: PlanSummary[];
  threads: Thread[];
  warps: Warp[];
  /** Linked hosts whose plans this index lacks. */
  unreachable?: Array<{ name: string; error: string }>;
}

/**
 * The `plans` reply. Asked with `summaries: true`, a daemon lists plan
 * summaries without threads or warps, which the window already shows; an
 * older daemon sends every plan body, thread and warp.
 */
interface PlanIndexReply {
  plans: PlanSummary[];
  threads?: Thread[];
  warps?: Warp[];
  unreachable?: PlanIndex['unreachable'];
}

/**
 * What the workspace pane knows about one plan. `plan` is `null` once the
 * host says no plan has the id; `offline` marks an `error` caused by the link.
 */
export interface PlanEntry {
  plan?: Artifact | null;
  summary?: PlanSummary;
  error: string;
  offline: boolean;
}

interface Load<T> {
  value?: T;
  error: string;
  offline: boolean;
  stale: boolean;
  watchers: number;
}

/** How a daemon older than the `plan` operation refuses it. */
const UNKNOWN_OPERATION = 'Unknown River Pilot operation: plan';
const CACHE_BYTES = 1024 * 1024;
/** Upper bound on revalidation fetches for one on-demand plan lookup. */
const MAX_REVALIDATIONS = 3;
/** Max concurrent background brief prefetches; yields while any user-selected load runs. */
const PREFETCH_CONCURRENCY = 2;
/** Bounded in-memory artifact cache size (unwatched entries evict in LRU order). */
const MAX_MEMORY_ENTRIES = 64;
/** Soft character budget for unpinned plain-text brief bodies kept for list search. */
const MAX_SEARCH_BODY_CHARS = 32 * 1024 * 1024;

export interface PrefetchCandidate {
  id: string;
  revision?: number;
  threadId?: string;
  /** Allow falling back to a full `plans` fetch when an owner lacks the `plan` operation (used by active search). */
  allowLegacyFallback?: boolean;
}

interface IndexInvalidation {
  all: boolean;
  keys: Set<string>;
  threads: Set<string>;
}

interface IndexFetch {
  promise: Promise<void>;
  plans?: PlanSummary[];
  failure?: unknown;
  failed: boolean;
  invalidated: IndexInvalidation;
}

const DEFAULT_PREFETCH_SOURCE = '';

interface QueuedPrefetch extends Omit<PrefetchCandidate, 'allowLegacyFallback'> {
  /** Maps each active caller source to whether it permits full-index legacy fallback. */
  sources: Map<string, boolean>;
}

function allowsLegacyFallback(sources: ReadonlyMap<string, boolean>): boolean {
  for (const allow of sources.values()) {
    if (allow) return true;
  }
  return false;
}

function legacyFallbackSourcesOf(sources: ReadonlyMap<string, boolean>): Set<string> {
  const allowed = new Set<string>();
  for (const [source, allow] of sources) {
    if (allow) allowed.add(source);
  }
  return allowed;
}

function addLegacyFallbackSource(id: string, source: string) {
  let set = legacyFallbackRequested.get(id);
  if (!set) {
    set = new Set();
    legacyFallbackRequested.set(id, set);
  }
  set.add(source);
}

const plans = new Map<string, Load<Artifact | null>>();
const summaryById = new Map<string, PlanSummary>();
const briefSearchBodies = new Map<string, { revision: number; lower: string }>();
const pinnedSearchIds = new Map<string, number>();
let searchBodyChars = 0;
const index: Load<PlanIndexReply> = {
  error: '',
  offline: false,
  stale: true,
  watchers: 0,
};
let cache: Map<string, Artifact> | undefined;
let indexFetch: IndexFetch | undefined;
let indexLoop: Promise<void> | undefined;
const planLoads = new Set<string>();
const inFlightRevision = new Map<string, number>();
const activeUserLoads = new Set<string>();
const activePrefetches = new Set<string>();
const prefetchQueue = new Map<string, QueuedPrefetch>();
const prefetchFailedRevision = new Map<string, number>();
const legacyPlanOwners = new Set<string>();
const legacyFallbackRequested = new Map<string, Set<string>>();
const pendingPrefetchRevisions = new Map<string, QueuedPrefetch>();
let legacyFullPlansFetch: Promise<FullPlansReply> | undefined;
let recoveryVersion = 0;
let listening = false;
let indexVersion = 0;
let plansVersion = 0;
let searchVersion = 0;
const indexSubscribers = new Set<() => void>();
const planSubscribers = new Set<() => void>();
const searchSubscribers = new Set<() => void>();

const message = (error: unknown) => (error instanceof Error ? error.message : String(error));
const noopSubscribe = () => () => {};
const zeroSnapshot = () => 0;
const EMPTY_BRIEFS: readonly PlanSummary[] = [];
const EMPTY_SEARCH_BODIES: ReadonlyMap<string, { revision: number; lower: string }> = new Map();

function hasBody(value: Artifact | PlanSummary | null | undefined): value is Artifact {
  return (
    !!value &&
    value.kind === 'brief' &&
    typeof value.id === 'string' &&
    (('text' in value && typeof value.text === 'string') ||
      ('html' in value && typeof value.html === 'string'))
  );
}

function indexBriefSearchBody(
  artifact: Artifact | PlanSummary | null | undefined,
  protect?: ReadonlySet<string>,
): boolean {
  if (!hasBody(artifact)) return false;
  const existing = briefSearchBodies.get(artifact.id);
  if (existing && existing.revision >= artifact.revision) return false;
  const lower = cachedBriefSearchBody(artifact).toLowerCase();
  if (existing) searchBodyChars -= existing.lower.length;
  briefSearchBodies.delete(artifact.id);
  briefSearchBodies.set(artifact.id, { revision: artifact.revision, lower });
  searchBodyChars += lower.length;
  if (searchBodyChars <= MAX_SEARCH_BODY_CHARS) return true;
  for (const [id, entry] of briefSearchBodies) {
    if (searchBodyChars <= MAX_SEARCH_BODY_CHARS) break;
    if (pinnedSearchIds.has(id) || protect?.has(id)) continue;
    briefSearchBodies.delete(id);
    searchBodyChars -= entry.lower.length;
  }
  return true;
}

function setIndexValue(reply: PlanIndexReply | undefined) {
  index.value = reply;
  summaryById.clear();
  if (reply) {
    for (const plan of reply.plans) summaryById.set(plan.id, plan);
  }
}

function publishIndex() {
  indexVersion++;
  for (const subscriber of indexSubscribers) subscriber();
}

function publishPlans() {
  plansVersion++;
  for (const subscriber of planSubscribers) subscriber();
}

function publishSearch() {
  searchVersion++;
  for (const subscriber of searchSubscribers) subscriber();
}

function subscribeIndex(subscriber: () => void) {
  indexSubscribers.add(subscriber);
  return () => void indexSubscribers.delete(subscriber);
}

function subscribePlans(subscriber: () => void) {
  planSubscribers.add(subscriber);
  return () => void planSubscribers.delete(subscriber);
}

function subscribeSearch(subscriber: () => void) {
  searchSubscribers.add(subscriber);
  return () => void searchSubscribers.delete(subscriber);
}

const indexSnapshot = () => indexVersion;
const plansSnapshot = () => plansVersion;
const searchSnapshot = () => searchVersion;

// One cache per daemon this window is a client of: a store that moved to
// another machine is another daemon, with plans of its own.
const cacheKey = () => `river-pilot-plans:${hostsSnapshot().self.id}`;
let loadedCacheKey: string | undefined;

function cached() {
  const key = cacheKey();
  if (!cache || loadedCacheKey !== key) {
    loadedCacheKey = key;
    const raw = readJsonObject(localStorage, key) ?? {};
    cache = new Map(
      Object.entries(raw).filter(
        (entry): entry is [string, Artifact] =>
          entry[1] !== null && typeof entry[1] === 'object' && !Array.isArray(entry[1]),
      ),
    );
  }
  return cache;
}

function flushPlanCache(plans: Map<string, Artifact>) {
  let bytes = 0;
  for (const [id, kept] of [...plans].reverse()) {
    bytes += JSON.stringify(kept).length;
    if (bytes > CACHE_BYTES) plans.delete(id);
  }
  try {
    localStorage.setItem(cacheKey(), JSON.stringify(Object.fromEntries(plans)));
  } catch (error) {
    console.warn(`Not caching plans in localStorage: ${message(error)}`);
    plans.clear();
    localStorage.removeItem(cacheKey());
  }
}

function remember(plan: Artifact) {
  const plans = cached();
  plans.delete(plan.id);
  plans.set(plan.id, plan);
  flushPlanCache(plans);
}

function entry(id: string) {
  let load = plans.get(id);
  if (!load) {
    load = {
      value: cached().get(id),
      error: '',
      offline: false,
      stale: true,
      watchers: 0,
    };
    plans.set(id, load);
  }
  return load;
}

function touchEntry(id: string, load: Load<Artifact | null>) {
  if (plans.get(id) === load) {
    plans.delete(id);
    plans.set(id, load);
  }
}

function pruneMemoryCache() {
  if (plans.size <= MAX_MEMORY_ENTRIES) return;
  for (const [id, load] of plans) {
    if (plans.size <= MAX_MEMORY_ENTRIES) break;
    if (load.watchers > 0 || planLoads.has(id)) continue;
    plans.delete(id);
  }
}

function summaryOf(id: string): PlanSummary | undefined {
  return summaryById.get(id);
}

function summaryRevision(id: string): number | undefined {
  return summaryOf(id)?.revision;
}

function reconcileSummaryFlags(artifact: Artifact, summary?: PlanSummary): Artifact {
  if (!summary || summary.revision < artifact.revision) return artifact;
  if (artifact.unread === summary.unread && artifact.archived === summary.archived) return artifact;
  return { ...artifact, unread: summary.unread, archived: summary.archived };
}

function needsFetch(load: Load<Artifact | null>, targetRevision?: number): boolean {
  if (load.value === undefined) return true;
  if (load.value === null) return load.stale;
  if (load.stale) return true;
  if (targetRevision !== undefined && load.value.revision < targetRevision) return true;
  return false;
}

function removeFromPrefetchQueue(id: string) {
  prefetchQueue.delete(id);
}

function prependToPrefetchQueue(candidate: QueuedPrefetch) {
  prefetchQueue.delete(candidate.id);
  const rest = [...prefetchQueue.entries()];
  prefetchQueue.clear();
  prefetchQueue.set(candidate.id, candidate);
  for (const [id, item] of rest) prefetchQueue.set(id, item);
}

function emptyInvalidation(): IndexInvalidation {
  return { all: false, keys: new Set(), threads: new Set() };
}

function invalidateIndex(all: boolean, keys?: ReadonlySet<string>, threads?: ReadonlySet<string>) {
  index.stale = true;
  if (!indexFetch) return;
  if (all || (!keys?.size && !threads?.size)) {
    indexFetch.invalidated.all = true;
    return;
  }
  if (keys?.size) {
    for (const key of keys) indexFetch.invalidated.keys.add(key);
  } else if (threads?.size) {
    for (const thread of threads) indexFetch.invalidated.threads.add(thread);
  }
}

interface InvalidationCheck {
  direct: boolean;
  keyless: boolean;
}

function checkInvalidation(
  invalidated: IndexInvalidation,
  reference: string,
  matched?: PlanSummary,
): InvalidationCheck {
  if (invalidated.all) return { direct: true, keyless: false };
  for (const key of invalidated.keys) {
    if (key.startsWith(reference)) return { direct: true, keyless: false };
  }
  if (invalidated.threads.size) {
    if (!matched || reference !== matched.id || invalidated.threads.has(matched.threadId)) {
      return { direct: false, keyless: true };
    }
  }
  return { direct: false, keyless: false };
}

function listenOnce() {
  if (listening) return;
  listening = true;
  rowsStore.onChanges((changes) => {
    const threads = changes.touched.get('artifacts');
    if (!threads && !changes.everything) return;
    const keys = changes.keys?.get('artifacts');
    invalidateIndex(Boolean(changes.everything), keys, threads);
    if (index.watchers) void loadIndex();
    for (const [id, load] of plans) {
      const current =
        !changes.everything &&
        load.value &&
        !load.error &&
        !keys?.has(id) &&
        !(threads?.has(load.value.threadId) ?? false);
      if (current) continue;
      load.stale = true;
      prefetchFailedRevision.delete(id);
      if (load.watchers) void loadPlan(id);
    }
    if (changes.everything) prefetchFailedRevision.clear();
    else if (keys?.size) {
      for (const key of keys) prefetchFailedRevision.delete(key);
    }
  });
  const reloadAll = () => {
    invalidateIndex(true);
    const hadFailures = prefetchFailedRevision.size > 0;
    prefetchFailedRevision.clear();
    legacyPlanOwners.clear();
    recoveryVersion++;
    if (index.watchers) void loadIndex();
    for (const [id, load] of plans) {
      load.stale = true;
      if (load.watchers) void loadPlan(id);
    }
    if (hadFailures || pinnedSearchIds.size > 0) publishSearch();
  };
  void listen('river-pilot-resync', reloadAll).catch((error) =>
    console.debug('planStore resync listener unavailable:', error),
  );
  void listen('river-pilot-peer-synced', reloadAll).catch((error) =>
    console.debug('planStore peer-synced listener unavailable:', error),
  );
}

function startFetch(): IndexFetch {
  if (indexFetch) return indexFetch;
  index.stale = false;
  const current: IndexFetch = {
    promise: Promise.resolve(),
    failed: false,
    invalidated: emptyInvalidation(),
  };
  indexFetch = current;
  current.promise = (async () => {
    try {
      const reply = await workflow<PlanIndexReply>('', 'plans', { summaries: true });
      setIndexValue(reply);
      index.error = '';
      index.offline = false;
      current.plans = reply.plans;
      for (const summary of reply.plans) {
        const load = plans.get(summary.id);
        if (!load) continue;
        if (load.value && summary.revision === load.value.revision) {
          const reconciled = reconcileSummaryFlags(load.value, summary);
          if (reconciled !== load.value) {
            load.value = reconciled;
            remember(reconciled);
          }
        }
        const staleCached = load.value && summary.revision > load.value.revision;
        const startedRev = inFlightRevision.get(summary.id);
        const staleInFlight =
          !load.value &&
          planLoads.has(summary.id) &&
          startedRev !== undefined &&
          startedRev < summary.revision;
        if (staleCached || staleInFlight) {
          load.stale = true;
          prefetchFailedRevision.delete(summary.id);
          if (load.watchers) void loadPlan(summary.id);
        }
      }
    } catch (error) {
      index.error = message(error);
      index.offline = isLinkError(error);
      current.failed = true;
      current.failure = error;
    } finally {
      if (indexFetch === current) indexFetch = undefined;
    }
    publishIndex();
    publishPlans();
  })();
  return current;
}

function loadIndex() {
  indexLoop ??= (async () => {
    while (index.watchers && (index.stale || indexFetch)) {
      await startFetch().promise;
    }
  })().finally(() => {
    indexLoop = undefined;
    if (index.watchers && index.stale) void loadIndex();
  });
  return indexLoop;
}

interface FullPlansReply {
  plans: Artifact[];
  unreachable?: PlanIndex['unreachable'];
}

function resolveLegacyPlan(id: string, reply: FullPlansReply): Artifact | null {
  const found = reply.plans.find((plan) => plan.id === id);
  if (found) return found;
  if (reply.unreachable?.length) {
    const hosts = reply.unreachable.map((host) => host.name).join(', ');
    throw new LinkError(`${hosts} unreachable`);
  }
  return null;
}

/** A daemon without the `plan` operation: find the plan in a fresh index. */
async function planFromIndex(id: string): Promise<Artifact | null> {
  const reply = await workflow<FullPlansReply>('', 'plans');
  let indexedAny = false;
  for (const item of reply.plans) {
    if (hasBody(item) && indexBriefSearchBody(item)) indexedAny = true;
  }
  if (indexedAny) publishSearch();
  return resolveLegacyPlan(id, reply);
}

function hasIndexedSearchBody(id: string, targetRevision?: number): boolean {
  const indexed = briefSearchBodies.get(id);
  if (!indexed) return false;
  const rev = targetRevision ?? summaryRevision(id);
  return rev === undefined || indexed.revision >= rev;
}

/**
 * Coalesced full `plans` fetch used only when an active search encounters an owner
 * that lacks the single-item `plan` operation (e.g. a legacy linked peer behind a
 * modern hub whose summary index stripped bodies). Indexes every returned brief
 * body and drains satisfied search-prefetch entries so N legacy briefs cost one fetch.
 */
async function fetchLegacySearchBody(id: string): Promise<Artifact | null> {
  const inflight = (legacyFullPlansFetch ??= workflow<FullPlansReply>('', 'plans')
    .then((reply) => {
      let indexedAny = false;
      for (const item of reply.plans) {
        if (hasBody(item) && indexBriefSearchBody(item)) indexedAny = true;
      }
      for (const [queuedId, queued] of prefetchQueue) {
        if (
          allowsLegacyFallback(queued.sources) &&
          hasIndexedSearchBody(queuedId, queued.revision)
        ) {
          for (const [source, allow] of queued.sources) {
            if (allow) queued.sources.delete(source);
          }
          if (queued.sources.size === 0) prefetchQueue.delete(queuedId);
        }
      }
      if (indexedAny) publishSearch();
      return reply;
    })
    .finally(() => {
      if (legacyFullPlansFetch === inflight) legacyFullPlansFetch = undefined;
    }));
  const reply = await inflight;
  return resolveLegacyPlan(id, reply);
}

function ownerKeyOf(id: string, threadIdHint?: string): string {
  const summary = summaryOf(id);
  const host = summary?.host ?? '';
  const thread = threadIdHint ?? summary?.threadId ?? '';
  return host ? `host:${host}` : thread ? `thread:${thread}` : `id:${id}`;
}

function drainPrefetchQueue() {
  if (activeUserLoads.size > 0) return;
  while (activePrefetches.size < PREFETCH_CONCURRENCY && prefetchQueue.size > 0) {
    const first = prefetchQueue.entries().next();
    if (first.done) break;
    const [nextId, next] = first.value;
    prefetchQueue.delete(nextId);
    const load = entry(next.id);
    if (load.watchers > 0 || planLoads.has(next.id)) continue;
    const rev = next.revision ?? summaryRevision(next.id) ?? 0;
    if (prefetchFailedRevision.get(next.id) === rev) continue;
    if (allowsLegacyFallback(next.sources) && hasIndexedSearchBody(next.id, next.revision))
      continue;
    if (!needsFetch(load, next.revision)) continue;
    void runPlanFetch(
      next.id,
      'prefetch',
      next.threadId,
      next.revision,
      legacyFallbackSourcesOf(next.sources),
    );
  }
}

function loadPlan(id: string, threadIdHint?: string) {
  return runPlanFetch(id, 'user', threadIdHint, undefined);
}

async function runPlanFetch(
  id: string,
  initialMode: 'user' | 'prefetch',
  threadIdHint?: string,
  targetRevision?: number,
  initialLegacyFallbackSources?: ReadonlySet<string>,
) {
  const load = entry(id);
  removeFromPrefetchQueue(id);
  if (planLoads.has(id)) {
    if (initialMode === 'user' && activePrefetches.has(id)) {
      activePrefetches.delete(id);
      activeUserLoads.add(id);
    }
    return;
  }
  planLoads.add(id);
  if (initialMode === 'user') activeUserLoads.add(id);
  else activePrefetches.add(id);
  if (initialLegacyFallbackSources?.size) {
    for (const source of initialLegacyFallbackSources) addLegacyFallbackSource(id, source);
  }

  let mode: 'user' | 'prefetch' = initialMode;
  const hasLiveLegacyFallback = () =>
    mode === 'user' || load.watchers > 0 || (legacyFallbackRequested.get(id)?.size ?? 0) > 0;
  try {
    let shouldRun =
      mode === 'user' ? load.stale && load.watchers > 0 : needsFetch(load, targetRevision);
    while (shouldRun) {
      load.stale = false;
      const startedRevision = targetRevision ?? summaryRevision(id);
      if (startedRevision !== undefined) inFlightRevision.set(id, startedRevision);
      else inFlightRevision.delete(id);
      const ownerKey = ownerKeyOf(id, threadIdHint);
      const idKey = `id:${id}`;
      const legacy = legacyPlanOwners.has(ownerKey) || legacyPlanOwners.has(idKey);
      if (legacy && mode === 'prefetch' && load.watchers === 0 && !hasLiveLegacyFallback()) {
        load.stale = true;
        break;
      }
      try {
        const fetched = legacy
          ? mode === 'user' || load.watchers > 0
            ? await planFromIndex(id)
            : await fetchLegacySearchBody(id)
          : await (() => {
              const summaryThreadId = threadIdHint ?? summaryOf(id)?.threadId;
              return workflow<Artifact | null>(
                '',
                'plan',
                summaryThreadId ? { id, threadId: summaryThreadId } : { id },
              );
            })();
        if (!load.value || fetched === null || fetched.revision >= load.value.revision) {
          load.value = fetched;
        }
        const latestSummaryRev = summaryRevision(id);
        if (
          load.value &&
          latestSummaryRev !== undefined &&
          latestSummaryRev > load.value.revision &&
          (startedRevision === undefined || startedRevision < latestSummaryRev)
        ) {
          load.stale = true;
        }
        load.error = '';
        load.offline = false;
        prefetchFailedRevision.delete(id);
        const isWatched = mode === 'user' || load.watchers > 0;
        if (load.value && isWatched) remember(load.value);
        let searchIndexed = false;
        if (hasBody(load.value)) {
          searchIndexed = indexBriefSearchBody(load.value);
        } else if (mode === 'prefetch' && load.watchers === 0) {
          prefetchFailedRevision.set(id, targetRevision ?? summaryRevision(id) ?? 0);
        }
        touchEntry(id, load);
        if (isWatched) publishPlans();
        if (searchIndexed) publishSearch();
      } catch (error) {
        if (!legacy && message(error).includes(UNKNOWN_OPERATION)) {
          legacyPlanOwners.add(ownerKey);
          legacyPlanOwners.add(idKey);
          load.stale = true;
          if (load.watchers > 0) {
            mode = 'user';
            activePrefetches.delete(id);
            activeUserLoads.add(id);
            continue;
          }
          if (hasLiveLegacyFallback()) continue;
          break;
        }
        const isUser = mode === 'user' || load.watchers > 0;
        if (isUser) {
          load.error = message(error);
          load.offline = isLinkError(error);
          publishPlans();
        } else {
          load.stale = true;
          prefetchFailedRevision.set(id, targetRevision ?? summaryRevision(id) ?? 0);
        }
      }
      if (load.watchers > 0) {
        mode = 'user';
        activePrefetches.delete(id);
        activeUserLoads.add(id);
        shouldRun = load.stale;
      } else {
        shouldRun = false;
      }
    }
  } finally {
    planLoads.delete(id);
    inFlightRevision.delete(id);
    activeUserLoads.delete(id);
    activePrefetches.delete(id);
    legacyFallbackRequested.delete(id);
    const pendingNext = pendingPrefetchRevisions.get(id);
    pendingPrefetchRevisions.delete(id);
    if (pendingNext && needsFetch(load, pendingNext.revision)) {
      const pendingRev = pendingNext.revision ?? summaryRevision(id) ?? 0;
      if (prefetchFailedRevision.get(id) !== pendingRev) {
        prependToPrefetchQueue(pendingNext);
      }
    }
    pruneMemoryCache();
    drainPrefetchQueue();
  }
}

/**
 * Cancels queued background prefetches owned exclusively by `source` (e.g. a
 * hidden `BriefList` suspending cold search) and revokes its legacy-fallback
 * permission on any shared queued or in-flight fetches, while preserving
 * entries that another active caller still needs.
 */
export function cancelPrefetchSource(source: string): void {
  for (const [id, item] of prefetchQueue) {
    item.sources.delete(source);
    if (item.sources.size === 0) prefetchQueue.delete(id);
  }
  for (const [id, item] of pendingPrefetchRevisions) {
    item.sources.delete(source);
    if (item.sources.size === 0) pendingPrefetchRevisions.delete(id);
  }
  for (const [id, sources] of legacyFallbackRequested) {
    sources.delete(source);
    if (sources.size === 0) legacyFallbackRequested.delete(id);
  }
}

/**
 * Queues cold or outdated brief bodies for background prefetch in priority
 * order with bounded concurrency, yielding while any explicit user-selected
 * plan/brief fetch is in flight and deduplicating against in-flight requests.
 */
export function prefetchBriefs(
  candidates: readonly PrefetchCandidate[],
  source = DEFAULT_PREFETCH_SOURCE,
): void {
  if (candidates.length === 0) return;
  listenOnce();
  const seen = new Set<string>();
  const nextQueue = new Map<string, QueuedPrefetch>();
  for (const candidate of candidates) {
    if (!candidate.id || seen.has(candidate.id)) continue;
    seen.add(candidate.id);
    const allowFallback = candidate.allowLegacyFallback === true;
    if (planLoads.has(candidate.id)) {
      if (allowFallback) addLegacyFallbackSource(candidate.id, source);
      const startedRev = inFlightRevision.get(candidate.id);
      if (
        candidate.revision !== undefined &&
        (startedRev === undefined || candidate.revision > startedRev)
      ) {
        const prevPending = pendingPrefetchRevisions.get(candidate.id);
        if (!prevPending || (prevPending.revision ?? 0) <= candidate.revision) {
          const sources = prevPending ? new Map(prevPending.sources) : new Map<string, boolean>();
          sources.set(source, allowFallback);
          pendingPrefetchRevisions.set(candidate.id, {
            id: candidate.id,
            revision: candidate.revision,
            threadId: candidate.threadId,
            sources,
          });
        } else {
          prevPending.sources.set(source, allowFallback);
        }
      }
      continue;
    }
    if (allowFallback && hasIndexedSearchBody(candidate.id, candidate.revision)) {
      continue;
    }
    const existing = plans.get(candidate.id);
    if (existing) {
      if (existing.watchers > 0) continue;
      if (!needsFetch(existing, candidate.revision)) continue;
    } else {
      const persisted = cached().get(candidate.id);
      const summary = summaryOf(candidate.id);
      if (persisted && summary && persisted.revision >= summary.revision) {
        // Hydrate into memory cache with reconciled mutable flags from the
        // current index summary without issuing a redundant IPC fetch.
        const hydrated: Load<Artifact | null> = {
          value: reconcileSummaryFlags(persisted, summary),
          error: '',
          offline: false,
          stale: false,
          watchers: 0,
        };
        plans.set(candidate.id, hydrated);
        pruneMemoryCache();
        continue;
      }
    }
    const rev = candidate.revision ?? summaryRevision(candidate.id) ?? 0;
    if (prefetchFailedRevision.get(candidate.id) === rev) continue;
    const prev = prefetchQueue.get(candidate.id);
    const sources = prev ? new Map(prev.sources) : new Map<string, boolean>();
    sources.set(source, allowFallback);
    nextQueue.set(candidate.id, {
      id: candidate.id,
      revision: candidate.revision,
      threadId: candidate.threadId,
      sources,
    });
  }
  // Preserve previously queued items not superseded by this batch so concurrent
  // callers (e.g. BriefList search and RecordPane neighbor prefetch) never drop each other.
  for (const [id, existing] of prefetchQueue) {
    if (!seen.has(id)) {
      nextQueue.set(id, existing);
    }
  }
  prefetchQueue.clear();
  for (const [id, item] of nextQueue) prefetchQueue.set(id, item);
  drainPrefetchQueue();
}

/**
 * The plans open in workspace tabs, each fetched on its own by id. A plan
 * seen before renders from the cache at once; a host change to its owner,
 * or a resync, refreshes it. Remounting refetches nothing that is current.
 */
export function usePlans(ids: readonly string[], threadHints?: ReadonlyMap<string, string>) {
  useSyncExternalStore(subscribePlans, plansSnapshot);
  const key = [...new Set(ids.filter(Boolean))].join('\n');
  const watchedRef = useRef<readonly string[]>([]);
  const hintsRef = useRef(threadHints);
  useLayoutEffect(() => {
    hintsRef.current = threadHints;
  }, [threadHints]);
  useEffect(() => {
    const next = key ? key.split('\n') : [];
    const prev = watchedRef.current;
    const prevSet = new Set(prev);
    const nextSet = new Set(next);
    watchedRef.current = next;
    const added = next.filter((id) => !prevSet.has(id));
    const removed = prev.filter((id) => !nextSet.has(id));
    if (added.length > 0) listenOnce();
    for (const id of added) {
      const load = entry(id);
      touchEntry(id, load);
      load.watchers++;
      const summary = summaryOf(id);
      if (load.value && summary && load.value.revision === summary.revision) {
        load.value = reconcileSummaryFlags(load.value, summary);
      }
      if (load.value) {
        const persisted = cached().get(id);
        if (
          !persisted ||
          persisted.revision !== load.value.revision ||
          persisted.unread !== load.value.unread ||
          persisted.archived !== load.value.archived
        ) {
          remember(load.value);
        }
      }
      if (load.error || (summary && load.value && summary.revision > load.value.revision)) {
        load.stale = true;
      }
      void loadPlan(id, hintsRef.current?.get(id));
    }
    for (const id of removed) {
      const load = entry(id);
      load.watchers--;
      if (load.watchers === 0 && activeUserLoads.has(id)) {
        activeUserLoads.delete(id);
        if (planLoads.has(id)) activePrefetches.add(id);
      }
    }
    if (removed.length > 0) {
      pruneMemoryCache();
      drainPrefetchQueue();
    }
  }, [key]);
  useEffect(
    () => () => {
      const current = watchedRef.current;
      watchedRef.current = [];
      for (const id of current) {
        const load = entry(id);
        load.watchers--;
        if (load.watchers === 0 && activeUserLoads.has(id)) {
          activeUserLoads.delete(id);
          if (planLoads.has(id)) activePrefetches.add(id);
        }
      }
      if (current.length > 0) {
        pruneMemoryCache();
        drainPrefetchQueue();
      }
    },
    [],
  );
  return {
    plan: (id: string): PlanEntry => {
      const load = entry(id);
      return {
        plan: load.value,
        summary: summaryOf(id),
        error: load.error,
        offline: load.offline,
      };
    },
    retry: (id: string) => {
      prefetchFailedRevision.delete(id);
      entry(id).stale = true;
      void loadPlan(id, hintsRef.current?.get(id));
    },
  };
}

/**
 * The body of the plan or brief `summary` describes, when this window already
 * holds it at that revision or newer: in memory, or in the stored cache.
 */
export function loadedPlan(summary: Pick<PlanSummary, 'id' | 'revision'>): Artifact | undefined {
  const open = plans.get(summary.id);
  // `null` is the owner saying no plan had the id; an older copy in the cache must not stand in.
  const known = open && open.value !== undefined ? open.value : cached().get(summary.id);
  return known && known.revision >= summary.revision ? known : undefined;
}

/**
 * One plan or brief with its body, for a one-off read such as a download: the
 * loaded copy when it is current (`loadedPlan`), otherwise the owner's `plan`
 * read, as an open tab fetches it (a full `plans` list from a daemon without
 * that read). `null` once the owner says no plan has the id.
 */
export async function readPlan(
  summary: Pick<PlanSummary, 'id' | 'threadId' | 'revision'>,
): Promise<Artifact | null> {
  const known = loadedPlan(summary);
  if (known) return known;
  const { id, threadId } = summary;
  if (legacyPlanOwners.has(ownerKeyOf(id, threadId)) || legacyPlanOwners.has(`id:${id}`)) {
    return planFromIndex(id);
  }
  try {
    return await workflow<Artifact | null>('', 'plan', { id, threadId });
  } catch (error) {
    if (!message(error).includes(UNKNOWN_OPERATION)) throw error;
    return planFromIndex(id);
  }
}

function findPlanIn(
  list: readonly PlanSummary[] | undefined,
  reference: string,
): PlanSummary | undefined {
  const matches = list?.filter((plan) => !plan.trashed && plan.id.startsWith(reference)) ?? [];
  return matches.length === 1 ? matches[0] : undefined;
}

/** Synchronous lookup of one untrashed plan/brief by ID or prefix from the shared index. */
export function findPlanReference(reference: string): PlanSummary | undefined {
  return findPlanIn(index.value?.plans, reference);
}

/** Synchronous lookup of one untrashed plan/brief when the shared index is settled and current. */
export function currentPlanReference(reference: string): PlanSummary | undefined {
  return index.value && !index.stale && !index.error && !indexFetch
    ? findPlanReference(reference)
    : undefined;
}

/** Whether the shared plan index has not yet loaded cleanly (cold or last load failed). */
export function isPlanIndexUnavailable(): boolean {
  return !index.value || Boolean(index.error);
}

/**
 * Resolves one untrashed plan or brief by ID or unique prefix, loading or
 * refreshing the shared summary index on demand when it is absent, stale,
 * in flight, or last failed to refresh. Revalidates if an invalidation
 * affecting `reference` lands while a fetch is in flight, without waiting
 * for unrelated background watcher refreshes to drain; key-less peer
 * notifications trigger at most one revalidation fetch and `cancelled`
 * stops retries immediately. If validity remains unresolved when the retry
 * budget expires, returns `undefined` (fails closed without navigating from
 * an invalidated snapshot). Rejects when a refresh fails so callers can
 * report the error.
 */
export async function resolvePlanReference(
  reference: string,
  cancelled?: () => boolean,
): Promise<PlanSummary | undefined> {
  if (cancelled?.()) return undefined;
  if (index.value && !index.stale && !index.error && !indexFetch) {
    return findPlanReference(reference);
  }
  listenOnce();
  let keylessRevalidated = false;
  for (let attempt = 0; ; attempt++) {
    if (cancelled?.()) return undefined;
    const fetch = startFetch();
    await fetch.promise;
    if (cancelled?.()) return undefined;
    if (fetch.failed) throw fetch.failure;
    const matched = findPlanIn(fetch.plans, reference);
    const { direct, keyless } = checkInvalidation(fetch.invalidated, reference, matched);
    if (!direct && !keyless) return matched;
    if (attempt >= MAX_REVALIDATIONS) return undefined;
    if (!direct && keyless) {
      if (keylessRevalidated) return undefined;
      keylessRevalidated = true;
    }
  }
}

/**
 * The one untrashed plan whose ID is `reference` or starts with it, from the shared index of
 * every host's plans, so a chip asks the host for nothing of its own.
 */
export function usePlanReference(reference: string): PlanSummary | undefined {
  useSyncExternalStore(subscribeIndex, indexSnapshot, indexSnapshot);
  useEffect(() => {
    listenOnce();
    index.watchers++;
    void loadIndex();
    return () => {
      index.watchers--;
    };
  }, []);
  return findPlanReference(reference);
}

/**
 * The plan summaries with the threads and warps the window shows, then any
 * the reply named that the window lacks.
 */
function planIndex(reply: PlanIndexReply, threads: Thread[], warps: Warp[]): PlanIndex {
  const threadIds = new Set(threads.map((thread) => thread.id));
  const warpIds = new Set(warps.map((warp) => warp.id));
  return {
    plans: reply.plans,
    threads: [...threads, ...(reply.threads ?? []).filter((thread) => !threadIds.has(thread.id))],
    warps: [...warps, ...(reply.warps ?? []).filter((warp) => !warpIds.has(warp.id))],
    unreachable: reply.unreachable,
  };
}

/**
 * Every plan summary, with its owner threads and warps from the window's own
 * `threads` and `warps`, for the Plans list. It is fetched only while
 * `enabled` and only when a plan changed or the link resynced; thread and
 * warp changes never refetch it.
 */
export function usePlanIndex(enabled: boolean, threads: Thread[], warps: Warp[]) {
  useSyncExternalStore(subscribeIndex, indexSnapshot);
  const reply = index.value;
  const value = useMemo(() => reply && planIndex(reply, threads, warps), [reply, threads, warps]);
  useEffect(() => {
    if (!enabled) return;
    listenOnce();
    index.watchers++;
    void loadIndex();
    return () => {
      index.watchers--;
    };
  }, [enabled]);
  return {
    index: value,
    error: index.error,
    retry: () => {
      invalidateIndex(true);
      void loadIndex();
    },
  };
}

/**
 * Every known brief summary from the shared index. Fetches and subscribes
 * lazily only while `enabled` (e.g. while the composer's `@` picker is open),
 * so unrelated plan or brief updates never re-render idle surfaces.
 */
export function useBriefSummaries(enabled: boolean): readonly PlanSummary[] {
  useSyncExternalStore(
    enabled ? subscribeIndex : noopSubscribe,
    enabled ? indexSnapshot : zeroSnapshot,
    zeroSnapshot,
  );
  useEffect(() => {
    if (!enabled) return;
    listenOnce();
    if (index.error) index.stale = true;
    index.watchers++;
    void loadIndex();
    return () => {
      index.watchers--;
    };
  }, [enabled]);
  const reply = enabled ? index.value : undefined;
  return useMemo(
    () => (reply ? reply.plans.filter((plan) => plan.kind === 'brief') : EMPTY_BRIEFS),
    [reply],
  );
}

/**
 * Returns pre-lowercased plain-text searchable bodies for cached, prefetched,
 * or legacy-index briefs in `summaries`, updating reactively only while
 * `enabled` (e.g. while `BriefList` has an active search query). Pins active
 * ids against cache eviction so searches over >512 briefs stay stable.
 */
export function useBriefSearchBodies(
  summaries: readonly PlanSummary[],
  enabled: boolean,
): { bodies: ReadonlyMap<string, { revision: number; lower: string }>; recovery: number } {
  const storeVersion = useSyncExternalStore(
    enabled ? subscribeSearch : noopSubscribe,
    enabled ? searchSnapshot : zeroSnapshot,
    zeroSnapshot,
  );
  const key = useMemo(
    () => (enabled ? summaries.map((item) => item.id).join('\n') : ''),
    [enabled, summaries],
  );
  const ids = useMemo(() => (key ? key.split('\n') : []), [key]);
  useEffect(() => {
    if (!enabled || ids.length === 0) return;
    for (const id of ids) pinnedSearchIds.set(id, (pinnedSearchIds.get(id) ?? 0) + 1);
    return () => {
      for (const id of ids) {
        const next = (pinnedSearchIds.get(id) ?? 0) - 1;
        if (next > 0) pinnedSearchIds.set(id, next);
        else pinnedSearchIds.delete(id);
      }
    };
  }, [enabled, ids]);
  const summaryMap = useMemo(
    () => (enabled ? new Map(summaries.map((item) => [item.id, item])) : undefined),
    [enabled, summaries],
  );
  return useMemo(() => {
    if (!enabled || ids.length === 0) return { bodies: EMPTY_SEARCH_BODIES, recovery: 0 };
    void storeVersion;
    const protect = new Set(ids);
    const persisted = cached();
    const result = new Map<string, { revision: number; lower: string }>();
    for (const id of ids) {
      const value = plans.get(id)?.value ?? persisted.get(id);
      if (value) indexBriefSearchBody(value, protect);
      const inline = summaryMap?.get(id);
      if (inline && hasBody(inline)) indexBriefSearchBody(inline, protect);
      const indexed = briefSearchBodies.get(id);
      if (indexed) result.set(id, indexed);
    }
    return { bodies: result, recovery: recoveryVersion };
  }, [enabled, ids, storeVersion, summaryMap]);
}

/**
 * Updates cached brief read/archive flags immediately once the host confirms
 * `set_brief_state`, preventing flicker before the next `plans` refresh lands.
 */
export function patchBriefSummary(
  id: string,
  patch: { unread?: boolean; archived?: boolean },
): void {
  let indexChanged = false;
  let planChanged = false;
  if (index.value) {
    const next = index.value.plans.map((plan) => (plan.id === id ? { ...plan, ...patch } : plan));
    if (next.some((plan, i) => plan !== index.value!.plans[i])) {
      setIndexValue({ ...index.value, plans: next });
      indexChanged = true;
    }
  }
  const open = plans.get(id);
  if (open?.value) {
    open.value = { ...open.value, ...patch };
    remember(open.value);
    planChanged = true;
  }
  if (indexChanged) publishIndex();
  if (planChanged || indexChanged) publishPlans();
}

/**
 * Updates cached brief read/archive flags for multiple briefs in one pass and
 * publishes once, avoiding per-row array copies during bulk triage.
 */
export function patchBriefSummaries(
  patches: ReadonlyMap<string, { unread?: boolean; archived?: boolean }>,
): void {
  if (patches.size === 0) return;
  let listChanged = false;
  let planChanged = false;
  if (index.value) {
    const next = index.value.plans.map((plan) => {
      const patch = patches.get(plan.id);
      if (!patch) return plan;
      listChanged = true;
      return { ...plan, ...patch };
    });
    if (listChanged) {
      setIndexValue({ ...index.value, plans: next });
    }
  }
  let cacheChanged = false;
  const persisted = cached();
  for (const [id, patch] of patches) {
    const open = plans.get(id);
    if (open?.value) {
      open.value = { ...open.value, ...patch };
      persisted.delete(open.value.id);
      persisted.set(open.value.id, open.value);
      cacheChanged = true;
      planChanged = true;
    }
  }
  if (cacheChanged) flushPlanCache(persisted);
  if (listChanged) publishIndex();
  if (planChanged || listChanged) publishPlans();
}

/** Updates the cached artifact immediately once the editor or host confirms a save. */
export function rememberSavedPlan(plan: Artifact): void {
  const searchIndexed = indexBriefSearchBody(plan);
  const existing = plans.get(plan.id);
  const open = existing ?? entry(plan.id);
  if (!open.value || plan.revision >= open.value.revision) {
    if (!existing && !planLoads.has(plan.id) && (summaryRevision(plan.id) ?? 0) <= plan.revision) {
      open.error = '';
      open.offline = false;
      open.stale = false;
    }
    open.value = plan;
    touchEntry(plan.id, open);
    remember(plan);
    pruneMemoryCache();
    publishPlans();
  }
  if (searchIndexed) publishSearch();
}

/** Clears in-memory caches, index state, and prefetch queues between tests. */
export function resetPlanStoreForTest(): void {
  plans.clear();
  summaryById.clear();
  briefSearchBodies.clear();
  pinnedSearchIds.clear();
  searchBodyChars = 0;
  setIndexValue(undefined);
  index.error = '';
  index.offline = false;
  index.stale = true;
  index.watchers = 0;
  cache = undefined;
  loadedCacheKey = undefined;
  indexFetch = undefined;
  indexLoop = undefined;
  planLoads.clear();
  inFlightRevision.clear();
  activeUserLoads.clear();
  activePrefetches.clear();
  prefetchQueue.clear();
  prefetchFailedRevision.clear();
  legacyPlanOwners.clear();
  legacyFallbackRequested.clear();
  pendingPrefetchRevisions.clear();
  legacyFullPlansFetch = undefined;
  recoveryVersion = 0;
  publishIndex();
  publishPlans();
  publishSearch();
}
