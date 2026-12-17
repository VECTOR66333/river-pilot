// @vitest-environment jsdom
import { act, createElement } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { Markdown } from '../src/Markdown';
import { PlanStrip } from '../src/PlanStrip';
import { RunningWork } from '../src/RunningWork';
import { ThreadChip } from '../src/ThreadChip';
import { ThreadIndicator } from '../src/ThreadIndicator';
import { LiveTasks, registerSpinner, registerThreadSpinner } from '../src/threadSpinner';
import type { Artifact, Item, Thread } from '../src/types';

vi.mock('../src/api', () => ({
  act: vi.fn(),
  workflow: vi.fn(() => Promise.resolve(undefined)),
}));
vi.mock('@tauri-apps/api/event', () => ({
  listen: vi.fn(() => Promise.resolve(() => {})),
}));

function mockMotion(initial = false) {
  let matches = initial;
  const listeners = new Set<() => void>();
  const query = {
    get matches() {
      return matches;
    },
    media: '(prefers-reduced-motion: reduce)',
    addEventListener: (_event: string, listener: () => void) => {
      listeners.add(listener);
    },
    removeEventListener: (_event: string, listener: () => void) => {
      listeners.delete(listener);
    },
  };
  Object.defineProperty(window, 'matchMedia', {
    configurable: true,
    writable: true,
    value: vi.fn(() => query),
  });
  return {
    set(next: boolean) {
      matches = next;
      for (const listener of listeners) listener();
    },
    listenerCount() {
      return listeners.size;
    },
  };
}

function setDocumentHidden(value: boolean) {
  Object.defineProperty(document, 'hidden', { configurable: true, value });
  document.dispatchEvent(new Event('visibilitychange'));
}

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  vi.stubGlobal(
    'IntersectionObserver',
    class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  );
  vi.stubGlobal('CSS', { escape: (value: string) => value });
  Object.defineProperty(document, 'hidden', { configurable: true, value: false });
});

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  document.body.innerHTML = '';
});

it('runs zero timers, rAF callbacks, or DOM scans when no spinners are registered', () => {
  vi.useFakeTimers();
  mockMotion(false);
  const querySpy = vi.spyOn(document, 'querySelectorAll');
  const rafSpy = vi.spyOn(window, 'requestAnimationFrame');

  vi.advanceTimersByTime(2000);

  expect(vi.getTimerCount()).toBe(0);
  expect(querySpy).not.toHaveBeenCalled();
  expect(rafSpy).not.toHaveBeenCalled();
});

it('shares one clock and phase across registered arcs and rotating spinners without DOM scans', () => {
  vi.useFakeTimers();
  mockMotion(false);
  let now = 0;
  vi.spyOn(performance, 'now').mockImplementation(() => now);
  const querySpy = vi.spyOn(document, 'querySelectorAll');

  const firstArc = document.createElementNS('http://www.w3.org/2000/svg', 'circle');
  const secondArc = document.createElementNS('http://www.w3.org/2000/svg', 'circle');
  const rotating = document.createElement('span');

  const stopFirst = registerThreadSpinner(firstArc);
  const stopRotating = registerSpinner(rotating);
  expect(vi.getTimerCount()).toBe(1);

  try {
    now = 200;
    vi.advanceTimersByTime(34);
    const initialArc = firstArc.getAttribute('stroke-dashoffset');
    expect(initialArc).not.toBeNull();
    expect(rotating.style.transform).toBe('rotate(90deg)');

    // Late-joining arc syncs immediately to the current painted phase without starting a second timer.
    const stopSecond = registerThreadSpinner(secondArc);
    expect(vi.getTimerCount()).toBe(1);
    expect(secondArc.getAttribute('stroke-dashoffset')).toBe(initialArc);

    now = 500;
    vi.advanceTimersByTime(34);
    expect(firstArc.getAttribute('stroke-dashoffset')).not.toBe(initialArc);
    expect(secondArc.getAttribute('stroke-dashoffset')).toBe(
      firstArc.getAttribute('stroke-dashoffset'),
    );

    stopSecond();
    const frozenSecond = secondArc.getAttribute('stroke-dashoffset');
    now = 900;
    vi.advanceTimersByTime(34);
    expect(firstArc.getAttribute('stroke-dashoffset')).not.toBe(frozenSecond);
    expect(secondArc.getAttribute('stroke-dashoffset')).toBe(frozenSecond);
  } finally {
    stopFirst();
    stopRotating();
  }

  expect(rotating.style.transform).toBe('');
  expect(vi.getTimerCount()).toBe(0);
  expect(querySpy).not.toHaveBeenCalled();

  const restart = registerThreadSpinner(firstArc);
  expect(vi.getTimerCount()).toBe(1);
  restart();
  expect(vi.getTimerCount()).toBe(0);
});

