// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { App } from '../src/App';
import { act as appAction, backend, type ThreadPatch } from '../src/api';
import { CLOSE_IF_UNTITLED } from '../src/closeThread';
import { setHostsForTest } from '../src/hosts';
import { LinkError } from '../src/linkError';
import { showToast } from '../src/Toast';
import { defaultConfig, type Action, type Item, type Thread } from '../src/types';

const native = vi.hoisted(() => ({
  invoke: vi.fn<(command: string, args?: Record<string, unknown>) => Promise<unknown>>(),
  listeners: new Map<string, (event: { payload: unknown }) => void>(),
}));
/** What the window hands the workspace pane, whose menu's Retire and Mark finished call it. */
const pane = vi.hoisted(() => ({
  save: undefined as ((patch: ThreadPatch, from?: Element) => unknown) | undefined,
  finish: undefined as ((thread: Thread, from?: Element) => unknown) | undefined,
}));
vi.mock('@tauri-apps/api/core', () => ({ invoke: native.invoke }));
vi.mock('@tauri-apps/api/event', () => ({
  listen: vi.fn(async (name: string, callback: (event: { payload: unknown }) => void) => {
    native.listeners.set(name, callback);
    return () => native.listeners.delete(name);
  }),
  emit: vi.fn(async () => {}),
}));
vi.mock('@tauri-apps/api/window', () => ({ getCurrentWindow: () => ({}) }));
vi.mock('@tauri-apps/api/webview', () => ({
  getCurrentWebview: () => ({ setZoom: vi.fn(async () => {}) }),
}));
vi.mock('../src/windowWatch', () => ({ watchWindowFit: () => () => {} }));
vi.mock('../src/fullScreenPreference', () => ({ applyFullScreenPreference: async () => {} }));
vi.mock('../src/api', () => ({
  act: vi.fn(),
  saveThread: vi.fn(async () => ({})),
  workflow: vi.fn(async () => ({ prs: [] })),
  backend: vi.fn(async () => ({ docs: [], skills: [], invalidSkills: [] })),
}));
vi.mock('../src/ThreadHeader', () => ({
  ThreadHeader: () => null,
  useDetails: () => ({ details: undefined, error: '' }),
  prefetchDetails: async () => {},
}));
vi.mock('../src/RecordPane', () => ({
  RecordPane: (props: {
    save(patch: ThreadPatch, from?: Element): unknown;
    finish(thread: Thread, from?: Element): unknown;
  }) => {
    pane.save = props.save;
    pane.finish = props.finish;
    return null;
  },
}));
vi.mock('../src/Activity', () => ({ Activity: () => null }));
vi.mock('../src/StatusBar', () => ({ StatusBar: () => null }));
vi.mock('../src/Toast', () => ({ Toast: () => null, showToast: vi.fn(() => 1) }));
vi.mock('../src/AppliedThemeMode', () => ({ AppliedThemeMode: () => null }));
vi.mock('../src/ChatgptControls', () => ({
  useChatgptOffered: () => false,
  useChatgpt: () => ({
    status: { signedIn: false, ready: false },
    phase: null,
    error: '',
    act: vi.fn(),
  }),
}));
vi.mock('../src/UpdateControls', () => ({
  useUpdates: () => ({ status: null, open: false }),
  UpdateDialog: () => null,
}));

let container: HTMLDivElement;
let root: Root;
let storage: Map<string, string>;

function thread(id: string, patch: Partial<Thread> = {}): Thread {
  return {
    id,
    title: id,
    cwd: '/tmp/project',
    model: '',
    effort: '',
    window: 0,
    contextWindow: null,
    instructions: '',
    placement: 'active',
    hold: '',
    position: 0,
    draft: '',
    document: '',
    scroll: 0,
    status: 'idle',
    unread: false,
    untitled: false,
    queuePaused: false,
    warp: null,
    ...patch,
  };
}

/** A quick new thread on a linked host, which this window's daemon holds a replica of. */
const remote = thread('Remote', { host: 'vm-host', untitled: true, position: 0 });
/** A quick new thread this window's daemon owns. */
const local = thread('Local', { untitled: true, position: 1 });

function entry(row: Thread) {
  return { tbl: 'threads', key: row.id, thread: row.id, seq: 1, row: { id: row.id, body: row } };
}

