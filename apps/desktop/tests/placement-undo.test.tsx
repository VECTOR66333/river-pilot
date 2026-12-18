// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PlacementUndoBar } from '../src/PlacementUndoBar';
import { showToast, Toast } from '../src/Toast';
import { contrast, rgb, TEXT_CONTRAST } from '../src/themeContrast';
import { focusPlacement, type PlacementResult, usePlacementUndo } from '../src/placementUndo';
import type { Thread } from '../src/types';

const native = vi.hoisted(() => ({
  invoke: vi.fn(async (name: string, args: object) => ({ name, args })),
  undo: undefined as undefined | (() => void),
}));
vi.mock('@tauri-apps/api/core', () => ({ invoke: native.invoke }));
vi.mock('@tauri-apps/api/event', () => ({
  listen: async (name: string, run: () => void) => {
    if (name === 'river-pilot-undo-placement') native.undo = run;
    return () => {
      if (native.undo === run) native.undo = undefined;
    };
  },
}));

const send = vi.fn<Parameters<typeof usePlacementUndo>[0]>();
let controls: ReturnType<typeof usePlacementUndo>;
let root: Root;
let container: HTMLElement;
function Harness({ unanswered = new Set<string>() }: { unanswered?: Set<string> }) {
  controls = usePlacementUndo(send, unanswered);
  const { bar } = controls;
  return (
    <>
      <input />
      <textarea />
      <div contentEditable />
      <div tabIndex={-1} role="textbox" />
      <div tabIndex={0} className="chat" />
      {(bar.moves.length > 0 || bar.message) && (
        <PlacementUndoBar {...bar} unanswered={unanswered} retry={vi.fn()} />
      )}
    </>
  );
}

beforeEach(async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  send.mockReset().mockResolvedValue('done');
  container = document.createElement('div');
  document.body.appendChild(container);
  root = createRoot(container);
  await act(async () => root.render(<Harness />));
});
afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

const find = (selector: string) => container.querySelector<HTMLElement>(selector)!;
const card = () => find('.placement-undo');
const click = async (selector: string) => act(async () => find(selector).click());
const tick = async (ms: number) => act(async () => vi.advanceTimersByTimeAsync(ms));
const move = async (id: string, placement: 'retired' | 'backlog' = 'retired') =>
  act(async () =>
    controls.move({ id, title: id, placement: 'active' } as Thread, placement, vi.fn()),
  );
function key(target: EventTarget = document, init: KeyboardEventInit = {}) {
  const event = new KeyboardEvent('keydown', {
    key: 'z',
    ctrlKey: true,
    bubbles: true,
    cancelable: true,
    ...init,
  });
  target.dispatchEvent(event);
  return event.defaultPrevented;
}
const undos = () =>
  send.mock.calls.map(([call]) => call).filter((call) => call.action === 'undo_placement');

function loadStyles() {
  const style = document.createElement('style');
  style.textContent = ['style', 'placementUndo', 'answer']
    .map((name) => readFileSync(resolve(import.meta.dirname, `../src/${name}.css`), 'utf8'))
    .join('\n')
    .replaceAll(':hover', '.hover');
  container.prepend(style);
}

it('keeps a row toast between the pointer and the thread under it, without taking focus', async () => {
  await act(async () =>
    root.render(
      <>
        <button>Row</button>
        <Toast />
      </>,
    ),
  );
  loadStyles();
  const row = find('button');
  row.focus();
  await act(async () => {
    showToast('Waiting for the host', row);
  });
  const toast = document.querySelector<HTMLElement>('.toast')!;
  expect(getComputedStyle(toast).pointerEvents).not.toBe('none');
  const press = new MouseEvent('mousedown', { bubbles: true, cancelable: true });
  toast.dispatchEvent(press);
  expect(press.defaultPrevented).toBe(true);
  await tick(2000);
  expect(toast.isConnected).toBe(false);
});

it.each([
  { tab: 'hidden', needsYou: false, target: 'nav' },
  { tab: 'shown', needsYou: true, target: '.sidebar-focus [aria-checked="true"]' },
])(
  'takes focus from an editor to the sidebar before a move, the Needs you tab $tab',
  async ({ needsYou, target }) => {
    await act(async () =>
      root.render(
        <aside className="sidebar">
          {needsYou && (
            <div className="sidebar-focus" role="radiogroup" aria-label="Threads shown">
              <button role="radio" aria-checked="false">
                All
              </button>
              <button role="radio" aria-checked="true">
                Needs you
              </button>
            </div>
          )}
          <nav aria-label="Threads" tabIndex={-1} />
          <textarea />
        </aside>,
      ),
    );
    find('textarea').focus();
    focusPlacement();
    expect(document.activeElement).toBe(find(target));
  },
);

