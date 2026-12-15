import { onZoomerVersion, zoomerVersion } from './version';

/**
 * Full-pane moving AI-slop background canvas drawn *behind* the conversation
 * text (`z-index: -1`, `pointer-events: none`, mirroring `sortie/console.ts`).
 *
 * Layers:
 * 1. Morphing holographic neon plasma orbs (violet, hot pink, electric cyan)
 * 2. Endless 3D Outrun / Vaporwave neon laser floor & ceiling perspective grid
 * 3. Hyperspace token-warp speed streaks radiating from the vanishing point
 * 4. Rotating 3D wireframe "AI Brain Core" octahedron
 * 5. Drifting translucent AI-slop buzzword & emoji rain (`10X`, `DELVE`, `NO CAP`, `🚀`, `✨`, `🧠`)
 *
 * Automatically adapts to light/dark mode, throttles to ~28 fps, pauses when
 * `document.hidden`, and shuts off completely in `MILD SLOP` or under
 * `prefers-reduced-motion: reduce`.
 */

const SLOP_RAIN = [
  '10X',
  'SYNERGY',
  'DELVE',
  'NO CAP',
  'AI SLOP',
  'TOKENS',
  'SHIP IT',
  'AGI',
  'RIZZ',
  'LOCKED IN',
  '🚀',
  '✨',
  '🧠',
  '🔥',
  '💯',
  '⚡',
] as const;

interface WarpStar {
  angle: number;
  dist: number;
  speed: number;
  color: string;
}

interface RainDrop {
  x: number;
  y: number;
  vy: number;
  text: string;
  size: number;
  alpha: number;
}

const WARP_COLORS = ['#e070ff', '#00f0ff', '#ff4da6', '#ffd93d', '#4affb5'];

const reducedMotion = () =>
  typeof window !== 'undefined' &&
  typeof window.matchMedia === 'function' &&
  window.matchMedia('(prefers-reduced-motion: reduce)').matches;

const isDark = () => document.documentElement.dataset.theme === 'dark';

let stop: (() => void) | undefined;

export function stopZoomerBackdrop() {
  stop?.();
  stop = undefined;
}

