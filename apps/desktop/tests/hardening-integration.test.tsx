// @vitest-environment jsdom
import { act, type ReactElement } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Item, ProviderWallet, ProviderWalletsList } from '../src/types';

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const eventListeners = new Map<string, Set<(event: { payload: unknown }) => void>>();
let rejectListenFor: string | null = null;

vi.mock('@tauri-apps/api/event', () => ({
  listen: vi.fn((name: string, cb: (event: { payload: unknown }) => void) => {
    if (rejectListenFor === name) return Promise.reject(new Error(`listen(${name}) rejected`));
    let set = eventListeners.get(name);
    if (!set) {
      set = new Set();
      eventListeners.set(name, set);
    }
    set.add(cb);
    return Promise.resolve(() => {
      set?.delete(cb);
    });
  }),
}));

vi.mock('@tauri-apps/api/core', () => ({
  invoke: vi.fn().mockResolvedValue(undefined),
}));

vi.mock('../src/api', () => ({
  backend: vi.fn(),
}));

import { invoke } from '@tauri-apps/api/core';
import { backend } from '../src/api';
import { BrowserPage } from '../src/BrowserPage';
import { setComposeHosts } from '../src/composerDrafts';
import { emptyDelivered, reduceDelivered } from '../src/deliveredState';
import { loadOutbox, useHeldAnswers, type PendingSend } from '../src/outbox';
import { resetProviderWalletsForTest, useProviderWallets } from '../src/providerWallets';
import { useRestartSequence, type RestartController } from '../src/restartSequence';
import { rowsStore } from '../src/rows';
import { createTranscriptCache, type TranscriptPage } from '../src/transcripts';
import type { WorkspaceTab } from '../src/workspace';

function emit(name: string, payload: unknown) {
  for (const cb of [...(eventListeners.get(name) ?? [])]) cb({ payload });
}

let roots: Array<{ root: Root; host: HTMLElement }> = [];

function mount(element: ReactElement) {
  const host = document.createElement('div');
  document.body.appendChild(host);
  const root = createRoot(host);
  const entry = { root, host };
  roots.push(entry);
  act(() => {
    root.render(element);
  });
  return {
    host,
    unmount() {
      act(() => {
        root.unmount();
      });
      host.remove();
      roots = roots.filter((candidate) => candidate !== entry);
    },
  };
}

