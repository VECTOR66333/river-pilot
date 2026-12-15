// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { act as dispatchAction, workflow } from '../src/api';
import { resetArtifactSharesForTest } from '../src/artifactShares';
import { resetBriefStateForTest } from '../src/briefState';
import { setHostsForTest } from '../src/hosts';
import { parseMarkdownTree } from '../src/markdownTree';
import { createNavigation, NavigationContext, type Navigation } from '../src/navigation';
import { resetPlanStoreForTest } from '../src/planStore';
import {
  deleteReaderDocument,
  openInReader,
  readerTitle,
  type ReaderDocument,
} from '../src/readerStore';
import { RecordPane } from '../src/RecordPane';
import { defaultConfig, type Artifact, type Thread } from '../src/types';
import { clearSessionWorkspaces, OPEN_WORKSPACE_VIEW } from '../src/workspace';

vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn() }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => vi.fn()) }));
vi.mock('../src/markdownParser', () => ({
  cachedDocumentMarkdown: () => undefined,
  parseDocumentMarkdown: vi.fn(async (text: string, active: () => boolean) => {
    if (!active()) return;
    return parseMarkdownTree(text);
  }),
}));
vi.mock('../src/api', () => ({
  workflow: vi.fn(() => new Promise(() => {})),
  act: vi.fn(() => Promise.resolve({})),
  backend: vi.fn(() => new Promise(() => {})),
  isLinkError: () => false,
}));

function makeThread(overrides: Partial<Thread> = {}): Thread {
  return {
    id: 'local-thread',
    title: 'Local Thread',
    cwd: '/repo',
    host: 'mac-host',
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
    ...overrides,
  };
}

let container: HTMLDivElement;
let root: Root;
const openedReaderDocs: Array<{ threadId: string; itemId: string }> = [];

async function openReaderDoc(doc: ReaderDocument) {
  openedReaderDocs.push({ threadId: doc.threadId, itemId: doc.itemId });
  await act(async () => {
    openInReader(doc);
  });
}

async function renderPane(
  thread: Thread,
  threads: Thread[] = [thread],
  navigation?: Navigation,
  visible = true,
) {
  const pane = (
    <RecordPane
      visible={visible}
      save={vi.fn(async () => {})}
      finish={vi.fn(async () => {})}
      actionsTarget={document.body as HTMLDivElement}
      config={defaultConfig}
      warps={[]}
      threads={threads}
      reveal={() => {}}
      thread={thread}
      openPalette={() => {}}
      fail={vi.fn()}
      select={() => {}}
      dates={{ from: '', to: '' }}
      setDates={() => {}}
    />
  );
  await act(async () =>
    root.render(
      navigation ? (
        <NavigationContext.Provider
          value={{ history: navigation, entry: navigation.getState().current }}
        >
          {pane}
        </NavigationContext.Provider>
      ) : (
        pane
      ),
    ),
  );
}

function saveButton(): HTMLButtonElement | undefined {
  return [
    ...container.querySelectorAll<HTMLButtonElement>(
      '.workspace-panel:not([hidden]) .reader-action',
    ),
  ].find((button) => /Save as Brief|Saving…/.test(button.textContent ?? ''));
}

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('matchMedia', () => ({ matches: false }));
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  vi.stubGlobal('requestAnimationFrame', (cb: FrameRequestCallback) => {
    cb(0);
    return 1;
  });
  vi.stubGlobal('cancelAnimationFrame', () => {});
  setHostsForTest({
    self: { id: 'mac-host', name: 'my-mac' },
    hosts: [{ id: 'vm-host', name: 'build-vm', state: 'connected' }],
  });
  localStorage.clear();
  clearSessionWorkspaces();
  resetPlanStoreForTest();
  resetBriefStateForTest();
  resetArtifactSharesForTest();
  vi.mocked(workflow).mockReset();
  vi.mocked(workflow).mockImplementation(() => new Promise(() => {}));
  vi.mocked(dispatchAction).mockReset();
  vi.mocked(dispatchAction).mockResolvedValue({});
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  for (const entry of openedReaderDocs.splice(0)) {
    deleteReaderDocument(entry.threadId, entry.itemId);
  }
  container.remove();
  clearSessionWorkspaces();
  resetPlanStoreForTest();
  resetBriefStateForTest();
  resetArtifactSharesForTest();
  setHostsForTest({ self: { id: '', name: '' }, hosts: [] });
  localStorage.clear();
  vi.unstubAllGlobals();
});

