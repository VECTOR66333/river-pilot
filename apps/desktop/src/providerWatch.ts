import { listen } from '@tauri-apps/api/event';
import { backend } from './api';
import { selfHostId } from './hosts';
import { rowsStore, type Changes } from './rows';
import type { Thread } from './types';

export interface ProviderSnapshotEntry {
  account: string;
  signIn: number;
}

export interface ProviderReadResult<T extends ProviderSnapshotEntry> {
  accounts: string[];
  entries: T[];
  transient: Record<string, number>;
}

type SignInEvent = {
  account?: unknown;
  signIn?: unknown;
  ready?: unknown;
} | null;

/** Extracts valid finite numeric `signIn` entries from a backend `transient` map. */
export function parseTransientMap(raw: unknown): Record<string, number> {
  const transient: Record<string, number> = {};
  if (raw && typeof raw === 'object' && !Array.isArray(raw)) {
    for (const [account, signIn] of Object.entries(raw as Record<string, unknown>)) {
      if (typeof signIn === 'number' && Number.isFinite(signIn)) {
        transient[account] = signIn;
      }
    }
  }
  return transient;
}

/** Extracts string account IDs from a backend `accounts` array. */
export function parseAccountsList(raw: unknown): string[] {
  return Array.isArray(raw) ? raw.filter((item): item is string => typeof item === 'string') : [];
}

/** Whether `thread` belongs to the local host (or has no host metadata yet). */
export function isLocalThread(thread: Pick<Thread, 'host'> | undefined): boolean {
  const self = selfHostId();
  return !thread?.host || !self || thread.host === self;
}

/** Safely calls every Tauri `listen()` cleanup handle, swallowing listen failures. */
export function unlistenAll(stops: readonly Promise<() => void>[], label?: string): void {
  for (const stop of stops) {
    void stop
      .then((unlisten) => unlisten())
      .catch((error: unknown) => {
        if (label) console.debug(`${label} unlisten failed:`, error);
      });
  }
}

export interface ProviderStoreOptions<T extends ProviderSnapshotEntry> {
  label: string;
  method: string;
  forceMethod?: string;
  pollMs: number;
  visibilityStaleMs: number;
  turnDebounceMs?: number;
  requireWatching?: boolean;
  filterUnknownSignIn?: boolean;
  forceOnSignIn?: boolean;
  clearOnStop?: boolean;
  listenResync?: boolean;
  listenChatgpt?: boolean;
  parseRead(raw: unknown): ProviderReadResult<T>;
  filterSnapshot?(entry: T): boolean;
  onPublish?(entries: readonly T[], watching: boolean): void;
  onWatchStart?(): void;
  onWatchStop?(): void;
  onRowsChange?(
    changes: Changes,
    helpers: { invalidateAll: () => void; clearConfigured: () => void },
  ): boolean;
  onReset?(): void;
  clearListenersOnReset?: boolean;
}

/**
 * Shared subscription, background polling, sign-in epoch deduplication, and
 * generation-guarded refresh engine used by provider billing, wallets, and limits.
 */
