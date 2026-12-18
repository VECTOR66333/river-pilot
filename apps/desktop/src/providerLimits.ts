import { useEffect, useSyncExternalStore } from 'react';
import {
  createProviderStore,
  isLocalThread,
  parseAccountsList,
  parseTransientMap,
} from './providerWatch';
import { rowsStore, type Changes } from './rows';
import type {
  ProviderLimitPool,
  ProviderLimitWindow,
  ProviderLimits,
  ProviderLimitsList,
} from './types';

/** Visual severity of a limit window based on how much allowance remains. */
export type LimitTone = 'ok' | 'warn' | 'exhausted';

/** Percentage remaining at or below which a window enters the warning state. */
export const LIMIT_WARN_PERCENT = 20;

const POLL_MS = 3 * 60_000;
const VISIBILITY_STALE_MS = 60_000;
const TURN_DEBOUNCE_MS = 1_200;
const RESET_BUFFER_MS = 2_000;
const MAX_TIMER_MS = 24 * 60 * 60_000;

/** Clamps a numeric percentage to an integer in 0–100. */
export function clampPercent(value: number): number {
  if (!Number.isFinite(value)) return 0;
  return Math.max(0, Math.min(100, Math.round(value)));
}

/** Severity tone for a single window's remaining percentage. */
export function limitTone(remainingPercent: number): LimitTone {
  const remaining = clampPercent(remainingPercent);
  if (remaining <= 0) return 'exhausted';
  if (remaining <= LIMIT_WARN_PERCENT) return 'warn';
  return 'ok';
}

/** Tightest severity tone across a list of windows. */
export function overallLimitTone(windows: readonly ProviderLimitWindow[]): LimitTone {
  let tone: LimitTone = 'ok';
  for (const window of windows) {
    const next = limitTone(window.remainingPercent);
    if (next === 'exhausted') return 'exhausted';
    if (next === 'warn') tone = 'warn';
  }
  return tone;
}

/** Compact label for status-bar pills and collapsed Settings summaries. */
export function shortWindowLabel(window: Pick<ProviderLimitWindow, 'id' | 'label'>): string {
  switch (window.id) {
    case 'five_hour':
      return '5h';
    case 'seven_day':
      return '7d';
    case 'monthly':
      return 'Mo';
    default: {
      const label = window.label.trim();
      return label.length <= 6 ? label : label.slice(0, 6);
    }
  }
}

/** Heading shown above a window's progress bar in cards and popovers. */
export function windowHeading(window: Pick<ProviderLimitWindow, 'id' | 'label'>): string {
  const label = window.label.trim();
  if (!label) {
    if (window.id === 'five_hour') return '5-hour limit';
    if (window.id === 'seven_day') return 'Weekly limit';
    if (window.id === 'monthly') return 'Monthly limit';
    return 'Usage limit';
  }
  return /limit$/i.test(label) ? label : `${label} limit`;
}

/**
 * Formats an RFC 3339 reset timestamp into a concise, human-friendly caption:
 * - under 24 hours: "Resets in 3h 12m" / "Resets in 42m" / "Resets in <1m"
 * - 1 to 7 days: "Resets Thu 14:00" (local timezone)
 * - 7+ days: "Resets Jan 1" (local timezone)
 */
