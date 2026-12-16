// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { workflow } from '../src/api';
import { DaemonCapabilities } from '../src/hooks';
import { clearThreadPrsForTest, type ThreadPrsReply } from '../src/mentionedPrs';
import { openLink } from '../src/openLink';
import { PrDescription, stripHtmlComments } from '../src/PrDescription';
import { ThreadPrsPane } from '../src/ThreadPrsPane';
import type { Thread } from '../src/types';

vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn(async () => ({})) }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => vi.fn()) }));
vi.mock('@tauri-apps/plugin-opener', () => ({ revealItemInDir: vi.fn(async () => {}) }));
vi.mock('../src/api', () => ({
  workflow: vi.fn(),
  act: vi.fn(async () => ({})),
  isLinkError: () => false,
}));
vi.mock('../src/openLink', () => ({
  openLink: vi.fn(async () => {}),
}));
vi.mock('../src/clipboard', () => ({
  copyText: vi.fn(async () => {}),
}));

const mockedWorkflow = vi.mocked(workflow);
const mockedOpenLink = vi.mocked(openLink);

const baseThread: Thread = {
  id: 't-desc',
  title: 'PR description thread',
  cwd: '/repo',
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
  rev: 1,
};

let container: HTMLDivElement;
let root: Root;
let resizeCallbacks: Set<ResizeObserverCallback>;

function triggerResize() {
  for (const cb of resizeCallbacks) cb([], {} as ResizeObserver);
}

