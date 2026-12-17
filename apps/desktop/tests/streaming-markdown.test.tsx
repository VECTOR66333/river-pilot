// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { Markdown } from '../src/Markdown';
import { markdownPlugins } from '../src/markdownTree';
import { streamingMarkdown } from '../src/streamingMarkdown';
import { elementClipboard } from '../src/richCopy';

const prelude = '*First paragraph.*\n\n'.repeat(128);
const references = {
  repoUrl: 'https://github.com/sample/test',
  prs: { known: true, prs: [] },
  listed: [],
};
const container = document.createElement('div');
let root: Root;
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  document.body.append(container);
  root = createRoot(container);
});
afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  vi.unstubAllGlobals();
});

it('renders only the open group after an append, and discards it on replacement', () => {
  const render = vi.fn(() => null);
  const blocks: number[] = [];
  const measure = () => (tree: import('mdast').Root) => {
    blocks.push(tree.children.length);
  };
  const update = streamingMarkdown([...markdownPlugins, measure], false, render);
  const first = update(prelude);
  expect(first.length).toBeGreaterThan(1);
  render.mockClear();
  const next = update(prelude + 'More');
  expect(blocks).toEqual([128, 1]);
  expect(render).toHaveBeenCalledTimes(1);
  expect(next[0]).toBe(first[0]);
  expect(update('Changed')[0]).not.toBe(first[0]);
});

it('keeps literal ampersands cacheable but reparses encoded repository references', () => {
  const update = streamingMarkdown(markdownPlugins, true, () => null);
  const text = 'R&D: build && test\n\n' + prelude;
  const first = update(text);
  expect(update(text + 'More')[0]).toBe(first[0]);
  for (const marker of ['&num;', '&#x23;', '&#35;']) {
    const encoded = text + marker + '42';
    const previous = update(encoded);
    expect(update(encoded + '\n\nMore')[0]).not.toBe(previous[0]);
  }
});

it('reuses mixed blocks even when every 64th block is a heading', () => {
  const render = vi.fn(() => null);
  const update = streamingMarkdown(markdownPlugins, false, render);
  const mixed = 'Text\r\n \t\r\n### Title\r\n\r\n'.repeat(128);
  const first = update(mixed);
  expect(first.length).toBeGreaterThan(1);
  render.mockClear();
  const next = update(mixed + 'Another line');
  expect(render).toHaveBeenCalledTimes(1);
  expect(next[0]).toBe(first[0]);
});

it('invalidates a group if an edit removes its separating blank line', async () => {
  const prefix = '*Text*\n\n'.repeat(63) + 'Last';
  for (const text of [prefix + '\n\nOther', prefix + '\n---', prefix, '*Short*']) {
    await act(async () => root.render(<Markdown text={text} streaming />));
    expect(container.querySelector('h2')?.textContent).toBe(
      text.endsWith('---') ? 'Last' : undefined,
    );
  }
  expect(container.textContent).toBe('Short');
});

it('refreshes cached paragraphs when message line-break settings change', async () => {
  const text = 'Top\nsecond line\n\n' + prelude;
  for (const breaks of [false, true, false]) {
    await act(async () => root.render(<Markdown text={text} streaming breaks={breaks} />));
    expect(container.querySelectorAll('br')).toHaveLength(breaks ? 1 : 0);
  }
});

it('copies rich text across groups, including the current partial paragraph', async () => {
  for (const text of [prelude + 'A **partial', prelude + 'A **partial** sentence.']) {
    await act(async () =>
      root.render(
        <>
          <div>
            <Markdown text={text} streaming />
          </div>
          <div>
            <Markdown text={text} />
          </div>
        </>,
      ),
    );
    const expected = elementClipboard(container.lastElementChild!);
    expect(expected).toBeDefined();
    expect(elementClipboard(container.firstElementChild!)).toEqual(expected);
  }
});

it.each([
  ['fence', '```\nalpha\n\n', 'beta\n```'],
  ['table', 'A | B\n', '---|---\n1 | 2'],
  ['tasks', '- [ ] One\n\n', '- [/] Two'],
  ['math', '$$\nx\n\n', '+y\n$$'],
  ['nested quote', '> a\n>\n', '> b'],
  ['reference', 'See [docs][ref].\n\n', '[ref]: https://example.org'],
  ['footnote', 'Footnote[^note]\n\n', '[^note]: Here.'],
  ['repository ambiguity', '#42\n\n', 'See sample/other#1.'],
  ['escaped HTML', '<b>text</b>\n\n', '[unsafe](javascript:alert%281%29)'],
  ['partial paragraph', '**unfin', 'ished**\n\n末尾'],
  ['multi-line code', 'Example `a\n', 'b` here'],
  ['trailing blank lines', '🦦 café\r\n \t\r\n', '    indented\r\n\r\n# Title'],
])('matches a complete parse at each revision: %s', async (name, start, end) => {
  // The first block starts just before a group boundary. The next group of
  // paragraphs forces re-evaluation of any message-wide dependencies.
  const before = prelude + '*More*\n\n'.repeat(63) + start;
  const after = before + end;
  for (const text of [before, after, after + '\n\n' + prelude, 'Replacement\n\n' + after]) {
    await act(async () =>
      root.render(
        <>
          <div>
            <Markdown {...references} streaming text={text} />
          </div>
          <div>
            <Markdown {...references} text={text} />
          </div>
        </>,
      ),
    );
    expect(container.firstElementChild!.innerHTML, name).toBe(
      container.lastElementChild!.innerHTML,
    );
  }
});

it('keeps selection across grouping, a late definition and completion', async () => {
  const show = async (text: string, streaming = true) => {
    await act(async () => root.render(<Markdown text={text} streaming={streaming} />));
  };
  const first = 'Read [docs][ref].\n\n' + prelude;
  await show(first);
  const em = container.querySelector('em')!;
  const selection = window.getSelection()!;
  selection.selectAllChildren(em);
  const completed = first + prelude + '[ref]: https://example.org';
  await show(first + prelude);
  await show(completed);
  await show(completed, false);
  expect(container.querySelector('a')?.getAttribute('href')).toBe('https://example.org');
  expect(container.querySelector('em')).toBe(em);
  expect(selection.toString()).toBe(em.textContent);
});
