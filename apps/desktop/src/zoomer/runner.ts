import { awardDopamine } from './dopamine';
import { zoomerSound } from './sound';

/**
 * Self-contained offline HTML5 Canvas brainrot engines for Zoomer Mode:
 *
 * 1. `createSubwayRunner`: 3-lane pseudo-3D neon Subway Surfers endless runner
 *    with oncoming graffiti trains, jumpable barriers, spinning gold coins
 *    (`+10 🪙` popups + Dopamine XP), rainbow hoverboard trails, speed lines,
 *    a fake live TikTok/Shorts engagement rail (`❤️ 420.6K`), AI Auto-Pilot,
 *    AND manual keyboard/click lane switching & jumping.
 * 2. `createSlimeKaraoke`: Hypnotic rainbow kinetic-sand / slime slicing canvas
 *    layered with rapid-fire bouncing MrBeast/TikTok word-by-word AI-slop
 *    karaoke captions ("AITA FOR SHIPPING TO PROD ON FRIDAY?! 💀").
 * 3. `createDvdBounce`: Classic bouncing neon "AI SLOP ✨ / DVD 🚀" logo with
 *    corner-hit celebrations (+250 XP & MLG fanfare).
 *
 * All three pause automatically when hidden, inactive, or under `prefers-reduced-motion`.
 */

export interface CanvasToy {
  setActive(active: boolean): void;
  destroy(): void;
}

export interface SubwayRunnerHandle extends CanvasToy {
  setAutoPlay(on: boolean): void;
  isAutoPlay(): boolean;
  moveLane(delta: -1 | 1): void;
  jump(): void;
}

interface Obstacle {
  lane: number; // 0, 1, 2
  z: number; // 1.0 (horizon) -> 0.0 (player) -> -0.2 (past)
  kind: 'train' | 'barrier' | 'coin';
  color: string;
  stripe: string;
  collected?: boolean;
}

interface CoinPopup {
  x: number;
  y: number;
  text: string;
  life: number;
}

const TRAIN_COLORS = [
  ['#ff3b9a', '#ffd93d'],
  ['#00e5ff', '#ff4da6'],
  ['#9b5cff', '#4affb5'],
  ['#ff7b00', '#00f0ff'],
] as const;

const DVD_COLORS = ['#d966ff', '#00f0ff', '#ff4da6', '#ffd93d', '#4affb5', '#7c5cff'];

const KARAOKE_WORDS = [
  'AITA',
  'FOR',
  'SHIPPING',
  'TO PROD',
  'ON FRIDAY?!',
  '💀',
  'NO CAP',
  'THE AGENT',
  'LITERALLY',
  'COOKED',
  'SO HARD',
  '🔥',
  '10X',
  'VELOCITY',
  'UNLOCKED',
  '🚀',
  'CHAT',
  'IS THIS',
  'REAL?!',
  '😭',
  'BRO REALLY',
  'USED',
  'AI SLOP',
  'AND IT',
  'PASSED CI',
  '💯',
  'DELVE INTO',
  'SYNERGY',
  '✨',
  'ABSOLUTE',
  'CINEMA',
  '🎬',
  'ZERO',
  'THOUGHTS',
  'JUST',
  'TOKENS',
  '🧠',
] as const;

const SLIME_PALETTE = ['#ff4da6', '#ffd93d', '#00f0ff', '#b84dff', '#4affb5', '#ff7b00'];

const reducedMotion = () =>
  typeof window !== 'undefined' &&
  typeof window.matchMedia === 'function' &&
  window.matchMedia('(prefers-reduced-motion: reduce)').matches;