export function formatLimitReset(
  resetsAt: string | null | undefined,
  nowMs: number = Date.now(),
  locale?: string,
): string | null {
  if (!resetsAt) return null;
  const targetMs = Date.parse(resetsAt);
  if (Number.isNaN(targetMs)) return null;
  const diffMs = targetMs - nowMs;
  if (diffMs <= 0) return 'Resets soon';
  if (diffMs < 60_000) return 'Resets in <1m';
  if (diffMs < 24 * 3_600_000) {
    const totalMinutes = Math.ceil(diffMs / 60_000);
    if (totalMinutes < 60) return `Resets in ${totalMinutes}m`;
    const hours = Math.floor(totalMinutes / 60);
    const minutes = totalMinutes % 60;
    return minutes === 0 ? `Resets in ${hours}h` : `Resets in ${hours}h ${minutes}m`;
  }
  const date = new Date(targetMs);
  if (diffMs < 7 * 24 * 3_600_000) {
    const formatted = new Intl.DateTimeFormat(locale, {
      weekday: 'short',
      hour: '2-digit',
      minute: '2-digit',
      hourCycle: 'h23',
    }).format(date);
    return `Resets ${formatted.replace(',', '')}`;
  }
  const formatted = new Intl.DateTimeFormat(locale, {
    month: 'short',
    day: 'numeric',
  }).format(date);
  return `Resets ${formatted}`;
}

/**
 * Picks which provider's limits to highlight in the status bar: the active
 * thread's signed-in provider account when it reports limits, otherwise the
 * provider whose tightest window has the lowest remaining percentage.
 */
export function selectPrimaryLimits(
  entries: readonly ProviderLimits[] | undefined,
  activeAccount?: string | null,
): ProviderLimits | undefined {
  if (!entries?.length) return undefined;
  if (activeAccount) {
    const exact = entries.find((entry) => entry.account === activeAccount);
    if (exact) return exact;
  }
  let chosen = entries[0];
  let lowest = minRemaining(chosen);
  for (let i = 1; i < entries.length; i++) {
    const candidate = entries[i];
    const min = minRemaining(candidate);
    if (min < lowest) {
      chosen = candidate;
      lowest = min;
    }
  }
  return chosen;
}

/** Returns every window across top-level windows and named pools for tone and reset checks. */
export function allLimitWindows(entry: ProviderLimits): ProviderLimitWindow[] {
  if (!entry.pools?.length) return entry.windows;
  const out = [...entry.windows];
  for (const pool of entry.pools) {
    out.push(...pool.windows);
  }
  return out;
}

/** Returns compact summary windows (top-level windows, or the first named pool when top-level is empty). */
export function primaryLimitWindows(entry: ProviderLimits): ProviderLimitWindow[] {
  if (entry.windows.length > 0) return entry.windows;
  return entry.pools?.[0]?.windows ?? [];
}

/** Whether top-level `windows` is explicitly identified by the service as a
 * backwards-compatible mirror of one of the rendered named `pools`. */
export function topWindowsMirrorNamedPool(entry: ProviderLimits): boolean {
  if (!entry.primaryPoolKey || !entry.pools?.length) return false;
  return entry.pools.some((pool) => pool.poolKey === entry.primaryPoolKey);
}

function minRemaining(entry: ProviderLimits): number {
  return allLimitWindows(entry).reduce(
    (lowest, window) => Math.min(lowest, clampPercent(window.remainingPercent)),
    100,
  );
}

/** Last seen local thread status and retry state so idle metadata edits never trigger refreshes. */
const threadStates = new Map<
  string,
  { status: string; retryAttempt?: number; rateLimited?: boolean }
>();
let resetTimer: ReturnType<typeof setTimeout> | undefined;

function clearResetTimer() {
  if (resetTimer !== undefined) {
    clearTimeout(resetTimer);
    resetTimer = undefined;
  }
}

function sanitizeWindow(raw: unknown): ProviderLimitWindow | null {
  if (!raw || typeof raw !== 'object') return null;
  const candidate = raw as Partial<ProviderLimitWindow>;
  if (typeof candidate.id !== 'string' || !candidate.id.trim()) return null;
  if (
    typeof candidate.label !== 'string' ||
    !candidate.label.trim() ||
    candidate.label.includes('$')
  )
    return null;
  const remaining =
    typeof candidate.remainingPercent === 'number'
      ? clampPercent(candidate.remainingPercent)
      : typeof candidate.usedPercent === 'number'
        ? 100 - clampPercent(candidate.usedPercent)
        : null;
  if (remaining === null) return null;
  const used =
    typeof candidate.usedPercent === 'number'
      ? clampPercent(candidate.usedPercent)
      : 100 - remaining;
  return {
    id: candidate.id.trim(),
    label: candidate.label.trim(),
    usedPercent: used,
    remainingPercent: remaining,
    resetsAt:
      typeof candidate.resetsAt === 'string' && candidate.resetsAt ? candidate.resetsAt : null,
    windowSeconds:
      typeof candidate.windowSeconds === 'number' && Number.isFinite(candidate.windowSeconds)
        ? candidate.windowSeconds
        : null,
  };
}

