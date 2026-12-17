// @vitest-environment jsdom
import { act, createElement } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { address, browserCall, BrowserPage, covered } from '../src/BrowserPage';
import { browserTab, emptyWorkspace, isDocumentTab, openTab } from '../src/workspace';

const host = vi.hoisted(() => ({
  invoke: vi.fn<(command: string, args?: Record<string, unknown>) => Promise<unknown>>(),
}));
vi.mock('@tauri-apps/api/core', () => ({ invoke: host.invoke }));
vi.mock('@tauri-apps/api/event', () => ({
  listen: vi.fn(() => Promise.resolve(() => {})),
}));

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  document.body.innerHTML = '';
});

it('reads what was typed as an address, a bare host, or a search', () => {
  expect(address('  https://example.com/a?b ')).toBe('https://example.com/a?b');
  expect(address('example.com')).toBe('https://example.com');
  expect(address('docs.example.com/guide')).toBe('https://docs.example.com/guide');
  expect(address('localhost:3000')).toBe('http://localhost:3000');
  expect(address('127.0.0.1:8080/health')).toBe('http://127.0.0.1:8080/health');
  expect(new URL(address('how do tides work')).searchParams.get('q')).toBe('how do tides work');
  expect(new URL(address('tides')).searchParams.get('q')).toBe('tides');
  expect(address('   ')).toBe('');
});

it('names a new browser tab so the host can label its page', () => {
  const first = browserTab();
  expect(first.id).toMatch(/^[A-Za-z0-9-]{1,64}$/);
  expect(first.id).not.toBe(browserTab().id);
  expect(first.url).toBe('');
  expect(isDocumentTab(first)).toBe(true);
});

it('keeps an open browser tab where its page is when an older copy of the tab is opened', () => {
  const blank = browserTab();
  const loaded = { ...blank, url: 'https://example.com/docs', title: 'Docs' };
  const state = openTab(openTab(emptyWorkspace, loaded), { id: 'work', kind: 'work' });
  // History going back to the tab holds the copy from when it was opened, with no address.
  const back = openTab(state, blank);
  expect(back.active).toBe(blank.id);
  expect(back.tabs.find((tab) => tab.id === blank.id)).toEqual(loaded);
});

it('numbers what it asks of the host, so the host can settle on the last ask', async () => {
  host.invoke.mockResolvedValue(undefined);
  await browserCall('browser_show', 'a', { url: 'https://example.com' });
  await browserCall('browser_hide', 'a');
  await browserCall('browser_close', 'b');
  const turns = host.invoke.mock.calls.map(([command, args]) => [command, args?.id, args?.turn]);
  expect(turns.map(([command, id]) => `${String(command)}:${String(id)}`)).toEqual([
    'browser_show:a',
    'browser_hide:a',
    'browser_close:b',
  ]);
  const numbers = turns.map(([, , number]) => number as number);
  expect(numbers[0]).toBeLessThan(numbers[1]);
  expect(numbers[1]).toBeLessThan(numbers[2]);
  expect(host.invoke.mock.calls[0][1]).toMatchObject({ url: 'https://example.com' });
});

it('gives a page way to what the window lays over it, but not to its own sheet', () => {
  const box = { left: 600, top: 40, right: 1000, bottom: 540 } as DOMRect;
  const over = (html: string) => {
    document.body.innerHTML = html;
    return covered(box);
  };
  expect(over('<div class="app"></div>')).toBe(false);
  // Dialogs are marked in more than one way; each covers the whole window.
  expect(over('<div role="dialog"></div>')).toBe(true);
  expect(over('<div class="modal-backdrop"><section class="modal"></section></div>')).toBe(true);
  // The thread list's sheet lies over the page; the workspace sheet is the pane the page is in.
  expect(over('<div class="app" data-sheet="threads"></div>')).toBe(true);
  expect(over('<div class="app" data-sheet="workspace"></div>')).toBe(false);
  // A dialog kept in the document while closed, as a popover is, covers nothing.
  over('<div role="dialog" popover></div>');
  document.querySelector('[role="dialog"]')!.checkVisibility = () => false;
  expect(covered(box)).toBe(false);
  // An older webview cannot say what is on screen; a dialog inside something with no box is not.
  expect(over('<div style="display: none"><div role="dialog"></div></div>')).toBe(false);
  expect(over('<div><div role="dialog"></div></div>')).toBe(true);
  document.body.innerHTML = '';
});

async function flushMutationsAndFrame(runFrame: () => void) {
  await Promise.resolve();
  await Promise.resolve();
  runFrame();
}

function mountActiveBrowser() {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  host.invoke.mockReset();
  host.invoke.mockResolvedValue(null);
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  const frames: FrameRequestCallback[] = [];
  const rafSpy = vi.spyOn(window, 'requestAnimationFrame').mockImplementation((callback) => {
    frames.push(callback);
    return frames.length;
  });
  vi.spyOn(window, 'cancelAnimationFrame').mockImplementation(() => {});
  const runFrame = () => {
    const pending = frames.splice(0, frames.length);
    for (const callback of pending) callback(performance.now());
  };

  const app = document.createElement('div');
  app.className = 'app';
  const messages = document.createElement('div');
  messages.className = 'messages';
  const pane = document.createElement('div');
  app.append(messages, pane);
  document.body.append(app);

  const root = createRoot(pane);
  const tab = { id: 'tab-1', kind: 'browser' as const, url: 'https://example.com', title: 'Ex' };
  const frameRect = {
    left: 600,
    top: 40,
    right: 1000,
    bottom: 540,
    width: 400,
    height: 500,
  } as DOMRect;
  const rectSpy = vi
    .spyOn(HTMLElement.prototype, 'getBoundingClientRect')
    .mockImplementation(function (this: HTMLElement) {
      if (this.classList.contains('browser-frame')) return frameRect;
      return { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 } as DOMRect;
    });

  return { app, messages, pane, root, tab, frameRect, rafSpy, rectSpy, runFrame };
}