it('suspends the clock while the document is hidden and resumes on visibilitychange', () => {
  vi.useFakeTimers();
  const motion = mockMotion(false);
  let now = 100;
  vi.spyOn(performance, 'now').mockImplementation(() => now);
  const spinner = document.createElement('span');

  setDocumentHidden(true);
  const stop = registerSpinner(spinner);
  try {
    expect(vi.getTimerCount()).toBe(0);
    expect(spinner.style.transform).toBe('');

    now = 400;
    setDocumentHidden(false);
    expect(vi.getTimerCount()).toBe(1);
    expect(spinner.style.transform).toBe('rotate(180deg)');

    now = 600;
    setDocumentHidden(true);
    expect(vi.getTimerCount()).toBe(0);
    vi.advanceTimersByTime(2000);
    expect(spinner.style.transform).toBe('rotate(180deg)');
  } finally {
    stop();
  }

  expect(vi.getTimerCount()).toBe(0);
  expect(motion.listenerCount()).toBe(0);
});

it('suspends the clock under prefers-reduced-motion and responds to runtime toggles', () => {
  vi.useFakeTimers();
  const motion = mockMotion(true);
  const now = 200;
  vi.spyOn(performance, 'now').mockImplementation(() => now);
  const arc = document.createElementNS('http://www.w3.org/2000/svg', 'circle');
  const spinner = document.createElement('span');

  const stopArc = registerThreadSpinner(arc);
  const stopSpinner = registerSpinner(spinner);
  try {
    expect(vi.getTimerCount()).toBe(0);
    vi.advanceTimersByTime(2000);
    expect(arc.getAttribute('stroke-dashoffset')).toBeNull();
    expect(spinner.style.transform).toBe('');

    motion.set(false);
    expect(vi.getTimerCount()).toBe(1);
    expect(arc.getAttribute('stroke-dashoffset')).not.toBeNull();
    expect(spinner.style.transform).toBe('rotate(90deg)');

    motion.set(true);
    expect(vi.getTimerCount()).toBe(0);
    expect(spinner.style.transform).toBe('');
  } finally {
    stopArc();
    stopSpinner();
  }

  expect(vi.getTimerCount()).toBe(0);
  expect(motion.listenerCount()).toBe(0);
});

