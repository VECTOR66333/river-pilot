// @vitest-environment jsdom
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { expect, it, vi } from 'vitest';
import { olderClient, UpdateSuggestion } from '../src/UpdateSuggestion';

let receive: (event: { payload: string }) => Promise<void>;
vi.mock('@tauri-apps/api/event', () => ({
  listen: async (event: string, callback: typeof receive) => {
    if (event === 'river-pilot-min-client-version') receive = callback;
    return () => {};
  },
}));
vi.mock('@tauri-apps/api/app', () => ({ getVersion: async () => '2.9.1' }));

it.each([
  ['2.9.1', '2.10.0', true],
  ['1.0.0-beta.3', '1.0.0', true],
  ['2.0.0+build.3', '2.0.0+build.4', false],
  ['1.0.0', '1.0.0-rc.5', false],
  ['3.0.0', '1.0.0', false],
  ['0.0.0-dev', '1.0.0', false],
  ['0.0.0+261214-ffffffff.main', '0.0.0+261215-01234567', true],
  ['0.0.0+261214-00000000', '0.0.0+261214-ffffffff.main', false],
  ['0.0.0+261214-12345678', '1.0.0', false],
  ['0.0.0+261214-12345678', '0.0.0+261399-12345678', false],
  ['broken', '9.0.0', false],
  ['1.0.0', '9.0', false],
  ['1.0.0', '999999999999999999999999.0.0', false],
  ['1.0.0', '', false],
])('compares %s with minimum %s', (current, minimum, older) => {
  expect(olderClient(current, minimum)).toBe(older);
});

it('only checks for updates on request and stays dismissed on repeated responses', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const host = document.createElement('div');
  const root = createRoot(host);
  const check = vi.fn();
  const emit = (payload: string) => act(async () => receive({ payload }));
  try {
    await act(async () => root.render(<UpdateSuggestion checkUpdate={check} />));
    await emit('not-a-version');
    await emit('2.9.1');
    expect(host.childElementCount).toBe(0);
    await emit('2.10.0');
    const buttons = host.querySelectorAll('button');
    expect(buttons).toHaveLength(2);
    expect(check).not.toHaveBeenCalled();
    await act(async () => buttons[0].click());
    expect(check).toHaveBeenCalledTimes(1);
    await act(async () => buttons[1].click());
    await emit('2.10.0');
    expect(host.childElementCount).toBe(0);
  } finally {
    await act(async () => root.unmount());
    vi.unstubAllGlobals();
  }
});
