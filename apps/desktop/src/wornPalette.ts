import { useSyncExternalStore } from 'react';

function watch(changed: () => void) {
  const observer = new MutationObserver(changed);
  observer.observe(document.documentElement, { attributeFilter: ['data-palette'] });
  return () => observer.disconnect();
}
const worn = () => document.documentElement.dataset.palette ?? 'river-pilot';

/** The palette on screen, including a preview that hasn't been saved. */
export function useWornPalette() {
  return useSyncExternalStore(watch, worn);
}