it('saves a reply unchanged as a brief in the same thread, deduplicates clicks, and opens it with Share ready', async () => {
  const thread = makeThread({ id: 'thread-local', host: 'mac-host' });
  const replyMarkdown = [
    '## Storage & Sync Architecture',
    '',
    'Replication lag stays bounded under 200 ms across linked computers.',
    '',
    '| Layer | Local | Remote |',
    '| --- | --- | --- |',
    '| Store | SQLite | SQLite |',
    '',
    '```html',
    '<!DOCTYPE html><html><body>fenced snippet</body></html>',
    '```',
    '',
  ].join('\n');

  let resolveCreate!: (artifact: Artifact) => void;
  const createCalls: Array<{ threadId: string; input: Record<string, unknown> }> = [];
  const planReads: string[] = [];

  vi.mocked(workflow).mockImplementation((threadId, operation, input) => {
    if (operation === 'create_brief') {
      createCalls.push({ threadId, input: input as Record<string, unknown> });
      return new Promise<Artifact>((resolve) => {
        resolveCreate = resolve;
      });
    }
    if (operation === 'plan') {
      planReads.push(String((input as { id?: string } | undefined)?.id ?? ''));
      return new Promise(() => {});
    }
    if (operation === 'set_brief_state') return Promise.resolve({});
    if (operation === 'share_providers') {
      return Promise.resolve({
        providers: [
          {
            id: 'github-gist',
            label: 'GitHub Gist',
            status: { kind: 'ready' },
            capabilities: {
              liveUpdates: true,
              audiences: [{ kind: 'anyone_with_link', label: 'Anyone with the link' }],
            },
          },
        ],
      });
    }
    if (operation === 'share_list') return Promise.resolve({ shares: [] });
    return new Promise(() => {});
  });

  await renderPane(thread);
  await openReaderDoc({
    threadId: thread.id,
    itemId: 'reply-1',
    title: readerTitle(replyMarkdown, thread.title),
    text: replyMarkdown,
    at: '2026-12-14T22:30:00Z',
    host: null,
  });

  const button = saveButton();
  expect(button).toBeDefined();
  expect(button!.disabled).toBe(false);
  expect(button!.textContent).toBe('Save as Brief');

  // Double-clicking while in flight sends only one `create_brief` call.
  await act(async () => {
    button!.click();
    button!.click();
  });
  expect(createCalls).toHaveLength(1);
  expect(createCalls[0]).toEqual({
    threadId: 'thread-local',
    input: {
      title: 'Storage & Sync Architecture',
      summary: 'Replication lag stays bounded under 200 ms across linked computers.',
      text: replyMarkdown,
    },
  });
  expect(saveButton()?.textContent).toBe('Saving…');
  expect(saveButton()?.disabled).toBe(true);

  const createdBrief: Artifact = {
    id: 'brief-saved-1',
    threadId: thread.id,
    kind: 'brief',
    title: 'Storage & Sync Architecture',
    summary: 'Replication lag stays bounded under 200 ms across linked computers.',
    text: replyMarkdown,
    revision: 1,
    at: '2026-12-14T22:31:00Z',
    unread: true,
    archived: false,
  };
  await act(async () => {
    resolveCreate(createdBrief);
    await Promise.resolve();
  });

  // The reader tab was replaced by the opened brief, rendered immediately without a redundant plan fetch.
  expect(container.querySelector('.reader-pane')).toBeNull();
  expect(container.querySelector('.brief-bar-title')?.textContent).toBe(
    'Storage & Sync Architecture',
  );
  expect(container.querySelector('.plan-pane .markdown')?.textContent).toContain(
    'Replication lag stays bounded under 200 ms',
  );
  expect(planReads).toEqual([]);

  // Existing SharePopover flow applies immediately on the opened brief.
  const shareButton = container.querySelector<HTMLButtonElement>(
    '.brief-bar button[aria-label="Share"]',
  );
  expect(shareButton).not.toBeNull();
  expect(shareButton!.disabled).toBe(false);
  await act(async () => {
    shareButton!.click();
    await Promise.resolve();
  });
  expect(document.body.querySelector('.share-popover')).not.toBeNull();
});