export function createSubwayRunner(
  canvas: HTMLCanvasElement,
  onHud?: (stats: { score: number; coins: number; auto: boolean }) => void,
): SubwayRunnerHandle {
  let active = false;
  let autoPlay = true;
  let raf = 0;
  let lastTs = 0;

  let lane = 1;
  let visualLane = 1;
  let jumpY = 0;
  let jumpVy = 0;
  let distance = 0;
  let runCoins = 0;
  let likes = 420_690;
  let speed = 0.85;
  let spawnCooldown = 0.16;
  let flashTimer = 0;
  let trackOffset = 0;
  let hueTick = 0;
  const obstacles: Obstacle[] = [];
  const popups: CoinPopup[] = [];
  const trail: { x: number; y: number }[] = [];

  const resetRun = () => {
    lane = 1;
    visualLane = 1;
    jumpY = 0;
    jumpVy = 0;
    distance = 0;
    speed = 0.85;
    obstacles.length = 0;
    trail.length = 0;
    flashTimer = 0.4;
  };

  const spawnWave = () => {
    const blocked = new Set<number>();
    const mainLane = Math.floor(Math.random() * 3);
    const kind: Obstacle['kind'] = Math.random() < 0.65 ? 'train' : 'barrier';
    const pair = TRAIN_COLORS[Math.floor(Math.random() * TRAIN_COLORS.length)]!;
    obstacles.push({
      lane: mainLane,
      z: 1.05,
      kind,
      color: pair[0],
      stripe: pair[1],
    });
    blocked.add(mainLane);

    if (Math.random() < 0.48) {
      const otherLanes = [0, 1, 2].filter((l) => l !== mainLane);
      const second = otherLanes[Math.floor(Math.random() * otherLanes.length)]!;
      const pair2 = TRAIN_COLORS[Math.floor(Math.random() * TRAIN_COLORS.length)]!;
      obstacles.push({
        lane: second,
        z: 1.05 + Math.random() * 0.08,
        kind: Math.random() < 0.52 ? 'train' : 'barrier',
        color: pair2[0],
        stripe: pair2[1],
      });
      blocked.add(second);
    }

    const freeLane = [0, 1, 2].find((l) => !blocked.has(l)) ?? 1;
    for (let i = 0; i < 4; i++) {
      obstacles.push({
        lane: freeLane,
        z: 0.94 + i * 0.08,
        kind: 'coin',
        color: '#ffd93d',
        stripe: '#ffffff',
      });
    }
  };

  const runAutoPilot = () => {
    const dangerAt = (checkLane: number) =>
      obstacles.some(
        (o) =>
          o.lane === checkLane &&
          o.kind !== 'coin' &&
          o.z > -0.02 &&
          o.z < 0.36 &&
          !(o.kind === 'barrier' && jumpY > 0.25),
      );
    if (dangerAt(lane)) {
      const barrierAhead = obstacles.find(
        (o) => o.lane === lane && o.kind === 'barrier' && o.z > 0.04 && o.z < 0.26,
      );
      if (barrierAhead && jumpY === 0) {
        jumpVy = 2.75;
        return;
      }
      const safe = [0, 1, 2].filter((l) => !dangerAt(l));
      if (safe.length > 0) {
        safe.sort((a, b) => Math.abs(a - lane) - Math.abs(b - lane));
        lane = safe[0]!;
        return;
      }
    }
    const coin = obstacles.find(
      (o) => o.kind === 'coin' && !o.collected && o.z > 0.1 && o.z < 0.48,
    );
    if (coin && !dangerAt(coin.lane)) lane = coin.lane;
  };

  const draw = () => {
    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    const w = canvas.width;
    const h = canvas.height;
    const horizonY = h * 0.28;
    const vanishX = w * 0.48;

    // Vaporwave hyper-saturated sky
    const sky = ctx.createLinearGradient(0, 0, 0, horizonY);
    sky.addColorStop(0, '#0c0224');
    sky.addColorStop(0.5, '#5b0eb5');
    sky.addColorStop(1, '#ff3b9a');
    ctx.fillStyle = sky;
    ctx.fillRect(0, 0, w, horizonY);

    // Striped retro sun
    const sunR = Math.min(w, h) * 0.16;
    ctx.fillStyle = '#ffd93d';
    ctx.beginPath();
    ctx.arc(vanishX, horizonY - 2, sunR, Math.PI, 0);
    ctx.fill();
    ctx.fillStyle = '#ff3b9a';
    for (let sy = 4; sy < sunR; sy += 7) {
      ctx.fillRect(vanishX - sunR, horizonY - sy, sunR * 2, 2);
    }

    // Ground
    const ground = ctx.createLinearGradient(0, horizonY, 0, h);
    ground.addColorStop(0, '#1f0b45');
    ground.addColorStop(1, '#080214');
    ctx.fillStyle = ground;
    ctx.fillRect(0, horizonY, w, h - horizonY);

    const project = (laneIdx: number, z: number) => {
      const p = Math.max(0.02, 1 - z);
      const persp = p * p;
      const y = horizonY + (h - horizonY) * persp;
      const trackHalf = w * 0.42 * (0.14 + 0.86 * persp);
      const laneOffset = (laneIdx - 1) * (trackHalf * 0.66);
      const scale = 0.16 + 0.84 * persp;
      return { x: vanishX + laneOffset, y, scale, trackHalf };
    };

    // Scrolling rail sleepers
    ctx.strokeStyle = 'rgba(217, 102, 255, 0.34)';
    ctx.lineWidth = 1.5;
    for (let i = 0; i < 14; i++) {
      const z = (((i / 14 - trackOffset) % 1) + 1) % 1;
      const row = project(1, z);
      ctx.beginPath();
      ctx.moveTo(vanishX - row.trackHalf, row.y);
      ctx.lineTo(vanishX + row.trackHalf, row.y);
      ctx.stroke();
    }

    // Glowing cyan lane rails
    ctx.strokeStyle = 'rgba(0, 240, 255, 0.68)';
    ctx.lineWidth = 1.6;
    for (const edge of [-1.5, -0.5, 0.5, 1.5]) {
      const top = project(1 + edge / 1.5, 1);
      const bot = project(1 + edge / 1.5, 0);
      ctx.beginPath();
      ctx.moveTo(top.x, horizonY);
      ctx.lineTo(bot.x, h);
      ctx.stroke();
    }

    // Peripheral speed lines
    ctx.strokeStyle = 'rgba(255, 255, 255, 0.22)';
    ctx.lineWidth = 1;
    for (let i = 0; i < 6; i++) {
      const phase = (hueTick * 3 + i * 0.37) % 1;
      const side = i % 2 === 0 ? -1 : 1;
      const sx = vanishX + side * (w * 0.18 + phase * w * 0.34);
      const sy = horizonY + phase * (h - horizonY);
      ctx.beginPath();
      ctx.moveTo(sx, sy);
      ctx.lineTo(sx + side * 14, sy + 20);
      ctx.stroke();
    }

    // Obstacles & coins far-to-near
    const sorted = [...obstacles].sort((a, b) => b.z - a.z);
    for (const o of sorted) {
      if (o.collected || o.z < -0.1 || o.z > 1.05) continue;
      const pt = project(o.lane, o.z);
      if (o.kind === 'coin') {
        const spin = Math.max(0.25, Math.abs(Math.cos(hueTick * 8 + o.z * 12)));
        const r = Math.max(3, 10.5 * pt.scale);
        ctx.fillStyle = '#ffd93d';
        ctx.beginPath();
        ctx.ellipse(pt.x, pt.y - r * 1.45, r * spin, r, 0, 0, Math.PI * 2);
        ctx.fill();
        ctx.strokeStyle = '#ffffff';
        ctx.lineWidth = 1.2;
        ctx.stroke();
      } else if (o.kind === 'barrier') {
        const bw = 42 * pt.scale;
        const bh = 21 * pt.scale;
        ctx.fillStyle = '#ff3b9a';
        ctx.fillRect(pt.x - bw / 2, pt.y - bh, bw, bh);
        ctx.fillStyle = '#ffd93d';
        ctx.fillRect(pt.x - bw / 2, pt.y - bh * 0.65, bw, bh * 0.26);
      } else {
        // Subway train with graffiti racing stripe + headlights
        const tw = 46 * pt.scale;
        const th = 54 * pt.scale;
        ctx.fillStyle = o.color;
        ctx.fillRect(pt.x - tw / 2, pt.y - th, tw, th);
        ctx.fillStyle = o.stripe;
        ctx.fillRect(pt.x - tw / 2, pt.y - th * 0.48, tw, th * 0.14);
        ctx.fillStyle = '#0e0324';
        ctx.fillRect(pt.x - tw * 0.36, pt.y - th * 0.84, tw * 0.72, th * 0.28);
        ctx.fillStyle = '#fff9c4';
        const hr = Math.max(1.5, 4 * pt.scale);
        ctx.beginPath();
        ctx.arc(pt.x - tw * 0.24, pt.y - th * 0.22, hr, 0, Math.PI * 2);
        ctx.arc(pt.x + tw * 0.24, pt.y - th * 0.22, hr, 0, Math.PI * 2);
        ctx.fill();
      }
    }

    // Rainbow hoverboard trail
    const player = project(visualLane, 0.09);
    const lift = jumpY * 40;
    trail.unshift({ x: player.x, y: player.y - 3 - lift });
    if (trail.length > 9) trail.pop();
    for (let i = trail.length - 1; i >= 1; i--) {
      const seg = trail[i]!;
      const alpha = (1 - i / trail.length) * 0.7;
      ctx.fillStyle = SLIME_PALETTE[i % SLIME_PALETTE.length]!;
      ctx.globalAlpha = alpha;
      const spread = 14 * (1 - i / trail.length);
      ctx.fillRect(seg.x - spread, seg.y + i * 2.2, spread * 2, 4);
    }
    ctx.globalAlpha = 1;

    // Player shadow, hoverboard, hoodie, cap
    ctx.fillStyle = 'rgba(0, 0, 0, 0.5)';
    ctx.beginPath();
    ctx.ellipse(player.x, player.y + 2, 16 * (1 - jumpY * 0.3), 5, 0, 0, Math.PI * 2);
    ctx.fill();
    ctx.fillStyle = '#00f0ff';
    ctx.fillRect(player.x - 16, player.y - 6 - lift, 32, 6);
    ctx.fillStyle = '#e070ff';
    ctx.fillRect(player.x - 10, player.y - 28 - lift, 20, 22);
    ctx.fillStyle = '#ffd93d';
    ctx.beginPath();
    ctx.arc(player.x, player.y - 35 - lift, 8.5, 0, Math.PI * 2);
    ctx.fill();

    // Floating coin popups
    for (const pop of popups) {
      ctx.save();
      ctx.globalAlpha = Math.max(0, 1 - pop.life / 0.55);
      ctx.fillStyle = '#ffd93d';
      ctx.strokeStyle = '#120428';
      ctx.lineWidth = 3;
      ctx.font = '900 11px system-ui, sans-serif';
      ctx.textAlign = 'center';
      ctx.strokeText(pop.text, pop.x, pop.y);
      ctx.fillText(pop.text, pop.x, pop.y);
      ctx.restore();
    }

    // Fake TikTok/Shorts engagement sidebar on right edge
    const railX = w - 22;
    ctx.fillStyle = 'rgba(9, 3, 20, 0.55)';
    ctx.fillRect(w - 38, h * 0.34, 34, 78);
    ctx.textAlign = 'center';
    ctx.font = '11px system-ui, "Apple Color Emoji", sans-serif';
    ctx.fillText('❤️', railX, h * 0.34 + 14);
    ctx.fillStyle = '#ffffff';
    ctx.font = 'bold 8px ui-monospace, monospace';
    ctx.fillText(`${(likes / 1000).toFixed(1)}K`, railX, h * 0.34 + 26);
    ctx.font = '11px system-ui, "Apple Color Emoji", sans-serif';
    ctx.fillText('🔥', railX, h * 0.34 + 44);
    ctx.fillStyle = '#ffd93d';
    ctx.font = 'bold 8px ui-monospace, monospace';
    ctx.fillText('LIVE', railX, h * 0.34 + 56);
    ctx.font = '10px system-ui, "Apple Color Emoji", sans-serif';
    ctx.fillText('🚀', railX, h * 0.34 + 71);
    ctx.textAlign = 'left';

    if (flashTimer > 0) {
      ctx.fillStyle = `rgba(255, 77, 166, ${Math.min(0.45, flashTimer)})`;
      ctx.fillRect(0, 0, w, h);
    }

    // Top HUD pill
    ctx.fillStyle = 'rgba(13, 6, 24, 0.78)';
    ctx.fillRect(5, 5, w - 10, 20);
    ctx.fillStyle = '#f7eeff';
    ctx.font = 'bold 10px ui-monospace, SFMono-Regular, Menlo, monospace';
    ctx.textBaseline = 'middle';
    ctx.fillText(`🚇 ${Math.floor(distance * 10)}m`, 10, 15);
    ctx.fillStyle = '#ffd93d';
    ctx.textAlign = 'right';
    ctx.fillText(`🪙 ${runCoins} · ${autoPlay ? 'AUTO' : 'PLAY'}`, w - 10, 15);
    ctx.textAlign = 'left';
  };

  const step = (ts: number) => {
    raf = 0;
    if (!active || document.hidden || reducedMotion()) return;
    if (ts - lastTs < 30) {
      raf = window.requestAnimationFrame(step);
      return;
    }
    const dt = Math.min(0.05, Math.max(0.016, (ts - (lastTs || ts)) / 1000));
    lastTs = ts;
    hueTick += dt;
    likes += Math.round(dt * 42);

    speed = Math.min(1.65, speed + dt * 0.018);
    distance += speed * dt * 14;
    trackOffset = (trackOffset + speed * dt * 1.55) % 1;
    if (flashTimer > 0) flashTimer = Math.max(0, flashTimer - dt);

    spawnCooldown -= dt;
    if (spawnCooldown <= 0) {
      spawnWave();
      spawnCooldown = Math.max(0.44, 0.86 - (speed - 0.85) * 0.45);
    }

    if (autoPlay) runAutoPilot();

    visualLane += (lane - visualLane) * Math.min(1, dt * 16);
    if (jumpY > 0 || jumpVy !== 0) {
      jumpY += jumpVy * dt;
      jumpVy -= 7.6 * dt;
      if (jumpY <= 0) {
        jumpY = 0;
        jumpVy = 0;
      }
    }

    for (let i = popups.length - 1; i >= 0; i--) {
      const p = popups[i]!;
      p.life += dt;
      p.y -= 38 * dt;
      if (p.life >= 0.55) popups.splice(i, 1);
    }

    for (let i = obstacles.length - 1; i >= 0; i--) {
      const o = obstacles[i]!;
      o.z -= speed * dt;
      if (o.z < -0.15) {
        obstacles.splice(i, 1);
        continue;
      }
      if (!o.collected && Math.abs(o.z - 0.09) < 0.08 && Math.abs(o.lane - visualLane) < 0.45) {
        if (o.kind === 'coin') {
          o.collected = true;
          runCoins += 1;
          likes += 137;
          popups.push({
            x: canvas.width * (0.28 + o.lane * 0.2),
            y: canvas.height * 0.72,
            text: '+10 🪙',
            life: 0,
          });
          if (!autoPlay) zoomerSound.play('coin');
          awardDopamine(2, { kind: 'coin' });
        } else if (o.kind === 'barrier' && jumpY > 0.24) {
          // Cleared!
        } else if (!autoPlay) {
          zoomerSound.play('boom');
          resetRun();
          break;
        }
      }
    }

    draw();
    onHud?.({ score: Math.floor(distance * 10), coins: runCoins, auto: autoPlay });
    raf = window.requestAnimationFrame(step);
  };

  const startLoop = () => {
    if (!raf && active && !document.hidden && !reducedMotion()) {
      lastTs = performance.now();
      raf = window.requestAnimationFrame(step);
    } else if (active) {
      draw();
    }
  };

  const onVis = () => {
    if (document.hidden) {
      window.cancelAnimationFrame(raf);
      raf = 0;
    } else {
      startLoop();
    }
  };
  document.addEventListener('visibilitychange', onVis);

  return {
    setActive(on) {
      active = on;
      if (on) startLoop();
      else {
        window.cancelAnimationFrame(raf);
        raf = 0;
      }
    },
    setAutoPlay(on) {
      autoPlay = on;
      onHud?.({ score: Math.floor(distance * 10), coins: runCoins, auto: autoPlay });
    },
    isAutoPlay: () => autoPlay,
    moveLane(delta) {
      autoPlay = false;
      lane = Math.max(0, Math.min(2, lane + delta));
      zoomerSound.play('pop');
    },
    jump() {
      autoPlay = false;
      if (jumpY === 0) {
        jumpVy = 2.75;
        zoomerSound.play('pop');
      }
    },
    destroy() {
      active = false;
      window.cancelAnimationFrame(raf);
      raf = 0;
      document.removeEventListener('visibilitychange', onVis);
    },
  };
}

