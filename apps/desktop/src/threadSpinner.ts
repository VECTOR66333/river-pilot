import { createContext, useCallback, useContext } from 'react';

/** Whether open-task spinners in this Markdown block are live (thread currently working). */
export const LiveTasks = createContext(false);
/** Whether spinners inside this subtree are visible on screen (e.g. false inside a closed tooltip). */
export const SpinnersActive = createContext(true);

/** How long one turn of the sidebar thread arc takes, in milliseconds. */
const ARC_MS = 1150;
/** How long one turn of the rotating border spinners takes, in milliseconds. */
const SPIN_MS = 800;
/** Frame interval for the shared spinner clock (30 Hz). */
const FRAME_MS = 1000 / 30;

const arcs = new Set<Element>();
const spinners = new Set<HTMLElement>();

let timer: ReturnType<typeof setInterval> | undefined;
let listening = false;
let motionQuery: MediaQueryList | undefined;
let lastPaintNow = 0;

function reducedMotion(): boolean {
  if (!motionQuery && typeof window !== 'undefined' && typeof window.matchMedia === 'function') {
    motionQuery = window.matchMedia('(prefers-reduced-motion: reduce)');
  }
  return motionQuery?.matches ?? false;
}

function hidden(): boolean {
  return typeof document !== 'undefined' && Boolean(document.hidden);
}

function arcOffset(now: number): string {
  return String(-((now % ARC_MS) / ARC_MS) * 100);
}

function spinTransform(now: number): string {
  return `rotate(${Math.round(((now % SPIN_MS) / SPIN_MS) * 360)}deg)`;
}

function stopClock() {
  if (timer !== undefined) {
    clearInterval(timer);
    timer = undefined;
  }
}

function clearSpinnerTransforms() {
  for (const spinner of spinners) spinner.style.transform = '';
}

function paint() {
  if (hidden() || reducedMotion()) {
    stopClock();
    if (reducedMotion()) clearSpinnerTransforms();
    return;
  }
  const now = performance.now();
  lastPaintNow = now;
  if (arcs.size > 0) {
    const offset = arcOffset(now);
    for (const arc of arcs) arc.setAttribute('stroke-dashoffset', offset);
  }
  if (spinners.size > 0) {
    const angle = spinTransform(now);
    for (const spinner of spinners) spinner.style.transform = angle;
  }
}

function onEnvironmentChange() {
  reconcileClock();
}

function attachListeners() {
  if (listening) return;
  listening = true;
  if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
    document.addEventListener('visibilitychange', onEnvironmentChange);
  }
  // Initialize the media query while active so runtime reduced-motion toggles are observed.
  reducedMotion();
  motionQuery?.addEventListener?.('change', onEnvironmentChange);
}

function detachListeners() {
  if (!listening) return;
  listening = false;
  if (typeof document !== 'undefined' && typeof document.removeEventListener === 'function') {
    document.removeEventListener('visibilitychange', onEnvironmentChange);
  }
  motionQuery?.removeEventListener?.('change', onEnvironmentChange);
  motionQuery = undefined;
}

function reconcileClock() {
  if (arcs.size === 0 && spinners.size === 0) {
    stopClock();
    detachListeners();
    return;
  }
  attachListeners();
  if (hidden() || reducedMotion()) {
    stopClock();
    if (reducedMotion()) clearSpinnerTransforms();
    return;
  }
  if (timer === undefined) {
    paint();
    timer = setInterval(paint, FRAME_MS);
  }
}

/**
 * Registers an active sidebar thread spinner arc (`<circle>`) with the shared
 * clock. Returns a cleanup that unregisters it and suspends the clock when no
 * spinners remain.
 */
export function registerThreadSpinner(element: Element): () => void {
  const already = arcs.has(element);
  arcs.add(element);
  const wasRunning = timer !== undefined;
  reconcileClock();
  if (wasRunning && !already && timer !== undefined) {
    element.setAttribute('stroke-dashoffset', arcOffset(lastPaintNow));
  }
  let removed = false;
  return () => {
    if (removed) return;
    removed = true;
    arcs.delete(element);
    reconcileClock();
  };
}

/**
 * Registers an active rotating border spinner (`HTMLElement`) with the shared
 * clock. Returns a cleanup that unregisters it, clears its inline rotation,
 * and suspends the clock when no spinners remain.
 */
export function registerSpinner(element: HTMLElement): () => void {
  const already = spinners.has(element);
  spinners.add(element);
  const wasRunning = timer !== undefined;
  reconcileClock();
  if (wasRunning && !already && timer !== undefined) {
    element.style.transform = spinTransform(lastPaintNow);
  }
  let removed = false;
  return () => {
    if (removed) return;
    removed = true;
    spinners.delete(element);
    element.style.transform = '';
    reconcileClock();
  };
}

/** Ref callback that registers a sidebar thread arc while `active` is true. */
export function useThreadSpinner(active: boolean) {
  const enabled = useContext(SpinnersActive) && active;
  return useCallback(
    (element: Element | null) => {
      if (!enabled || !element) return;
      return registerThreadSpinner(element);
    },
    [enabled],
  );
}

/** Ref callback that registers a rotating border spinner while `active` is true. */
export function useSpinner(active = true) {
  const enabled = useContext(SpinnersActive) && active;
  return useCallback(
    (element: HTMLElement | null) => {
      if (!enabled || !element) return;
      return registerSpinner(element);
    },
    [enabled],
  );
}
