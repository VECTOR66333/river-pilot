// @vitest-environment jsdom
import { act, Profiler } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { HostGlyph, hostHue } from '../src/HostGlyph';
import { setHostsForTest, UNRESPONSIVE_MS, type HostLink } from '../src/hosts';
import { ThreadIndicator } from '../src/ThreadIndicator';

let container: HTMLDivElement;
let root: Root;

const STRIKE_PATH = 'M2 14 14 2';

function configureHosts(hosts: HostLink[], defaultHost = 'devbox') {
  setHostsForTest({
    self: { id: 'mac', name: 'ada-mbp' },
    hosts,
    config: {
      defaultHost,
      hosts: [{ name: 'devbox', workspace: '/home/ada/work', command: [] }],
    },
  });
}

function renderGlyph(host: string) {
  act(() => {
    root.render(<HostGlyph thread={{ host }} />);
  });
  return container.querySelector<SVGSVGElement>('svg.host-glyph')!;
}

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(() => {
  act(() => root.unmount());
  setHostsForTest({
    self: { id: '', name: '' },
    hosts: [],
    config: { defaultHost: '', hosts: [] },
  });
  container.remove();
  vi.unstubAllGlobals();
  vi.useRealTimers();
});

it('skips RTT samples and changes only the glyph whose link went down', () => {
  const renders: string[] = [];
  const peer: HostLink = { id: 'peer', name: 'devbox', state: 'connected', synced: true };
  const other: HostLink = { ...peer, id: 'other', name: 'other' };
  configureHosts([peer, other]);
  act(() =>
    root.render(
      ['mac', 'peer', 'other'].map((host) => (
        <Profiler key={host} id={host} onRender={(id) => renders.push(id)}>
          <HostGlyph thread={{ host }} />
          <ThreadIndicator host={host} status="idle" unread={false} />
        </Profiler>
      )),
    ),
  );
  renders.length = 0;
  for (const rttMs of [30, 15, 20]) {
    act(() => configureHosts([{ ...peer, rttMs, samples: [rttMs] }, { ...other }]));
  }
  expect(renders).toEqual([]);
  act(() => configureHosts([{ ...peer, state: 'reconnecting' }, { ...other }]));
  expect(renders).toEqual(['peer']);
  expect(container.querySelector('.offline')?.getAttribute('aria-label')).toBe('devbox offline');
});

it('shares one silence clock and updates only running indicators at the threshold and recovery', () => {
  vi.useFakeTimers();
  const renders: string[] = [];
  const peer: HostLink = { id: 'peer', name: 'devbox', state: 'connected', synced: true };
  configureHosts([peer]);
  act(() =>
    root.render(
      ['idle', 'one', 'two'].map((id) => (
        <Profiler key={id} id={id} onRender={(id) => renders.push(id)}>
          <ThreadIndicator host="peer" status={id === 'idle' ? 'idle' : 'running'} unread={false} />
        </Profiler>
      )),
    ),
  );
  const spinnerTimers = vi.getTimerCount();
  act(() => configureHosts([{ ...peer, quietSince: new Date().toISOString() }]));
  expect(vi.getTimerCount()).toBe(spinnerTimers + 1);
  renders.length = 0;
  act(() => vi.advanceTimersByTime(UNRESPONSIVE_MS - 1));
  expect(renders).toEqual([]);
  act(() => vi.advanceTimersByTime(1));
  expect(renders).toEqual(['one', 'two']);
  expect(container.querySelectorAll('.host-silent')).toHaveLength(2);
  renders.length = 0;
  act(() => vi.advanceTimersByTime(5_000));
  expect(renders).toEqual([]);
  act(() => configureHosts([peer]));
  expect(renders).toEqual(['one', 'two']);
  expect(container.querySelectorAll('.host-silent')).toHaveLength(0);
  expect(vi.getTimerCount()).toBe(spinnerTimers);
});

