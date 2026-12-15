// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { act, createElement } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';
import { BrowserPage } from '../src/BrowserPage';
import { applyPalette, choosePalette, palettes } from '../src/colorTheme';
import { closeAllTaggedBrowserTabs, reconcileStaleTaggedBrowserTabs } from '../src/linkActions';
import { deleteLocalHistory, followHistory } from '../src/localHistory';
import { reloadAfterSaving } from '../src/reload';
import { contrast, rgb, TEXT_CONTRAST } from '../src/themeContrast';
import {
  browserTab,
  clearSessionWorkspaces,
  CLOSE_WORKSPACE_BROWSER_TAG,
  emptyWorkspace,
  loadWorkspace,
  OPEN_WORKSPACE_BROWSER,
  openTab,
  persistableWorkspace,
  registerTaggedBrowserTab,
  rememberWorkspace,
  restorableTab,
  type WorkspaceBrowserCloseTagRequest,
  type WorkspaceBrowserRequest,
} from '../src/workspace';
import { awardDopamine, dopamineSnapshot, resetDopamineForTest } from '../src/zoomer/dopamine';
import {
  BRAINROT_PRESETS,
  launchSideBrowserPreset,
  normalizePresetUrl,
  ZOOMER_BROWSER_TAG,
} from '../src/zoomer/presets';
import { zoomerSound } from '../src/zoomer/sound';
import { chooseZoomerVersion, zoomerVersion } from '../src/zoomer/version';

const native = vi.hoisted(() => ({ setEffects: vi.fn(), clearEffects: vi.fn() }));
vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn().mockResolvedValue(undefined) }));
vi.mock('@tauri-apps/api/event', () => ({
  listen: vi.fn().mockResolvedValue(() => undefined),
}));
vi.mock('@tauri-apps/api/window', () => ({
  getCurrentWindow: () => native,
  Effect: { Sidebar: 'sidebar' },
  EffectState: { FollowsWindowActiveState: 'followsWindowActiveState' },
}));
vi.mock('../src/workspace', async (importOriginal) => {
  const actual = await importOriginal<typeof import('../src/workspace')>();
  return {
    ...actual,
    supportsInternalBrowser: () => true,
  };
});

beforeEach(() => {
  vi.mocked(invoke).mockResolvedValue(undefined);
  vi.mocked(listen).mockResolvedValue(() => undefined);
  native.setEffects.mockResolvedValue(undefined);
  native.clearEffects.mockResolvedValue(undefined);
  const storage = new Map<string, string>();
  vi.stubGlobal('localStorage', {
    getItem: (key: string) => storage.get(key) ?? null,
    setItem: (key: string, value: string) => storage.set(key, value),
    removeItem: (key: string) => storage.delete(key),
    clear: () => storage.clear(),
  });
  const session = new Map<string, string>();
  vi.stubGlobal('sessionStorage', {
    getItem: (key: string) => session.get(key) ?? null,
    setItem: (key: string, value: string) => session.set(key, value),
    removeItem: (key: string) => session.delete(key),
    clear: () => session.clear(),
  });
  clearSessionWorkspaces();
  resetDopamineForTest();
});

afterEach(() => {
  applyPalette('river-pilot');
  delete document.documentElement.dataset.palette;
  delete document.documentElement.dataset.theme;
  delete document.documentElement.dataset.zoomerVersion;
  delete document.documentElement.dataset.zoomerBg;
  document.body.innerHTML = '';
  vi.useRealTimers();
  vi.resetAllMocks();
  vi.unstubAllGlobals();
});