it.each(['light', 'dark'])('keeps the button ink on shortcut hints in %s', async (theme) => {
  loadStyles();
  document.documentElement.dataset.theme = theme;
  try {
    await move('A');
    const check = (hint: HTMLElement) => {
      const button = hint.closest('button')!;
      for (const hover of [false, true]) {
        button.classList.toggle('hover', hover);
        const label = getComputedStyle(hint);
        const fill = getComputedStyle(button);
        const color = (value: string) => rgb(fill.getPropertyValue(value.slice(4, -1)).trim());
        expect(label.color).toBe(fill.color);
        expect(Number(label.opacity || 1)).toBe(1);
        expect(contrast(color(label.color), color(fill.background))).toBeGreaterThanOrEqual(
          TEXT_CONTRAST,
        );
      }
    };
    check(find('.undo-foot kbd'));
    await move('B', 'backlog');
    await click('[aria-label="Show moves"]');
    check(find('.undo-row kbd'));
    const approval = document.createElement('button');
    approval.className = 'primary';
    approval.innerHTML = '<kbd class="approval-key"></kbd>';
    container.append(approval);
    check(find('.approval-key'));
  } finally {
    delete document.documentElement.dataset.theme;
  }
});

it('does not show hover feedback while waiting for an Undo receipt', async () => {
  loadStyles();
  await move('A');
  send.mockImplementationOnce(() => new Promise(() => {}));
  await click('.undo-foot button');
  const button = find('.undo-foot button:disabled');
  const resting = getComputedStyle(button).background;
  button.classList.add('hover');
  expect(getComputedStyle(button).background).toBe(resting);
});

it('summarizes mixed moves, preserves scroll and undoes only the chosen row, then the visible batch newest first', async () => {
  await move('earlier');
  await click('[aria-label="Dismiss thread moves"]');
  await move('A');
  await move('B', 'backlog');
  await move('C');
  expect(find('.undo-rows')).toBeNull();
  expect(card().textContent).toContain('2 retired · 1 in Backlog');
  expect(find('.undo-foot .undo-caption span').textContent).toBe('C');
  await click('[aria-label="Show moves"]');
  const rows = find('.undo-rows');
  rows.scrollTop = 81;
  rows.dispatchEvent(new Event('scroll'));
  await click('[aria-label="Collapse moves"]');
  await click('[aria-label="Show moves"]');
  expect(find('.undo-rows').scrollTop).toBe(81);
  await click('[aria-label="Undo move of B"]');
  expect(undos().map((call) => call.id)).toEqual(['B']);
  expect(find('.undo-foot').textContent).toBe('Undo all 2');
  await click('.undo-foot button');
  expect(undos().map((call) => call.id)).toEqual(['B', 'C', 'A']);
  expect(card()).toBeNull();
  await act(async () => {
    expect(key()).toBe(true);
  });
  expect(undos().at(-1)?.id).toBe('earlier');
});

it('pauses on hover, focus and expansion, resumes remaining time, resets on new move and expires each token after five minutes', async () => {
  await move('A');
  await tick(7000);
  await move('B');
  await tick(2000);
  await act(async () => card().dispatchEvent(new MouseEvent('mouseover', { bubbles: true })));
  await tick(16000);
  await act(async () => find('.undo-foot button').focus());
  await act(async () => card().dispatchEvent(new MouseEvent('mouseout', { bubbles: true })));
  await tick(10000);
  await click('[aria-label="Show moves"]');
  await act(async () => find('.undo-foot button').blur());
  await tick(10000);
  await click('[aria-label="Collapse moves"]');
  await tick(5999);
  expect(card()).not.toBeNull();
  await tick(1);
  expect(card()).toBeNull();
  await tick(249000);
  await act(async () => {
    expect(key()).toBe(true);
  });
  expect(undos().map((call) => call.id)).toEqual(['B']);
  expect(key()).toBe(false);
});

it('reserves pending moves immediately, serializes repeated keys and does not send duplicate undos', async () => {
  let settle!: (result: PlacementResult) => void;
  await move('A');
  send.mockImplementationOnce(
    () =>
      new Promise<PlacementResult>((done) => {
        settle = done;
      }),
  );
  await move('B');
  expect(card().textContent).toContain('Moving');
  await act(async () => {
    expect(key()).toBe(true);
    expect(key()).toBe(true);
    expect(key()).toBe(false);
  });
  expect(undos()).toEqual([]);
  await act(async () => settle('done'));
  expect(undos().map((call) => call.id)).toEqual(['B', 'A']);
  expect(card()).toBeNull();
});

it('retains accepted Undo across expiry while both the move and the restore reconcile', async () => {
  let moved!: (result: PlacementResult) => void;
  let restored!: (result: PlacementResult) => void;
  send.mockImplementationOnce(() => new Promise((done) => (moved = done)));
  await move('A');
  await tick(299_999);
  await act(async () => expect(key()).toBe(true));
  await move('B');
  await tick(300_001);
  expect(key()).toBe(false);
  expect(controls.protects('B')).toBe(false);
  expect(controls.protects('A')).toBe(true);
  send.mockImplementationOnce(() => new Promise((done) => (restored = done)));
  await act(async () => moved('done'));
  expect(undos()).toEqual([
    { action: 'undo_placement', id: 'A', token: send.mock.calls[0][0].token },
  ]);
  expect(controls.protects('A')).toBe(true);
  await act(async () => restored('done'));
  expect(controls.protects('A')).toBe(false);
});