async function start(
  closable: string[],
  answer: (action: Action) => Promise<unknown>,
  peerItems: Item[] = [],
) {
  storage.set('river-pilot-selected', local.id);
  vi.mocked(appAction).mockImplementation(answer);
  native.invoke.mockImplementation(async (command, args) => {
    if (command === 'rows') return { entries: [remote, local].map(entry), through: 1 };
    if (command === 'views') return { outstandingRequests: [], closable, discards: true };
    if (command === 'snapshot')
      return {
        warps: [],
        welcome: { threadId: null, dismissed: true },
        config: { ...defaultConfig, defaultWorkspace: '/tmp/project' },
        configPath: '/tmp/config.toml',
        home: '/tmp',
        project: null,
        launchThreads: null,
        error: null,
      };
    if (command === 'transcript_page') {
      const threadId = args?.threadId;
      return { threadId, items: threadId === remote.id ? peerItems : [], before: null };
    }
    if (
      [
        'frontend_loaded',
        'attach_sync_progress',
        'attach_resumed',
        'attach_badge',
        'set_tray_state',
        'attach_host',
        'tail_from',
        'set_thread_menu',
        'set_menu_keys',
        'compose_save_draft',
      ].includes(command)
    )
      return;
    throw new Error(`Unexpected IPC command: ${command}`);
  });
  await act(async () => root.render(<App />));
  await vi.waitFor(() => {
    expect(container.querySelector('[data-thread="Remote"]')).not.toBeNull();
    expect(container.querySelector('[data-thread="Local"]')).not.toBeNull();
  });
}

/** The `action`s the window sent its host. */
const sent = (action: Action['action']) =>
  vi
    .mocked(appAction)
    .mock.calls.map(([call]) => call)
    .filter((call) => call.action === action);

const toasts = () => vi.mocked(showToast).mock.calls.map(([text]) => text);

function rowButton(label: string) {
  return container.querySelector<HTMLButtonElement>(`button[aria-label="${label}"]`);
}

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  sessionStorage.clear();
  storage = new Map();
  vi.stubGlobal('localStorage', {
    getItem: (key: string) => storage.get(key) ?? null,
    setItem: (key: string, value: string) => storage.set(key, value),
    removeItem: (key: string) => storage.delete(key),
  });
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  vi.stubGlobal('matchMedia', () => ({
    matches: true,
    addEventListener() {},
    removeEventListener() {},
  }));
  vi.mocked(backend).mockImplementation(async (method: string) =>
    method === 'attach' ? { state: 'local' } : { docs: [], skills: [], invalidSkills: [] },
  );
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  setHostsForTest({});
  native.listeners.clear();
  vi.clearAllMocks();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it("retires a linked host's thread its replica calls unused, never closing it", async () => {
  await start(['Remote', 'Local'], () => new Promise(() => {}));
  await vi.waitFor(() => expect(rowButton('Close Local')).not.toBeNull());
  expect(rowButton('Close Remote')).toBeNull();
  await act(async () => rowButton('Retire Remote')!.click());
  const message = document.querySelector('.placement-confirm')!.textContent;
  expect(message).toContain('permanently deleted');
  expect(message).toContain('restore saved threads');
  expect(sent('set_placement')).toEqual([]);
  await act(async () =>
    document.querySelector<HTMLButtonElement>('.placement-confirm .danger')!.click(),
  );
  expect(sent('set_placement')).toEqual([
    { action: 'set_placement', id: 'Remote', placement: 'retired' },
  ]);
  expect(sent('close_thread')).toEqual([]);
});