describe('zoomer mode 🚀 theme', () => {
  test('is registered in palettes as a solid built-in theme and lazy-loads zoomer.css', () => {
    const entry = palettes.find((p) => p.id === 'zoomer');
    expect(entry).toBeDefined();
    expect(entry?.name).toBe('zoomer mode 🚀');
    expect(entry?.glass).toBe(false);

    const mountSrc = readFileSync(resolve(import.meta.dirname, '../src/mount.tsx'), 'utf8');
    expect(mountSrc).not.toContain('zoomer.css');
  });

  test('mounts controls, marquee, stimulation dock, backdrop, and 6X surround, and tears down synchronously', async () => {
    applyPalette('zoomer');

    await vi.waitFor(() => {
      expect(document.querySelector('.zoomer-controls')).not.toBeNull();
    });
    expect(document.documentElement.dataset.palette).toBe('zoomer');
    expect(document.documentElement.dataset.zoomerVersion).toBe('max');
    expect(document.querySelector('.zoomer-marquee')).not.toBeNull();
    expect(document.querySelector('.zoomer-dock')).not.toBeNull();
    expect(document.querySelector('.zoomer-confetti')).not.toBeNull();
    expect(document.querySelector('.zoomer-reaction-stream')).not.toBeNull();
    expect(document.querySelector('.zoomer-backdrop')).not.toBeNull();
    expect('zoomerBg' in document.documentElement.dataset).toBe(true);
    expect(document.querySelectorAll('.zoomer-max-panel canvas')).toHaveLength(2);
    expect(document.querySelectorAll('.zoomer-sfx-pad')).toHaveLength(10);
    expect(document.querySelectorAll('.zoomer-pod')).toHaveLength(5);

    // Switching to MILD SLOP hides the marquee, dock, backdrop, and all peripheral pods.
    chooseZoomerVersion('mild');
    expect(zoomerVersion()).toBe('mild');
    expect(document.querySelector<HTMLElement>('.zoomer-marquee')?.hidden).toBe(true);
    expect(document.querySelector<HTMLElement>('.zoomer-dock')?.hidden).toBe(true);
    expect(document.querySelector<HTMLElement>('.zoomer-backdrop')?.hidden).toBe(true);
    for (const pod of document.querySelectorAll<HTMLElement>('.zoomer-pod')) {
      expect(pod.hidden).toBe(true);
    }

    // Switching off Zoomer Mode tears down synchronously (no async wait needed once loaded).
    applyPalette('river-pilot');
    expect(document.documentElement.dataset.zoomerVersion).toBeUndefined();
    expect('zoomerBg' in document.documentElement.dataset).toBe(false);
    expect(document.querySelector('.zoomer-controls')).toBeNull();
    expect(document.querySelector('.zoomer-marquee')).toBeNull();
    expect(document.querySelector('.zoomer-dock')).toBeNull();
    expect(document.querySelector('.zoomer-confetti')).toBeNull();
    expect(document.querySelector('.zoomer-reaction-stream')).toBeNull();
    expect(document.querySelector('.zoomer-backdrop')).toBeNull();
    expect(document.querySelectorAll('.zoomer-pod')).toHaveLength(0);
  });

  test('tracks Dopamine XP, combo streaks, and level-ups', () => {
    expect(dopamineSnapshot().xp).toBe(0);
    expect(dopamineSnapshot().level).toBe(1);

    awardDopamine(25, { kind: 'prompt' });
    awardDopamine(10, { kind: 'tool' });
    const mid = dopamineSnapshot();
    expect(mid.xp).toBe(35);
    expect(mid.combo).toBe(2);
    expect(mid.prompts).toBe(1);
    expect(mid.tools).toBe(1);

    awardDopamine(150, { kind: 'done' });
    const after = dopamineSnapshot();
    expect(after.level).toBeGreaterThanOrEqual(2);
    expect(after.combo).toBe(3);
  });

  test('validates preset URLs, tags Zoomer-opened browser tabs, and closes them on teardown', async () => {
    expect(normalizePresetUrl('javascript:alert(1)')).toBeNull();
    expect(normalizePresetUrl('poki.com/en/g/subway-surfers')).toBe(
      'https://poki.com/en/g/subway-surfers',
    );

    const opened: WorkspaceBrowserRequest[] = [];
    const closed: WorkspaceBrowserCloseTagRequest[] = [];
    const onOpen = (event: Event) => {
      event.preventDefault();
      opened.push((event as CustomEvent<WorkspaceBrowserRequest>).detail);
    };
    const onClose = (event: Event) => {
      closed.push((event as CustomEvent<WorkspaceBrowserCloseTagRequest>).detail);
    };
    window.addEventListener(OPEN_WORKSPACE_BROWSER, onOpen);
    window.addEventListener(CLOSE_WORKSPACE_BROWSER_TAG, onClose);
    try {
      expect(launchSideBrowserPreset(BRAINROT_PRESETS[0]!.url)).toBe(true);
      expect(opened).toHaveLength(1);
      expect(opened[0]?.url).toBe(BRAINROT_PRESETS[0]!.url);
      expect(opened[0]?.ephemeralTag).toBe(ZOOMER_BROWSER_TAG);

      // Hover preview (river-pilot-palette !== 'zoomer') must not auto-open browser tabs.
      localStorage.setItem('river-pilot-zoomer-auto-browser', 'on');
      applyPalette('zoomer');
      await vi.waitFor(() => {
        expect(document.querySelector('.zoomer-pill-accent')).not.toBeNull();
      });
      expect(opened).toHaveLength(1);

      const quickBtn = document.querySelector<HTMLButtonElement>('.zoomer-pill-accent');
      quickBtn!.click();
      expect(opened).toHaveLength(2);
      expect(opened[1]?.ephemeralTag).toBe(ZOOMER_BROWSER_TAG);
      expect(document.querySelector<HTMLElement>('.zoomer-dock')?.dataset.side).toBe('left');

      // Switching away closes Zoomer-tagged browser tabs synchronously.
      registerTaggedBrowserTab(ZOOMER_BROWSER_TAG, 'thread-current', 'browser:current-zoomer');
      applyPalette('river-pilot');
      expect(closed).toContainEqual(
        expect.objectContaining({ tag: ZOOMER_BROWSER_TAG, ids: ['browser:current-zoomer'] }),
      );
    } finally {
      window.removeEventListener(OPEN_WORKSPACE_BROWSER, onOpen);
      window.removeEventListener(CLOSE_WORKSPACE_BROWSER_TAG, onClose);
    }
  });

  test('closes Zoomer-owned browser tabs across thread switches (A -> B -> disable -> A) and excludes them from reload/navigation persistence', async () => {
    vi.mocked(invoke).mockClear();
    const userTab = browserTab('https://example.com/docs');
    const zoomerTab = browserTab(BRAINROT_PRESETS[0]!.url, ZOOMER_BROWSER_TAG);
    const threadAKey = 'river-pilot-workspace-thread-a';
    const threadAClosedKey = 'river-pilot-workspace-closed-thread-a';

    // Thread A has a pre-existing user browser tab plus a newly created Zoomer stimulation tab.
    const stateA = openTab(openTab(emptyWorkspace, userTab), zoomerTab);
    // Ephemeral Zoomer tabs are stripped before localStorage persistence while user tabs persist.
    const persistedA = persistableWorkspace(stateA);
    expect(persistedA.tabs.map((t) => t.id)).toEqual([userTab.id]);
    localStorage.setItem(threadAKey, JSON.stringify(persistedA));
    rememberWorkspace('thread-a', stateA);
    localStorage.setItem(threadAClosedKey, JSON.stringify([zoomerTab]));

    // Within the same session while Zoomer is active, switching back to A still sees both tabs.
    expect(
      loadWorkspace('thread-a', localStorage.getItem(threadAKey)).tabs.map((t) => t.id),
    ).toEqual([userTab.id, zoomerTab.id]);

    applyPalette('zoomer');
    await vi.waitFor(() => {
      expect(document.querySelector('.zoomer-controls')).not.toBeNull();
    });
    registerTaggedBrowserTab(ZOOMER_BROWSER_TAG, 'thread-a', zoomerTab.id);
    // While registered and active in the same session, live navigation accepts the Zoomer tab.
    expect(restorableTab(zoomerTab)).toBe(true);

    // Simulate switching to Thread B (Thread A's RecordPane is unmounted) and disabling Zoomer Mode.
    applyPalette('river-pilot');

    // Native browser_close is issued for Thread A's Zoomer tab even while Thread A is inactive.
    expect(vi.mocked(invoke)).toHaveBeenCalledWith(
      'browser_close',
      expect.objectContaining({ id: zoomerTab.id }),
    );
    expect(vi.mocked(invoke)).not.toHaveBeenCalledWith(
      'browser_close',
      expect.objectContaining({ id: userTab.id }),
    );

    // Returning to Thread A: session overlay, localStorage, and closed-tabs list no longer contain zoomerTab,
    // navigation restoration refuses zoomerTab, and the pre-existing userTab is preserved intact.
    const restoredA = loadWorkspace('thread-a', localStorage.getItem(threadAKey));
    expect(restoredA.tabs.map((t) => t.id)).toEqual([userTab.id]);
    expect(JSON.parse(localStorage.getItem(threadAClosedKey) ?? '[]')).toEqual([]);
    expect(restorableTab(zoomerTab)).toBe(false);
    expect(restorableTab(userTab)).toBe(true);

    // Simulate a full window reload while Zoomer was selected: session state clears,
    // only ordinary user browser tabs survive, and no ownerless Zoomer tab resurrects.
    const zoomerTab2 = browserTab(BRAINROT_PRESETS[1]!.url, ZOOMER_BROWSER_TAG);
    registerTaggedBrowserTab(ZOOMER_BROWSER_TAG, 'thread-a', zoomerTab2.id);
    expect(restorableTab(zoomerTab2)).toBe(true);
    const stateBeforeReload = openTab(openTab(emptyWorkspace, userTab), zoomerTab2);
    localStorage.setItem(threadAKey, JSON.stringify(persistableWorkspace(stateBeforeReload)));
    rememberWorkspace('thread-a', stateBeforeReload);
    clearSessionWorkspaces();
    const afterReload = loadWorkspace('thread-a', localStorage.getItem(threadAKey));
    expect(afterReload.tabs.map((t) => t.id)).toEqual([userTab.id]);
    expect(restorableTab(zoomerTab2)).toBe(false);
    expect(restorableTab(userTab)).toBe(true);
  });

  test('cancels Pop-It reset timer on teardown so detached bubbles are never mutated', async () => {
    applyPalette('zoomer');
    await vi.waitFor(() => {
      expect(document.querySelectorAll('.zoomer-pop-bubble')).toHaveLength(16);
    });
    vi.useFakeTimers();
    const bubbles = [...document.querySelectorAll<HTMLButtonElement>('.zoomer-pop-bubble')];
    for (const b of bubbles) b.click();
    expect(bubbles.every((b) => b.dataset.popped === 'true')).toBe(true);

    // Tear down before the 360ms board-reset timeout fires.
    applyPalette('river-pilot');
    vi.advanceTimersByTime(1000);
    expect(bubbles.every((b) => b.dataset.popped === 'true')).toBe(true);
  });

  test('persists sound preferences, blocks audio off-theme, and bounds clock-jump catch-up', async () => {
    let createdContexts = 0;
    let nodeAllocations = 0;
    class FakeAudioContext {
      state: AudioContextState = 'running';
      currentTime = 0;
      sampleRate = 44100;
      destination = {};
      constructor() {
        createdContexts += 1;
      }
      createGain() {
        nodeAllocations += 1;
        return {
          gain: {
            value: 1,
            setValueAtTime: vi.fn(),
            linearRampToValueAtTime: vi.fn(),
            exponentialRampToValueAtTime: vi.fn(),
          },
          connect: vi.fn().mockReturnThis(),
        };
      }
      createOscillator() {
        nodeAllocations += 1;
        return {
          type: 'sine',
          frequency: {
            setValueAtTime: vi.fn(),
            exponentialRampToValueAtTime: vi.fn(),
            linearRampToValueAtTime: vi.fn(),
          },
          detune: { setValueAtTime: vi.fn() },
          connect: vi.fn().mockReturnThis(),
          start: vi.fn(),
          stop: vi.fn(),
        };
      }
      createBiquadFilter() {
        nodeAllocations += 1;
        return {
          type: 'lowpass',
          frequency: { setValueAtTime: vi.fn(), exponentialRampToValueAtTime: vi.fn() },
          Q: { setValueAtTime: vi.fn() },
          connect: vi.fn().mockReturnThis(),
        };
      }
      createDynamicsCompressor() {
        nodeAllocations += 1;
        return {
          threshold: { value: 0 },
          knee: { value: 0 },
          ratio: { value: 0 },
          attack: { value: 0 },
          release: { value: 0 },
          connect: vi.fn().mockReturnThis(),
        };
      }
      createWaveShaper() {
        nodeAllocations += 1;
        return { curve: null, connect: vi.fn().mockReturnThis() };
      }
      createBuffer(_ch: number, len: number) {
        return { getChannelData: () => new Float32Array(len) };
      }
      createBufferSource() {
        nodeAllocations += 1;
        return { buffer: null, connect: vi.fn().mockReturnThis(), start: vi.fn(), stop: vi.fn() };
      }
      resume = vi.fn().mockResolvedValue(undefined);
      suspend = vi.fn().mockResolvedValue(undefined);
      close = vi.fn().mockResolvedValue(undefined);
    }

    let latestCtx: FakeAudioContext | undefined;
    vi.stubGlobal(
      'AudioContext',
      class extends FakeAudioContext {
        constructor() {
          super();
          // eslint-disable-next-line @typescript-eslint/no-this-alias
          latestCtx = this;
        }
      },
    );

    // Off-theme: no AudioContext may be constructed even if play/unlock are called.
    expect(zoomerSound.enabled()).toBe(true);
    expect(zoomerSound.volume()).toBe(0.85);
    expect(zoomerSound.bed()).toBe('phonk');
    zoomerSound.unlock();
    zoomerSound.play('boom');
    expect(createdContexts).toBe(0);

    // Preference writes still work cleanly.
    expect(zoomerSound.cycleBed()).toBe('hyperpop');
    zoomerSound.setBed('phonk');
    zoomerSound.setVolume(0.4);
    expect(zoomerSound.volume()).toBeCloseTo(0.4, 2);
    zoomerSound.setTypingEnabled(false);
    expect(zoomerSound.typingEnabled()).toBe(false);

    // Activate Zoomer Mode and test bounded catch-up across a 60s clock jump.
    applyPalette('zoomer');
    await vi.waitFor(() => {
      expect(document.querySelector('.zoomer-controls')).not.toBeNull();
    });
    vi.useFakeTimers();
    zoomerSound.unlock();
    expect(createdContexts).toBe(1);
    nodeAllocations = 0;

    // Simulate a 60-second main-thread stall / audio clock jump.
    latestCtx!.currentTime = 60;
    vi.advanceTimersByTime(60);
    expect(nodeAllocations).toBeLessThan(60);

    // Switch away synchronously: immediate pointerdown must NOT create or play audio.
    const beforeSwitch = createdContexts;
    applyPalette('river-pilot');
    const fakeBtn = document.createElement('button');
    fakeBtn.className = 'primary';
    document.body.append(fakeBtn);
    fakeBtn.dispatchEvent(new Event('pointerdown', { bubbles: true }));
    zoomerSound.play('coin');
    expect(createdContexts).toBe(beforeSwitch);
  });

  test('all white-foreground gradient stops in zoomer.css meet >= 4.5:1 WCAG contrast', () => {
    const css = readFileSync(resolve(import.meta.dirname, '../src/zoomer.css'), 'utf8');
    const white = rgb('#ffffff');
    const slopMatch = /--zoomer-slop-grad:\s*linear-gradient\(([^)]+)\)/.exec(css);
    expect(slopMatch).not.toBeNull();
    const warnMatch = /\.zoomer-xp-toast-warn\s*\{[^}]*linear-gradient\(([^)]+)\)/.exec(css);
    expect(warnMatch).not.toBeNull();
    const marqueeMatch = /\.zoomer-marquee\s*\{[^}]*linear-gradient\(([^)]+)\)/.exec(css);
    expect(marqueeMatch).not.toBeNull();

    for (const gradient of [slopMatch![1]!, warnMatch![1]!, marqueeMatch![1]!]) {
      const hexes = gradient.match(/#[0-9a-f]{6}/gi) ?? [];
      expect(hexes.length).toBeGreaterThanOrEqual(2);
      for (const hex of hexes) {
        expect(contrast(white, rgb(hex))).toBeGreaterThanOrEqual(TEXT_CONTRAST);
      }
    }
  });

  test('pauses and hides peripheral pods on narrow viewports or during first-run setup', async () => {
    vi.stubGlobal('matchMedia', (query: string) => ({
      matches: query.includes('max-width: 960px'),
      media: query,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
    }));

    applyPalette('zoomer');
    await vi.waitFor(() => {
      expect(document.querySelectorAll('.zoomer-pod')).toHaveLength(5);
    });
    for (const pod of document.querySelectorAll<HTMLElement>('.zoomer-pod')) {
      expect(pod.hidden).toBe(true);
    }
  });

  test('never activates or leaves artifacts when wearing any non-zoomer theme', async () => {
    for (const id of ['mac', 'river-pilot', 'sakura', 'clearwater', 'sortie'] as const) {
      applyPalette(id);
    }
    await new Promise((resolve) => setTimeout(resolve, 40));
    expect(document.documentElement.dataset.zoomerVersion).toBeUndefined();
    expect('zoomerBg' in document.documentElement.dataset).toBe(false);
    expect(document.querySelector('.zoomer-controls')).toBeNull();
    expect(document.querySelector('.zoomer-marquee')).toBeNull();
    expect(document.querySelector('.zoomer-dock')).toBeNull();
    expect(document.querySelector('.zoomer-backdrop')).toBeNull();
    expect(document.querySelector('.zoomer-confetti')).toBeNull();
    expect(document.querySelector('.zoomer-reaction-stream')).toBeNull();
    expect(document.querySelectorAll('.zoomer-pod')).toHaveLength(0);
  });

  test('closes Zoomer-owned native browser pages on Reload Window and reconciles stale pages on hard reload', async () => {
    vi.mocked(invoke).mockClear();
    const userTab = browserTab('https://example.com/user');
    const zoomerTab1 = browserTab(BRAINROT_PRESETS[0]!.url, ZOOMER_BROWSER_TAG);
    registerTaggedBrowserTab(ZOOMER_BROWSER_TAG, 'thread-a', zoomerTab1.id);

    // 1. Reload Window (`reloadAfterSaving`) closes owned native pages before reloading.
    const reload = vi.fn();
    await reloadAfterSaving(reload, async () => undefined);
    expect(vi.mocked(invoke)).toHaveBeenCalledWith(
      'browser_close',
      expect.objectContaining({ id: zoomerTab1.id }),
    );
    expect(vi.mocked(invoke)).not.toHaveBeenCalledWith(
      'browser_close',
      expect.objectContaining({ id: userTab.id }),
    );
    expect(reload).toHaveBeenCalledOnce();

    // 2. Hard reload (module memory cleared while sessionStorage survives) still closes orphaned pages on boot.
    vi.mocked(invoke).mockClear();
    const zoomerTab2 = browserTab(BRAINROT_PRESETS[1]!.url, ZOOMER_BROWSER_TAG);
    registerTaggedBrowserTab(ZOOMER_BROWSER_TAG, 'thread-a', zoomerTab2.id);
    clearSessionWorkspaces();
    reconcileStaleTaggedBrowserTabs();
    expect(vi.mocked(invoke)).toHaveBeenCalledWith(
      'browser_close',
      expect.objectContaining({ id: zoomerTab2.id }),
    );
    expect(vi.mocked(invoke)).not.toHaveBeenCalledWith(
      'browser_close',
      expect.objectContaining({ id: userTab.id }),
    );
  });

  test('keeps Zoomer overlays strictly below modal-backdrop (z-index < 10) and hides pods during dialogs', async () => {
    const css = readFileSync(resolve(import.meta.dirname, '../src/zoomer.css'), 'utf8');
    for (const selector of [
      '\\.zoomer-controls',
      '\\.zoomer-marquee',
      '\\.zoomer-dock',
      '\\.zoomer-pod',
      '\\.zoomer-confetti',
      '\\.zoomer-reaction-stream',
      '\\.zoomer-toast-host',
    ]) {
      const match = new RegExp(`${selector}\\s*\\{[^}]*z-index:\\s*(\\d+)`).exec(css);
      expect(match, `expected z-index for ${selector}`).not.toBeNull();
      expect(Number(match![1])).toBeLessThan(10);
    }

    const modal = document.createElement('div');
    modal.className = 'modal-backdrop';
    document.body.append(modal);

    applyPalette('zoomer');
    await vi.waitFor(() => {
      expect(document.querySelectorAll('.zoomer-pod')).toHaveLength(5);
    });
    for (const pod of document.querySelectorAll<HTMLElement>('.zoomer-pod')) {
      expect(pod.hidden).toBe(true);
    }
  });

  test('snaps dock right and clears left-side pods when opening side browser in a mirrored layout', async () => {
    const app = document.createElement('div');
    app.className = 'app';
    app.dataset.mirror = 'true';
    const pane = document.createElement('aside');
    pane.className = 'document-pane';
    app.append(pane);
    document.body.append(app);

    const acceptOpen = (event: Event) => event.preventDefault();
    window.addEventListener(OPEN_WORKSPACE_BROWSER, acceptOpen);
    try {
      applyPalette('zoomer');
      await vi.waitFor(() => {
        expect(document.querySelector('.zoomer-pill-accent')).not.toBeNull();
      });
      const quickBtn = document.querySelector<HTMLButtonElement>('.zoomer-pill-accent')!;
      quickBtn.click();

      // Workspace pane is on the left in mirrored layout, so dock moves right and left pods clear.
      expect(document.querySelector<HTMLElement>('.zoomer-dock')?.dataset.side).toBe('right');
      expect(document.querySelector<HTMLElement>('.zoomer-pod-bl')?.hidden).toBe(true);
      expect(document.querySelector<HTMLElement>('.zoomer-pod-ml')?.hidden).toBe(true);
      expect(document.querySelector<HTMLElement>('.zoomer-pod-ul')?.hidden).toBe(true);
      expect(document.querySelector<HTMLElement>('.zoomer-pod-tr')?.hidden).toBe(false);
    } finally {
      window.removeEventListener(OPEN_WORKSPACE_BROWSER, acceptOpen);
    }
  });

  test('BrowserPage restores native browser_show when an overlapping Zoomer dock closes or switches to MILD SLOP', async () => {
    vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
    vi.stubGlobal(
      'ResizeObserver',
      class {
        observe = vi.fn();
        disconnect = vi.fn();
      },
    );
    const rect = (left: number, top: number, width: number, height: number): DOMRect =>
      ({
        left,
        top,
        width,
        height,
        right: left + width,
        bottom: top + height,
        x: left,
        y: top,
        toJSON: () => ({}),
      }) as DOMRect;

    applyPalette('zoomer');
    await vi.waitFor(() => {
      expect(document.querySelector('.zoomer-dock')).not.toBeNull();
    });
    const dock = document.querySelector<HTMLElement>('.zoomer-dock')!;
    dock.getBoundingClientRect = () => (dock.hidden ? rect(0, 0, 0, 0) : rect(620, 400, 280, 360));
    for (const pod of document.querySelectorAll<HTMLElement>('.zoomer-pod')) {
      pod.getBoundingClientRect = () => rect(0, 0, 0, 0);
    }

    const host = document.createElement('div');
    document.body.append(host);
    const root = createRoot(host);
    const tab = browserTab('https://example.com/subway');
    vi.mocked(invoke).mockClear();

    await act(async () => {
      root.render(
        createElement(BrowserPage, {
          tab,
          active: true,
          update: () => undefined,
          fail: () => undefined,
        }),
      );
    });
    const frame = host.querySelector<HTMLElement>('.browser-frame')!;
    frame.getBoundingClientRect = () => rect(600, 100, 400, 600);

    // Dock overlaps frame -> browser_hide is requested.
    window.dispatchEvent(new Event('resize'));
    await vi.waitFor(() => {
      expect(vi.mocked(invoke)).toHaveBeenCalledWith(
        'browser_hide',
        expect.objectContaining({ id: tab.id }),
      );
    });

    // Closing the dock toggles `hidden` -> MutationObserver triggers browser_show recovery.
    vi.mocked(invoke).mockClear();
    dock.querySelector<HTMLButtonElement>('[aria-label="Hide Stimulation Dock"]')!.click();
    await vi.waitFor(() => {
      expect(vi.mocked(invoke)).toHaveBeenCalledWith(
        'browser_show',
        expect.objectContaining({ id: tab.id }),
      );
    });

    // Re-opening dock hides browser again, and switching to MILD SLOP restores browser_show.
    vi.mocked(invoke).mockClear();
    document
      .querySelector<HTMLButtonElement>('[title="Toggle Split-Screen Stimulation Dock"]')!
      .click();
    await vi.waitFor(() => {
      expect(vi.mocked(invoke)).toHaveBeenCalledWith(
        'browser_hide',
        expect.objectContaining({ id: tab.id }),
      );
    });

    vi.mocked(invoke).mockClear();
    chooseZoomerVersion('mild');
    await vi.waitFor(() => {
      expect(vi.mocked(invoke)).toHaveBeenCalledWith(
        'browser_show',
        expect.objectContaining({ id: tab.id }),
      );
    });

    await act(async () => root.unmount());
    host.remove();
  });

  test('closes inactive Zoomer native browser pages during history deletion and startup followHistory before clearing sessionStorage', async () => {
    vi.mocked(invoke).mockClear();
    const userTab = browserTab('https://example.com/user-docs');
    const zoomerTab1 = browserTab(BRAINROT_PRESETS[0]!.url, ZOOMER_BROWSER_TAG);
    registerTaggedBrowserTab(ZOOMER_BROWSER_TAG, 'inactive-thread-a', zoomerTab1.id);

    // 1. deleteLocalHistory invokes beforeReload (closeAllTaggedBrowserTabs) before reloading.
    const reload = vi.fn();
    await deleteLocalHistory({
      ask: async () => undefined,
      linked: async () => ({ root: '/tmp/data' }),
      state: async () => ({
        answers: true,
        root: '/tmp/data',
        record: { id: 'del-1', state: 'done', serving: true, scope: 'history' },
      }),
      ensure: async () => undefined,
      seal: async () => undefined,
      unseal: async () => undefined,
      beforeReload: closeAllTaggedBrowserTabs,
      reload,
      id: 'del-1',
      wait: async () => undefined,
    });
    expect(vi.mocked(invoke)).toHaveBeenCalledWith(
      'browser_close',
      expect.objectContaining({ id: zoomerTab1.id }),
    );
    expect(vi.mocked(invoke)).not.toHaveBeenCalledWith(
      'browser_close',
      expect.objectContaining({ id: userTab.id }),
    );
    expect(reload).toHaveBeenCalledOnce();

    // 2. Startup followHistory drains & closes stale ephemeral tabs BEFORE clearing sessionStorage.
    vi.mocked(invoke).mockClear();
    const zoomerTab2 = browserTab(BRAINROT_PRESETS[1]!.url, ZOOMER_BROWSER_TAG);
    registerTaggedBrowserTab(ZOOMER_BROWSER_TAG, 'inactive-thread-b', zoomerTab2.id);
    clearSessionWorkspaces();
    const closedInStartup: string[] = [];
    await followHistory({
      state: async () => ({
        answers: true,
        record: { id: 'del-2', state: 'done', serving: true, scope: 'everything' },
      }),
      ensure: async () => undefined,
      retry: async () => undefined,
      clearCompose: async () => undefined,
      unseal: async () => undefined,
      closeBrowser: async (id) => {
        closedInStartup.push(id);
      },
      render: () => undefined,
      wait: async () => undefined,
    });
    expect(closedInStartup).toEqual([zoomerTab2.id]);
  });

  test('hovering zoomer stays isolated while clicking to commit triggers enabled auto-open', async () => {
    const app = document.createElement('div');
    app.className = 'app';
    const pane = document.createElement('aside');
    pane.className = 'document-pane';
    app.append(pane);
    document.body.append(app);

    localStorage.setItem('river-pilot-palette', 'river-pilot');
    localStorage.setItem('river-pilot-zoomer-auto-browser', 'on');

    const opened: WorkspaceBrowserRequest[] = [];
    const onOpen = (event: Event) => {
      event.preventDefault();
      opened.push((event as CustomEvent<WorkspaceBrowserRequest>).detail);
    };
    window.addEventListener(OPEN_WORKSPACE_BROWSER, onOpen);
    try {
      // Hover preview loads Zoomer runtime while saved palette is still river-pilot -> no auto-open.
      applyPalette('zoomer');
      await vi.waitFor(() => {
        expect(document.querySelector('.zoomer-dock')).not.toBeNull();
      });
      expect(opened).toHaveLength(0);

      // Clicking commits Zoomer selection while runtime is already mounted -> auto-open fires once.
      choosePalette('zoomer');
      expect(opened).toHaveLength(1);
      expect(opened[0]?.url).toBe(BRAINROT_PRESETS[0]!.url);
      expect(opened[0]?.ephemeralTag).toBe(ZOOMER_BROWSER_TAG);
    } finally {
      window.removeEventListener(OPEN_WORKSPACE_BROWSER, onOpen);
    }
  });

  test('retries auto-open across delayed startup (> 500ms) until RecordPane listener accepts it exactly once', async () => {
    const app = document.createElement('div');
    app.className = 'app';
    document.body.append(app);

    localStorage.setItem('river-pilot-palette', 'zoomer');
    localStorage.setItem('river-pilot-zoomer-auto-browser', 'on');

    vi.useFakeTimers();
    applyPalette('zoomer');
    // Flush dynamic imports while no RecordPane listener exists yet.
    await vi.advanceTimersByTimeAsync(1200);
    expect(document.querySelector('.zoomer-dock')).not.toBeNull();

    // Now RecordPane mounts after > 1s of delayed startup and registers its listener.
    const opened: WorkspaceBrowserRequest[] = [];
    const onOpen = (event: Event) => {
      event.preventDefault();
      opened.push((event as CustomEvent<WorkspaceBrowserRequest>).detail);
    };
    window.addEventListener(OPEN_WORKSPACE_BROWSER, onOpen);
    try {
      await vi.advanceTimersByTimeAsync(1600);
      expect(opened).toHaveLength(1);
      expect(opened[0]?.url).toBe(BRAINROT_PRESETS[0]!.url);
      expect(opened[0]?.ephemeralTag).toBe(ZOOMER_BROWSER_TAG);
    } finally {
      window.removeEventListener(OPEN_WORKSPACE_BROWSER, onOpen);
    }
  });

  test('collapses title-bar Zoomer toolbar whenever actual left/right header controls lack room (420px and >960px with custom menu)', async () => {
    const rect = (left: number, top: number, width: number, height: number): DOMRect =>
      ({
        left,
        top,
        width,
        height,
        right: left + width,
        bottom: top + height,
        x: left,
        y: top,
        toJSON: () => ({}),
      }) as DOMRect;

    // Matches the exact header DOM rendered by App.tsx: `<div class="title-side">` + `<div class="title-side end">`.
    const titleBar = document.createElement('header');
    titleBar.className = 'title-bar';
    const leftGroup = document.createElement('div');
    leftGroup.className = 'title-side';
    const navButtons = document.createElement('div');
    const customMenu = document.createElement('div');
    leftGroup.append(navButtons, customMenu);
    const titleEl = document.createElement('span');
    titleEl.className = 'title';
    const end = document.createElement('div');
    end.className = 'title-side end';
    const modeBtn = document.createElement('button');
    const winControls = document.createElement('div');
    end.append(modeBtn, winControls);
    titleBar.append(leftGroup, titleEl, end);
    document.body.append(titleBar);

    let headerWidth = 420;
    let leftWidth = 88;
    let endWidth = 180;
    titleBar.getBoundingClientRect = () => rect(0, 0, headerWidth, 34);
    leftGroup.getBoundingClientRect = () => rect(0, 0, leftWidth, 34);
    navButtons.getBoundingClientRect = () => rect(0, 4, 88, 26);
    customMenu.getBoundingClientRect = () =>
      leftWidth > 88 ? rect(88, 4, leftWidth - 88, 26) : rect(0, 0, 0, 0);
    end.getBoundingClientRect = () => rect(headerWidth - endWidth, 0, endWidth, 34);
    modeBtn.getBoundingClientRect = () => rect(headerWidth - endWidth, 4, 60, 26);
    winControls.getBoundingClientRect = () => rect(headerWidth - 120, 0, 120, 34);

    applyPalette('zoomer');
    await vi.waitFor(() => {
      expect(document.querySelector('.zoomer-controls')).not.toBeNull();
    });
    const controls = document.querySelector<HTMLElement>('.zoomer-controls')!;
    controls.getBoundingClientRect = () => rect(0, 6, 460, 22);

    // 1. At 420px minimum width, Zoomer toolbar collapses and spacer is 0px.
    window.dispatchEvent(new Event('resize'));
    await vi.waitFor(() => {
      expect(controls.hidden).toBe(true);
      expect(document.documentElement.style.getPropertyValue('--zoomer-controls-wide')).toBe('0px');
    });

    // 2. Above 960px (1000px) with an expanded Windows/Linux custom menu bar + window controls
    //    (left=380px, end=180px -> only 344px left < 460px), toolbar STILL collapses.
    headerWidth = 1000;
    leftWidth = 380;
    endWidth = 180;
    window.dispatchEvent(new Event('resize'));
    await vi.waitFor(() => {
      expect(controls.hidden).toBe(true);
      expect(document.documentElement.style.getPropertyValue('--zoomer-controls-wide')).toBe('0px');
    });

    // 3. At 1440px wide window (1440 - 380 - 180 - 96 = 784px >= 460px), toolbar expands cleanly.
    headerWidth = 1440;
    window.dispatchEvent(new Event('resize'));
    await vi.waitFor(() => {
      expect(controls.hidden).toBe(false);
      expect(document.documentElement.style.getPropertyValue('--zoomer-controls-wide')).toBe(
        '460px',
      );
    });
  });

  test('hides overlapping arcade pods when a second (later) browser tab is active while the first tab is hidden', async () => {
    const rect = (left: number, top: number, width: number, height: number): DOMRect =>
      ({
        left,
        top,
        width,
        height,
        right: left + width,
        bottom: top + height,
        x: left,
        y: top,
        toJSON: () => ({}),
      }) as DOMRect;

    // First browser panel is mounted but hidden (inactive tab); second browser panel is active.
    const panel1 = document.createElement('div');
    panel1.hidden = true;
    const frame1 = document.createElement('div');
    frame1.className = 'browser-frame';
    frame1.getBoundingClientRect = () => rect(0, 0, 0, 0);
    panel1.append(frame1);

    const panel2 = document.createElement('div');
    const frame2 = document.createElement('div');
    frame2.className = 'browser-frame';
    frame2.getBoundingClientRect = () => rect(700, 40, 460, 700);
    panel2.append(frame2);

    document.body.append(panel1, panel2);

    applyPalette('zoomer');
    await vi.waitFor(() => {
      expect(document.querySelectorAll('.zoomer-pod')).toHaveLength(5);
    });

    const rightPod = document.querySelector<HTMLElement>('.zoomer-pod-tr')!;
    const leftPod = document.querySelector<HTMLElement>('.zoomer-pod-bl')!;
    rightPod.getBoundingClientRect = () => rect(920, 58, 224, 120);
    leftPod.getBoundingClientRect = () => rect(12, 580, 224, 120);

    window.dispatchEvent(new Event('resize'));
    expect(rightPod.hidden).toBe(true);
    expect(leftPod.hidden).toBe(false);
  });
});
