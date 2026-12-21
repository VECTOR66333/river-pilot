// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ChatTextDirection } from '../src/chatTypography';
import { MentionTextarea } from '../src/MentionTextarea';
import { AfterTurnRow } from '../src/AfterTurnRow';
import { UserMessage } from '../src/ThreadChat';
import { NewThreadBar } from '../src/NewThreadBar';
import type { Item } from '../src/types';

vi.mock('../src/compose', () => ({ launchCommitted: () => Promise.resolve() }));
vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn(async () => null) }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => () => {}) }));
vi.mock('../src/api', () => ({
  act: vi.fn(async () => ({})),
  workflow: vi.fn(async () => ({})),
}));

let container: HTMLDivElement;
let root: Root;
const fail = vi.fn();
const mixed =
  'سلام، لطفاً https://example.com/path?a=1 را ببین.\n\n```text\nconst answer = 42;\n```';
const item: Item = {
  id: 'mixed',
  threadId: 'thread',
  kind: 'user',
  state: 'complete',
  text: mixed,
};

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  const stored = new Map<string, string>();
  vi.stubGlobal('localStorage', {
    getItem: (key: string) => stored.get(key) ?? null,
    setItem: (key: string, value: string) => stored.set(key, value),
    removeItem: (key: string) => stored.delete(key),
  });
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  vi.clearAllMocks();
  vi.unstubAllGlobals();
});

it.each(['ltr', 'rtl'] as const)(
  'renders %s messages and editing with isolated code',
  async (direction) => {
    await act(async () =>
      root.render(
        <ChatTextDirection value={direction}>
          <UserMessage item={item} fail={fail} />
          <MentionTextarea aria-label="Message" value={mixed} onChange={() => {}} />
        </ChatTextDirection>,
      ),
    );
    expect(container.querySelector('.message.user')?.getAttribute('dir')).toBe(direction);
    expect(container.querySelector('.mention-input')?.getAttribute('dir')).toBe(direction);
    const pre = container.querySelector<HTMLElement>('pre')!;
    const codeBlock = pre.parentElement!;
    expect(codeBlock.getAttribute('dir')).toBe('ltr');
    expect(pre.querySelector('code')?.getAttribute('dir')).toBe('ltr');
    expect(pre.textContent).toContain('const answer = 42;');
    expect(container.textContent).toContain('https://example.com/path?a=1');
  },
);

it('switches existing prose live without reversing application chrome', async () => {
  await act(async () =>
    root.render(
      <ChatTextDirection value="ltr">
        <UserMessage item={item} fail={fail} />
        <MentionTextarea aria-label="Message" value={mixed} onChange={() => {}} />
      </ChatTextDirection>,
    ),
  );
  expect(document.documentElement.dir).toBe('');
  await act(async () =>
    root.render(
      <ChatTextDirection value="rtl">
        <UserMessage item={item} fail={fail} />
        <MentionTextarea aria-label="Message" value={mixed} onChange={() => {}} />
      </ChatTextDirection>,
    ),
  );
  expect(container.querySelector('.message.user')?.getAttribute('dir')).toBe('rtl');
  expect(container.querySelector('.mention-input')?.getAttribute('dir')).toBe('rtl');
  expect(container.querySelector('code')?.getAttribute('dir')).toBe('ltr');
  expect(container.querySelector('a')?.getAttribute('dir')).toBe('ltr');
  expect(document.documentElement.dir).toBe('');
});

it('uses the configured direction for queued messages and a new thread', async () => {
  await act(async () =>
    root.render(
      <>
        <ChatTextDirection value="rtl">
          <AfterTurnRow
            thread={{ id: 'thread' }}
            message={{ item, state: 'waiting', delivery: 'queue' }}
            held={{
              id: 'queued',
              threadId: 'thread',
              prompt: mixed,
              skills: [],
              attachments: [],
              state: 'editing',
            }}
            fail={fail}
          />
        </ChatTextDirection>
        <NewThreadBar direction="rtl" start={async () => true} fail={fail} />
      </>,
    ),
  );
  const editor = container.querySelector<HTMLTextAreaElement>(
    'textarea[aria-label="Message sent after this turn"]',
  );
  expect(editor?.closest('li')?.getAttribute('dir')).toBe('rtl');
  expect(container.querySelector('.new-thread-bar textarea')?.getAttribute('dir')).toBe('rtl');
  expect(container.querySelector('.new-thread-bar')?.hasAttribute('dir')).toBe(false);
});
