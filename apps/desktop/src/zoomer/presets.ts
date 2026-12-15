import { address } from '../BrowserPage';
import { closeTaggedBrowserTabs, tryDispatchBrowserTab } from '../linkActions';
import { safeWebUrl } from '../openLink';
import { supportsInternalBrowser } from '../workspace';

export const ZOOMER_BROWSER_TAG = 'zoomer';

/** A one-click side-browser stimulation preset for Zoomer Mode. */
export interface BrainrotPreset {
  readonly id: string;
  readonly label: string;
  readonly badge: string;
  readonly url: string;
  readonly about: string;
}

export const BRAINROT_PRESETS: readonly BrainrotPreset[] = [
  {
    id: 'subway-game',
    label: 'Subway Surfers',
    badge: 'PLAY',
    url: 'https://poki.com/en/g/subway-surfers',
    about: 'Playable Subway Surfers in the side browser tab',
  },
  {
    id: 'subway-clips',
    label: 'Subway Surfers Clips',
    badge: 'VIDS',
    url: 'https://www.youtube.com/results?search_query=subway+surfers+gameplay+no+commentary',
    about: 'Subway Surfers no-commentary gameplay videos',
  },
  {
    id: 'minecraft-parkour',
    label: 'Minecraft Parkour',
    badge: 'VIDS',
    url: 'https://www.youtube.com/results?search_query=minecraft+parkour+gameplay+no+commentary',
    about: 'Endless Minecraft parkour gameplay',
  },
  {
    id: 'kinetic-slime',
    label: 'Kinetic Sand & Slime',
    badge: 'ASMR',
    url: 'https://www.youtube.com/results?search_query=satisfying+kinetic+sand+slime+asmr',
    about: 'Satisfying kinetic sand cutting & slime ASMR',
  },
];

const CUSTOM_URL_KEY = 'river-pilot-zoomer-custom-url';
const AUTO_OPEN_KEY = 'river-pilot-zoomer-auto-browser';

export function savedCustomUrl(): string {
  return localStorage.getItem(CUSTOM_URL_KEY) ?? '';
}

export function saveCustomUrl(raw: string): string | null {
  const normalized = normalizePresetUrl(raw);
  if (!normalized) return null;
  localStorage.setItem(CUSTOM_URL_KEY, normalized);
  return normalized;
}

export function normalizePresetUrl(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  if (/^[a-z][a-z0-9+.-]*:/i.test(trimmed) && !/^https?:/i.test(trimmed)) return null;
  const candidate = address(trimmed);
  if (!candidate) return null;
  return safeWebUrl(candidate) ?? null;
}

export function autoOpenSideBrowser(): boolean {
  return localStorage.getItem(AUTO_OPEN_KEY) === 'on';
}

export function setAutoOpenSideBrowser(on: boolean) {
  localStorage.setItem(AUTO_OPEN_KEY, on ? 'on' : 'off');
}

/**
 * Opens a stimulation URL in River Pilot's native macOS side browser tab (or the
 * system browser on platforms without internal browser tabs).
 */
export function launchSideBrowserPreset(url: string): boolean {
  const safe = normalizePresetUrl(url);
  if (!safe) return false;
  return tryDispatchBrowserTab(safe, undefined, ZOOMER_BROWSER_TAG);
}

export function closeZoomerBrowserTabs() {
  closeTaggedBrowserTabs(ZOOMER_BROWSER_TAG);
}

export function hasSideBrowserPane(): boolean {
  return supportsInternalBrowser();
}
