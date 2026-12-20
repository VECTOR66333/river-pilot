// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ThreadChat } from '../src/ThreadChat';
import { createTranscriptCache, type TranscriptPage } from '../src/transcripts';
import { defaultConfig, type Thread } from '../src/types';

vi.mock('../src/compose', () => ({
  useLaunchCommitted: () => true,
  launchCommitted: () => Promise.resolve(),
}));
vi.mock('../src/Markdown', () => ({
  Markdown: ({ text }: { text: string }) => <p>{text}</p>,
}));
vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn(async () => null) }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => () => {}) }));
vi.mock('../src/ThreadHeader', () => ({ ThreadHeader: () => null }));
vi.mock('../src/SessionRestore', () => ({ ResumeThread: () => null }));
vi.mock('../src/api', () => ({
  act: vi.fn(async () => ({})),
  workflow: vi.fn(async () => null),
  backend: vi.fn(async () => ({ docs: [], skills: [], invalidSkills: [] })),
}));

let container: HTMLDivElement;
let root: Root;
const fail = vi.fn();

beforeEach(() => {
  vi.useFakeTimers();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const storage = new Map<string, string>();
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
  vi.stubGlobal('CSS', { escape: (value: string) => value });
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
  vi.useRealTimers();
  vi.clearAllMocks();
  vi.unstubAllGlobals();
});

const baseFork: Thread = {
  id: 'fork-1',
  title: 'sampling (fork)',
  cwd: '/tmp',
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
  forkedFrom: { threadId: 'source-1', eventSeq: 1000 },
  setup: { state: 'preparing', detail: 'Copying history' },
};

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((yes, no) => {
    resolve = yes;
    reject = no;
  });
  return { promise, resolve, reject };
}

it('shows copying status instead of a dead Retry timeout while fork history copies, then loads latest messages once ready', async () => {
  const latestPage = deferred<TranscriptPage>();
  const fetchPage = vi.fn<(threadId: string, before?: number) => Promise<TranscriptPage>>(
    () => latestPage.promise,
  );
  const transcripts = createTranscriptCache(fetchPage);

  const renderWith = async (thread: Thread) => {
    await act(async () => {
      root.render(
        <ThreadChat
          thread={thread}
          transcripts={transcripts}
          controlItems={[]}
          queued={[]}
          detailsError=""
          save={vi.fn(async () => thread)}
          fail={fail}
          fork={vi.fn(async () => {})}
          config={defaultConfig}
          openPalette={vi.fn()}
        />,
      );
    });
  };

  await renderWith(baseFork);
  expect(fetchPage).not.toHaveBeenCalled();

  // Even after 15 s of copying history, ThreadChat must not trip the 10 s
  // "Still waiting on the messages · Retry" fallback.
  await act(async () => {
    vi.advanceTimersByTime(15_000);
  });
  expect(container.textContent).toContain('Copying history…');
  expect(container.textContent).not.toContain('Still waiting on the messages');
  expect(fetchPage).not.toHaveBeenCalled();

  // Once copying finishes, ThreadChat immediately fetches the latest page and
  // starts the 10 s message-wait timer fresh instead of showing Retry at 0 ms.
  await renderWith({ ...baseFork, setup: undefined });
  expect(fetchPage).toHaveBeenCalledTimes(1);
  expect(fetchPage).toHaveBeenCalledWith('fork-1', undefined);
  expect(container.textContent).not.toContain('Still waiting on the messages');

  await act(async () => {
    vi.advanceTimersByTime(500);
  });
  expect(container.textContent).toContain('Loading messages…');
  expect(container.textContent).not.toContain('Still waiting on the messages');

  await act(async () => {
    latestPage.resolve({
      threadId: 'fork-1',
      items: [
        {
          id: 'latest-reply',
          threadId: 'fork-1',
          kind: 'assistant',
          state: 'complete',
          text: 'Latest forked reply',
          seq: 1000,
        },
      ],
      before: 900,
    });
    await latestPage.promise;
  });
  expect(container.textContent).toContain('Latest forked reply');
  expect(container.textContent).not.toContain('Copying history…');
  expect(container.textContent).not.toContain('Loading messages…');
});