it('starts and stops the shared clock cleanly across React spinner consumers', async () => {
  vi.useFakeTimers();
  mockMotion(false);
  let now = 200;
  vi.spyOn(performance, 'now').mockImplementation(() => now);
  const querySpy = vi.spyOn(document, 'querySelectorAll');

  const container = document.body.appendChild(document.createElement('div'));
  const scroller = document.body.appendChild(document.createElement('div'));
  const root = createRoot(container);

  const plan: Artifact = {
    id: 'plan-1',
    threadId: 't-1',
    kind: 'plan',
    title: 'Plan',
    summary: '',
    text: '',
    revision: 1,
    at: '2026-12-17T00:00:00Z',
    state: 'active',
    todos: [{ id: '1', content: 'Step 1', status: 'in_progress' }],
  };
  const runningItem: Item = {
    id: 'call-1',
    threadId: 't-1',
    kind: 'tool',
    state: 'running',
    text: '',
    tool: { name: 'bash', arguments: { command: 'pnpm test' } },
  };
  const runningThread = {
    id: 't-1',
    title: 'Thread',
    status: 'running',
    runningTools: ['call-1'],
  } as Thread;

  try {
    // Idle indicator + completed plan + non-live task list: zero timers.
    await act(async () =>
      root.render(
        createElement(
          'div',
          null,
          createElement(ThreadIndicator, { status: 'idle', unread: false }),
          createElement(
            LiveTasks.Provider,
            { value: false },
            createElement(Markdown, { text: '- [x] Done\n- [ ] Waiting' }),
          ),
        ),
      ),
    );
    expect(vi.getTimerCount()).toBe(0);

    // Mount all spinner surfaces simultaneously: still only one shared clock.
    await act(async () =>
      root.render(
        createElement(
          'div',
          null,
          createElement(ThreadIndicator, { status: 'running', unread: false }),
          createElement(PlanStrip, { artifacts: [plan], open: () => {} }),
          createElement(RunningWork, {
            thread: runningThread,
            items: [runningItem],
            scroller: { current: scroller },
            fail: () => {},
          }),
          createElement(
            LiveTasks.Provider,
            { value: true },
            createElement(Markdown, { text: '- [/] Explicit\n- [ ] Open' }),
          ),
          createElement(
            LiveTasks.Provider,
            { value: true },
            createElement(Markdown, { text: '- [x] Done\n- [ ] Next live' }),
          ),
        ),
      ),
    );
    expect(vi.getTimerCount()).toBe(1);

    now = 400;
    vi.advanceTimersByTime(34);
    const arc = container.querySelector('.thread-spinner-arc')!;
    const planMark = container.querySelector<HTMLElement>('.plan-task-mark')!;
    const toolSpinner = container.querySelector<HTMLElement>('.running-spinner')!;
    const taskMarks = [...container.querySelectorAll<HTMLElement>('.task-mark')];
    expect(arc.getAttribute('stroke-dashoffset')).toBe(String(-((400 % 1150) / 1150) * 100));
    expect(planMark.style.transform).toBe('rotate(180deg)');
    expect(toolSpinner.style.transform).toBe('rotate(180deg)');
    // Explicit [/] spins, its sibling [ ] does not; in the second list [x] does not, live [ ] spins.
    expect(taskMarks.map((el) => el.style.transform)).toEqual([
      'rotate(180deg)',
      '',
      '',
      'rotate(180deg)',
    ]);

    // Turning live tasks off on the same mounted Markdown subtree keeps the DOM node,
    // clears its rotation, and leaves zero timers once the other spinners stop.
    await act(async () =>
      root.render(
        createElement(
          'div',
          null,
          createElement(ThreadIndicator, { status: 'idle', unread: false }),
          null,
          null,
          null,
          createElement(
            LiveTasks.Provider,
            { value: false },
            createElement(Markdown, { text: '- [x] Done\n- [ ] Next live' }),
          ),
        ),
      ),
    );
    const retainedMark = container.querySelectorAll<HTMLElement>('.task-mark')[1];
    expect(retainedMark).toBe(taskMarks[3]);
    expect(retainedMark.style.transform).toBe('');
    expect(vi.getTimerCount()).toBe(0);
    expect(querySpy).not.toHaveBeenCalled();
  } finally {
    await act(async () => root.unmount());
    container.remove();
    scroller.remove();
  }

  expect(vi.getTimerCount()).toBe(0);
});

it('keeps the clock idle for a closed ThreadChip tooltip and animates only while open', async () => {
  vi.useFakeTimers();
  mockMotion(false);
  let now = 200;
  vi.spyOn(performance, 'now').mockImplementation(() => now);

  const container = document.body.appendChild(document.createElement('div'));
  const root = createRoot(container);
  try {
    await act(async () =>
      root.render(
        createElement(ThreadChip, {
          thread: {
            kind: 'thread',
            id: 't-hist',
            label: 'Historical running thread',
            title: 'Historical running thread',
            status: 'running',
          },
        }),
      ),
    );

    const tooltip = document.body.querySelector<HTMLElement>('.thread-tooltip')!;
    const arc = tooltip.querySelector('.thread-spinner-arc')!;
    expect(arc).not.toBeNull();
    expect(vi.getTimerCount()).toBe(0);

    await act(async () => {
      const openEvent = new Event('toggle');
      Object.defineProperty(openEvent, 'newState', { value: 'open' });
      tooltip.dispatchEvent(openEvent);
    });
    expect(vi.getTimerCount()).toBe(1);
    now = 500;
    vi.advanceTimersByTime(34);
    expect(arc.getAttribute('stroke-dashoffset')).toBe(String(-((500 % 1150) / 1150) * 100));

    await act(async () => {
      const closeEvent = new Event('toggle');
      Object.defineProperty(closeEvent, 'newState', { value: 'closed' });
      tooltip.dispatchEvent(closeEvent);
    });
    expect(vi.getTimerCount()).toBe(0);
  } finally {
    await act(async () => root.unmount());
    container.remove();
  }

  expect(vi.getTimerCount()).toBe(0);
});
