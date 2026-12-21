// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ChatTextDirection } from '../src/chatTypography';
import { attachmentLink } from '../src/attachmentReferences';
import { mentionToken } from '../src/threadMentions';
import { MentionTextarea } from '../src/MentionTextarea';
import { AfterTurnRow } from '../src/AfterTurnRow';
import { FileHost, Files } from '../src/hooks';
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
const style = document.createElement('style');
const fail = vi.fn();
const stylesheet = readFileSync(resolve(process.cwd(), 'src/style.css'), 'utf8');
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
  style.textContent = stylesheet;
  document.head.append(style);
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
  style.remove();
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
    const user = container.querySelector<HTMLElement>('.message.user')!;
    expect(user.getAttribute('dir')).toBe(direction);
    expect(getComputedStyle(user).alignItems).toBe(direction === 'rtl' ? 'flex-start' : 'flex-end');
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
  expect(getComputedStyle(container.querySelector<HTMLElement>('.message.user')!).alignItems).toBe(
    'flex-start',
  );
  expect(container.querySelector('.mention-input')?.getAttribute('dir')).toBe('rtl');
  expect(container.querySelector('code')?.getAttribute('dir')).toBe('ltr');
  expect(container.querySelector('a')?.getAttribute('dir')).toBe('ltr');
  expect(document.documentElement.dir).toBe('');
});

it('keeps real composer thread and attachment chips LTR inside RTL text', async () => {
  const file = attachmentLink('draft.rs', `/state/attachments/${'a'.repeat(64)}.rs`);
  const value = `بررسی ${mentionToken({ id: 'chief-of-staff', title: 'Chief of Staff' })} و ${file}`;
  await act(async () =>
    root.render(
      <ChatTextDirection value="rtl">
        <MentionTextarea aria-label="Message" value={value} onChange={() => {}} />
      </ChatTextDirection>,
    ),
  );
  const chips = container.querySelectorAll<HTMLElement>('.mention-overlay .composer-mention');
  expect(chips).toHaveLength(2);
  expect(container.querySelector('.composer-attachment')?.textContent?.trim()).toBe('draft.rs');
  for (const chip of chips) {
    expect(getComputedStyle(chip).direction).toBe('ltr');
    expect(getComputedStyle(chip).getPropertyValue('unicode-bidi')).toBe('isolate');
  }
});

it('keeps file, PR, and attachment labels LTR in RTL messages', async () => {
  const text =
    'بررسی [src/main.rs](src/main.rs#L1) و [PR #123](https://github.com/riverai-org/river-pilot/pull/123)';
  const attachment = {
    path: `/state/attachments/${'b'.repeat(64)}.rs`,
    name: 'draft.rs',
    mediaType: 'text/rust',
  };
  await act(async () =>
    root.render(
      <ChatTextDirection value="rtl">
        <Files.Provider
          value={{ local: true, readImage: async () => ({ url: 'data:image/png,' }) }}
        >
          <FileHost value="remote">
            <UserMessage item={{ ...item, text, attachments: [attachment] }} fail={fail} />
          </FileHost>
        </Files.Provider>
      </ChatTextDirection>,
    ),
  );
  const links = [...container.querySelectorAll<HTMLAnchorElement>('.markdown a')].filter((link) =>
    ['src/main.rs', 'PR #123'].includes(link.textContent ?? ''),
  );
  expect(links).toHaveLength(2);
  for (const link of links) {
    expect(getComputedStyle(link).direction, link.outerHTML).toBe('ltr');
    expect(getComputedStyle(link).getPropertyValue('unicode-bidi')).toBe('isolate');
  }
  const attachments = container.querySelector<HTMLElement>('.message-attachments')!;
  expect(attachments.textContent).toContain('draft.rs');
  expect(getComputedStyle(attachments).direction).toBe('ltr');
  expect(getComputedStyle(attachments).getPropertyValue('unicode-bidi')).toBe('isolate');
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
  )!;
  const row = editor.closest('li')!;
  expect(row.getAttribute('dir')).toBeNull();
  expect(getComputedStyle(editor).direction).toBe('rtl');
  expect(row.querySelector('.after-turn-text')).toBeNull();
  expect(container.querySelector('.new-thread-bar textarea')?.getAttribute('dir')).toBe('rtl');
  expect(container.querySelector('.new-thread-bar')?.hasAttribute('dir')).toBe(false);

  await act(async () => {
    [...row.querySelectorAll('button')].find((button) => button.textContent === 'Cancel')?.click();
  });
  const pending = row.querySelector<HTMLElement>('.after-turn-text')!;
  expect(pending.getAttribute('dir')).toBe('rtl');
  expect(getComputedStyle(pending).direction).toBe('rtl');
  const chrome = [row.querySelector('.after-turn-label'), ...row.querySelectorAll('button')];
  for (const element of chrome) expect(getComputedStyle(element!).direction).toBe('ltr');
});
