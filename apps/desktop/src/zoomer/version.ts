import { useSyncExternalStore } from 'react';

/**
 * Intensity presets for Zoomer Mode, chosen from the strip in the title bar
 * (`dock.ts`):
 *
 * - `max` ("MAX BRAINROT"): marquee hype ticker, animated neon shimmers,
 *   Dopamine XP/combo HUD, confetti/emoji bursts, and stimulation dock.
 * - `mild` ("MILD SLOP"): keeps the AI-slop neon palette and chrome accents
 *   without the marquee ticker or continuous animations.
 *
 * Saved per device under `river-pilot-zoomer-version` and reflected on the root
 * as `data-zoomer-version`.
 */
export const ZOOMER_VERSIONS = [
  {
    id: 'max',
    name: 'MAX BRAINROT',
    about: 'Marquee hype ticker, neon shimmers, confetti bursts, and stimulation dock',
  },
  {
    id: 'mild',
    name: 'MILD SLOP',
    about: 'AI-slop neon palette without the marquee ticker or continuous motion',
  },
] as const;

export type ZoomerVersion = (typeof ZOOMER_VERSIONS)[number]['id'];

const KEY = 'river-pilot-zoomer-version';
const listeners = new Set<() => void>();

const known = (value: string | null | undefined): ZoomerVersion | undefined =>
  ZOOMER_VERSIONS.find((version) => version.id === value)?.id;

export function zoomerVersion(): ZoomerVersion {
  return (
    known(document.documentElement.dataset.zoomerVersion) ??
    known(localStorage.getItem(KEY)) ??
    'max'
  );
}

export function chooseZoomerVersion(version: ZoomerVersion) {
  localStorage.setItem(KEY, version);
  document.documentElement.dataset.zoomerVersion = version;
  for (const listener of listeners) listener();
}

export function wearZoomerVersion(on: boolean) {
  if (on) document.documentElement.dataset.zoomerVersion = zoomerVersion();
  else delete document.documentElement.dataset.zoomerVersion;
  for (const listener of listeners) listener();
}

export function onZoomerVersion(listener: () => void) {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function useZoomerVersion(): ZoomerVersion {
  return useSyncExternalStore(onZoomerVersion, zoomerVersion);
}