it('respects privacy on private threads identically to briefs today', async () => {
  const privateThread = makeThread({
    id: 'thread-private',
    title: 'Private Thread',
    host: 'mac-host',
    flags: ['private'],
  });
  const replyMarkdown = '## Confidential Notes\n\nInternal strategy details.';
  const shareOps: string[] = [];

  vi.mocked(workflow).mockImplementation((threadId, operation, input) => {
    if (operation === 'create_brief') {
      const body = input as { title: string; summary: string; text: string };
      return Promise.resolve<Artifact>({
        id: 'brief-private-1',
        threadId,
        kind: 'brief',
        title: body.title,
        summary: body.summary,
        text: body.text,
        revision: 1,
        at: '2026-12-14T22:32:00Z',
        unread: true,
        archived: false,
      });
    }
    if (operation === 'set_brief_state') return Promise.resolve({});
    if (operation.startsWith('share_')) shareOps.push(operation);
    return new Promise(() => {});
  });

  await renderPane(privateThread);
  await openReaderDoc({
    threadId: privateThread.id,
    itemId: 'reply-priv',
    title: 'Confidential Notes',
    text: replyMarkdown,
    host: null,
  });

  await act(async () => {
    saveButton()!.click();
    await Promise.resolve();
  });

  expect(workflow).toHaveBeenCalledWith('thread-private', 'create_brief', {
    title: 'Confidential Notes',
    summary: 'Internal strategy details.',
    text: replyMarkdown,
  });
  const shareButton = container.querySelector<HTMLButtonElement>(
    '.brief-bar button[aria-label="Share"]',
  );
  expect(shareButton).not.toBeNull();
  expect(shareButton!.disabled).toBe(true);
  expect(shareButton!.dataset.shareDisabled).toBe('private');
  expect(shareOps).toEqual([]);
});

it('creates the brief on the owning remote computer and thread, and opens it under remote-host Share rules', async () => {
  const remoteThread = makeThread({
    id: 'thread-remote',
    title: 'Remote Build Thread',
    host: 'vm-host',
  });
  const replyMarkdown = '## Remote Benchmark\n\nThroughput increased by 18% on build-vm.';
  const shareOps: string[] = [];

  vi.mocked(workflow).mockImplementation((threadId, operation, input) => {
    if (operation === 'create_brief') {
      const body = input as { title: string; summary: string; text: string };
      return Promise.resolve<Artifact>({
        id: 'brief-remote-1',
        threadId,
        kind: 'brief',
        title: body.title,
        summary: body.summary,
        text: body.text,
        revision: 1,
        at: '2026-12-14T22:33:00Z',
        unread: true,
        archived: false,
      });
    }
    if (operation === 'set_brief_state') return Promise.resolve({});
    if (operation.startsWith('share_')) shareOps.push(operation);
    return new Promise(() => {});
  });

  await renderPane(remoteThread);
  await openReaderDoc({
    threadId: remoteThread.id,
    itemId: 'reply-remote',
    title: 'Remote Benchmark',
    text: replyMarkdown,
    host: 'vm-host',
  });

  await act(async () => {
    saveButton()!.click();
    await Promise.resolve();
  });

  expect(workflow).toHaveBeenCalledWith('thread-remote', 'create_brief', {
    title: 'Remote Benchmark',
    summary: 'Throughput increased by 18% on build-vm.',
    text: replyMarkdown,
  });
  expect(container.querySelector('.brief-bar-title')?.textContent).toBe('Remote Benchmark');

  const shareButton = container.querySelector<HTMLButtonElement>(
    '.brief-bar button[aria-label="Share"]',
  )!;
  expect(shareButton.disabled).toBe(false);
  await act(async () => {
    shareButton.click();
    await Promise.resolve();
  });
  const popover = document.body.querySelector('.share-popover');
  expect(popover).not.toBeNull();
  expect(popover!.textContent).toContain('build-vm');
  expect(shareOps).toEqual([]);
});

