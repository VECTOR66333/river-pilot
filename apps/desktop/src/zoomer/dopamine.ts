import { listen } from '@tauri-apps/api/event';
import { peerThreadsStore, rowsStore } from '../rows';
import type { RuntimeEvent, Thread } from '../types';
import { zoomerSound } from './sound';
import { zoomerVersion } from './version';

/**
 * Dopamine HUD state, XP / combo streak engine, live Attention Span meter,
 * micro screen-shake, TikTok Live floating reaction stream, AI-slop achievement
 * banners, and confetti / emoji particle burster for Zoomer Mode.
 */

export interface DopamineSnapshot {
  xp: number;
  level: number;
  levelProgress: number; // 0..1 within current level
  combo: number;
  rank: string;
  attention: number; // 0..100 live dopamine/attention meter
  prompts: number;
  tools: number;
  coins: number;
}

const RANKS = [
  'VIBE CODER ✨',
  'PROMPT WIZARD 🪄',
  '10X AI SHIPPER 🚀',
  'LOCKED IN 🔥',
  'CRACKED ZOOMER 🧠',
  'SYNERGY OVERLORD 💯',
  'AGI SINGULARITY ⚡',
] as const;

const ACHIEVEMENTS = [
  '🏆 ACHIEVEMENT: 10X PROMPT ENGINEER ✨',
  '🏆 ACHIEVEMENT: ZERO HUMAN THOUGHTS DETECTED 🧠',
  '🏆 ACHIEVEMENT: CERTIFIED VIBE CODER 🚀',
  '🏆 ACHIEVEMENT: TOUCH GRASS DENIED 💀',
  '🏆 ACHIEVEMENT: AGENTIC SYNERGY SINGULARITY ⚡',
  '🏆 ACHIEVEMENT: PEAK AI SLOP UNLOCKED 🔥',
] as const;

const CONFETTI_COLORS = ['#d966ff', '#00f0ff', '#ff4da6', '#ffd93d', '#4affb5', '#7c5cff'];
const BURST_EMOJIS = ['🚀', '✨', '🔥', '💯', '🧠', '⚡', '💀', '🎉', '😭'];
const STREAM_EMOJIS = ['❤️', '🔥', '🚀', '💯', '✨', '💀', '🧠', '😭', '⚡'];
const HYPE_LINES = [
  'SHIPPED NO CAP 🚀',
  '10X VELOCITY UNLOCKED ✨',
  'SYNERGY MAXIMIZED 🔥',
  'ABSOLUTE CINEMA 💯',
  'LET HIM COOK 🍳',
  'CHAT IS THIS REAL?! 😭',
  'HYPER-SCALE CONTEXT 🧠',
];

const XP_PER_LEVEL = 120;
const COMBO_DECAY_MS = 14_000;
const STEP_THROTTLE_MS = 400;
const PRESSES =
  '.thread-row, .sidebar-actions button, button.primary, .approval-card button, ' +
  '.decision-dock button, .question-option, .workspace-tab';

interface Particle {
  x: number;
  y: number;
  vx: number;
  vy: number;
  rot: number;
  vrot: number;
  size: number;
  color: string;
  emoji?: string;
  life: number;
  maxLife: number;
}

let xp = 0;
let combo = 1;
let attention = 92;
let lastActionAt = 0;
let prompts = 0;
let tools = 0;
let coins = 0;
let actionsCount = 0;
let stop: (() => void) | undefined;
const listeners = new Set<(snap: DopamineSnapshot) => void>();

function rankForLevel(level: number): string {
  const index = Math.min(RANKS.length - 1, Math.floor((level - 1) / 2));
  return RANKS[index]!;
}

export function dopamineSnapshot(): DopamineSnapshot {
  const level = Math.floor(xp / XP_PER_LEVEL) + 1;
  const levelProgress = (xp % XP_PER_LEVEL) / XP_PER_LEVEL;
  return {
    xp,
    level,
    levelProgress,
    combo,
    rank: rankForLevel(level),
    attention: Math.round(attention),
    prompts,
    tools,
    coins,
  };
}