export function createProviderStore<T extends ProviderSnapshotEntry>(
  options: ProviderStoreOptions<T>,
) {
  let current: T[] | undefined;
  const listeners = new Set<() => void>();
  const byAccount = new Map<string, T>();
  const configuredAccounts = new Set<string>();
  let configuredKnown = false;
  const seenSignIn = new Map<string, number>();
  let loading: Promise<void> | undefined;
  let pendingAgain = false;
  let pendingForce = false;
  let generation = 0;
  let lastRefreshedAt = 0;
  let turnTimer: ReturnType<typeof setTimeout> | undefined;

  let watching:
    | {
        users: number;
        params?: (force: boolean) => object;
        stops: Promise<() => void>[];
        stopRows?: () => void;
        poll: ReturnType<typeof setInterval>;
        onVisibility?: () => void;
      }
    | undefined;

  const publish = () => {
    const values = [...byAccount.values()];
    current = options.filterSnapshot ? values.filter(options.filterSnapshot) : values;
    options.onPublish?.(current, watching !== undefined);
    for (const listener of listeners) listener();
  };

  const subscribe = (listener: () => void) => {
    listeners.add(listener);
    return () => {
      listeners.delete(listener);
    };
  };

  const snapshot = () => current;

  const clearTurnTimer = () => {
    if (turnTimer !== undefined) {
      clearTimeout(turnTimer);
      turnTimer = undefined;
    }
  };

  const invalidate = (account?: string) => {
    generation++;
    if (account) {
      if (byAccount.delete(account)) publish();
    } else if (byAccount.size > 0) {
      byAccount.clear();
      publish();
    }
  };

  const clearConfigured = () => {
    configuredAccounts.clear();
    configuredKnown = false;
    seenSignIn.clear();
  };

  const acceptRead = (read: ProviderReadResult<T>) => {
    const configured = new Set(read.accounts);
    configuredAccounts.clear();
    for (const account of configured) configuredAccounts.add(account);
    configuredKnown = true;
    const seen = new Set<string>();
    for (const incoming of read.entries) {
      if (!configured.has(incoming.account)) continue;
      if (incoming.signIn > 0) seenSignIn.set(incoming.account, incoming.signIn);
      byAccount.set(incoming.account, incoming);
      seen.add(incoming.account);
    }
    for (const [account, signIn] of Object.entries(read.transient)) {
      if (configured.has(account) && signIn > 0) seenSignIn.set(account, signIn);
    }
    for (const [account, held] of [...byAccount.entries()]) {
      if (
        !configured.has(account) ||
        (!seen.has(account) && read.transient[account] !== held.signIn)
      )
        byAccount.delete(account);
    }
    lastRefreshedAt = Date.now();
    publish();
  };

  const refresh = (force = false): Promise<void> => {
    if (options.requireWatching && !watching) return Promise.resolve();
    if (loading) {
      pendingAgain = true;
      pendingForce = pendingForce || force;
      return loading;
    }
    let useForce = force;
    loading = (async () => {
      try {
        do {
          if (options.requireWatching && !watching) break;
          pendingAgain = false;
          const method = useForce && options.forceMethod ? options.forceMethod : options.method;
          const params = watching?.params?.(useForce) ?? {};
          useForce = false;
          const readGen = generation;
          try {
            const answer = await backend<unknown>(method, params);
            if (!watching && (options.requireWatching || readGen !== generation)) break;
            if (readGen === generation) acceptRead(options.parseRead(answer));
            else pendingAgain = true;
          } catch (error) {
            if (!watching && (options.requireWatching || readGen !== generation)) break;
            if (readGen !== generation) {
              pendingAgain = true;
              continue;
            }
            if (/Unknown backend operation/.test(String(error))) {
              configuredAccounts.clear();
              configuredKnown = false;
              byAccount.clear();
              publish();
            } else {
              console.debug(`${method} skipped:`, error);
              if (!current) publish();
            }
          }
          if (pendingAgain && pendingForce) {
            useForce = true;
            pendingForce = false;
          }
        } while (pendingAgain && (!options.requireWatching || watching));
      } finally {
        loading = undefined;
        if (options.requireWatching && !watching) {
          pendingAgain = false;
          pendingForce = false;
        }
      }
    })();
    return loading;
  };

  const handleSignInEvent = (payload: SignInEvent) => {
    const account = typeof payload?.account === 'string' ? payload.account : undefined;
    const signIn = typeof payload?.signIn === 'number' ? payload.signIn : undefined;
    const ready = typeof payload?.ready === 'boolean' ? payload.ready : undefined;
    if (
      options.filterUnknownSignIn &&
      configuredKnown &&
      account &&
      !configuredAccounts.has(account)
    ) {
      return;
    }
    const force = Boolean(options.forceOnSignIn);
    if (account && ready === true && signIn !== undefined) {
      const held = byAccount.get(account);
      if (seenSignIn.get(account) === signIn || (held && held.signIn === signIn)) {
        seenSignIn.set(account, signIn);
        return;
      }
      seenSignIn.set(account, signIn);
      invalidate(account);
      void refresh(force);
      return;
    }
    if (account) seenSignIn.delete(account);
    else seenSignIn.clear();
    invalidate(account);
    void refresh(force);
  };

  const handleResync = () => {
    clearConfigured();
    invalidate();
    void refresh(false);
  };

  const scheduleTurnRefresh = () => {
    clearTurnTimer();
    turnTimer = setTimeout(() => {
      turnTimer = undefined;
      if (watching) void refresh(false);
    }, options.turnDebounceMs ?? 1_200);
  };

  const stopWatching = () => {
    if (!watching) return;
    const active = watching;
    watching = undefined;
    clearInterval(active.poll);
    clearTurnTimer();
    if (active.onVisibility && typeof document !== 'undefined') {
      document.removeEventListener('visibilitychange', active.onVisibility);
    }
    active.stopRows?.();
    unlistenAll(active.stops, options.label);
    options.onWatchStop?.();
    if (options.clearOnStop) {
      byAccount.clear();
      clearConfigured();
      current = undefined;
      pendingAgain = false;
      pendingForce = false;
      generation++;
    }
  };

  const watch = (params?: (force: boolean) => object) => {
    if (!watching) {
      options.onWatchStart?.();
      const stops: Promise<() => void>[] = [
        listen<SignInEvent>('river-pilot-sign-in', ({ payload }) => handleSignInEvent(payload)),
        listen('river-pilot-config', () => void refresh(false)),
      ];
      if (options.listenChatgpt) {
        // The dedicated ChatGPT driver emits no sign-in epoch. Drop any
        // previous reading before a delayed response can restore it.
        stops.push(listen('river-pilot-chatgpt', () => handleSignInEvent({ account: 'chatgpt' })));
      }
      if (options.listenResync) {
        stops.push(listen('river-pilot-resync', handleResync));
      }
      for (const stop of stops) {
        stop.catch((error: unknown) => console.debug(`${options.label} listen failed:`, error));
      }
      const stopRows = options.onRowsChange
        ? rowsStore.onChanges((changes) => {
            if (
              options.onRowsChange?.(changes, {
                invalidateAll: () => invalidate(),
                clearConfigured,
              })
            ) {
              scheduleTurnRefresh();
            }
          })
        : undefined;
      const poll = setInterval(() => {
        if (typeof document === 'undefined' || document.visibilityState !== 'hidden') {
          void refresh(false);
        }
      }, options.pollMs);
      const onVisibility =
        typeof document !== 'undefined'
          ? () => {
              if (
                document.visibilityState === 'visible' &&
                Date.now() - lastRefreshedAt >= options.visibilityStaleMs
              ) {
                void refresh(false);
              }
            }
          : undefined;
      if (onVisibility) document.addEventListener('visibilitychange', onVisibility);
      watching = { users: 0, stops, stopRows, poll, onVisibility, params };
      void refresh(false);
    }
    const active = watching;
    active.users += 1;
    return () => {
      if (watching !== active) return;
      active.users -= 1;
      if (active.users <= 0) stopWatching();
    };
  };

  const resetForTest = () => {
    stopWatching();
    clearTurnTimer();
    byAccount.clear();
    clearConfigured();
    current = undefined;
    loading = undefined;
    pendingAgain = false;
    pendingForce = false;
    generation = 0;
    lastRefreshedAt = 0;
    if (options.clearListenersOnReset) listeners.clear();
    options.onReset?.();
  };

  return {
    subscribe,
    snapshot,
    watch,
    refresh,
    getAccount: (account: string) => byAccount.get(account),
    isWatching: () => watching !== undefined,
    resetForTest,
  };
}
