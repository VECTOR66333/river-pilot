// @vitest-environment jsdom
import { afterEach, describe, expect, it } from 'vitest';
import {
  createSwipeNavigation,
  SWIPE_DISTANCE,
  SWIPE_GAP_MS,
  type SwipeWheel,
} from '../src/swipeNavigation';
import type { NavigationDirection } from '../src/navigationInputs';

const wheel = (deltaX: number, patch: Partial<SwipeWheel> = {}): SwipeWheel => ({
  deltaX,
  deltaY: 0,
  deltaMode: 0,
  ctrlKey: false,
  defaultPrevented: false,
  target: document.body,
  ...patch,
});

function swiper(enabled = true) {
  const went: NavigationDirection[] = [];
  let time = 0;
  const send = createSwipeNavigation(
    (direction) => {
      went.push(direction);
      return true;
    },
    () => enabled,
    () => time,
  );
  /** Sends a run of events 16 ms apart, starting `gap` ms after the last. */
  const swipe = (deltas: number[], patch: Partial<SwipeWheel> = {}, gap = SWIPE_GAP_MS + 1) => {
    time += gap;
    deltas.forEach((delta, index) => {
      if (index) time += 16;
      send(wheel(delta, patch));
    });
  };
  return { went, swipe };
}

const steps = (total: number, count = 10) => Array.from({ length: count }, () => total / count);

afterEach(() => document.body.replaceChildren());

describe('swipe between pages', () => {
  it('goes Back when the fingers move right and Forward when they move left', () => {
    const { went, swipe } = swiper();
    // Natural scrolling: content follows the fingers, so fingers to the right scroll left.
    swipe(steps(-2 * SWIPE_DISTANCE));
    swipe(steps(2 * SWIPE_DISTANCE));
    expect(went).toEqual(['back', 'forward']);
  });

  it('reads the fingers, not the content, without natural scrolling', () => {
    const { went, swipe } = swiper();
    swipe(steps(2 * SWIPE_DISTANCE), { webkitDirectionInvertedFromDevice: false });
    expect(went).toEqual(['back']);
  });

  it('steps once per swipe, momentum included', () => {
    const { went, swipe } = swiper();
    swipe([...steps(-3 * SWIPE_DISTANCE), ...steps(-2 * SWIPE_DISTANCE, 30)]);
    expect(went).toEqual(['back']);
  });

  it('leaves a short sideways nudge alone', () => {
    const { went, swipe } = swiper();
    swipe(steps(-SWIPE_DISTANCE / 2));
    swipe(steps(-SWIPE_DISTANCE / 2));
    expect(went).toEqual([]);
  });

  it('leaves a vertical scroll alone, even when it drifts sideways', () => {
    const { went, swipe } = swiper();
    swipe(steps(-3 * SWIPE_DISTANCE), { deltaY: 200 });
    expect(went).toEqual([]);
  });

  it('leaves pinches, line scrolls and handled wheels alone', () => {
    const { went, swipe } = swiper();
    swipe(steps(-3 * SWIPE_DISTANCE), { ctrlKey: true });
    swipe(steps(-3 * SWIPE_DISTANCE), { deltaMode: 1 });
    swipe(steps(-3 * SWIPE_DISTANCE), { defaultPrevented: true });
    expect(went).toEqual([]);
  });

  it('does nothing where the system setting turns it off', () => {
    const { went, swipe } = swiper(false);
    swipe(steps(-3 * SWIPE_DISTANCE));
    expect(went).toEqual([]);
  });

  it('lets something that scrolls sideways take the swipe until it reaches its edge', () => {
    const scroller = document.createElement('div');
    scroller.style.overflowX = 'auto';
    const inner = document.createElement('span');
    scroller.append(inner);
    document.body.append(scroller);
    Object.defineProperties(scroller, {
      scrollWidth: { value: 400 },
      clientWidth: { value: 200 },
      scrollLeft: { value: 0, writable: true },
    });
    const { went, swipe } = swiper();
    // At its left edge it can scroll right only: content moving left, fingers moving left.
    swipe(steps(3 * SWIPE_DISTANCE), { target: inner });
    expect(went).toEqual([]);
    swipe(steps(-3 * SWIPE_DISTANCE), { target: inner });
    expect(went).toEqual(['back']);
  });
});