it.each([
  [true, true],
  [true, false],
  [false, true],
])(
  'gates remote Undo on both hub %s and owner %s and sends both as commands',
  async (hub, owner) => {
    await start([], async (action) => ({
      id: 'Remote',
      rev: action.action === 'undo_placement' ? 3 : 2,
    }));
    const capabilities = ['placement_undo'];
    await act(async () => {
      setHostsForTest({
        hosts: [
          {
            id: remote.host,
            name: 'Linked computer',
            state: 'connected',
            daemon: { capabilities: owner ? capabilities : [] },
          },
        ],
      });
      native.listeners.get('river-pilot-attach')!({
        payload: {
          state: 'connected',
          host: 'hub',
          daemon: { host: 'hub', name: 'hub', version: '1', capabilities: hub ? capabilities : [] },
        },
      });
    });
    const activate = vi.fn();
    document.addEventListener('click', activate);
    await act(async () => rowButton('Retire Remote')!.click());
    if (hub && owner) {
      expect(sent('place_with_undo')).toHaveLength(1);
      await act(async () => container.querySelector<HTMLElement>('.undo-foot kbd')!.click());
      const commands = vi.mocked(appAction).mock.calls.filter(([action]) => 'token' in action);
      expect(commands.map(([a]) => a.action)).toEqual(['place_with_undo', 'undo_placement']);
      expect(commands.every(([, command]) => command?.id)).toBe(true);
    } else {
      expect(sent('place_with_undo')).toEqual([]);
      expect(document.querySelector('.placement-confirm')).not.toBeNull();
    }
    document.removeEventListener('click', activate);
    expect(activate).not.toHaveBeenCalled();
    expect(container.querySelector('.thread-row.selected')?.getAttribute('data-thread')).toBe(
      local.id,
    );
  },
);

it.each([true, false])(
  'leaving an untitled peer thread the hub calls unused (has messages: %s)',
  async (used) => {
    setHostsForTest({
      self: { id: 'local', name: 'local' },
      hosts: [
        {
          id: remote.host,
          name: 'peer',
          state: 'connected',
          daemon: { capabilities: [CLOSE_IF_UNTITLED] },
        },
      ],
    });
    const item: Item = {
      id: 'reply',
      threadId: remote.id,
      kind: 'assistant',
      text: 'Reply',
      state: 'complete',
    };
    await start([remote.id], () => new Promise(() => {}), used ? [item] : []);
    const select = (id: string) =>
      act(async () =>
        container.querySelector<HTMLButtonElement>(`[data-thread="${id}"] .thread-select`)!.click(),
      );
    await select(remote.id);
    expect(container.querySelector('.thread-row.selected')?.getAttribute('data-thread')).toBe(
      remote.id,
    );
    if (used) expect(container.querySelector('#message-reply')).not.toBeNull();
    await select(local.id);
    expect(container.querySelector('.thread-row.selected')?.getAttribute('data-thread')).toBe(
      local.id,
    );
    expect(sent('close_thread')).toEqual(
      used ? [] : [{ action: 'close_thread', id: remote.id, ifUntitled: true }],
    );
  },
);

it('shows a toast when the host refuses a close', async () => {
  await start(['Local'], (action) =>
    action.action === 'close_thread'
      ? Promise.reject(new Error('Only unused threads can be closed.'))
      : new Promise(() => {}),
  );
  await vi.waitFor(() => expect(rowButton('Close Local')).not.toBeNull());
  await act(async () => rowButton('Close Local')!.click());
  await vi.waitFor(() => expect(toasts().join('\n')).toContain('Only unused threads'));
  await vi.waitFor(() => expect(container.querySelector('[data-thread="Local"]')).not.toBeNull());
});

it('marks an edit its host has not answered pending, and says so once', async () => {
  await start([], () => Promise.reject(new LinkError('vm-host did not answer within 30s')));
  await act(async () =>
    container
      .querySelector('.thread-row[data-thread="Remote"]')!
      .dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, clientX: 10, clientY: 10 })),
  );
  const markUnread = [...document.querySelectorAll<HTMLButtonElement>('button')].find(
    (each) => each.textContent === 'Mark as unread',
  )!;
  await act(async () => markUnread.click());
  expect(sent('set_unread')).toHaveLength(1);
  const now = Date.now();
  vi.spyOn(Date, 'now').mockReturnValue(now + 31_000);
  await vi.waitFor(
    () => {
      const row = container.querySelector('.thread-row[data-thread="Remote"]');
      expect(row?.getAttribute('data-unconfirmed')).toBe('true');
      expect(row?.querySelector('.thread-pending')?.textContent).toBe('Pending');
    },
    { timeout: 3_000 },
  );
  await new Promise((resolve) => setTimeout(resolve, 1_200));
  expect(
    toasts().filter((text) => text.includes('has not confirmed the read-state change')),
  ).toHaveLength(1);
});