function setHeights(
  el: Element,
  { clientHeight, scrollHeight }: { clientHeight: number; scrollHeight: number },
) {
  Object.defineProperty(el, 'clientHeight', { configurable: true, value: clientHeight });
  Object.defineProperty(el, 'scrollHeight', { configurable: true, value: scrollHeight });
}

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  resizeCallbacks = new Set();
  vi.stubGlobal(
    'ResizeObserver',
    class {
      private cb: ResizeObserverCallback;
      constructor(cb: ResizeObserverCallback) {
        this.cb = cb;
      }
      observe() {
        resizeCallbacks.add(this.cb);
      }
      unobserve() {}
      disconnect() {
        resizeCallbacks.delete(this.cb);
      }
    },
  );
  if (typeof CSS === 'undefined' || !CSS.escape) {
    vi.stubGlobal('CSS', { escape: (v: string) => v.replace(/["\\]/g, '\\$&') });
  }
  localStorage.clear();
  clearThreadPrsForTest();
  mockedWorkflow.mockReset();
  mockedOpenLink.mockReset();
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
});

describe('stripHtmlComments', () => {
  it('strips single-line, multi-line, inline, and short HTML comments outside code', () => {
    expect(stripHtmlComments('<!-- review-bot: abc -->\nReal description.')).toBe(
      'Real description.',
    );
    expect(
      stripHtmlComments('<!--\nPR template hint\nfill this in\n-->\n\n## Summary\n\nDetails.'),
    ).toBe('## Summary\n\nDetails.');
    expect(stripHtmlComments('Fixes <!-- hidden -->the bug.')).toBe('Fixes the bug.');
    expect(stripHtmlComments('<!-->First line<!--->')).toBe('First line');
    expect(stripHtmlComments('<!-- bot -->   Starts with text')).toBe('Starts with text');
    expect(stripHtmlComments('<!-- bot -->\r\nWindows line endings')).toBe('Windows line endings');
  });

  it('returns empty string for whitespace-only or comment-only bodies', () => {
    expect(stripHtmlComments('')).toBe('');
    expect(stripHtmlComments('   \n\t\r\n  ')).toBe('');
    expect(stripHtmlComments('<!-- only a bot marker -->\n<!-- and another -->')).toBe('');
  });

  it('preserves HTML comments inside fenced, indented, and list-nested code, inline code, link destinations, and escapes', () => {
    const fenced = 'Example:\n```html\n<!-- keep inside fence -->\n<div>hi</div>\n```';
    expect(stripHtmlComments(fenced)).toBe(fenced);

    const tildeFence = '~~~html\n<!-- keep tilde -->\n~~~';
    expect(stripHtmlComments(tildeFence)).toBe(tildeFence);

    const nested = '````markdown\n```html\n<!-- keep nested -->\n```\n````';
    expect(stripHtmlComments(nested)).toBe(nested);

    const indented = '    <!-- keep indented -->\n    const x = 1;';
    expect(stripHtmlComments(indented)).toBe(indented);

    const listNestedFence =
      '- item\n\n  ```html\n  <!-- keep list fence -->\n\n  <div>ok</div>\n  ```';
    expect(stripHtmlComments(listNestedFence)).toBe(listNestedFence);

    const linkDestination = '[link](https://example.com/a<!--marker-->b)';
    expect(stripHtmlComments(linkDestination)).toBe(linkDestination);

    const refLinkDestination = '[link][r]\n\n[r]: https://example.com/a<!--marker-->b';
    expect(stripHtmlComments(refLinkDestination)).toBe(refLinkDestination);

    const inlineCode = 'Use `<!-- marker -->` or ``a `<!-- two -->` b`` in prose.';
    expect(stripHtmlComments(inlineCode)).toBe(inlineCode);

    const escaped = 'Literal \\<!-- not a comment --> here.';
    expect(stripHtmlComments(escaped)).toBe(escaped);

    const unclosed = 'Unclosed <!-- stays intact.';
    expect(stripHtmlComments(unclosed)).toBe(unclosed);

    const unclosedBlock = '<!-- unclosed block\nstill here';
    expect(stripHtmlComments(unclosedBlock)).toBe(unclosedBlock);

    // Comment delimiters inside HTML attributes, CDATA, processing instructions, and raw-text
    // elements are literal content rather than HTML comment nodes and must stay intact.
    const quotedAttr = '<div title="<!-- literal -->">Text</div>';
    expect(stripHtmlComments(quotedAttr)).toBe(quotedAttr);

    const htmlHref = "<a href='https://example.com/a<!--marker-->b'>link</a>";
    expect(stripHtmlComments(htmlHref)).toBe(htmlHref);

    const cdata = '<![CDATA[<!-- literal -->]]>';
    expect(stripHtmlComments(cdata)).toBe(cdata);

    const pi = '<?xml <!-- literal --> ?>';
    expect(stripHtmlComments(pi)).toBe(pi);

    const rawText = '<style>/* <!-- literal --> */</style>';
    expect(stripHtmlComments(rawText)).toBe(rawText);

    // Inline raw-text elements span multiple Markdown `html` nodes; preserve their literal content
    // while still stripping comments outside them.
    const inlineTextarea = 'Example <textarea><!-- literal --></textarea> text.';
    expect(stripHtmlComments(inlineTextarea)).toBe(inlineTextarea);
    expect(
      stripHtmlComments('Example <style>/* <!-- literal --> */</style> <!-- drop -->text.'),
    ).toBe('Example <style>/* <!-- literal --> */</style> text.');

    // Unterminated block and inline raw-text elements preserve their remaining literal content.
    const unterminatedStyle = '<style>/* <!-- literal --> */';
    expect(stripHtmlComments(unterminatedStyle)).toBe(unterminatedStyle);
    const unterminatedTextarea = 'Example <textarea><!-- literal -->';
    expect(stripHtmlComments(unterminatedTextarea)).toBe(unterminatedTextarea);

    // Length-changing Unicode characters (U+0130 `İ` -> 2 code units under `.toLowerCase()`)
    // must not shift offsets when matching closing raw-text tags.
    expect(stripHtmlComments('<div><style>İ</style><!-- drop -->Text</div>')).toBe(
      '<div><style>İ</style>Text</div>',
    );

    // Real HTML comments alongside quoted attributes are still removed.
    expect(stripHtmlComments('<div title="<!-- keep -->"><!-- drop -->Text</div>')).toBe(
      '<div title="<!-- keep -->">Text</div>',
    );
  });
});

describe('PrDescription', () => {
  it('hides the section completely when body is absent (older daemon)', async () => {
    await act(async () => {
      root.render(<PrDescription body={undefined} />);
    });
    expect(container.querySelector('.thread-prs-desc')).toBeNull();
    expect(container.textContent).toBe('');

    await act(async () => {
      root.render(<PrDescription body={null as unknown as string | undefined} />);
    });
    expect(container.querySelector('.thread-prs-desc')).toBeNull();
  });

  it('shows "No description" with no toggle when body is empty or only HTML comments', async () => {
    for (const body of ['', '   \n  ', '<!-- bot-marker -->\n<!-- template -->']) {
      await act(async () => {
        root.render(<PrDescription body={body} />);
      });
      const section = container.querySelector('.thread-prs-desc');
      expect(section).not.toBeNull();
      expect(section?.getAttribute('aria-label')).toBe('Description');
      expect(section?.textContent).toBe('No description');
      expect(container.querySelector('.thread-prs-desc-toggle')).toBeNull();
    }
  });

  it('renders short Markdown body without a toggle when content fits in 2 lines', async () => {
    await act(async () => {
      root.render(<PrDescription body="Fixes **race** in `poller.rs`." />);
    });
    const bodyEl = container.querySelector('.thread-prs-desc-body')!;
    setHeights(bodyEl, { clientHeight: 20, scrollHeight: 20 });
    await act(async () => {
      triggerResize();
    });

    expect(bodyEl.querySelector('strong')?.textContent).toBe('race');
    expect(bodyEl.querySelector('code')?.textContent).toBe('poller.rs');
    expect(bodyEl.classList.contains('is-overflowing')).toBe(false);
    expect(container.querySelector('.thread-prs-desc-toggle')).toBeNull();
  });

  it('collapses long Markdown body to 2 lines with toggle, aria-expanded, click-to-expand, and Show less', async () => {
    const longBody = [
      '<!-- review-bot: review-marker -->',
      'First line of the real PR description with **Markdown**.',
      '',
      'Second paragraph with lots of additional implementation details.',
      '',
      '- Bullet one',
      '- Bullet two',
    ].join('\n');

    await act(async () => {
      root.render(<PrDescription body={longBody} />);
    });

    const bodyEl = container.querySelector('.thread-prs-desc-body')!;
    expect(bodyEl.textContent).not.toContain('review-bot');
    expect(bodyEl.textContent).toContain('First line of the real PR description');

    // Simulate 2-line overflow (clientHeight ~35px, scrollHeight 140px).
    setHeights(bodyEl, { clientHeight: 35, scrollHeight: 140 });
    await act(async () => {
      triggerResize();
    });

    const toggle = container.querySelector<HTMLButtonElement>('.thread-prs-desc-toggle')!;
    expect(toggle).not.toBeNull();
    expect(toggle.type).toBe('button');
    expect(toggle.tabIndex).toBe(0);
    toggle.focus();
    expect(document.activeElement).toBe(toggle);
    expect(toggle.textContent).toBe('Show full description');
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(toggle.getAttribute('aria-controls')).toBe(bodyEl.id);
    expect(bodyEl.classList.contains('collapsed')).toBe(true);
    expect(bodyEl.classList.contains('is-overflowing')).toBe(true);

    // Click toggle -> expands (aria-expanded="true", Show less).
    await act(async () => {
      toggle.click();
    });
    expect(toggle.textContent).toBe('Show less');
    expect(toggle.getAttribute('aria-expanded')).toBe('true');
    expect(bodyEl.classList.contains('collapsed')).toBe(false);

    // Click toggle again -> collapses back (aria-expanded="false", Show full description).
    await act(async () => {
      toggle.click();
    });
    expect(toggle.textContent).toBe('Show full description');
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(bodyEl.classList.contains('collapsed')).toBe(true);

    // Clicking non-link collapsed prose expands too.
    const paragraph = bodyEl.querySelector('p')!;
    await act(async () => {
      paragraph.click();
    });
    expect(toggle.getAttribute('aria-expanded')).toBe('true');
    expect(bodyEl.classList.contains('collapsed')).toBe(false);
  });

  it('sanitizes raw HTML and unsafe URLs identically to chat and opens valid links via openLink', async () => {
    const body = [
      '<script>window.__xss = true</script>',
      '[Bad](javascript:alert%281%29)',
      '[Docs](https://docs.example.com/pr-guide)',
    ].join('\n\n');

    await act(async () => {
      root.render(<PrDescription body={body} threadId={baseThread.id} />);
    });

    const bodyEl = container.querySelector('.thread-prs-desc-body')!;
    setHeights(bodyEl, { clientHeight: 35, scrollHeight: 140 });
    await act(async () => {
      triggerResize();
    });

    // No executable script element or javascript: link.
    expect(bodyEl.querySelector('script')).toBeNull();
    expect(bodyEl.querySelector('a[href^="javascript:"]')).toBeNull();

    // Clicking a valid link (mousedown -> focus -> click, as a browser dispatches) inside the
    // collapsed preview opens via openLink without expanding.
    const link = bodyEl.querySelector<HTMLAnchorElement>(
      'a[href="https://docs.example.com/pr-guide"]',
    )!;
    expect(link).not.toBeNull();
    await act(async () => {
      link.dispatchEvent(new MouseEvent('mousedown', { bubbles: true }));
      link.focus();
      link.click();
    });
    expect(mockedOpenLink).toHaveBeenCalledWith(
      'https://docs.example.com/pr-guide',
      expect.any(Object),
    );
    expect(bodyEl.classList.contains('collapsed')).toBe(true);
  });

  it('expands collapsed description when keyboard focus enters a below-cutoff link', async () => {
    const body = [
      'First line of summary.',
      '',
      'Second paragraph pushing the link below the two-line clamp.',
      '',
      'Read [follow-up docs](https://docs.example.com/deep-link) for details.',
    ].join('\n');

    await act(async () => {
      root.render(<PrDescription body={body} threadId={baseThread.id} />);
    });

    const bodyEl = container.querySelector('.thread-prs-desc-body')!;
    setHeights(bodyEl, { clientHeight: 35, scrollHeight: 160 });
    await act(async () => {
      triggerResize();
    });

    const toggle = container.querySelector<HTMLButtonElement>('.thread-prs-desc-toggle')!;
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(bodyEl.classList.contains('collapsed')).toBe(true);

    // Keyboard Tab focuses the below-cutoff link without a preceding mousedown -> expands before activation.
    const deepLink = bodyEl.querySelector<HTMLAnchorElement>(
      'a[href="https://docs.example.com/deep-link"]',
    )!;
    expect(deepLink).not.toBeNull();
    await act(async () => {
      deepLink.focus();
    });
    expect(document.activeElement).toBe(deepLink);
    expect(bodyEl.classList.contains('collapsed')).toBe(false);
    expect(toggle.getAttribute('aria-expanded')).toBe('true');
    expect(toggle.textContent).toBe('Show less');
  });
});

describe('ThreadPrsPane description integration', () => {
  it('places Description under title, hides it on older-daemon PRs, handles empty body, and resets expansion across PR selection', async () => {
    const now = new Date().toISOString();
    const reply: ThreadPrsReply = {
      repoUrl: 'https://github.com/acme/app',
      owned: [
        {
          url: 'https://github.com/acme/app/pull/10',
          owner: 'acme',
          repo: 'app',
          number: 10,
          owned: true,
          mentionCount: 0,
          mentions: [],
          pr: {
            id: 'https://github.com/acme/app/pull/10',
            threadId: baseThread.id,
            url: 'https://github.com/acme/app/pull/10',
            number: 10,
            title: 'Long description PR',
            body: '<!-- marker -->\nLine 1\n\nLine 2\n\nLine 3\n\nLine 4',
            state: 'OPEN',
            isDraft: false,
            headRefName: 'feat/long',
            headRefOid: '1111111',
            baseRefName: 'main',
            checks: 'passed',
            reviewDecision: 'APPROVED',
            mergeable: 'MERGEABLE',
            mergedAt: null,
            lastCheckedAt: now,
            error: null,
          },
          cachedAt: now,
          needsRefresh: false,
        },
        {
          url: 'https://github.com/acme/app/pull/11',
          owner: 'acme',
          repo: 'app',
          number: 11,
          owned: true,
          mentionCount: 0,
          mentions: [],
          pr: {
            id: 'https://github.com/acme/app/pull/11',
            threadId: baseThread.id,
            url: 'https://github.com/acme/app/pull/11',
            number: 11,
            title: 'Empty description PR',
            body: '',
            state: 'OPEN',
            isDraft: false,
            headRefName: 'feat/empty',
            headRefOid: '2222222',
            baseRefName: 'main',
            checks: 'passed',
            reviewDecision: 'APPROVED',
            mergeable: 'MERGEABLE',
            mergedAt: null,
            lastCheckedAt: now,
            error: null,
          },
          cachedAt: now,
          needsRefresh: false,
        },
        {
          url: 'https://github.com/acme/app/pull/12',
          owner: 'acme',
          repo: 'app',
          number: 12,
          owned: true,
          mentionCount: 0,
          mentions: [],
          pr: {
            id: 'https://github.com/acme/app/pull/12',
            threadId: baseThread.id,
            url: 'https://github.com/acme/app/pull/12',
            number: 12,
            title: 'Older daemon PR (no body field)',
            state: 'OPEN',
            isDraft: false,
            headRefName: 'feat/legacy',
            headRefOid: '3333333',
            baseRefName: 'main',
            checks: 'passed',
            reviewDecision: 'APPROVED',
            mergeable: 'MERGEABLE',
            mergedAt: null,
            lastCheckedAt: now,
            error: null,
          },
          cachedAt: now,
          needsRefresh: false,
        },
      ],
      mentioned: [],
      totalMentioned: 0,
      hasMore: false,
    };

    mockedWorkflow.mockImplementation(async (_tid, operation) => {
      if (operation === 'thread_prs') return reply;
      return {};
    });

    await act(async () => {
      root.render(
        <DaemonCapabilities value={['thread_prs', 'pr_preview']}>
          <ThreadPrsPane thread={baseThread} active fail={vi.fn()} />
        </DaemonCapabilities>,
      );
      await Promise.resolve();
    });

    const inspector = container.querySelector('.thread-prs-inspector')!;
    const head = inspector.querySelector('.thread-prs-insp-head')!;
    const gate = inspector.querySelector('.prs-gate-card')!;
    const desc = inspector.querySelector('.thread-prs-desc')!;
    const actions = inspector.querySelector('.thread-prs-actions')!;
    // Description sits under title + Review/Checks card, ahead of Actions.
    expect(head.compareDocumentPosition(gate) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(gate.compareDocumentPosition(desc) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(desc.compareDocumentPosition(actions) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();

    // Expand PR #10
    const body10 = inspector.querySelector('.thread-prs-desc-body')!;
    setHeights(body10, { clientHeight: 35, scrollHeight: 150 });
    await act(async () => {
      triggerResize();
    });
    const toggle10 = inspector.querySelector<HTMLButtonElement>('.thread-prs-desc-toggle')!;
    await act(async () => {
      toggle10.click();
    });
    expect(toggle10.getAttribute('aria-expanded')).toBe('true');

    // Select PR #11 (empty body) -> shows "No description", no toggle.
    const row11 = container.querySelector<HTMLElement>(
      '[role="option"][data-pr-url="https://github.com/acme/app/pull/11"]',
    )!;
    await act(async () => {
      row11.click();
    });
    expect(inspector.querySelector('.thread-prs-desc')?.textContent).toContain('No description');
    expect(inspector.querySelector('.thread-prs-desc-toggle')).toBeNull();

    // Select PR #12 (older daemon, no `body` field) -> hides Description section completely.
    const row12 = container.querySelector<HTMLElement>(
      '[role="option"][data-pr-url="https://github.com/acme/app/pull/12"]',
    )!;
    await act(async () => {
      row12.click();
    });
    expect(inspector.querySelector('.thread-prs-desc')).toBeNull();

    // Switch back to PR #10 -> starts collapsed again (expanded state did not leak).
    const row10 = container.querySelector<HTMLElement>(
      '[role="option"][data-pr-url="https://github.com/acme/app/pull/10"]',
    )!;
    await act(async () => {
      row10.click();
    });
    const body10Again = inspector.querySelector('.thread-prs-desc-body')!;
    expect(body10Again.classList.contains('collapsed')).toBe(true);
  });
});