it('lets an earlier restore drain when a forward is parked or definitively refused', async () => {
  let answer!: (result: PlacementResult) => void;
  await move('A');
  send.mockImplementationOnce(() => new Promise((done) => (answer = done)));
  await move('B');
  await click('[aria-label="Show moves"]');
  await click('.undo-all');
  expect(undos()).toEqual([]);
  await act(async () => root.render(<Harness unanswered={new Set(['B'])} />));
  expect(undos().map(({ id }) => id)).toEqual(['A']);
  await act(async () => answer('refused'));
  expect(undos()).toHaveLength(1);
  expect(controls.protects('B')).toBe(false);
});

it('does not block a local restore behind an unreachable computer', async () => {
  await move('Here');
  send.mockImplementationOnce(() => new Promise(() => {}));
  await act(async () =>
    controls.move(
      { id: 'There', host: 'peer', title: 'There', placement: 'active' } as Thread,
      'retired',
      vi.fn(),
    ),
  );
  await click('[aria-label="Show moves"]');
  await click('.undo-foot button');
  expect(undos().map((action) => action.id)).toEqual(['Here']);
  expect(card().textContent).toContain('There');
});

it('blocks individual undo of an older move of the same thread, including while restoring the newer one', async () => {
  await move('A', 'backlog');
  await move('A');
  await click('[aria-label="Show moves"]');
  const buttons = container.querySelectorAll<HTMLButtonElement>('.undo-rows button');
  expect(buttons[1].disabled).toBe(true);
  await click('.undo-foot button');
  expect(undos().map((call) => call.token)).toEqual([
    send.mock.calls[1][0].token,
    send.mock.calls[0][0].token,
  ]);
});

it('never intercepts text undo, composing keys, redo, or alternate chords; the button still works while typing', async () => {
  await move('A');
  for (const field of ['input', 'textarea', '[contenteditable]', '[role="textbox"]']) {
    const element = find(field);
    await act(async () => element.focus());
    expect(key(element)).toBe(false);
    expect(key(document)).toBe(false);
    expect(controls.undoMenu).toBeUndefined();
  }
  await act(async () => find('.chat').focus());
  for (const init of [
    { shiftKey: true },
    { altKey: true },
    { isComposing: true },
    { metaKey: true },
    { ctrlKey: false, metaKey: true },
    { keyCode: 229 },
  ])
    expect(key(document, init)).toBe(false);
  expect(undos()).toEqual([]);
  await act(async () => find('textarea').focus());
  await click('.undo-foot button');
  expect(undos().length).toBe(1);
  expect(document.activeElement).toBe(find('textarea'));
});

it('hands the native menu back to editors, and accepts a bare Command-Z in chat or native Undo with no card', async () => {
  vi.spyOn(navigator, 'platform', 'get').mockReturnValue('MacIntel');
  await act(async () => root.render(<Harness key="mac" />));
  await move('A');
  await move('B');
  expect(card().textContent).toContain('⌘Z');
  await click('[aria-label="Dismiss thread moves"]');
  await act(async () => find('input').focus());
  expect(native.invoke).toHaveBeenLastCalledWith('set_placement_undo', { enabled: false });
  await act(async () => find('.chat').focus());
  expect(native.invoke).toHaveBeenLastCalledWith('set_placement_undo', { enabled: true });
  expect(key(find('.chat'))).toBe(false); // Control-Z is not Undo on macOS.
  // A browser tab took the keyboard after AppKit queued the event. The
  // main window must not touch either its history or an unfocused editor.
  const focus = vi.spyOn(document, 'hasFocus').mockReturnValue(false);
  await act(async () => native.undo!());
  expect(undos()).toEqual([]);
  await act(async () => find('input').focus());
  await act(async () => native.undo!());
  await act(async () => find('.chat').focus());
  focus.mockReturnValue(true);
  await act(async () => native.undo!());
  await act(async () => {
    expect(key(find('.chat'), { ctrlKey: false, metaKey: true })).toBe(true);
  });
  expect(undos().map((call) => call.id)).toEqual(['B', 'A']);
  expect(native.invoke).toHaveBeenLastCalledWith('set_placement_undo', { enabled: false });
});

it('offers another attempt after a definitive inverse refusal, even after dismissal', async () => {
  await move('A');
  await move('B');
  await click('[aria-label="Dismiss thread moves"]');
  send.mockResolvedValueOnce('refused');
  await act(async () => {
    expect(key()).toBe(true);
  });
  expect(card().textContent).toContain('“B” wasn’t restored');
  await click('.undo-foot button');
  expect(card()).toBeNull();
  await act(async () => {
    expect(key()).toBe(true);
  });
  expect(undos().map((call) => call.id)).toEqual(['B', 'B', 'A']);
});