it('renders a synced default host as quiet static default and preserves hue on non-default hosts', () => {
  configureHosts([{ id: 'peer-1', name: 'devbox', state: 'connected', synced: true }], 'devbox');
  const defaultGlyph = renderGlyph('peer-1');
  expect(defaultGlyph.classList.contains('default')).toBe(true);
  expect(defaultGlyph.classList.contains('syncing')).toBe(false);
  expect(defaultGlyph.classList.contains('offline')).toBe(false);
  expect(defaultGlyph.getAttribute('aria-label')).toBe('runs on devbox');
  expect(defaultGlyph.querySelector(`path[d="${STRIKE_PATH}"]`)).toBeNull();

  act(() => {
    configureHosts([{ id: 'peer-1', name: 'devbox', state: 'connected', synced: true }], '');
  });
  const nonDefaultGlyph = container.querySelector<SVGSVGElement>('svg.host-glyph')!;
  expect(nonDefaultGlyph.classList.contains('default')).toBe(false);
  expect(nonDefaultGlyph.classList.contains('syncing')).toBe(false);
  expect(nonDefaultGlyph.classList.contains('offline')).toBe(false);
  const expectedHue = document.createElement('span');
  expectedHue.style.color = `hsl(${hostHue('devbox')} 55% 45%)`;
  expect(nonDefaultGlyph.style.color).toBe(expectedHue.style.color);

  const localDefault = renderGlyph('mac');
  expect(localDefault.classList.contains('default')).toBe(true);
  expect(localDefault.classList.contains('syncing')).toBe(false);
  expect(localDefault.classList.contains('offline')).toBe(false);
  expect(localDefault.getAttribute('aria-label')).toBe('runs on ada-mbp');
});

it('renders connecting and unsynced hosts as syncing with accessible syncing label', () => {
  configureHosts([{ id: 'peer-1', name: 'devbox', state: 'connecting' }], 'devbox');
  const connecting = renderGlyph('peer-1');
  expect(connecting.classList.contains('syncing')).toBe(true);
  expect(connecting.classList.contains('offline')).toBe(false);
  expect(connecting.getAttribute('aria-label')).toBe('devbox syncing');
  expect(connecting.querySelector(`path[d="${STRIKE_PATH}"]`)).toBeNull();

  act(() => {
    configureHosts([{ id: 'peer-1', name: 'devbox', state: 'connected', synced: false }], 'devbox');
  });
  const catchingUp = container.querySelector<SVGSVGElement>('svg.host-glyph')!;
  expect(catchingUp.classList.contains('syncing')).toBe(true);
  expect(catchingUp.classList.contains('offline')).toBe(false);
  expect(catchingUp.getAttribute('aria-label')).toBe('devbox syncing');
  expect(catchingUp.querySelector(`path[d="${STRIKE_PATH}"]`)).toBeNull();
});

it('renders reconnecting, offline, and incompatible hosts as offline with strike-through', () => {
  configureHosts([{ id: 'peer-1', name: 'devbox', state: 'reconnecting' }], 'devbox');
  const reconnecting = renderGlyph('peer-1');
  expect(reconnecting.classList.contains('offline')).toBe(true);
  expect(reconnecting.classList.contains('syncing')).toBe(false);
  expect(reconnecting.getAttribute('aria-label')).toBe('devbox offline');
  expect(reconnecting.querySelector(`path[d="${STRIKE_PATH}"]`)).not.toBeNull();

  act(() => {
    configureHosts(
      [{ id: 'peer-1', name: 'devbox', state: 'incompatible', needsUpdate: true }],
      'devbox',
    );
  });
  const incompatible = container.querySelector<SVGSVGElement>('svg.host-glyph')!;
  expect(incompatible.classList.contains('offline')).toBe(true);
  expect(incompatible.classList.contains('syncing')).toBe(false);
  expect(incompatible.getAttribute('aria-label')).toBe('devbox offline');
  expect(incompatible.querySelector(`path[d="${STRIKE_PATH}"]`)).not.toBeNull();

  act(() => {
    configureHosts([], 'devbox');
  });
  const unlinked = renderGlyph('deadbeefcafebabe');
  expect(unlinked.classList.contains('offline')).toBe(true);
  expect(unlinked.classList.contains('syncing')).toBe(false);
  expect(unlinked.getAttribute('aria-label')).toBe('deadbeef offline');
  expect(unlinked.querySelector(`path[d="${STRIKE_PATH}"]`)).not.toBeNull();
});