it('disables Save as Brief when the owning remote computer is offline or unlinked', async () => {
  const remoteThread = makeThread({ id: 'thread-offline', host: 'vm-host' });
  setHostsForTest({
    self: { id: 'mac-host', name: 'my-mac' },
    hosts: [{ id: 'vm-host', name: 'build-vm', state: 'reconnecting' }],
  });

  await renderPane(remoteThread);
  await openReaderDoc({
    threadId: remoteThread.id,
    itemId: 'reply-offline',
    title: 'Offline Report',
    text: '## Offline Report\n\nDetails.',
    host: 'vm-host',
  });

  const button = saveButton()!;
  expect(button.disabled).toBe(true);
  expect(button.title).toContain('build-vm');
  await act(async () => {
    button.click();
  });
  expect(workflow).not.toHaveBeenCalledWith('thread-offline', 'create_brief', expect.anything());

  await act(async () => {
    setHostsForTest({
      self: { id: 'mac-host', name: 'my-mac' },
      hosts: [],
    });
  });
  expect(saveButton()!.disabled).toBe(true);
  expect(saveButton()!.title).toContain('not linked');
});

it('reports create_brief refusals to the owning thread via report(), keeps the reader tab open, and re-enables the button', async () => {
  const thread = makeThread({ id: 'thread-refused', host: 'mac-host' });
  const refusal = new Error('Peer does not support all flags on target thread');

  vi.mocked(workflow).mockImplementation((_threadId, operation) => {
    if (operation === 'create_brief') return Promise.reject(refusal);
    return new Promise(() => {});
  });

  await renderPane(thread);
  await openReaderDoc({
    threadId: thread.id,
    itemId: 'reply-refused',
    title: 'Refused Reply',
    text: '## Refused\n\nBody.',
    host: null,
  });

  await act(async () => {
    saveButton()!.click();
    await Promise.resolve();
  });

  expect(dispatchAction).toHaveBeenCalledWith({
    action: 'report_error',
    id: 'thread-refused',
    error: 'Peer does not support all flags on target thread',
  });
  expect(container.querySelector('.reader-pane')).not.toBeNull();
  expect(saveButton()?.disabled).toBe(false);
  expect(saveButton()?.textContent).toBe('Save as Brief');
});