function sanitizePool(raw: unknown): ProviderLimitPool | null {
  if (!raw || typeof raw !== 'object') return null;
  const candidate = raw as Partial<ProviderLimitPool>;
  if (typeof candidate.poolKey !== 'string' || !candidate.poolKey.trim()) return null;
  if (
    typeof candidate.label !== 'string' ||
    !candidate.label.trim() ||
    candidate.label.includes('$')
  ) {
    return null;
  }
  if (!Array.isArray(candidate.windows)) return null;
  const windows = candidate.windows
    .map(sanitizeWindow)
    .filter((window): window is ProviderLimitWindow => window !== null);
  if (windows.length === 0) return null;
  const models = Array.isArray(candidate.models)
    ? candidate.models
        .filter((item): item is string => typeof item === 'string' && !item.includes('$'))
        .map((item) => item.trim())
        .filter(Boolean)
    : [];
  return {
    poolKey: candidate.poolKey.trim(),
    label: candidate.label.trim(),
    ...(models.length > 0 ? { models } : {}),
    windows,
  };
}

function sanitizeEntry(raw: unknown): ProviderLimits | null {
  if (!raw || typeof raw !== 'object') return null;
  const candidate = raw as Partial<ProviderLimits>;
  if (typeof candidate.account !== 'string' || !candidate.account) return null;
  if (typeof candidate.name !== 'string' || !candidate.name) return null;
  const windows = Array.isArray(candidate.windows)
    ? candidate.windows
        .map(sanitizeWindow)
        .filter((window): window is ProviderLimitWindow => window !== null)
    : [];
  const seenPoolKeys = new Set<string>();
  const pools = Array.isArray(candidate.pools)
    ? candidate.pools.map(sanitizePool).filter((pool): pool is ProviderLimitPool => {
        if (pool === null || seenPoolKeys.has(pool.poolKey)) return false;
        seenPoolKeys.add(pool.poolKey);
        return true;
      })
    : [];
  if (windows.length === 0 && pools.length === 0) return null;
  const primaryPoolKey =
    typeof candidate.primaryPoolKey === 'string' &&
    pools.some((pool) => pool.poolKey === candidate.primaryPoolKey)
      ? candidate.primaryPoolKey
      : null;
  return {
    account: candidate.account,
    name: candidate.name,
    signIn: typeof candidate.signIn === 'number' ? candidate.signIn : 0,
    windows,
    ...(pools.length > 0 ? { pools } : {}),
    ...(primaryPoolKey ? { primaryPoolKey } : {}),
    checkedAt:
      typeof candidate.checkedAt === 'string' && candidate.checkedAt ? candidate.checkedAt : null,
  };
}

function scheduleResetRefresh(entries: readonly ProviderLimits[], watching: boolean) {
  clearResetTimer();
  if (!watching || entries.length === 0) return;
  const now = Date.now();
  let earliest = Number.POSITIVE_INFINITY;
  for (const entry of entries) {
    for (const window of allLimitWindows(entry)) {
      if (!window.resetsAt) continue;
      const at = Date.parse(window.resetsAt);
      if (!Number.isNaN(at) && at > now && at < earliest) earliest = at;
    }
  }
  if (!Number.isFinite(earliest)) return;
  const delay = Math.min(MAX_TIMER_MS, Math.max(RESET_BUFFER_MS, earliest - now + RESET_BUFFER_MS));
  resetTimer = setTimeout(() => {
    resetTimer = undefined;
    if (store.isWatching()) void refreshProviderLimits();
  }, delay);
}

