// @vitest-environment jsdom
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, test, vi } from 'vitest';
import { clearMocks } from '@tauri-apps/api/mocks';
import { Catalog } from '../src/lab/Catalog';
import { scenes } from '../src/lab/scenes';
import { installHost } from '../src/lab/host';
import { SETTINGS_PAGES } from '../src/Settings';

function show(search = '') {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  history.replaceState(null, '', `/lab.html${search}`);
  const root = createRoot(document.body.appendChild(document.createElement('div')));
  act(() => root.render(<Catalog />));
  return () => act(() => root.unmount());
}

afterEach(() => {
  clearMocks();
  document.body.replaceChildren();
  vi.unstubAllGlobals();
});

const links = () =>
  Array.from(
    document.querySelectorAll<HTMLAnchorElement>('.lab-card[href]'),
    (a) => new URL(a.href).searchParams,
  );

test('all scenes are reachable exactly once and cover every Settings page', () => {
  const unmount = show();
  expect(
    links()
      .map((link) => link.get('scene'))
      .sort(),
  ).toEqual(Object.keys(scenes).sort());
  const pages = Object.values(scenes).flatMap((scene) =>
    'settingsPage' in scene && scene.settingsPage ? [scene.settingsPage] : [],
  );
  expect([...new Set(pages)].sort()).toEqual([...SETTINGS_PAGES].sort());
  unmount();
});

test('filters combine across group and name, and empty results can be cleared without losing display settings', () => {
  const unmount = show('?q=brief&group=Conversation&width=480&theme=light&palette=mac');
  expect(links()).toHaveLength(0);
  act(() => document.querySelector<HTMLButtonElement>('[role="status"] button')!.click());
  expect(links()).toHaveLength(Object.keys(scenes).length);
  const group = document.querySelector<HTMLSelectElement>('select[aria-label="Group"]')!;
  act(() => {
    group.value = 'Workspace';
    group.dispatchEvent(new Event('change', { bubbles: true }));
  });
  expect(links().map((link) => link.get('scene'))).toContain('brief');
  expect(links().map((link) => link.get('scene'))).not.toContain('approval');
  for (const link of links())
    expect(Object.fromEntries(link)).toMatchObject({
      width: '480',
      theme: 'light',
      palette: 'mac',
    });
  expect(new URLSearchParams(location.search).get('group')).toBe('Workspace');
  unmount();
});

test('acting on an approval advances the sample queue and reset restores it', async () => {
  const host = installHost(scenes.threads);
  const unmount = show('?components=1&q=approval');
  const approval = () => document.querySelector<HTMLElement>('.approval-card')!.dataset.approval;
  const first = approval();
  expect(first).toBeTruthy();
  await act(async () =>
    document.querySelector<HTMLButtonElement>('.approval-actions .primary')!.click(),
  );
  expect(approval()).not.toBe(first);
  act(() => document.querySelector<HTMLButtonElement>('.lab-controls button')!.click());
  expect(approval()).toBe(first);
  expect([...host.unanswered]).toEqual([]);
  unmount();
});