it('prevents duplicate saves across thread switch and remount, and opens the brief when back on the thread', async () => {
  const thread = makeThread({ id: 'thread-remount', host: 'mac-host' });
  let resolveCreate!: (artifact: Artifact) => void;
  const createCalls: string[] = [];

  vi.mocked(workflow).mockImplementation((threadId, operation) => {
    if (operation === 'create_brief') {
      createCalls.push(threadId);
      return new Promise<Artifact>((resolve) => {
        resolveCreate = resolve;
      });
    }
    if (operation === 'set_brief_state') return Promise.resolve({});
    return new Promise(() => {});
  });

  await renderPane(thread);
  await openReaderDoc({
    threadId: thread.id,
    itemId: 'reply-remount',
    title: 'Long Report',
    text: '## Long Report\n\nStill saving across thread switch.',
    host: null,
  });

  await act(async () => {
    saveButton()!.click();
  });
  expect(createCalls).toHaveLength(1);

  // Simulate switching away to another thread and returning while the save is still in flight.
  await act(async () => {
    root.unmount();
  });
  root = createRoot(container);
  await renderPane(thread);

  expect(saveButton()?.disabled).toBe(true);
  expect(saveButton()?.textContent).toBe('Saving…');
  await act(async () => {
    saveButton()!.click();
  });
  expect(createCalls).toHaveLength(1);

  await act(async () => {
    resolveCreate({
      id: 'brief-remounted',
      threadId: thread.id,
      kind: 'brief',
      title: 'Long Report',
      summary: 'Still saving across thread switch.',
      text: '## Long Report\n\nStill saving across thread switch.',
      revision: 1,
      at: '2026-12-14T22:35:00Z',
      unread: true,
      archived: false,
    });
    await Promise.resolve();
  });

  expect(container.querySelector('.reader-pane')).toBeNull();
  expect(container.querySelector('.brief-bar-title')?.textContent).toBe('Long Report');
});

it('retains save completion when create_brief finishes while viewing another thread, and replaces the reader tab on return', async () => {
  const threadA = makeThread({ id: 'thread-a', title: 'Thread A', host: 'mac-host' });
  const threadB = makeThread({ id: 'thread-b', title: 'Thread B', host: 'mac-host' });
  let resolveCreate!: (artifact: Artifact) => void;

  vi.mocked(workflow).mockImplementation((_threadId, operation) => {
    if (operation === 'create_brief') {
      return new Promise<Artifact>((resolve) => {
        resolveCreate = resolve;
      });
    }
    if (operation === 'set_brief_state') return Promise.resolve({});
    return new Promise(() => {});
  });

  await renderPane(threadA, [threadA, threadB]);
  await openReaderDoc({
    threadId: threadA.id,
    itemId: 'reply-away',
    title: 'Away Report',
    text: '## Away Report\n\nFinished while on thread B.',
    host: null,
  });

  await act(async () => {
    saveButton()!.click();
  });

  // Switch away to Thread B (unmounts Thread A's RecordPane).
  await act(async () => {
    root.unmount();
  });
  root = createRoot(container);
  await renderPane(threadB, [threadA, threadB]);

  // `create_brief` completes while Thread B is shown.
  await act(async () => {
    resolveCreate({
      id: 'brief-away-1',
      threadId: threadA.id,
      kind: 'brief',
      title: 'Away Report',
      summary: 'Finished while on thread B.',
      text: '## Away Report\n\nFinished while on thread B.',
      revision: 1,
      at: '2026-12-14T22:35:30Z',
      unread: true,
      archived: false,
    });
    await Promise.resolve();
  });

  // Thread B is unaffected.
  expect(container.querySelector('.brief-bar')).toBeNull();

  // Switching back to Thread A replaces the stale reader tab with the saved brief immediately.
  await act(async () => {
    root.unmount();
  });
  root = createRoot(container);
  await renderPane(threadA, [threadA, threadB]);

  expect(container.querySelector('.reader-pane')).toBeNull();
  expect(container.querySelector('.brief-bar-title')?.textContent).toBe('Away Report');
});