/**
 * Hypnotic rainbow kinetic-slime slicer layered with rapid-fire bouncing
 * MrBeast/TikTok word-by-word AI-slop karaoke captions.
 */
export function createSlimeKaraoke(canvas: HTMLCanvasElement): CanvasToy {
  let active = false;
  let raf = 0;
  let lastTs = 0;
  let elapsed = 0;
  let slicePhase = 0;
  let wordIndex = 0;
  let wordTimer = 0;

  const draw = () => {
    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    const w = canvas.width;
    const h = canvas.height;

    ctx.fillStyle = '#110624';
    ctx.fillRect(0, 0, w, h);

    // Layered rainbow kinetic-sand / slime block being sliced into tumbling ribbons
    const blockY = h * 0.42;
    const blockH = h * 0.5;
    const layerH = blockH / SLIME_PALETTE.length;
    const cutX = w * (0.24 + 0.56 * (0.5 + 0.5 * Math.sin(elapsed * 1.4)));

    for (let i = 0; i < SLIME_PALETTE.length; i++) {
      ctx.fillStyle = SLIME_PALETTE[i]!;
      const wave = Math.sin(elapsed * 4 + i * 0.9) * 3;
      ctx.fillRect(10, blockY + i * layerH + wave, cutX - 10, layerH + 1);

      // Sliced peeling ribbon falling to the right
      const fall = slicePhase * 22;
      ctx.save();
      ctx.translate(cutX + 4 + fall * 0.5, blockY + i * layerH + fall * 0.35);
      ctx.rotate(slicePhase * 0.55);
      ctx.fillRect(0, 0, Math.max(12, w - cutX - 16), layerH - 1);
      ctx.restore();
    }

    // Gleaming neon slicer blade sweeping downward
    const bladeY = blockY - 8 + slicePhase * (blockH + 12);
    ctx.fillStyle = '#ffffff';
    ctx.fillRect(cutX - 2, Math.max(4, bladeY - 26), 4, 28);
    ctx.fillStyle = '#00f0ff';
    ctx.fillRect(cutX - 1, Math.max(4, bladeY - 26), 2, 28);

    // Bouncing TikTok / MrBeast word-by-word bold outlined karaoke caption!
    const word = KARAOKE_WORDS[wordIndex % KARAOKE_WORDS.length]!;
    const popScale = 1 + Math.max(0, 0.24 - wordTimer * 1.4);
    const captionColor =
      wordIndex % 3 === 0 ? '#ffd93d' : wordIndex % 3 === 1 ? '#00f0ff' : '#ff5ca8';

    ctx.save();
    ctx.translate(w / 2, h * 0.32);
    ctx.scale(popScale, popScale);
    ctx.rotate(Math.sin(wordIndex * 1.7) * 0.06);
    ctx.font = '900 22px Impact, "Arial Black", system-ui, sans-serif';
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.lineWidth = 5;
    ctx.strokeStyle = '#090214';
    ctx.strokeText(word, 0, 0);
    ctx.fillStyle = captionColor;
    ctx.fillText(word, 0, 0);
    ctx.restore();

    // Mini label
    ctx.fillStyle = 'rgba(9, 3, 20, 0.72)';
    ctx.fillRect(6, h - 18, 128, 14);
    ctx.fillStyle = '#d4b8ff';
    ctx.font = 'bold 8.5px ui-monospace, monospace';
    ctx.textBaseline = 'middle';
    ctx.fillText('🧪 ASMR SLIME + AI STORY', 10, h - 11);
  };

  const step = (ts: number) => {
    raf = 0;
    if (!active || document.hidden || reducedMotion()) return;
    if (ts - lastTs < 32) {
      raf = window.requestAnimationFrame(step);
      return;
    }
    const dt = Math.min(0.05, Math.max(0.016, (ts - (lastTs || ts)) / 1000));
    lastTs = ts;
    elapsed += dt;
    slicePhase = (slicePhase + dt * 0.95) % 1;
    wordTimer += dt;
    if (wordTimer >= 0.42) {
      wordTimer = 0;
      wordIndex = (wordIndex + 1) % KARAOKE_WORDS.length;
    }
    draw();
    raf = window.requestAnimationFrame(step);
  };

  const startLoop = () => {
    if (!raf && active && !document.hidden && !reducedMotion()) {
      lastTs = performance.now();
      raf = window.requestAnimationFrame(step);
    } else if (active) {
      draw();
    }
  };

  const onVis = () => {
    if (document.hidden) {
      window.cancelAnimationFrame(raf);
      raf = 0;
    } else {
      startLoop();
    }
  };
  document.addEventListener('visibilitychange', onVis);

  return {
    setActive(on) {
      active = on;
      if (on) startLoop();
      else {
        window.cancelAnimationFrame(raf);
        raf = 0;
      }
    },
    destroy() {
      active = false;
      window.cancelAnimationFrame(raf);
      raf = 0;
      document.removeEventListener('visibilitychange', onVis);
    },
  };
}