describe('hardening integration tests', () => {
  beforeEach(() => {
    eventListeners.clear();
    rejectListenFor = null;
    vi.clearAllMocks();
    resetProviderWalletsForTest();
    loadOutbox([], []);
    setComposeHosts(['local']);
    vi.stubGlobal(
      'ResizeObserver',
      class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
    );
  });

  afterEach(() => {
    vi.useRealTimers();
    for (const { root, host } of roots.splice(0)) {
      act(() => {
        root.unmount();
      });
      host.remove();
    }
    vi.unstubAllGlobals();
  });

  it('BrowserPage cancels pending 500ms browser_snapshot timer on unmount', async () => {
    vi.useFakeTimers();
    const tab: Extract<WorkspaceTab, { kind: 'browser' }> = {
      id: 'browser-1',
      kind: 'browser',
      url: 'https://example.com',
      title: 'Example',
    };
    const { unmount } = mount(
      <BrowserPage tab={tab} active={false} update={() => {}} fail={() => {}} />,
    );
    await act(async () => {
      await Promise.resolve();
    });
    vi.mocked(invoke).mockClear();

    act(() => {
      emit('river-pilot-browser-page', {
        id: 'browser-1',
        loading: false,
        url: 'https://example.com',
      });
    });
    unmount();

    await act(async () => {
      vi.advanceTimersByTime(1000);
      await Promise.resolve();
    });
    expect(vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'browser_snapshot')).toHaveLength(
      0,
    );
  });

  it('providerWallets still honors river-pilot-sign-in after rowsStore changes.everything resets configuredAccounts', async () => {
    const wallet: ProviderWallet = {
      account: 'hosted-api',
      name: 'Hosted API',
      signIn: 1,
      walletId: 'w-1',
      walletLabel: 'Personal',
      isTeam: false,
      balanceMicroUsd: 10_000_000,
      creditLimitMicroUsd: 0,
      heldMicroUsd: 0,
      availableMicroUsd: 10_000_000,
      lowBalance: false,
      canTopUp: true,
      billingRail: 'stripe',
      hasSavedCard: false,
      cardSummary: null,
      minTopupUsd: 10,
      billingUrl: null,
    };
    let currentList: ProviderWalletsList = { accounts: ['hosted-api'], wallets: [wallet] };
    vi.mocked(backend).mockImplementation(async (method: string) => {
      if (method === 'provider_wallets' || method === 'refresh_provider_wallets')
        return currentList;
      return undefined;
    });

    function Probe() {
      const wallets = useProviderWallets();
      return <div data-count={wallets?.length ?? -1} />;
    }
    const mounted = mount(<Probe />);
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(mounted.host.querySelector('[data-count]')?.getAttribute('data-count')).toBe('1');

    act(() => {
      rowsStore.invalidate();
    });

    currentList = {
      accounts: ['hosted-api', 'new-acct'],
      wallets: [wallet, { ...wallet, account: 'new-acct', signIn: 2, walletId: 'w-2' }],
    };
    const callsBefore = vi.mocked(backend).mock.calls.length;
    await act(async () => {
      emit('river-pilot-sign-in', { account: 'new-acct', signIn: 2, ready: true });
      await Promise.resolve();
      await Promise.resolve();
    });

    expect(vi.mocked(backend).mock.calls.length).toBeGreaterThan(callsBefore);
    expect(mounted.host.querySelector('[data-count]')?.getAttribute('data-count')).toBe('2');
  });

  it('useHeldAnswers isolates answers strictly per threadId and supports question IDs with newlines', () => {
    loadOutbox(
      [],
      [
        {
          id: 'ans-a',
          threadId: 'thread-a',
          question: 'q-a\nwith-newline',
          answers: { f: { selected: ['yes'], text: '' } },
          createdAt: '2026-12-01T00:00:00Z',
          host: 'local',
        },
        {
          id: 'ans-b',
          threadId: 'thread-b',
          question: 'q-b',
          answers: { f: { selected: ['no'], text: '' } },
          createdAt: '2026-12-01T00:00:00Z',
          host: 'local',
        },
      ],
    );

    let observedA: ReadonlySet<string> = new Set();
    let observedB: ReadonlySet<string> = new Set();
    function Probe() {
      observedA = useHeldAnswers('thread-a');
      observedB = useHeldAnswers('thread-b');
      return null;
    }
    mount(<Probe />);
    expect([...observedA]).toEqual(['q-a\nwith-newline']);
    expect([...observedB]).toEqual(['q-b']);
  });

  it('useRestartSequence cancels cleanly during saving without calling install_update', async () => {
    let resolveDrain!: (turns: number) => void;
    vi.mocked(invoke).mockImplementation((cmd: string) => {
      if (cmd === 'restart_drain') {
        return new Promise<number>((r) => {
          resolveDrain = r;
        });
      }
      return Promise.resolve(undefined);
    });

    let controller!: RestartController;
    let dialogOpen = false;
    function Harness() {
      controller = useRestartSequence({
        status: {
          currentBuildId: 'b-1',
          development: false,
          available: { buildId: 'b-2', notes: null, channel: 'release' },
          phase: 'ready',
          received: 0,
          total: null,
          error: null,
        },
        setOpen: (open) => {
          dialogOpen = open;
        },
      });
      return null;
    }
    mount(<Harness />);

    let startPromise!: Promise<void>;
    act(() => {
      startPromise = controller.start();
    });
    expect(controller.sequence?.step).toBe('draining');

    act(() => {
      controller.restartNow?.();
    });
    expect(dialogOpen).toBe(true);
    expect(controller.sequence?.step).toBe('saving');

    act(() => {
      controller.cancel();
    });
    expect(dialogOpen).toBe(false);
    expect(controller.sequence).toBeNull();

    resolveDrain(0);
    await act(async () => {
      await startPromise;
    });
    expect(vi.mocked(invoke).mock.calls.some(([cmd]) => cmd === 'install_update')).toBe(false);
    expect(vi.mocked(invoke).mock.calls.some(([cmd]) => cmd === 'release_restart')).toBe(true);
  });

  it('reconciles rowsStore + createTranscriptCache + deliveredState across pagination, reread, and settlement', async () => {
    const item = (seq: number, patch: Partial<Item> = {}): Item => ({
      id: `item-${seq}`,
      seq,
      threadId: 't-int',
      kind: 'assistant',
      state: 'complete',
      text: `msg-${seq}`,
      ...patch,
    });
    const fetch = vi
      .fn<(threadId: string, before?: number) => Promise<TranscriptPage>>()
      .mockResolvedValueOnce({ threadId: 't-int', items: [item(10), item(11)], before: 10 })
      .mockResolvedValueOnce({ threadId: 't-int', items: [item(5), item(6)], before: 5 })
      .mockResolvedValueOnce({
        threadId: 't-int',
        items: [item(11), item(12, { id: 'req-1', kind: 'user', text: 'hello' })],
        before: 11,
      });

    const cache = createTranscriptCache(fetch);
    const stop = cache.subscribe('t-int', vi.fn());
    await cache.ensure('t-int');
    await cache.earlier('t-int');
    expect(cache.get('t-int').before).toBe(5);

    const send: PendingSend = {
      item: {
        id: 'req-1',
        threadId: 't-int',
        kind: 'user',
        state: 'complete',
        text: 'hello',
      },
      state: 'delivered',
      delivery: 'queue',
    };
    let delivered = reduceDelivered(emptyDelivered, {
      kind: 'capability',
      threadId: 't-int',
      settling: 'signal',
    });
    delivered = reduceDelivered(delivered, { kind: 'delivered', id: 'req-1', send, at: 1000 });
    expect(delivered.messages.has('req-1')).toBe(true);

    cache.reread(['t-int']);
    await vi.waitFor(() => expect(fetch).toHaveBeenCalledTimes(3));
    await vi.waitFor(() =>
      expect(cache.get('t-int').items.some((entry) => entry.id === 'req-1')).toBe(true),
    );
    expect(cache.get('t-int').before).toBe(5);

    delivered = reduceDelivered(delivered, { kind: 'received', ids: ['req-1'] });
    delivered = reduceDelivered(delivered, { kind: 'delivered', id: 'req-1', send, at: 2000 });
    expect(delivered.messages.has('req-1')).toBe(false);
    expect(delivered.settled.has('req-1')).toBe(true);
    stop();
  });
});