it('preserves the active sidebar destination and navigation stack when a save completes in the background', async () => {
  const thread = makeThread({ id: 'thread-nav', title: 'Nav Thread', host: 'mac-host' });
  const nav = createNavigation({ thread: thread.id }, sessionStorage);
  let resolveCreate!: (artifact: Artifact) => void;

  vi.mocked(workflow).mockImplementation((_threadId, operation) => {
    if (operation === 'create_brief') {
      return new Promise<Artifact>((resolve) => {
        resolveCreate = resolve;
      });
    }
    if (operation === 'set_brief_state') return Promise.resolve({});
    return new Promise(() => {});
  });

  await renderPane(thread, [thread], nav);
  await openReaderDoc({
    threadId: thread.id,
    itemId: 'reply-nav',
    title: 'Nav Report',
    text: '## Nav Report\n\nSaved while navigating to History.',
    host: null,
  });

  await act(async () => {
    saveButton()!.click();
  });

  // User navigates to the History sidebar destination while the save is still in flight.
  await act(async () => {
    nav.navigate({ thread: thread.id, destination: 'history' });
  });
  await renderPane(thread, [thread], nav);
  expect(nav.getState().current.location.destination).toBe('history');
  const backCountBefore = nav.getState().back.length;

  await act(async () => {
    resolveCreate({
      id: 'brief-nav-1',
      threadId: thread.id,
      kind: 'brief',
      title: 'Nav Report',
      summary: 'Saved while navigating to History.',
      text: '## Nav Report\n\nSaved while navigating to History.',
      revision: 1,
      at: '2026-12-14T22:35:45Z',
      unread: true,
      archived: false,
    });
    await Promise.resolve();
  });

  // User stays on History with navigation history intact, while the thread's reader tab became the brief.
  expect(nav.getState().current.location.destination).toBe('history');
  expect(nav.getState().back).toHaveLength(backCountBefore);
  expect(
    [...container.querySelectorAll('[role="tab"]')].some((el) =>
      el.textContent?.includes('Nav Report'),
    ),
  ).toBe(true);
  expect(container.querySelector('.reader-pane')).toBeNull();

  // Navigating Back from History restores the saved brief rather than a stale reader tab.
  await act(async () => {
    nav.go('back');
  });
  await renderPane(thread, [thread], nav);
  expect(nav.getState().current.location.destination).toBeUndefined();
  expect(nav.getState().current.location.document?.kind).toBe('plan');
  expect(container.querySelector('.reader-pane')).toBeNull();
  expect(container.querySelector('.brief-bar-title')?.textContent).toBe('Nav Report');
});

it('replaces the reader tab silently without triggering navigation when the workspace pane is hidden', async () => {
  const thread = makeThread({ id: 'thread-hidden', title: 'Hidden Thread', host: 'mac-host' });
  const nav = createNavigation({ thread: thread.id }, sessionStorage);
  let resolveCreate!: (artifact: Artifact) => void;

  vi.mocked(workflow).mockImplementation((_threadId, operation) => {
    if (operation === 'create_brief') {
      return new Promise<Artifact>((resolve) => {
        resolveCreate = resolve;
      });
    }
    if (operation === 'set_brief_state') return Promise.resolve({});
    return new Promise(() => {});
  });

  await renderPane(thread, [thread], nav, true);
  await openReaderDoc({
    threadId: thread.id,
    itemId: 'reply-hidden',
    title: 'Dismissed Pane Report',
    text: '## Dismissed Pane Report\n\nSaved while workspace pane is hidden.',
    host: null,
  });

  await act(async () => {
    saveButton()!.click();
  });

  // User dismisses the workspace sheet / hides the sidebar before `create_brief` completes.
  await renderPane(thread, [thread], nav, false);
  const onNav = vi.fn();
  const stop = nav.subscribe(onNav);

  await act(async () => {
    resolveCreate({
      id: 'brief-hidden-1',
      threadId: thread.id,
      kind: 'brief',
      title: 'Dismissed Pane Report',
      summary: 'Saved while workspace pane is hidden.',
      text: '## Dismissed Pane Report\n\nSaved while workspace pane is hidden.',
      revision: 1,
      at: '2026-12-14T23:46:00Z',
      unread: true,
      archived: false,
    });
    await Promise.resolve();
  });
  stop();

  // Must not trigger navigation (which would reopen the dismissed workspace pane), while still replacing the tab.
  expect(onNav).not.toHaveBeenCalled();
  expect(container.querySelector('.reader-pane')).toBeNull();
  expect(
    [...container.querySelectorAll('[role="tab"]')].some((el) =>
      el.textContent?.includes('Dismissed Pane Report'),
    ),
  ).toBe(true);
});