export function onDopamine(listener: (snap: DopamineSnapshot) => void): () => void {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

function notify() {
  const snap = dopamineSnapshot();
  for (const listener of listeners) listener(snap);
}

const reducedMotion = () =>
  typeof window !== 'undefined' &&
  typeof window.matchMedia === 'function' &&
  window.matchMedia('(prefers-reduced-motion: reduce)').matches;

let burstFn: ((count: number, originX?: number, originY?: number, heavy?: boolean) => void) | null =
  null;
let toastFn: ((message: string, accent?: 'hype' | 'warn' | 'achievement') => void) | null = null;
let streamFn: ((count: number) => void) | null = null;
let shakeFn: (() => void) | null = null;

/** Triggers a brief non-blocking screen micro-shake (e.g. on Vine Boom or Level-Up). */
export function triggerScreenShake() {
  shakeFn?.();
}

/** Spawns a burst of rising TikTok Live reaction emojis on the right edge. */
export function triggerReactionStream(count = 6) {
  streamFn?.(count);
}

/** Awards XP, refills Attention Span, advances combo streak, and fires bursts. */
export function awardDopamine(
  baseXp: number,
  options?: {
    kind?: 'prompt' | 'tool' | 'coin' | 'done' | 'fidget' | 'dvd';
    label?: string;
    x?: number;
    y?: number;
    celebrate?: boolean;
  },
) {
  const now = performance.now();
  const prevLevel = Math.floor(xp / XP_PER_LEVEL) + 1;
  if (now - lastActionAt <= COMBO_DECAY_MS && lastActionAt > 0) {
    combo = Math.min(25, combo + 1);
  } else {
    combo = 1;
  }
  lastActionAt = now;
  attention = Math.min(100, attention + Math.max(4, Math.min(28, baseXp * 0.7)));
  actionsCount += 1;

  const mult = 1 + Math.floor((combo - 1) / 3) * 0.25;
  const gained = Math.max(1, Math.round(baseXp * mult));
  xp += gained;

  if (options?.kind === 'prompt') prompts += 1;
  else if (options?.kind === 'tool') tools += 1;
  else if (options?.kind === 'coin') coins += 1;

  const nextLevel = Math.floor(xp / XP_PER_LEVEL) + 1;
  const leveledUp = nextLevel > prevLevel;

  if (leveledUp) {
    zoomerSound.play('fanfare');
    burstFn?.(56, options?.x, options?.y, true);
    streamFn?.(10);
    shakeFn?.();
    toastFn?.(`LEVEL ${nextLevel} · ${rankForLevel(nextLevel)}`, 'hype');
    if (nextLevel % 2 === 0) {
      const ach = ACHIEVEMENTS[(Math.floor(nextLevel / 2) - 1) % ACHIEVEMENTS.length]!;
      toastFn?.(ach, 'achievement');
    }
  } else if (options?.celebrate) {
    burstFn?.(42, options?.x, options?.y, true);
    streamFn?.(8);
    shakeFn?.();
    const line =
      options.label ?? HYPE_LINES[Math.floor(Math.random() * HYPE_LINES.length)] ?? 'SHIPPED 🚀';
    toastFn?.(`+${gained} XP · ${line}`, 'hype');
  } else if (options?.label) {
    toastFn?.(`+${gained} XP · ${options.label}`, 'hype');
    streamFn?.(3);
  } else if (actionsCount % 12 === 0 && options?.kind !== 'coin') {
    const ach = ACHIEVEMENTS[Math.floor(actionsCount / 12) % ACHIEVEMENTS.length]!;
    toastFn?.(ach, 'achievement');
    streamFn?.(5);
  }

  notify();
}

export function triggerBurst(count = 24, originX?: number, originY?: number, heavy = false) {
  burstFn?.(count, originX, originY, heavy);
}

export function showZoomerBanner(
  message: string,
  accent: 'hype' | 'warn' | 'achievement' = 'hype',
) {
  toastFn?.(message, accent);
}

/** Resets session XP counters (used by tests). */
export function resetDopamineForTest() {
  xp = 0;
  combo = 1;
  attention = 92;
  lastActionAt = 0;
  prompts = 0;
  tools = 0;
  coins = 0;
  actionsCount = 0;
  notify();
}

export function stopDopamine() {
  stop?.();
  stop = undefined;
}

export function startDopamine() {
  if (stop) return;
  let alive = true;
  const isZoomer = () => alive && document.documentElement.dataset.palette === 'zoomer';

  // 1. Confetti + floating emoji canvas overlay (0% CPU when idle).
  const canvas = document.createElement('canvas');
  canvas.className = 'zoomer-confetti';
  canvas.setAttribute('aria-hidden', 'true');
  document.body.append(canvas);

  const toastHost = document.createElement('div');
  toastHost.className = 'zoomer-toast-host';
  toastHost.setAttribute('aria-hidden', 'true');
  document.body.append(toastHost);

  const streamHost = document.createElement('div');
  streamHost.className = 'zoomer-reaction-stream';
  streamHost.setAttribute('aria-hidden', 'true');
  document.body.append(streamHost);

  const particles: Particle[] = [];
  let raf = 0;
  let lastFrame = 0;
  let shakeTimer: number | undefined;

  const sizeCanvas = () => {
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    canvas.width = Math.max(1, Math.floor(window.innerWidth * dpr));
    canvas.height = Math.max(1, Math.floor(window.innerHeight * dpr));
    const ctx = canvas.getContext('2d');
    ctx?.setTransform(dpr, 0, 0, dpr, 0, 0);
  };
  sizeCanvas();

  const tickParticles = (now: number) => {
    raf = 0;
    const ctx = canvas.getContext('2d');
    if (!isZoomer() || !ctx || document.hidden || reducedMotion() || zoomerVersion() === 'mild') {
      particles.length = 0;
      ctx?.clearRect(0, 0, window.innerWidth, window.innerHeight);
      return;
    }
    const dt = Math.min(0.05, Math.max(0.008, (now - (lastFrame || now)) / 1000));
    lastFrame = now;
    ctx.clearRect(0, 0, window.innerWidth, window.innerHeight);

    for (let i = particles.length - 1; i >= 0; i--) {
      const p = particles[i]!;
      p.life += dt;
      if (p.life >= p.maxLife) {
        particles.splice(i, 1);
        continue;
      }
      p.vy += p.emoji ? 110 * dt : 520 * dt;
      p.vx *= 0.992;
      p.x += p.vx * dt;
      p.y += p.vy * dt;
      p.rot += p.vrot * dt;

      const alpha = Math.max(0, 1 - p.life / p.maxLife);
      ctx.save();
      ctx.globalAlpha = alpha;
      ctx.translate(p.x, p.y);
      ctx.rotate(p.rot);
      if (p.emoji) {
        ctx.font = `${Math.round(p.size)}px system-ui, "Apple Color Emoji", sans-serif`;
        ctx.textAlign = 'center';
        ctx.textBaseline = 'middle';
        ctx.fillText(p.emoji, 0, 0);
      } else {
        ctx.fillStyle = p.color;
        ctx.fillRect(-p.size / 2, -p.size * 0.3, p.size, p.size * 0.6);
      }
      ctx.restore();
    }

    if (particles.length > 0) {
      raf = window.requestAnimationFrame(tickParticles);
    } else {
      ctx.clearRect(0, 0, window.innerWidth, window.innerHeight);
    }
  };

  burstFn = (count, originX, originY, heavy = false) => {
    if (!isZoomer() || document.hidden || reducedMotion() || zoomerVersion() === 'mild') return;
    if (!canvas.getContext('2d')) return;
    const cx = originX ?? window.innerWidth * 0.5;
    const cy = originY ?? window.innerHeight * 0.38;
    const total = Math.min(68, Math.max(4, count));
    for (let i = 0; i < total; i++) {
      const angle = (Math.PI * 2 * i) / total + (Math.random() - 0.5) * 0.45;
      const speed = (heavy ? 190 : 115) + Math.random() * (heavy ? 380 : 220);
      const isEmoji = i % 3 === 0;
      particles.push({
        x: cx + (Math.random() - 0.5) * 28,
        y: cy + (Math.random() - 0.5) * 28,
        vx: Math.cos(angle) * speed,
        vy: Math.sin(angle) * speed - (heavy ? 175 : 85),
        rot: Math.random() * Math.PI * 2,
        vrot: (Math.random() - 0.5) * 9,
        size: isEmoji ? 19 + Math.random() * 12 : 7 + Math.random() * 7,
        color: CONFETTI_COLORS[i % CONFETTI_COLORS.length]!,
        emoji: isEmoji ? BURST_EMOJIS[i % BURST_EMOJIS.length] : undefined,
        life: 0,
        maxLife: 1.05 + Math.random() * 0.9,
      });
    }
    if (particles.length > 180) particles.splice(0, particles.length - 180);
    if (!raf) {
      lastFrame = performance.now();
      raf = window.requestAnimationFrame(tickParticles);
    }
  };

  const timers = new Set<number>();
  toastFn = (message, accent = 'hype') => {
    if (!isZoomer() || zoomerVersion() === 'mild') return;
    const pill = document.createElement('div');
    pill.className = `zoomer-xp-toast zoomer-xp-toast-${accent}`;
    pill.textContent = message;
    toastHost.append(pill);
    while (toastHost.childElementCount > 4) toastHost.firstElementChild?.remove();
    const timer = window.setTimeout(
      () => {
        timers.delete(timer);
        pill.remove();
      },
      accent === 'achievement' ? 3200 : 2400,
    );
    timers.add(timer);
  };

  streamFn = (count) => {
    if (!isZoomer() || document.hidden || reducedMotion() || zoomerVersion() === 'mild') return;
    const total = Math.min(12, Math.max(1, count));
    for (let i = 0; i < total; i++) {
      const delay = i * 85;
      const timer = window.setTimeout(() => {
        timers.delete(timer);
        if (!streamHost.isConnected) return;
        const el = document.createElement('span');
        el.className = 'zoomer-reaction-emoji';
        el.textContent = STREAM_EMOJIS[Math.floor(Math.random() * STREAM_EMOJIS.length)]!;
        el.style.right = `${8 + Math.round(Math.random() * 34)}px`;
        el.style.fontSize = `${16 + Math.round(Math.random() * 10)}px`;
        streamHost.append(el);
        while (streamHost.childElementCount > 18) streamHost.firstElementChild?.remove();
        const rm = window.setTimeout(() => {
          timers.delete(rm);
          el.remove();
        }, 1750);
        timers.add(rm);
      }, delay);
      timers.add(timer);
    }
  };

  shakeFn = () => {
    if (!isZoomer() || document.hidden || reducedMotion() || zoomerVersion() === 'mild') return;
    const target = document.querySelector<HTMLElement>('.app') ?? document.body;
    target.classList.remove('zoomer-shake');
    void target.offsetWidth;
    target.classList.add('zoomer-shake');
    window.clearTimeout(shakeTimer);
    shakeTimer = window.setTimeout(() => {
      target.classList.remove('zoomer-shake');
    }, 260);
  };

  // 2. Click listener for prompt sends + UI interactions.
  const onPress = (event: PointerEvent) => {
    if (!isZoomer()) return;
    zoomerSound.unlock();
    const target = event.target instanceof Element ? event.target : null;
    if (!target) return;
    if (target.closest('.zoomer-dock')) return;
    if (target.closest('.composer .send')) {
      zoomerSound.play('send');
      awardDopamine(25, {
        kind: 'prompt',
        x: event.clientX,
        y: event.clientY,
      });
      burstFn?.(18, event.clientX, event.clientY, false);
      streamFn?.(5);
    } else if (target.closest(PRESSES)) {
      zoomerSound.play('coin');
      awardDopamine(5, { x: event.clientX, y: event.clientY });
      streamFn?.(2);
    }
  };
  const onKeyDown = (event: KeyboardEvent) => {
    if (!isZoomer()) return;
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    if (event.key.length !== 1 && event.key !== 'Backspace' && event.key !== 'Enter') return;
    if (!zoomerSound.typingEnabled()) return;
    const target = event.target instanceof Element ? event.target : null;
    if (!target || !target.closest('textarea, input, [contenteditable="true"]')) return;
    zoomerSound.unlock();
    zoomerSound.play('thock');
    attention = Math.min(100, attention + 1.5);
  };
  const onVis = () => {
    if (!isZoomer()) return;
    zoomerSound.setBedPaused(document.hidden || zoomerVersion() === 'mild');
  };
  document.addEventListener('pointerdown', onPress, true);
  document.addEventListener('keydown', onKeyDown, true);
  document.addEventListener('visibilitychange', onVis);
  window.addEventListener('resize', sizeCanvas);

  // 3. Combo decay + Attention Span drain ticker.
  const decayTimer = window.setInterval(() => {
    let changed = false;
    if (combo > 1 && performance.now() - lastActionAt > COMBO_DECAY_MS) {
      combo = 1;
      changed = true;
    }
    if (zoomerVersion() === 'max' && !document.hidden && attention > 18) {
      attention = Math.max(18, attention - 2.2);
      changed = true;
    }
    if (changed) notify();
  }, 1800);

  // 4. Observe River Pilot thread lifecycle (completions, holds, failures, tool steps).
  const states = new Map<string, Thread['status']>();
  let lastStepAt = 0;
  const noteStep = () => {
    if (!isZoomer()) return;
    const now = performance.now();
    if (now - lastStepAt < STEP_THROTTLE_MS) return;
    lastStepAt = now;
    zoomerSound.play('coin');
    awardDopamine(10, { kind: 'tool' });
    streamFn?.(2);
  };

  const inspectThread = (thread: Thread, seedOnly: boolean) => {
    if (!isZoomer()) return;
    const prev = states.get(thread.id);
    states.set(thread.id, thread.status);
    if (seedOnly || !prev || prev === thread.status || thread.deleted) return;
    if (thread.placement !== 'active') return;
    const wasWorking = prev === 'running' || prev === 'delegating';
    if (thread.status === 'waiting') {
      zoomerSound.play('boom');
      shakeFn?.();
      toastFn?.('HOLD UP · NEEDS YOU 💀', 'warn');
    } else if (
      thread.status === 'failed' ||
      thread.status === 'disconnected' ||
      thread.status === 'killed'
    ) {
      zoomerSound.play('boom');
      shakeFn?.();
      toastFn?.('BRUH MOMENT · AGENT FAULT 💀', 'warn');
    } else if (wasWorking && thread.status === 'idle') {
      zoomerSound.play('fanfare');
      awardDopamine(100, { kind: 'done', celebrate: true });
    }
  };

  let unwatchRows: (() => void) | undefined;
  let unwatchPeers: (() => void) | undefined;
  let unlistenEvent: (() => void) | undefined;

  if ('__TAURI_INTERNALS__' in window) {
    for (const thread of rowsStore.get().threads.values()) states.set(thread.id, thread.status);
    for (const thread of peerThreadsStore.get()) states.set(thread.id, thread.status);

    unwatchRows = rowsStore.onChanges((changes) => {
      if (!isZoomer()) return;
      if (changes.items.length > 0) noteStep();
      for (const thread of changes.threads) inspectThread(thread, changes.everything === true);
      for (const id of changes.deletedThreads) states.delete(id);
    });

    let knownPeers = new Set(peerThreadsStore.get().map((t) => t.id));
    unwatchPeers = peerThreadsStore.subscribe(() => {
      if (!isZoomer()) return;
      const local = rowsStore.get().threads;
      const next = new Set<string>();
      for (const thread of peerThreadsStore.get()) {
        next.add(thread.id);
        if (!local.has(thread.id)) inspectThread(thread, !knownPeers.has(thread.id));
      }
      for (const id of knownPeers) if (!next.has(id) && !local.has(id)) states.delete(id);
      knownPeers = next;
    });

    void listen<RuntimeEvent>('river-pilot-event', ({ payload }) => {
      if (!isZoomer()) return;
      if (payload.kind === 'call' || payload.kind === 'command') noteStep();
    })
      .then((unlisten) => {
        if (!alive) unlisten();
        else unlistenEvent = unlisten;
      })
      .catch(() => undefined);
  }

  stop = () => {
    alive = false;
    document.removeEventListener('pointerdown', onPress, true);
    document.removeEventListener('keydown', onKeyDown, true);
    document.removeEventListener('visibilitychange', onVis);
    window.removeEventListener('resize', sizeCanvas);
    window.clearInterval(decayTimer);
    window.clearTimeout(shakeTimer);
    window.cancelAnimationFrame(raf);
    document.querySelector('.app')?.classList.remove('zoomer-shake');
    document.body.classList.remove('zoomer-shake');
    for (const timer of timers) window.clearTimeout(timer);
    timers.clear();
    unwatchRows?.();
    unwatchPeers?.();
    unlistenEvent?.();
    unlistenEvent = undefined;
    particles.length = 0;
    burstFn = null;
    toastFn = null;
    streamFn = null;
    shakeFn = null;
    canvas.remove();
    toastHost.remove();
    streamHost.remove();
  };
}
