// @vitest-environment jsdom
import { act, createRef } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { invoke } from '@tauri-apps/api/core';
import type { EditorCommands } from '../src/editorCommands';
import { MAX_EDITED_BYTES, tooLargeToEdit } from '../src/fileBuffer';
import FileEditor from '../src/FileEditor';

vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn() }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => () => {}) }));
vi.mock('@tauri-apps/plugin-opener', () => ({ openUrl: vi.fn(async () => undefined) }));
vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);

// jsdom lays out no text, which the source editor measures a frame after it opens.
Range.prototype.getClientRects = () => [] as unknown as DOMRectList;

let unmount = async () => {};
afterEach(async () => {
  await unmount();
  localStorage.clear();
  document.body.innerHTML = '';
});

async function open(content: string) {
  const opened: string[] = [];
  vi.mocked(invoke).mockImplementation(async (command, args) => {
    if (command === 'watch_document') return { path: '/ws/page.html', content, hash: 'h' };
    if (command === 'page_preview_open') {
      opened.push((args as { html: string }).html);
      return { session: 's', url: 'river-pilot-page://s/index.html', sha256: 'a'.repeat(64) };
    }
    return undefined;
  });
  const actions = document.createElement('div');
  const container = document.createElement('div');
  document.body.append(actions, container);
  const commands = createRef<EditorCommands>();
  const root = createRoot(container);
  unmount = () => act(async () => root.unmount());
  await act(async () =>
    root.render(
      <FileEditor
        path="/ws/page.html"
        cwd="/ws"
        host={null}
        active
        location={{ line: 3, column: 1, request: 1 }}
        commands={commands}
        dirtyChanged={() => {}}
        renamed={() => {}}
        viewActions={actions}
        openDocument={() => {}}
      />,
    ),
  );
  return {
    opened,
    views: () => actions.querySelectorAll('button').length,
    source: () => container.querySelector('.cm-editor'),
    page: () => container.querySelector('iframe'),
    menu: () => commands.current!.actions!.map((action) => action.label),
  };
}

it('shows a page too large to edit as a page only, whatever view was asked for', async () => {
  const large = `<p>${'a'.repeat(MAX_EDITED_BYTES)}</p>`;
  const shown = await open(large);
  // The link named a line, which opens the source of a page that has one.
  expect(shown.page()).not.toBeNull();
  expect(shown.opened).toEqual([large]);
  expect(shown.source()).toBeNull();
  expect(shown.views()).toBe(0);
  expect(shown.menu()).toEqual(['Revert file']);
});

it('keeps the source of a page the editor takes', async () => {
  const shown = await open('<p>one</p>\n\n<p>three</p>');
  expect(shown.source()).not.toBeNull();
  expect(shown.views()).toBeGreaterThan(0);
});

it('measures the limit in UTF-8 bytes, as the host does', () => {
  expect(tooLargeToEdit('a'.repeat(MAX_EDITED_BYTES))).toBe(false);
  expect(tooLargeToEdit('a'.repeat(MAX_EDITED_BYTES + 1))).toBe(true);
  const euros = Math.floor(MAX_EDITED_BYTES / 3);
  expect(tooLargeToEdit('€'.repeat(euros))).toBe(false);
  expect(tooLargeToEdit('€'.repeat(euros + 1))).toBe(true);
});