it('replaces the reader tab without stealing focus when the user switched to another tab mid-save', async () => {
  const thread = makeThread({ id: 'thread-bg-tab', host: 'mac-host' });
  let resolveCreate!: (artifact: Artifact) => void;

  vi.mocked(workflow).mockImplementation((_threadId, operation) => {
    if (operation === 'create_brief') {
      return new Promise<Artifact>((resolve) => {
        resolveCreate = resolve;
      });
    }
    if (operation === 'set_brief_state') return Promise.resolve({});
    return new Promise(() => {});
  });

  await renderPane(thread);
  await openReaderDoc({
    threadId: thread.id,
    itemId: 'reply-bg',
    title: 'Background Brief',
    text: '## Background Brief\n\nBody.',
    host: null,
  });

  await act(async () => {
    saveButton()!.click();
  });
  // User switches to the Work tab before `create_brief` settles.
  await act(async () => {
    window.dispatchEvent(new CustomEvent(OPEN_WORKSPACE_VIEW, { detail: 'work' }));
  });
  expect(container.querySelector('[role="tab"][aria-selected="true"]')?.textContent).toContain(
    'Work',
  );

  await act(async () => {
    resolveCreate({
      id: 'brief-bg-1',
      threadId: thread.id,
      kind: 'brief',
      title: 'Background Brief',
      summary: 'Body.',
      text: '## Background Brief\n\nBody.',
      revision: 1,
      at: '2026-12-14T22:36:00Z',
      unread: true,
      archived: false,
    });
    await Promise.resolve();
  });

  // Work stays active while the background reader tab became the brief tab.
  expect(container.querySelector('[role="tab"][aria-selected="true"]')?.textContent).toContain(
    'Work',
  );
  expect(
    [...container.querySelectorAll('[role="tab"]')].some((el) =>
      el.textContent?.includes('Background Brief'),
    ),
  ).toBe(true);
  expect(container.querySelector('.reader-pane')).toBeNull();
});

it('omits Save as Brief for provisional or deleted threads and disables it for blank or raw-HTML replies', async () => {
  const provisional = makeThread({ id: 'thread-prov', provisional: {} });
  await renderPane(provisional);
  await openReaderDoc({
    threadId: provisional.id,
    itemId: 'reply-prov',
    title: 'Draft',
    text: '## Draft\n\nBody.',
    host: null,
  });
  expect(saveButton()).toBeUndefined();

  const deleted = makeThread({ id: 'thread-del', deleted: true });
  await renderPane(deleted);
  await openReaderDoc({
    threadId: deleted.id,
    itemId: 'reply-del',
    title: 'Deleted',
    text: '## Deleted\n\nBody.',
    host: null,
  });
  expect(saveButton()).toBeUndefined();

  const owner = makeThread({ id: 'thread-guards' });
  await renderPane(owner);
  await openReaderDoc({
    threadId: owner.id,
    itemId: 'reply-blank',
    title: 'Empty',
    text: '   \n\t  ',
    host: null,
  });
  expect(saveButton()?.disabled).toBe(true);
  await act(async () => {
    saveButton()!.click();
  });

  await openReaderDoc({
    threadId: owner.id,
    itemId: 'reply-raw-html',
    title: 'Raw HTML',
    text: '<!DOCTYPE html><html><body><h1>Unfenced</h1></body></html>',
    host: null,
  });
  expect(
    container.querySelector('.workspace-panel:not([hidden]) .reader-header-title')?.textContent,
  ).toBe('Raw HTML');
  expect(saveButton()?.disabled).toBe(true);
  await act(async () => {
    saveButton()!.click();
  });
  expect(workflow).not.toHaveBeenCalledWith('thread-guards', 'create_brief', expect.anything());
});
