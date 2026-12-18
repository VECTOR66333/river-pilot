import type { NavigationDirection } from './navigationInputs';

/** Wheel events further apart than this belong to separate gestures. */
export const SWIPE_GAP_MS = 150;
/** How far, in pixels, fingers travel sideways before a swipe goes Back or Forward. */
export const SWIPE_DISTANCE = 120;

/** What a swipe reads of a wheel event. */
export interface SwipeWheel {
  deltaX: number;
  deltaY: number;
  deltaMode: number;
  ctrlKey: boolean;
  defaultPrevented: boolean;
  target: EventTarget | null;
  /** WebKit's: true under natural scrolling, where content follows the fingers. */
  webkitDirectionInvertedFromDevice?: boolean;
}

/**
 * Whether something under the pointer can still scroll sideways the way the
 * fingers push it: a wide table, a code block, a long field. It takes the
 * gesture, as in Safari.
 */
export function scrollsSideways(target: EventTarget | null, deltaX: number): boolean {
  for (
    let element = target instanceof Element ? target : null;
    element && element !== document.documentElement && element !== document.body;
    element = element.parentElement
  ) {
    if (element.scrollWidth <= element.clientWidth + 1) continue;
    const field = element instanceof HTMLInputElement || element instanceof HTMLTextAreaElement;
    if (!field && !/^(auto|scroll|overlay)$/.test(getComputedStyle(element).overflowX)) continue;
    const left = Math.abs(element.scrollLeft);
    if (deltaX > 0 ? left + element.clientWidth < element.scrollWidth - 1 : left > 0) return true;
  }
  return false;
}

/**
 * Two fingers swiped sideways on a trackpad go Back (fingers to the right) or
 * Forward (to the left), once per swipe, as in Safari. A swipe is a run of
 * wheel events with no gap longer than `SWIPE_GAP_MS`, momentum included, so
 * one swipe never steps twice. A run that starts mostly vertical, pinches
 * (`ctrlKey`), is taken by a page control, or starts over something that
 * scrolls sideways is a scroll, not a swipe, to its end.
 */
export function createSwipeNavigation(
  go: (direction: NavigationDirection) => boolean,
  enabled: () => boolean,
  now: () => number = () => performance.now(),
) {
  let last = -Infinity;
  /** The current run: undecided, a swipe still travelling, or anything else. */
  let run: 'undecided' | 'swipe' | 'other' = 'undecided';
  let travel = 0;
  return (event: SwipeWheel) => {
    const time = now();
    if (time - last > SWIPE_GAP_MS) {
      run = 'undecided';
      travel = 0;
    }
    last = time;
    if (run === 'other') return;
    if (run === 'undecided') {
      const { deltaX, deltaY } = event;
      if (deltaX === 0 && deltaY === 0) return;
      run =
        enabled() &&
        !event.ctrlKey &&
        !event.defaultPrevented &&
        event.deltaMode === WheelEvent.DOM_DELTA_PIXEL &&
        Math.abs(deltaX) > Math.abs(deltaY) &&
        !scrollsSideways(event.target, deltaX)
          ? 'swipe'
          : 'other';
      if (run === 'other') return;
    }
    // Where the fingers went: content follows them under natural scrolling.
    const natural = event.webkitDirectionInvertedFromDevice ?? true;
    travel += natural ? -event.deltaX : event.deltaX;
    if (Math.abs(travel) < SWIPE_DISTANCE) return;
    go(travel > 0 ? 'back' : 'forward');
    run = 'other';
  };
}

export function attachSwipeNavigation(
  window: Window,
  go: (direction: NavigationDirection) => boolean,
  enabled: () => boolean,
): () => void {
  const wheel = createSwipeNavigation(go, enabled);
  const listener = (event: WheelEvent) => wheel(event);
  window.addEventListener('wheel', listener, { passive: true });
  return () => window.removeEventListener('wheel', listener);
}