it('ignores chat/transcript DOM appends without running overlay queries or geometry reads', async () => {
  const { messages, root, tab, rafSpy, rectSpy, runFrame } = mountActiveBrowser();
  try {
    await act(async () =>
      root.render(
        createElement(BrowserPage, {
          tab,
          active: true,
          update: () => {},
          fail: () => {},
        }),
      ),
    );
    expect(host.invoke).toHaveBeenCalledWith(
      'browser_show',
      expect.objectContaining({ id: 'tab-1', url: 'https://example.com' }),
    );

    const querySpy = vi.spyOn(document, 'querySelectorAll');
    querySpy.mockClear();
    rectSpy.mockClear();
    rafSpy.mockClear();
    host.invoke.mockClear();

    for (let i = 0; i < 20; i++) {
      const article = document.createElement('article');
      article.className = 'message assistant';
      const p = document.createElement('p');
      p.textContent = `streamed chunk ${i}`;
      const li = document.createElement('li');
      li.className = 'task-list-item';
      li.setAttribute('data-state', 'in_progress');
      const details = document.createElement('details');
      details.setAttribute('open', '');
      article.append(p, li, details);
      messages.append(article);
      details.dispatchEvent(new Event('toggle'));
      await flushMutationsAndFrame(runFrame);
    }

    expect(querySpy).not.toHaveBeenCalled();
    expect(rectSpy).not.toHaveBeenCalled();
    expect(rafSpy).not.toHaveBeenCalled();
    expect(host.invoke).not.toHaveBeenCalled();
  } finally {
    await act(async () => root.unmount());
  }
});

it('still occludes and restores the browser frame on menu, modal, popover, and layout changes', async () => {
  const { app, root, tab, rectSpy, runFrame } = mountActiveBrowser();
  const overlapping = {
    left: 650,
    top: 80,
    right: 850,
    bottom: 260,
    width: 200,
    height: 180,
  } as DOMRect;
  const outside = { left: 10, top: 10, right: 120, bottom: 90, width: 110, height: 80 } as DOMRect;
  try {
    await act(async () =>
      root.render(
        createElement(BrowserPage, {
          tab,
          active: true,
          update: () => {},
          fail: () => {},
        }),
      ),
    );
    host.invoke.mockClear();

    // 1. Overlapping context menu opens, then closes.
    const menu = document.createElement('div');
    menu.className = 'context-menu';
    menu.setAttribute('role', 'menu');
    menu.getBoundingClientRect = () => overlapping;
    document.body.append(menu);
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_hide');

    menu.remove();
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_show');

    // 2. CommandPalette-style portal wrapper holding a role="dialog" descendant opens, then closes.
    const paletteOverlay = document.createElement('div');
    paletteOverlay.className = 'commands-overlay';
    const dialog = document.createElement('section');
    dialog.setAttribute('role', 'dialog');
    dialog.setAttribute('aria-modal', 'true');
    paletteOverlay.append(dialog);
    document.body.append(paletteOverlay);
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_hide');

    paletteOverlay.remove();
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_show');

    // 3. Native <dialog> toggling `open` attribute.
    const nativeDialog = document.createElement('dialog');
    app.append(nativeDialog);
    await flushMutationsAndFrame(runFrame);
    nativeDialog.setAttribute('open', '');
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_hide');

    nativeDialog.removeAttribute('open');
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_show');

    // 4. Document outline popover toggling `data-state="open"` / `"closed"`.
    const outline = document.createElement('nav');
    outline.className = 'document-outline-popover';
    outline.setAttribute('data-state', 'closed');
    outline.getBoundingClientRect = () => overlapping;
    document.body.append(outline);
    await flushMutationsAndFrame(runFrame);
    outline.setAttribute('data-state', 'open');
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_hide');

    outline.setAttribute('data-state', 'closed');
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_show');

    // 5. Existing menu growing into the frame when child items are added.
    let menuRect = outside;
    const dynamicMenu = document.createElement('div');
    dynamicMenu.setAttribute('role', 'menu');
    dynamicMenu.getBoundingClientRect = () => menuRect;
    document.body.append(dynamicMenu);
    await flushMutationsAndFrame(runFrame);
    host.invoke.mockClear();

    menuRect = overlapping;
    dynamicMenu.append(document.createElement('button'));
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_hide');

    dynamicMenu.remove();
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_show');

    // 6. Popover `toggle` event on `.link-hover-bar`.
    let hoverVisible = false;
    const hoverBar = document.createElement('div');
    hoverBar.className = 'link-hover-bar';
    hoverBar.setAttribute('popover', 'manual');
    hoverBar.checkVisibility = () => hoverVisible;
    hoverBar.getBoundingClientRect = () => overlapping;
    document.body.append(hoverBar);
    await flushMutationsAndFrame(runFrame);
    host.invoke.mockClear();

    hoverVisible = true;
    hoverBar.dispatchEvent(new Event('toggle'));
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_hide');

    hoverVisible = false;
    hoverBar.dispatchEvent(new Event('toggle'));
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_show');

    // 7. Layout attribute change on `.app` (`data-sheet="threads"`).
    app.setAttribute('data-sheet', 'threads');
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_hide');

    app.removeAttribute('data-sheet');
    await flushMutationsAndFrame(runFrame);
    expect(host.invoke.mock.calls.at(-1)?.[0]).toBe('browser_show');

    expect(rectSpy).toHaveBeenCalled();
  } finally {
    await act(async () => root.unmount());
  }
});