export function startZoomerBackdrop() {
  if (stop) return;
  const root = document.documentElement;
  const canvas = document.createElement('canvas');
  canvas.className = 'zoomer-backdrop';
  canvas.setAttribute('aria-hidden', 'true');
  document.body.append(canvas);

  let raf = 0;
  let lastTs = 0;
  let elapsed = 0;
  let gridScroll = 0;
  let host: Element | null = null;
  let width = 800;
  let height = 600;

  const stars: WarpStar[] = Array.from({ length: 54 }, (_, i) => ({
    angle: (Math.PI * 2 * i) / 54 + Math.random() * 0.25,
    dist: Math.random(),
    speed: 0.28 + Math.random() * 0.62,
    color: WARP_COLORS[i % WARP_COLORS.length]!,
  }));

  const drops: RainDrop[] = Array.from({ length: 28 }, (_, i) => ({
    x: (i / 28 + Math.random() * 0.03) % 1,
    y: Math.random(),
    vy: 0.04 + Math.random() * 0.085,
    text: SLOP_RAIN[i % SLOP_RAIN.length]!,
    size: 10 + (i % 4) * 3,
    alpha: 0.14 + (i % 3) * 0.06,
  }));

  const syncBounds = () => {
    if (!host?.isConnected) {
      host = document.querySelector('main.conversation');
    }
    const rect = host?.getBoundingClientRect();
    const left = rect && rect.width > 0 ? rect.left : 0;
    const top = rect && rect.height > 0 ? rect.top : 0;
    const w = Math.max(1, Math.round(rect && rect.width > 0 ? rect.width : window.innerWidth));
    const h = Math.max(1, Math.round(rect && rect.height > 0 ? rect.height : window.innerHeight));

    canvas.style.left = `${left}px`;
    canvas.style.top = `${top}px`;
    canvas.style.width = `${w}px`;
    canvas.style.height = `${h}px`;

    // Half-res internal buffer is super crisp for neon glow & ultra-cheap on GPU/CPU!
    const scale = Math.min(window.devicePixelRatio || 1, 1.25);
    const bw = Math.max(1, Math.round(w * scale));
    const bh = Math.max(1, Math.round(h * scale));
    if (canvas.width !== bw || canvas.height !== bh) {
      canvas.width = bw;
      canvas.height = bh;
    }
    width = w;
    height = h;
    const ctx = canvas.getContext('2d');
    ctx?.setTransform(scale, 0, 0, scale, 0, 0);
  };

  const draw = () => {
    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    const w = width;
    const h = height;
    const dark = isDark();
    const cx = w * 0.5;
    const cy = h * 0.48;

    // 1. Base cosmic / ultraviolet canvas fill
    ctx.fillStyle = dark ? '#0b0416' : '#f7efff';
    ctx.fillRect(0, 0, w, h);

    // 2. Morphing holographic AI-slop plasma orbs
    const blobs = [
      {
        x: cx + Math.sin(elapsed * 0.55) * w * 0.28,
        y: cy + Math.cos(elapsed * 0.42) * h * 0.22,
        r: Math.min(w, h) * 0.42,
        color: dark ? 'rgba(184, 77, 255, 0.22)' : 'rgba(155, 66, 245, 0.14)',
      },
      {
        x: cx + Math.cos(elapsed * 0.48 + 1.4) * w * 0.32,
        y: cy + Math.sin(elapsed * 0.62) * h * 0.24,
        r: Math.min(w, h) * 0.36,
        color: dark ? 'rgba(0, 240, 255, 0.18)' : 'rgba(0, 184, 217, 0.13)',
      },
      {
        x: cx + Math.sin(elapsed * 0.36 + 3.1) * w * 0.26,
        y: cy + Math.cos(elapsed * 0.5 + 2.0) * h * 0.28,
        r: Math.min(w, h) * 0.34,
        color: dark ? 'rgba(255, 77, 166, 0.19)' : 'rgba(224, 30, 132, 0.12)',
      },
    ];
    for (const blob of blobs) {
      const grad = ctx.createRadialGradient(blob.x, blob.y, 0, blob.x, blob.y, blob.r);
      grad.addColorStop(0, blob.color);
      grad.addColorStop(1, 'rgba(0, 0, 0, 0)');
      ctx.fillStyle = grad;
      ctx.fillRect(0, 0, w, h);
    }

    // 3. Endless 3D Outrun / Vaporwave flying neon laser grid (floor + ceiling)
    const horizon = h * 0.52 + Math.sin(elapsed * 0.7) * 14;
    const floorSpan = h - horizon;
    const ceilSpan = horizon;

    ctx.lineWidth = 1;
    // Perspective vertical laser rays
    const rayColor = dark ? 'rgba(0, 240, 255, 0.22)' : 'rgba(122, 20, 230, 0.14)';
    ctx.strokeStyle = rayColor;
    for (let i = -8; i <= 8; i++) {
      const spread = (i / 8) * w * 1.15;
      ctx.beginPath();
      ctx.moveTo(cx, horizon);
      ctx.lineTo(cx + spread, h);
      ctx.stroke();

      ctx.beginPath();
      ctx.moveTo(cx, horizon);
      ctx.lineTo(cx + spread, 0);
      ctx.stroke();
    }

    // Horizontal scrolling grid lines rushing toward the viewer
    const horizColor = dark ? 'rgba(224, 112, 255, 0.28)' : 'rgba(184, 0, 110, 0.15)';
    ctx.strokeStyle = horizColor;
    for (let i = 0; i < 12; i++) {
      const p = (i / 12 + gridScroll) % 1;
      const persp = p * p * p;
      const fy = horizon + floorSpan * persp;
      ctx.beginPath();
      ctx.moveTo(0, fy);
      ctx.lineTo(w, fy);
      ctx.stroke();

      const cyLine = horizon - ceilSpan * persp;
      ctx.beginPath();
      ctx.moveTo(0, cyLine);
      ctx.lineTo(w, cyLine);
      ctx.stroke();
    }

    // Horizon neon glow bar
    const hGlow = ctx.createLinearGradient(0, horizon - 18, 0, horizon + 18);
    hGlow.addColorStop(0, 'rgba(255, 77, 166, 0)');
    hGlow.addColorStop(0.5, dark ? 'rgba(255, 77, 166, 0.28)' : 'rgba(122, 20, 230, 0.16)');
    hGlow.addColorStop(1, 'rgba(255, 77, 166, 0)');
    ctx.fillStyle = hGlow;
    ctx.fillRect(0, horizon - 18, w, 36);

    // 4. Hyperspace token-warp speed streaks radiating from the horizon
    const maxR = Math.hypot(w * 0.55, h * 0.55);
    ctx.lineWidth = 1.6;
    for (const s of stars) {
      const r0 = s.dist * s.dist * maxR;
      const r1 = Math.min(maxR, (s.dist + 0.06) * (s.dist + 0.06) * maxR);
      const x0 = cx + Math.cos(s.angle) * r0;
      const y0 = horizon + Math.sin(s.angle) * r0;
      const x1 = cx + Math.cos(s.angle) * r1;
      const y1 = horizon + Math.sin(s.angle) * r1;
      ctx.strokeStyle = s.color;
      ctx.globalAlpha = (dark ? 0.45 : 0.28) * Math.min(1, s.dist * 1.6);
      ctx.beginPath();
      ctx.moveTo(x0, y0);
      ctx.lineTo(x1, y1);
      ctx.stroke();
    }
    ctx.globalAlpha = 1;

    // 5. Rotating 3D wireframe "AI Brain Core" octahedron
    const radius = Math.min(w, h) * 0.18;
    const ay = elapsed * 0.75;
    const ax = elapsed * 0.45;
    const rawVerts: [number, number, number][] = [
      [0, -1, 0],
      [1, 0, 0],
      [0, 0, 1],
      [-1, 0, 0],
      [0, 0, -1],
      [0, 1, 0],
    ];
    const proj = rawVerts.map(([vx, vy, vz]) => {
      // Rotate Y then X
      const rx = vx * Math.cos(ay) - vz * Math.sin(ay);
      const rz1 = vx * Math.sin(ay) + vz * Math.cos(ay);
      const ry = vy * Math.cos(ax) - rz1 * Math.sin(ax);
      const rz = vy * Math.sin(ax) + rz1 * Math.cos(ax);
      const persp = 2.6 / (2.6 - rz);
      return [cx + rx * radius * persp, horizon + ry * radius * persp] as const;
    });
    const edges: [number, number][] = [
      [0, 1],
      [0, 2],
      [0, 3],
      [0, 4],
      [5, 1],
      [5, 2],
      [5, 3],
      [5, 4],
      [1, 2],
      [2, 3],
      [3, 4],
      [4, 1],
    ];
    ctx.strokeStyle = dark ? 'rgba(0, 240, 255, 0.36)' : 'rgba(122, 20, 230, 0.24)';
    ctx.lineWidth = 1.4;
    for (const [a, b] of edges) {
      const pa = proj[a]!;
      const pb = proj[b]!;
      ctx.beginPath();
      ctx.moveTo(pa[0], pa[1]);
      ctx.lineTo(pb[0], pb[1]);
      ctx.stroke();
    }

    // 6. Drifting AI-slop buzzword & emoji rain
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    for (const d of drops) {
      ctx.save();
      ctx.globalAlpha = dark ? d.alpha : d.alpha * 0.78;
      ctx.fillStyle = dark ? '#e0aaff' : '#7a14e6';
      ctx.font = `900 ${d.size}px ui-monospace, SFMono-Regular, Menlo, sans-serif`;
      ctx.fillText(d.text, d.x * w, d.y * h);
      ctx.restore();
    }
    ctx.textAlign = 'left';
  };

  const isRunning = () => zoomerVersion() === 'max' && !document.hidden && !reducedMotion();

  const applyRootMark = () => {
    const active = zoomerVersion() === 'max';
    if (active) root.dataset.zoomerBg = '';
    else delete root.dataset.zoomerBg;
    canvas.hidden = !active;
  };

  const step = (ts: number) => {
    raf = 0;
    if (!isRunning()) return;
    if (ts - lastTs < 34) {
      raf = window.requestAnimationFrame(step);
      return;
    }
    const dt = Math.min(0.05, Math.max(0.016, (ts - (lastTs || ts)) / 1000));
    lastTs = ts;
    elapsed += dt;
    gridScroll = (gridScroll + dt * 0.48) % 1;

    for (const s of stars) {
      s.dist += s.speed * dt;
      if (s.dist > 1) {
        s.dist = 0.03;
        s.angle = Math.random() * Math.PI * 2;
      }
    }
    for (const d of drops) {
      d.y += d.vy * dt;
      if (d.y > 1.06) {
        d.y = -0.05;
        d.x = Math.random();
      }
    }

    syncBounds();
    draw();
    raf = window.requestAnimationFrame(step);
  };

  const kick = () => {
    applyRootMark();
    syncBounds();
    if (isRunning()) {
      if (!raf) {
        lastTs = performance.now();
        raf = window.requestAnimationFrame(step);
      }
    } else {
      window.cancelAnimationFrame(raf);
      raf = 0;
      if (zoomerVersion() === 'max') draw();
    }
  };

  const onVis = () => kick();
  const onResize = () => {
    syncBounds();
    if (zoomerVersion() === 'max') draw();
  };
  const unversion = onZoomerVersion(kick);
  const watchRoot = new MutationObserver(() => kick());
  watchRoot.observe(root, { attributeFilter: ['data-theme'] });

  const lookTimer = window.setInterval(() => {
    if (!host?.isConnected) syncBounds();
  }, 500);

  document.addEventListener('visibilitychange', onVis);
  window.addEventListener('resize', onResize);
  kick();

  stop = () => {
    unversion();
    window.cancelAnimationFrame(raf);
    window.clearInterval(lookTimer);
    document.removeEventListener('visibilitychange', onVis);
    window.removeEventListener('resize', onResize);
    watchRoot.disconnect();
    delete root.dataset.zoomerBg;
    canvas.remove();
  };
}
