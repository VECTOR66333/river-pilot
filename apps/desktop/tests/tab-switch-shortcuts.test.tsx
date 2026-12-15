// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { App } from '../src/App';
import { RecordPane } from '../src/RecordPane';
import { act as appAction, backend, workflow } from '../src/api';
import { FRAME_PRESS_EVENT, onFrameKey } from '../src/frameKeys';
import { runAction, send } from '../src/keys';
import { defaultConfig, type Config, type Thread } from '../src/types';

const native = vi.hoisted(() => ({
  invoke: vi.fn<(command: string, args?: Record<string, unknown>) => Promise<unknown>>(),
  listeners: new Map<string, Set<(event: { payload: unknown }) => void>>(),
}));

vi.mock('@tauri-apps/api/core', () => ({ invoke: native.invoke }));
vi.mock('@tauri-apps/api/event', () => ({
  listen: vi.fn(async (name: string, callback: (event: { payload: unknown }) => void) => {
    const set = native.listeners.get(name) ?? new Set();
    set.add(callback);
    native.listeners.set(name, set);
    return () => {
      set.delete(callback);
    };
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
  act: vi.fn(async () => ({})),
  saveThread: vi.fn(async () => ({})),
  workflow: vi.fn(async (_threadId: string, operation: string) => {
    if (operation === 'plans') return { plans: [] };
    if (operation === 'prs') return { prs: [] };
    return {};
  }),
  backend: vi.fn(),
  watchDocument: vi.fn(async () => () => {}),
  readDocument: vi.fn(async () => ({ text: '', mtime: 0 })),
}));
vi.mock('../src/ThreadHeader', () => ({
  ThreadHeader: () => null,
  useDetails: () => ({ details: undefined, error: '' }),
  prefetchDetails: async () => {},
}));
vi.mock('../src/Activity', () => ({ Activity: () => null }));
vi.mock('../src/StatusBar', () => ({ StatusBar: () => null }));
vi.mock('../src/Toast', () => ({ Toast: () => null }));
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
let rowSeq = 1;

function makeThread(id: string, position = 0): Thread {
  return {
    id,
    title: `Thread ${id}`,
    cwd: '/tmp/project',
    model: 'hosted/alpha',
    effort: 'medium',
    window: 0,
    contextWindow: null,
    instructions: '',
    placement: 'active',
    hold: '',
    position,
    draft: '',
    document: '',
    scroll: 0,
    status: 'idle',
    unread: false,
    untitled: false,
    queuePaused: false,
    warp: null,
  };
}

function threadEntry(thread: Thread) {
  return {
    tbl: 'threads',
    key: thread.id,
    thread: thread.id,
    seq: rowSeq,
    row: { id: thread.id, body: thread },
  };
}

function pressCmdOptArrow(
  direction: 'ArrowLeft' | 'ArrowRight',
  target: EventTarget = window,
): KeyboardEvent {
  const event = new KeyboardEvent('keydown', {
    key: direction,
    code: direction,
    metaKey: true,
    altKey: true,
    bubbles: true,
    cancelable: true,
  });
  target.dispatchEvent(event);
  return event;
}

beforeEach(() => {
  rowSeq = 1;
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Element.prototype.scrollIntoView = vi.fn();
  vi.spyOn(navigator, 'platform', 'get').mockReturnValue('MacIntel');
  storage = new Map();
  vi.stubGlobal('localStorage', {
    getItem: (key: string) => storage.get(key) ?? null,
    setItem: (key: string, value: string) => storage.set(key, value),
    removeItem: (key: string) => storage.delete(key),
  });
  const session = new Map<string, string>();
  vi.stubGlobal('sessionStorage', {
    getItem: (key: string) => session.get(key) ?? null,
    setItem: (key: string, value: string) => session.set(key, value),
    removeItem: (key: string) => session.delete(key),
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
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  native.listeners.clear();
  vi.resetAllMocks();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

async function mountApp(
  threads: Thread[],
  configPatch?: Partial<Config>,
  split?: { left: string; right: string; ratio: number; focus: 'left' | 'right' },
) {
  const config: Config = {
    ...defaultConfig,
    defaultWorkspace: '/tmp/project',
    providers: [
      {
        id: 'hosted',
        name: 'Hosted',
        api: 'responses',
        baseUrl: 'https://tab-switch.invalid/v1',
        credential: 'none',
      },
    ],
    ...configPatch,
  };
  storage.set('river-pilot-selected', threads[0].id);
  storage.set('river-pilot-pane-start', 'beside');
  if (split) {
    storage.set('river-pilot-split', JSON.stringify(split));
  }
  vi.mocked(appAction).mockResolvedValue({});
  vi.mocked(workflow).mockImplementation(async (_threadId, operation) => {
    if (operation === 'plans') return { plans: [] };
    if (operation === 'prs') return { prs: [] };
    return {};
  });
  vi.mocked(backend).mockImplementation(async (method: string) => {
    if (method === 'models')
      return {
        models: [{ id: 'hosted/alpha', api: 'responses', owner: 'hosted', efforts: ['medium'] }],
        errors: [],
        defaultModel: 'hosted/alpha',
        defaultEffort: 'medium',
      };
    if (method === 'model_availability') return { available: true };
    if (method === 'provider_presets') return [];
    if (method === 'attach')
      return {
        state: 'connected',
        host: 'devbox',
        daemon: { capabilities: ['model_availability', 'host_models'] },
      };
    if (method === 'hosts')
      return { self: { id: 'self', name: 'devbox' }, hosts: [], config: { hosts: [] } };
    return { docs: [], skills: [], invalidSkills: [] };
  });
  native.invoke.mockImplementation(async (command, args) => {
    if (command === 'rows') return { entries: threads.map(threadEntry), through: rowSeq };
    if (command === 'views') return { outstandingRequests: [], closable: [] };
    if (command === 'snapshot')
      return {
        warps: [],
        welcome: { threadId: null, dismissed: true },
        config,
        configPath: '/tmp/config.toml',
        home: '/tmp',
        project: null,
        launchThreads: null,
        error: null,
      };
    if (command === 'transcript_page') return { threadId: args?.threadId, items: [], before: null };
    if (
      [
        'frontend_loaded',
        'attach_sync_progress',
        'attach_resumed',
        'attach_badge',
        'set_tray_state',
        'tail_from',
        'set_thread_menu',
        'set_menu_keys',
        'take_notification_target',
        'take_link',
      ].includes(command)
    )
      return undefined;
    if (
      command === 'installed_font_families' ||
      command === 'app_notices' ||
      command === 'vendor_sign_ins'
    )
      return [];
    if (command === 'attach_host') return '';
    if (command === 'pr_index') return { prs: [] };
    if (command === 'local_history_state') return { record: { state: 'none' } };
    return undefined;
  });

  await act(async () => {
    root.render(<App />);
  });
  await act(async () => {
    await Promise.resolve();
    await Promise.resolve();
  });
}

describe('tab switching shortcuts', () => {
  it('switches workspace tabs with Cmd+Opt+Left/Right when unsplit, including wrapping and focused tab buttons', async () => {
    const t1 = makeThread('t1', 0);
    storage.set(
      `river-pilot-workspace-${t1.id}`,
      JSON.stringify({
        tabs: [
          { id: 'plans', kind: 'plans' },
          { id: 'instructions', kind: 'instructions', pinned: true },
          { id: 'briefs', kind: 'briefs' },
        ],
        active: 'plans',
        document: '',
      }),
    );
    storage.set('river-pilot-workspace-panes', JSON.stringify({ [t1.id]: true }));

    await mountApp([t1]);

    const selectedTab = () =>
      container
        .querySelector<HTMLElement>('.editor-tab[data-tab] [role="tab"][aria-selected="true"]')
        ?.closest<HTMLElement>('.editor-tab')?.dataset.tab;

    // Visual order puts pinned tabs first: instructions -> plans -> briefs.
    expect(selectedTab()).toBe('plans');

    await act(async () => {
      expect(pressCmdOptArrow('ArrowRight').defaultPrevented).toBe(true);
    });
    expect(selectedTab()).toBe('briefs');

    // Wraps around to the first tab (pinned instructions).
    await act(async () => {
      expect(pressCmdOptArrow('ArrowRight').defaultPrevented).toBe(true);
    });
    expect(selectedTab()).toBe('instructions');

    // Wraps backward to the last tab (briefs).
    await act(async () => {
      expect(pressCmdOptArrow('ArrowLeft').defaultPrevented).toBe(true);
    });
    expect(selectedTab()).toBe('briefs');

    // Even when a tab button inside .editor-tabstrip is focused, Cmd+Opt+ArrowLeft bubbles cleanly.
    const tabButton = container.querySelector<HTMLButtonElement>('#tab-briefs')!;
    tabButton.focus();
    await act(async () => {
      expect(pressCmdOptArrow('ArrowLeft', tabButton).defaultPrevented).toBe(true);
    });
    expect(selectedTab()).toBe('plans');

    // Synthetic menu/palette focus_left_pane when unsplit must not secretly switch tabs.
    await act(async () => {
      send('focus_left_pane');
    });
    expect(selectedTab()).toBe('plans');
  });

  it('keeps Cmd+Opt+Left/Right for split panes when split view is open and lets custom previous_tab/next_tab work everywhere', async () => {
    const t1 = makeThread('t1', 0);
    const t2 = makeThread('t2', 1);
    storage.set(
      `river-pilot-workspace-${t1.id}`,
      JSON.stringify({
        tabs: [
          { id: 'plans', kind: 'plans' },
          { id: 'briefs', kind: 'briefs' },
        ],
        active: 'plans',
        document: '',
      }),
    );
    storage.set(
      `river-pilot-workspace-${t2.id}`,
      JSON.stringify({
        tabs: [
          { id: 'work', kind: 'work' },
          { id: 'scratchpad', kind: 'scratchpad' },
        ],
        active: 'work',
        document: '',
      }),
    );
    storage.set('river-pilot-workspace-panes', JSON.stringify({ [t1.id]: true, [t2.id]: true }));

    await mountApp(
      [t1, t2],
      {
        keybindings: {
          chords: { previous_tab: ['cmd+shift+['], next_tab: ['cmd+shift+]'] },
          bindings: {},
          errors: [],
        },
      },
      { left: t1.id, right: t2.id, ratio: 0.5, focus: 'left' },
    );

    const focusedPaneThread = () =>
      container.querySelector<HTMLElement>('.thread-pane[data-focused]')?.dataset.paneThread;
    const selectedTab = () =>
      container
        .querySelector<HTMLElement>('.editor-tab[data-tab] [role="tab"][aria-selected="true"]')
        ?.closest<HTMLElement>('.editor-tab')?.dataset.tab;

    expect(focusedPaneThread()).toBe(t1.id);
    expect(selectedTab()).toBe('plans');

    // In split view, Cmd+Opt+Right focuses the right pane rather than stepping tabs.
    await act(async () => {
      expect(pressCmdOptArrow('ArrowRight').defaultPrevented).toBe(true);
    });
    expect(focusedPaneThread()).toBe(t2.id);
    expect(selectedTab()).toBe('work');

    // Explicit next_tab binding still switches tabs in the focused pane while split view is open.
    await act(async () => {
      window.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: ']',
          code: 'BracketRight',
          metaKey: true,
          shiftKey: true,
          bubbles: true,
          cancelable: true,
        }),
      );
    });
    expect(focusedPaneThread()).toBe(t2.id);
    expect(selectedTab()).toBe('scratchpad');

    // Cmd+Opt+Left focuses back to the left pane.
    await act(async () => {
      expect(pressCmdOptArrow('ArrowLeft').defaultPrevented).toBe(true);
    });
    expect(focusedPaneThread()).toBe(t1.id);
    expect(selectedTab()).toBe('plans');
  });

  it('cycles through the leading chat tab and open workspace tabs in takeover mode', async () => {
    const t1 = makeThread('t1', 0);
    storage.set(
      `river-pilot-workspace-${t1.id}`,
      JSON.stringify({
        tabs: [
          { id: 'plans', kind: 'plans' },
          { id: 'briefs', kind: 'briefs' },
        ],
        active: 'plans',
        document: '',
      }),
    );

    let visible = false;
    const reveal = vi.fn(() => {
      visible = true;
    });
    const showChat = vi.fn(() => {
      visible = false;
    });

    const renderTakeover = async () => {
      await act(async () =>
        root.render(
          <RecordPane
            save={vi.fn()}
            finish={vi.fn()}
            actionsTarget={document.body as HTMLDivElement}
            config={defaultConfig}
            warps={[]}
            threads={[t1]}
            visible={visible}
            takeover
            showChat={showChat}
            reveal={reveal}
            thread={t1}
            openPalette={() => {}}
            fail={() => {}}
            select={() => {}}
            dates={{ from: '', to: '' }}
            setDates={() => {}}
          />,
        ),
      );
    };

    await renderTakeover();
    expect(container.querySelector('.chat-tab')?.classList.contains('active')).toBe(true);

    // Chat -> Plans
    await act(async () => {
      expect(runAction('next_tab')).toBe(true);
    });
    await renderTakeover();
    expect(document.getElementById('tab-plans')?.getAttribute('aria-selected')).toBe('true');

    // Plans -> Briefs
    await act(async () => {
      expect(runAction('next_tab')).toBe(true);
    });
    await renderTakeover();
    expect(document.getElementById('tab-briefs')?.getAttribute('aria-selected')).toBe('true');

    // Briefs -> wraps to Chat
    await act(async () => {
      expect(runAction('next_tab')).toBe(true);
    });
    await renderTakeover();
    expect(container.querySelector('.chat-tab')?.classList.contains('active')).toBe(true);

    // Chat -> wraps backward to Briefs
    await act(async () => {
      expect(runAction('previous_tab')).toBe(true);
    });
    await renderTakeover();
    expect(document.getElementById('tab-briefs')?.getAttribute('aria-selected')).toBe('true');

    // Briefs -> Plans -> Chat
    await act(async () => {
      expect(runAction('previous_tab')).toBe(true);
    });
    await renderTakeover();
    expect(document.getElementById('tab-plans')?.getAttribute('aria-selected')).toBe('true');

    await act(async () => {
      expect(runAction('previous_tab')).toBe(true);
    });
    await renderTakeover();
    expect(container.querySelector('.chat-tab')?.classList.contains('active')).toBe(true);
  });

  it('turns down previous_tab and next_tab when there is no other tab to switch to', async () => {
    const t1 = makeThread('t1', 0);
    storage.set(
      `river-pilot-workspace-${t1.id}`,
      JSON.stringify({
        tabs: [{ id: 'plans', kind: 'plans' }],
        active: 'plans',
        document: '',
      }),
    );

    await act(async () =>
      root.render(
        <RecordPane
          save={vi.fn()}
          finish={vi.fn()}
          actionsTarget={document.body as HTMLDivElement}
          config={defaultConfig}
          warps={[]}
          threads={[t1]}
          visible
          takeover={false}
          reveal={vi.fn()}
          thread={t1}
          openPalette={() => {}}
          fail={() => {}}
          select={() => {}}
          dates={{ from: '', to: '' }}
          setDates={() => {}}
        />,
      ),
    );

    await act(async () => {
      expect(runAction('next_tab')).toBe(false);
      expect(runAction('previous_tab')).toBe(false);
    });
  });

  it('forwards Cmd+Opt+Left/Right tab switching from a focused HTML preview iframe', async () => {
    const t1 = makeThread('t1', 0);
    storage.set(
      `river-pilot-workspace-${t1.id}`,
      JSON.stringify({
        tabs: [
          { id: 'plans', kind: 'plans' },
          { id: 'briefs', kind: 'briefs' },
        ],
        active: 'plans',
        document: '',
      }),
    );
    storage.set('river-pilot-workspace-panes', JSON.stringify({ [t1.id]: true }));

    await mountApp([t1]);

    const selectedTab = () =>
      container
        .querySelector<HTMLElement>('.editor-tab[data-tab] [role="tab"][aria-selected="true"]')
        ?.closest<HTMLElement>('.editor-tab')?.dataset.tab;
    expect(selectedTab()).toBe('plans');

    const iframe = document.createElement('iframe');
    iframe.tabIndex = 0;
    container.append(iframe);
    const stop = onFrameKey(iframe, () => {});
    try {
      iframe.focus();
      expect(document.activeElement).toBe(iframe);

      const listeners = native.listeners.get(FRAME_PRESS_EVENT);
      expect(listeners && listeners.size > 0).toBe(true);
      await act(async () => {
        for (const listener of listeners ?? []) {
          listener({
            payload: {
              key: 'ArrowRight',
              code: '',
              metaKey: true,
              ctrlKey: false,
              shiftKey: false,
              altKey: true,
              repeat: false,
            },
          });
        }
      });
      expect(selectedTab()).toBe('briefs');

      await act(async () => {
        for (const listener of listeners ?? []) {
          listener({
            payload: {
              key: 'ArrowLeft',
              code: '',
              metaKey: true,
              ctrlKey: false,
              shiftKey: false,
              altKey: true,
              repeat: false,
            },
          });
        }
      });
      expect(selectedTab()).toBe('plans');
    } finally {
      stop();
      iframe.remove();
    }
  });

  it('forwards Cmd+Opt+Left/Right tab switching from a focused browser tab window without stealing Cmd+F', async () => {
    const t1 = makeThread('t1', 0);
    storage.set(
      `river-pilot-workspace-${t1.id}`,
      JSON.stringify({
        tabs: [
          { id: 'plans', kind: 'plans' },
          { id: 'briefs', kind: 'briefs' },
        ],
        active: 'plans',
        document: '',
      }),
    );
    storage.set('river-pilot-workspace-panes', JSON.stringify({ [t1.id]: true }));

    await mountApp([t1]);

    const selectedTab = () =>
      container
        .querySelector<HTMLElement>('.editor-tab[data-tab] [role="tab"][aria-selected="true"]')
        ?.closest<HTMLElement>('.editor-tab')?.dataset.tab;
    expect(selectedTab()).toBe('plans');
    expect(document.activeElement instanceof HTMLIFrameElement).toBe(false);

    const listeners = native.listeners.get(FRAME_PRESS_EVENT);
    expect(listeners && listeners.size > 0).toBe(true);

    // Cmd+Opt+Right from a native browser tab window switches tabs.
    await act(async () => {
      for (const listener of listeners ?? []) {
        listener({
          payload: {
            key: 'ArrowRight',
            code: '',
            metaKey: true,
            ctrlKey: false,
            shiftKey: false,
            altKey: true,
            repeat: false,
            fromBrowser: true,
          },
        });
      }
    });
    expect(selectedTab()).toBe('briefs');

    // Cmd+F from a native browser tab window stays with the web page (does not open find-in-chat).
    const windowKeys: string[] = [];
    const spy = (event: KeyboardEvent) => windowKeys.push(event.key);
    window.addEventListener('keydown', spy);
    try {
      await act(async () => {
        for (const listener of listeners ?? []) {
          listener({
            payload: {
              key: 'f',
              code: 'KeyF',
              metaKey: true,
              ctrlKey: false,
              shiftKey: false,
              altKey: false,
              repeat: false,
              fromBrowser: true,
            },
          });
        }
      });
      expect(windowKeys).toEqual([]);
    } finally {
      window.removeEventListener('keydown', spy);
    }

    // Cmd+Opt+Left switches back.
    await act(async () => {
      for (const listener of listeners ?? []) {
        listener({
          payload: {
            key: 'ArrowLeft',
            code: '',
            metaKey: true,
            ctrlKey: false,
            shiftKey: false,
            altKey: true,
            repeat: false,
            fromBrowser: true,
          },
        });
      }
    });
    expect(selectedTab()).toBe('plans');
  });
});