function seedThreadStates() {
  threadStates.clear();
  for (const [id, thread] of rowsStore.get().threads) {
    if (isLocalThread(thread)) {
      threadStates.set(id, {
        status: thread.status,
        retryAttempt: thread.retry?.attempt,
        rateLimited: !!thread.retry?.rateLimitedSince,
      });
    }
  }
}

const store = createProviderStore<ProviderLimits>({
  label: 'provider_limits',
  method: 'provider_limits',
  pollMs: POLL_MS,
  visibilityStaleMs: VISIBILITY_STALE_MS,
  turnDebounceMs: TURN_DEBOUNCE_MS,
  parseRead(answer) {
    const read = answer as Partial<ProviderLimitsList> | undefined;
    return {
      accounts: parseAccountsList(read?.accounts),
      entries: Array.isArray(read?.limits)
        ? read.limits.map(sanitizeEntry).filter((item): item is ProviderLimits => item !== null)
        : [],
      transient: parseTransientMap(read?.transient),
    };
  },
  filterSnapshot: (entry) => entry.windows.length > 0 || (entry.pools?.length ?? 0) > 0,
  onPublish: scheduleResetRefresh,
  onWatchStart: seedThreadStates,
  onWatchStop() {
    threadStates.clear();
    clearResetTimer();
  },
  onRowsChange(changes: Changes, { invalidateAll, clearConfigured }) {
    if (changes.everything) {
      seedThreadStates();
      clearConfigured();
      invalidateAll();
      return true;
    }
    for (const id of changes.deletedThreads) {
      threadStates.delete(id);
    }
    let refresh = false;
    if (changes.keys?.has('threads')) {
      for (const thread of changes.threads) {
        if (!isLocalThread(thread)) continue;
        const prev = threadStates.get(thread.id);
        const retryAttempt = thread.retry?.attempt;
        const rateLimitedRetry = !!thread.retry?.rateLimitedSince;
        if (
          (thread.status === 'failed' && prev?.status !== 'failed') ||
          (thread.status === 'idle' && prev !== undefined && prev.status !== 'idle') ||
          (retryAttempt !== undefined &&
            retryAttempt !== prev?.retryAttempt &&
            !rateLimitedRetry) ||
          (prev?.rateLimited && !rateLimitedRetry && thread.status === 'running')
        ) {
          refresh = true;
        }
        threadStates.set(thread.id, {
          status: thread.status,
          retryAttempt,
          rateLimited: rateLimitedRetry,
        });
      }
    }
    if (!refresh && changes.keys?.has('events')) {
      const threads = rowsStore.get().threads;
      refresh = changes.events.some(
        ({ threadId, body }) =>
          isLocalThread(threads.get(threadId)) && body.kind === 'usage' && body.estimated === false,
      );
    }
    return refresh;
  },
  onReset() {
    threadStates.clear();
    clearResetTimer();
  },
});

/**
 * Fetches current usage limits from the host, deduplicated in flight.
 * Silent on older daemons (`Unknown backend operation`) and transient failures.
 */
export function refreshProviderLimits(): Promise<void> {
  return store.refresh(false);
}

/** Subscribes to all providers' usage limits, starting background refresh while mounted. */
export function useProviderLimits(): ProviderLimits[] | undefined {
  const value = useSyncExternalStore(store.subscribe, store.snapshot, store.snapshot);
  useEffect(() => store.watch(), []);
  return value;
}

/** Usage limits for one configured sign-in account, when available. */
export function useAccountLimits(account: string | undefined): ProviderLimits | undefined {
  const all = useProviderLimits();
  if (!account || !all) return undefined;
  return all.find((entry) => entry.account === account);
}

/** Clears module state between unit tests. */
export function resetProviderLimitsForTest() {
  store.resetForTest();
}