export function createDvdBounce(
  canvas: HTMLCanvasElement,
  onStats?: (stats: { bounces: number; corners: number }) => void,
): CanvasToy {
  let active = false;
  let raf = 0;
  let lastTs = 0;
  let x = 28;
  let y = 34;
  let vx = 96;
  let vy = 78;
  let colorIdx = 0;
  let bounces = 0;
  let corners = 0;
  const boxW = 86;
  const boxH = 38;

  const draw = () => {
    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    const w = canvas.width;
    const h = canvas.height;
    ctx.fillStyle = '#090314';
    ctx.fillRect(0, 0, w, h);

    ctx.strokeStyle = 'rgba(124, 92, 255, 0.16)';
    ctx.lineWidth = 1;
    for (let gx = 0; gx < w; gx += 24) {
      ctx.beginPath();
      ctx.moveTo(gx, 0);
      ctx.lineTo(gx, h);
      ctx.stroke();
    }
    for (let gy = 0; gy < h; gy += 24) {
      ctx.beginPath();
      ctx.moveTo(0, gy);
      ctx.lineTo(w, gy);
      ctx.stroke();
    }

    const color = DVD_COLORS[colorIdx % DVD_COLORS.length]!;
    ctx.fillStyle = color;
    ctx.beginPath();
    ctx.roundRect(x, y, boxW, boxH, 10);
    ctx.fill();

    ctx.fillStyle = '#0d0618';
    ctx.font = 'bold 12px system-ui, -apple-system, sans-serif';
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.fillText('AI SLOP ✨', x + boxW / 2, y + boxH * 0.36);
    ctx.font = 'bold 10px ui-monospace, SFMono-Regular, Menlo, monospace';
    ctx.fillText('DVD 🚀', x + boxW / 2, y + boxH * 0.72);
    ctx.textAlign = 'left';

    ctx.fillStyle = '#f7eeff';
    ctx.font = 'bold 10px ui-monospace, SFMono-Regular, Menlo, monospace';
    ctx.fillText(`BOUNCES ${bounces}  ·  CORNERS ${corners}`, 10, h - 12);
  };

  const step = (ts: number) => {
    raf = 0;
    if (!active || document.hidden || reducedMotion()) return;
    if (ts - lastTs < 30) {
      raf = window.requestAnimationFrame(step);
      return;
    }
    const dt = Math.min(0.05, Math.max(0.016, (ts - (lastTs || ts)) / 1000));
    lastTs = ts;

    x += vx * dt;
    y += vy * dt;
    const maxX = Math.max(1, canvas.width - boxW);
    const maxY = Math.max(1, canvas.height - boxH);
    let hitX = false;
    let hitY = false;

    if (x <= 0) {
      x = 0;
      vx = Math.abs(vx);
      hitX = true;
    } else if (x >= maxX) {
      x = maxX;
      vx = -Math.abs(vx);
      hitX = true;
    }
    if (y <= 0) {
      y = 0;
      vy = Math.abs(vy);
      hitY = true;
    } else if (y >= maxY) {
      y = maxY;
      vy = -Math.abs(vy);
      hitY = true;
    }

    if (hitX || hitY) {
      bounces += 1;
      colorIdx = (colorIdx + 1) % DVD_COLORS.length;
      const nearCorner = (x <= 4 || x >= maxX - 4) && (y <= 4 || y >= maxY - 4);
      if ((hitX && hitY) || nearCorner) {
        corners += 1;
        zoomerSound.play('fanfare');
        awardDopamine(250, { kind: 'dvd', label: 'DVD CORNER HIT!! 💯', celebrate: true });
      }
      onStats?.({ bounces, corners });
    }

    draw();
    raf = window.requestAnimationFrame(step);
  };

  const startLoop = () => {
    if (!raf && active && !document.hidden && !reducedMotion()) {
      lastTs = performance.now();
      raf = window.requestAnimationFrame(step);
    } else if (active) {
      draw();
    }
  };

  const onVis = () => {
    if (document.hidden) {
      window.cancelAnimationFrame(raf);
      raf = 0;
    } else {
      startLoop();
    }
  };
  document.addEventListener('visibilitychange', onVis);

  return {
    setActive(on) {
      active = on;
      if (on) startLoop();
      else {
        window.cancelAnimationFrame(raf);
        raf = 0;
      }
    },
    destroy() {
      active = false;
      window.cancelAnimationFrame(raf);
      raf = 0;
      document.removeEventListener('visibilitychange', onVis);
    },
  };
}
