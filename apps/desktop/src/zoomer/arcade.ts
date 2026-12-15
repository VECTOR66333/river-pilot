import { awardDopamine } from './dopamine';
import { type CanvasToy } from './runner';
import { zoomerSound } from './sound';

/**
 * Three additional self-contained offline surfer-type HTML5 Canvas games for
 * Zoomer Mode's 4X Peripheral Surround layout:
 *
 * 1. `createMinecraftParkour`: Endless voxel parkour jumper over a glowing lava
 *    void (grass/diamond/gold/obsidian platforms, blocky runner doing 360° neo
 *    flips, lava embers, click for manual jump / boost).
 * 2. `createGtaMegaRamp`: Endless rainbow sky-ramp stunt supercar surfer (3D
 *    perspective neon ramp, `>>>` boost chevrons, stunt hoops, twin nitro flames,
 *    barrel rolls, click for NITRO BOOST).
 * 3. `createGeometrySurfer`: Endless Geometry Dash neon cube surfer (beat-synced
 *    scrolling floor, glowing pink spikes, jump pads, rotating cube with trail
 *    sparks, click for manual jump).
 *
 * All three throttle to ~28 fps and pause automatically when hidden, inactive,
 * or under `prefers-reduced-motion`.
 */

const reducedMotion = () =>
  typeof window !== 'undefined' &&
  typeof window.matchMedia === 'function' &&
  window.matchMedia('(prefers-reduced-motion: reduce)').matches;

const RAINBOW = ['#ff4da6', '#ff8c00', '#ffd93d', '#4affb5', '#00f0ff', '#b84dff'];

// ── 1. Minecraft Parkour Surfer ──────────────────────────────────────────────

interface VoxelBlock {
  x: number;
  y: number;
  w: number;
  top: string;
  side: string;
  passed?: boolean;
}

const BLOCK_STYLES = [
  ['#4aff6e', '#7c4d2b'], // grass + dirt
  ['#00f0ff', '#245c7a'], // diamond
  ['#ffd93d', '#996b00'], // gold
  ['#c066ff', '#321454'], // amethyst / obsidian
] as const;

export function createMinecraftParkour(canvas: HTMLCanvasElement): CanvasToy {
  let active = false;
  let raf = 0;
  let lastTs = 0;
  let elapsed = 0;
  let jumps = 0;
  let playerY = 64;
  let playerVy = 0;
  let spin = 0;
  let callout = '';
  let calloutLife = 0;

  const blocks: VoxelBlock[] = [
    { x: 16, y: 84, w: 54, top: '#4aff6e', side: '#7c4d2b', passed: true },
    { x: 96, y: 74, w: 46, top: '#00f0ff', side: '#245c7a' },
    { x: 168, y: 86, w: 48, top: '#ffd93d', side: '#996b00' },
    { x: 242, y: 70, w: 44, top: '#c066ff', side: '#321454' },
  ];

  const triggerJump = (manual = false) => {
    playerVy = -215;
    spin = Math.PI * 2;
    jumps += 1;
    if (jumps % 4 === 0 || manual) {
      callout = manual ? 'MANUAL NEO! ⚡' : jumps % 8 === 0 ? '360° NEO! 🔥' : 'CLUTCH! 💎';
      calloutLife = 0.7;
    }
    if (manual) {
      zoomerSound.play('pop');
      awardDopamine(3, { kind: 'coin' });
    }
  };

  const onClick = () => {
    zoomerSound.unlock();
    triggerJump(true);
  };
  canvas.addEventListener('click', onClick);

  const draw = () => {
    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    const w = canvas.width;
    const h = canvas.height;

    // Twilight sky
    const sky = ctx.createLinearGradient(0, 0, 0, h);
    sky.addColorStop(0, '#0b0422');
    sky.addColorStop(0.62, '#2d0b59');
    sky.addColorStop(1, '#ff4500');
    ctx.fillStyle = sky;
    ctx.fillRect(0, 0, w, h);

    // Rising lava embers
    for (let i = 0; i < 8; i++) {
      const ex = (i * 37 + elapsed * 24) % w;
      const ey = h - 10 - ((elapsed * 36 + i * 29) % 52);
      ctx.fillStyle = i % 2 === 0 ? '#ffd93d' : '#ff5500';
      ctx.fillRect(ex, ey, 3, 3);
    }

    // Glowing lava floor
    ctx.fillStyle = '#ff3b00';
    ctx.fillRect(0, h - 14, w, 14);
    ctx.fillStyle = '#ffd93d';
    for (let lx = 0; lx < w; lx += 22) {
      const shift = Math.sin(elapsed * 4 + lx) * 4;
      ctx.fillRect(lx + shift, h - 12, 10, 4);
    }

    // Floating voxel platforms
    for (const b of blocks) {
      ctx.fillStyle = b.side;
      ctx.fillRect(b.x, b.y + 6, b.w, 16);
      ctx.fillStyle = b.top;
      ctx.fillRect(b.x, b.y, b.w, 7);
      // Voxel highlight pixel
      ctx.fillStyle = 'rgba(255,255,255,0.35)';
      ctx.fillRect(b.x + 2, b.y + 1, b.w - 4, 2);
    }

    // Blocky parkour runner at x = 44
    const px = 44;
    ctx.save();
    ctx.translate(px, playerY - 12);
    ctx.rotate(spin);
    // Legs
    ctx.fillStyle = '#3b4dff';
    ctx.fillRect(-5, 2, 4, 10);
    ctx.fillRect(1, 2, 4, 10);
    // Cyan shirt torso
    ctx.fillStyle = '#00e5ff';
    ctx.fillRect(-6, -8, 12, 11);
    // Head
    ctx.fillStyle = '#ffcf9e';
    ctx.fillRect(-5, -17, 10, 9);
    // Diamond sword
    ctx.fillStyle = '#5cfffa';
    ctx.fillRect(6, -12, 3, 12);
    ctx.restore();

    if (calloutLife > 0) {
      ctx.save();
      ctx.globalAlpha = Math.min(1, calloutLife * 2);
      ctx.font = '900 11px Impact, system-ui, sans-serif';
      ctx.fillStyle = '#ffd93d';
      ctx.strokeStyle = '#0c0220';
      ctx.lineWidth = 3;
      ctx.strokeText(callout, px + 14, Math.max(26, playerY - 26));
      ctx.fillText(callout, px + 14, Math.max(26, playerY - 26));
      ctx.restore();
    }

    // HUD
    ctx.fillStyle = 'rgba(11, 4, 34, 0.72)';
    ctx.fillRect(5, 5, w - 10, 17);
    ctx.fillStyle = '#4affb5';
    ctx.font = 'bold 9.5px ui-monospace, monospace';
    ctx.textBaseline = 'middle';
    ctx.fillText(`⛏️ PARKOUR`, 9, 13.5);
    ctx.fillStyle = '#ffd93d';
    ctx.textAlign = 'right';
    ctx.fillText(`JUMPS ${jumps}`, w - 9, 13.5);
    ctx.textAlign = 'left';
  };

  const step = (ts: number) => {
    raf = 0;
    if (!active || document.hidden || reducedMotion()) return;
    if (ts - lastTs < 34) {
      raf = window.requestAnimationFrame(step);
      return;
    }
    const dt = Math.min(0.05, Math.max(0.016, (ts - (lastTs || ts)) / 1000));
    lastTs = ts;
    elapsed += dt;
    if (calloutLife > 0) calloutLife = Math.max(0, calloutLife - dt);
    if (spin > 0) spin = Math.max(0, spin - dt * 13);

    const scroll = 96 * dt;
    for (const b of blocks) b.x -= scroll;
    while (blocks.length > 0 && blocks[0]!.x + blocks[0]!.w < -12) blocks.shift();

    const last = blocks[blocks.length - 1]!;
    if (last.x + last.w < canvas.width + 24) {
      const style = BLOCK_STYLES[Math.floor(Math.random() * BLOCK_STYLES.length)]!;
      const gap = 24 + Math.random() * 26;
      const nextY = Math.max(54, Math.min(92, last.y + (Math.random() - 0.5) * 28));
      blocks.push({
        x: last.x + last.w + gap,
        y: nextY,
        w: 40 + Math.random() * 20,
        top: style[0],
        side: style[1],
      });
    }

    // Physics + auto-parkour jump at platform edge
    playerVy += 620 * dt;
    playerY += playerVy * dt;

    const px = 44;
    const under = blocks.find((b) => px >= b.x - 5 && px <= b.x + b.w + 5);
    if (under && playerVy >= 0 && playerY >= under.y - 2 && playerY <= under.y + 18) {
      playerY = under.y;
      playerVy = 0;
      if (!under.passed) {
        under.passed = true;
        awardDopamine(1, { kind: 'coin' });
      }
      // Auto-jump right before the edge!
      if (px >= under.x + under.w - 10) {
        triggerJump(false);
      }
    } else if (playerY > canvas.height - 20) {
      // Clutch save bounce off lava!
      playerY = canvas.height - 22;
      triggerJump(false);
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
    } else startLoop();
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
      canvas.removeEventListener('click', onClick);
      document.removeEventListener('visibilitychange', onVis);
    },
  };
}

// ── 2. GTA V Mega-Ramp Stunt Supercar Surfer ─────────────────────────────────

export function createGtaMegaRamp(canvas: HTMLCanvasElement): CanvasToy {
  let active = false;
  let raf = 0;
  let lastTs = 0;
  let elapsed = 0;
  let carX = 0; // -1..1
  let targetX = 0;
  let nitro = 0;
  let airTime = 0;
  let roll = 0;
  let ringZ = 1.0;
  let stunts = 0;

  const boost = () => {
    nitro = 1.0;
    airTime = 0.75;
    stunts += 1;
    zoomerSound.play('send');
    awardDopamine(5, { kind: 'coin' });
  };

  const onClick = () => {
    zoomerSound.unlock();
    boost();
  };
  canvas.addEventListener('click', onClick);

  const draw = () => {
    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    const w = canvas.width;
    const h = canvas.height;
    const horizonY = h * 0.36;
    const cx = w * 0.5;

    // Bright California sunset sky
    const sky = ctx.createLinearGradient(0, 0, 0, h);
    sky.addColorStop(0, '#091540');
    sky.addColorStop(0.38, '#9b23ea');
    sky.addColorStop(0.68, '#ff4da6');
    sky.addColorStop(1, '#120624');
    ctx.fillStyle = sky;
    ctx.fillRect(0, 0, w, h);

    // Passing clouds
    ctx.fillStyle = 'rgba(255, 255, 255, 0.22)';
    for (let i = 0; i < 4; i++) {
      const cloudX = ((((i * 74 - elapsed * 22) % (w + 60)) + (w + 60)) % (w + 60)) - 30;
      ctx.beginPath();
      ctx.roundRect(cloudX, 18 + (i % 2) * 12, 36, 9, 5);
      ctx.fill();
    }

    // 3D Rainbow Mega-Ramp perspective stripes
    const stripes = RAINBOW.length;
    const topW = w * 0.14;
    const botW = w * 0.88;
    for (let i = 0; i < stripes; i++) {
      const t0 = i / stripes - 0.5;
      const t1 = (i + 1) / stripes - 0.5;
      ctx.fillStyle = RAINBOW[i]!;
      ctx.beginPath();
      ctx.moveTo(cx + t0 * topW, horizonY);
      ctx.lineTo(cx + t1 * topW, horizonY);
      ctx.lineTo(cx + t1 * botW, h);
      ctx.lineTo(cx + t0 * botW, h);
      ctx.closePath();
      ctx.fill();
    }

    // Scrolling speed-boost chevrons on the ramp
    ctx.strokeStyle = 'rgba(255, 255, 255, 0.72)';
    ctx.lineWidth = 2;
    for (let i = 0; i < 6; i++) {
      const p = (i / 6 + elapsed * (nitro > 0 ? 2.4 : 1.35)) % 1;
      const persp = p * p;
      const y = horizonY + (h - horizonY) * persp;
      const half = (topW + (botW - topW) * persp) * 0.22;
      ctx.beginPath();
      ctx.moveTo(cx - half, y + 4 * persp);
      ctx.lineTo(cx, y - 5 * persp);
      ctx.lineTo(cx + half, y + 4 * persp);
      ctx.stroke();
    }

    // Approaching neon stunt hoop!
    const rp = Math.max(0.05, 1 - ringZ);
    const rPersp = rp * rp;
    const ry = horizonY + (h - horizonY) * rPersp - 26 * rPersp;
    const rr = 10 + 38 * rPersp;
    ctx.strokeStyle = '#00f0ff';
    ctx.lineWidth = Math.max(1.5, 4 * rPersp);
    ctx.beginPath();
    ctx.arc(cx, ry, rr, 0, Math.PI * 2);
    ctx.stroke();

    // Supercar with nitro flames & barrel roll
    const sx = cx + carX * (w * 0.24);
    const lift = airTime > 0 ? Math.sin((airTime / 0.75) * Math.PI) * 32 : 0;
    const sy = h - 22 - lift;

    ctx.save();
    ctx.translate(sx, sy);
    ctx.rotate(roll);
    // Twin nitro flames
    const flameLen = nitro > 0 ? 18 + Math.random() * 8 : 7 + Math.random() * 4;
    ctx.fillStyle = '#00f0ff';
    ctx.fillRect(-11, 6, 5, flameLen);
    ctx.fillRect(6, 6, 5, flameLen);
    ctx.fillStyle = '#ffd93d';
    ctx.fillRect(-10, 6, 3, flameLen * 0.6);
    ctx.fillRect(7, 6, 3, flameLen * 0.6);
    // Car chassis
    ctx.fillStyle = '#120428';
    ctx.beginPath();
    ctx.roundRect(-18, -8, 36, 16, 5);
    ctx.fill();
    ctx.strokeStyle = '#ff4da6';
    ctx.lineWidth = 2;
    ctx.stroke();
    // Spoiler + neon tail lights
    ctx.fillStyle = '#ffd93d';
    ctx.fillRect(-16, -11, 32, 3);
    ctx.fillStyle = '#ff2a55';
    ctx.fillRect(-15, 2, 8, 3);
    ctx.fillRect(7, 2, 8, 3);
    ctx.restore();

    // HUD
    const mph = Math.round(218 + Math.sin(elapsed * 3) * 14 + nitro * 95);
    ctx.fillStyle = 'rgba(9, 3, 20, 0.76)';
    ctx.fillRect(5, 5, w - 10, 17);
    ctx.fillStyle = '#00f0ff';
    ctx.font = 'bold 9.5px ui-monospace, monospace';
    ctx.textBaseline = 'middle';
    ctx.fillText(`🚗 MEGA-RAMP`, 9, 13.5);
    ctx.fillStyle = nitro > 0 ? '#ff4da6' : '#ffd93d';
    ctx.textAlign = 'right';
    ctx.fillText(`${mph} MPH · ${stunts}🔥`, w - 9, 13.5);
    ctx.textAlign = 'left';
  };

  const step = (ts: number) => {
    raf = 0;
    if (!active || document.hidden || reducedMotion()) return;
    if (ts - lastTs < 34) {
      raf = window.requestAnimationFrame(step);
      return;
    }
    const dt = Math.min(0.05, Math.max(0.016, (ts - (lastTs || ts)) / 1000));
    lastTs = ts;
    elapsed += dt;

    if (Math.random() < dt * 1.4) targetX = (Math.random() - 0.5) * 1.5;
    carX += (targetX - carX) * Math.min(1, dt * 4);
    if (nitro > 0) nitro = Math.max(0, nitro - dt * 1.1);
    if (airTime > 0) {
      airTime = Math.max(0, airTime - dt);
      roll = (1 - airTime / 0.75) * Math.PI * 2;
      if (airTime === 0) roll = 0;
    }

    ringZ -= dt * (nitro > 0 ? 1.15 : 0.65);
    if (ringZ <= 0.02) {
      ringZ = 1.0;
      stunts += 1;
      if (airTime === 0) airTime = 0.75;
      awardDopamine(2, { kind: 'coin' });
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
    } else startLoop();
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
      canvas.removeEventListener('click', onClick);
      document.removeEventListener('visibilitychange', onVis);
    },
  };
}

// ── 3. Geometry Dash Neon Cube Surfer ────────────────────────────────────────

interface Spike {
  x: number;
  kind: 'spike' | 'double' | 'pad';
  cleared?: boolean;
}

export function createGeometrySurfer(canvas: HTMLCanvasElement): CanvasToy {
  let active = false;
  let raf = 0;
  let lastTs = 0;
  let elapsed = 0;
  let floorOffset = 0;
  let cubeY = 0; // height above floor
  let cubeVy = 0;
  let angle = 0;
  let cleared = 0;
  const spikes: Spike[] = [
    { x: 130, kind: 'spike' },
    { x: 225, kind: 'pad' },
    { x: 310, kind: 'double' },
  ];
  const trail: { x: number; y: number }[] = [];

  const jump = (boost = 265, manual = false) => {
    if (cubeY <= 2) {
      cubeVy = boost;
      if (manual) {
        zoomerSound.play('pop');
        awardDopamine(2, { kind: 'coin' });
      }
    }
  };

  const onClick = () => {
    zoomerSound.unlock();
    jump(285, true);
  };
  canvas.addEventListener('click', onClick);

  const draw = () => {
    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    const w = canvas.width;
    const h = canvas.height;
    const floorY = h - 22;

    // Beat-pulsing neon grid background
    const beat = 0.5 + 0.5 * Math.sin(elapsed * 9.5);
    const bg = ctx.createLinearGradient(0, 0, w, h);
    bg.addColorStop(0, '#09021c');
    bg.addColorStop(1, beat > 0.7 ? '#2c0a5e' : '#180538');
    ctx.fillStyle = bg;
    ctx.fillRect(0, 0, w, h);

    // Scrolling synthwave background squares
    ctx.strokeStyle = `rgba(0, 240, 255, ${0.14 + beat * 0.12})`;
    ctx.lineWidth = 1;
    const tile = 22;
    for (let gx = -(floorOffset * 0.5) % tile; gx < w; gx += tile) {
      ctx.beginPath();
      ctx.moveTo(gx, 0);
      ctx.lineTo(gx, floorY);
      ctx.stroke();
    }
    for (let gy = 22; gy < floorY; gy += tile) {
      ctx.beginPath();
      ctx.moveTo(0, gy);
      ctx.lineTo(w, gy);
      ctx.stroke();
    }

    // Glowing floor line
    ctx.fillStyle = '#150630';
    ctx.fillRect(0, floorY, w, h - floorY);
    ctx.strokeStyle = '#00f0ff';
    ctx.lineWidth = 2;
    ctx.beginPath();
    ctx.moveTo(0, floorY);
    ctx.lineTo(w, floorY);
    ctx.stroke();

    // Spikes & yellow jump pads
    for (const s of spikes) {
      if (s.kind === 'pad') {
        ctx.fillStyle = '#ffd93d';
        ctx.beginPath();
        ctx.arc(s.x + 8, floorY, 9, Math.PI, 0);
        ctx.fill();
      } else {
        const count = s.kind === 'double' ? 2 : 1;
        for (let k = 0; k < count; k++) {
          const sx = s.x + k * 14;
          ctx.fillStyle = '#ff3b9a';
          ctx.beginPath();
          ctx.moveTo(sx, floorY);
          ctx.lineTo(sx + 7, floorY - 18);
          ctx.lineTo(sx + 14, floorY);
          ctx.closePath();
          ctx.fill();
          ctx.strokeStyle = '#ffffff';
          ctx.lineWidth = 1;
          ctx.stroke();
        }
      }
    }

    // Cube particle trail
    const cx = 42;
    const cy = floorY - 11 - cubeY;
    trail.unshift({ x: cx, y: cy });
    if (trail.length > 10) trail.pop();
    for (let i = trail.length - 1; i >= 1; i--) {
      const seg = trail[i]!;
      ctx.fillStyle = RAINBOW[i % RAINBOW.length]!;
      ctx.globalAlpha = (1 - i / trail.length) * 0.55;
      ctx.fillRect(seg.x - i * 4.5 - 4, seg.y - 4, 8, 8);
    }
    ctx.globalAlpha = 1;

    // Spinning neon Geometry Dash cube
    ctx.save();
    ctx.translate(cx, cy);
    ctx.rotate(angle);
    ctx.fillStyle = '#ffd93d';
    ctx.fillRect(-10, -10, 20, 20);
    ctx.strokeStyle = '#09021c';
    ctx.lineWidth = 2;
    ctx.strokeRect(-10, -10, 20, 20);
    // Cube face eyes + grin
    ctx.fillStyle = '#00f0ff';
    ctx.fillRect(-5, -5, 4, 4);
    ctx.fillRect(1, -5, 4, 4);
    ctx.fillRect(-5, 2, 10, 3);
    ctx.restore();

    // HUD
    ctx.fillStyle = 'rgba(9, 2, 28, 0.76)';
    ctx.fillRect(5, 5, w - 10, 17);
    ctx.fillStyle = '#ffd93d';
    ctx.font = 'bold 9.5px ui-monospace, monospace';
    ctx.textBaseline = 'middle';
    ctx.fillText(`🟨 GEO SURFER`, 9, 13.5);
    ctx.fillStyle = '#ff66b2';
    ctx.textAlign = 'right';
    ctx.fillText(`STREAK ${cleared}⚡`, w - 9, 13.5);
    ctx.textAlign = 'left';
  };

  const step = (ts: number) => {
    raf = 0;
    if (!active || document.hidden || reducedMotion()) return;
    if (ts - lastTs < 34) {
      raf = window.requestAnimationFrame(step);
      return;
    }
    const dt = Math.min(0.05, Math.max(0.016, (ts - (lastTs || ts)) / 1000));
    lastTs = ts;
    elapsed += dt;
    const speed = 132;
    floorOffset += speed * dt;

    for (const s of spikes) s.x -= speed * dt;
    while (spikes.length > 0 && spikes[0]!.x < -30) spikes.shift();
    const last = spikes[spikes.length - 1]!;
    if (last.x < canvas.width + 20) {
      const r = Math.random();
      spikes.push({
        x: last.x + 76 + Math.random() * 44,
        kind: r < 0.25 ? 'pad' : r < 0.65 ? 'spike' : 'double',
      });
    }

    // Auto-jump right ahead of spikes / boost on yellow pad
    const upcoming = spikes.find((s) => s.x > 46 && s.x < 78);
    if (upcoming && cubeY <= 2) {
      jump(upcoming.kind === 'pad' ? 320 : 270, false);
    }

    // Vertical physics + crisp 90-degree flip rotation
    if (cubeY > 0 || cubeVy > 0) {
      cubeY += cubeVy * dt;
      cubeVy -= 980 * dt;
      angle += dt * 7.8;
      if (cubeY <= 0) {
        cubeY = 0;
        cubeVy = 0;
        angle = Math.round(angle / (Math.PI / 2)) * (Math.PI / 2);
      }
    }

    for (const s of spikes) {
      if (!s.cleared && s.x < 30) {
        s.cleared = true;
        cleared += 1;
        if (cleared % 3 === 0) awardDopamine(1, { kind: 'coin' });
      }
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
    } else startLoop();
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
      canvas.removeEventListener('click', onClick);
      document.removeEventListener('visibilitychange', onVis);
    },
  };
}

// ── 4. Neon AI-Slop Snake ────────────────────────────────────────────────────

export function createNeonSnake(canvas: HTMLCanvasElement): CanvasToy {
  let active = false;
  let raf = 0;
  let lastTs = 0;
  let moveAccum = 0;
  let turboTimer = 0;

  const cols = 22;
  const rows = 8;
  const hudH = 20;
  let snake: { x: number; y: number }[] = [
    { x: 8, y: 4 },
    { x: 7, y: 4 },
    { x: 6, y: 4 },
    { x: 5, y: 4 },
  ];
  let dir = { x: 1, y: 0 };
  let food = { x: 15, y: 4 };
  let eaten = 0;

  const placeFood = () => {
    for (let attempt = 0; attempt < 40; attempt++) {
      const fx = Math.floor(Math.random() * cols);
      const fy = Math.floor(Math.random() * rows);
      if (!snake.some((seg) => seg.x === fx && seg.y === fy)) {
        food = { x: fx, y: fy };
        return;
      }
    }
    food = { x: (snake[0]!.x + 7) % cols, y: (snake[0]!.y + 3) % rows };
  };

  const resetSnake = () => {
    snake = [
      { x: 8, y: 4 },
      { x: 7, y: 4 },
      { x: 6, y: 4 },
      { x: 5, y: 4 },
    ];
    dir = { x: 1, y: 0 };
    placeFood();
  };

  const onClick = () => {
    zoomerSound.unlock();
    zoomerSound.play('pop');
    turboTimer = 1.6;
    awardDopamine(3, { kind: 'coin' });
  };
  canvas.addEventListener('click', onClick);

  const pickAutoDir = () => {
    const head = snake[0]!;
    const candidates = [
      { x: 1, y: 0 },
      { x: -1, y: 0 },
      { x: 0, y: 1 },
      { x: 0, y: -1 },
    ].filter((c) => {
      if (c.x === -dir.x && c.y === -dir.y) return false;
      const nx = head.x + c.x;
      const ny = head.y + c.y;
      if (nx < 0 || nx >= cols || ny < 0 || ny >= rows) return false;
      return !snake.slice(0, -1).some((s) => s.x === nx && s.y === ny);
    });
    if (candidates.length === 0) return dir;
    candidates.sort((a, b) => {
      const da = Math.abs(head.x + a.x - food.x) + Math.abs(head.y + a.y - food.y);
      const db = Math.abs(head.x + b.x - food.x) + Math.abs(head.y + b.y - food.y);
      return da - db;
    });
    return candidates[0]!;
  };

  const draw = () => {
    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    const w = canvas.width;
    const h = canvas.height;
    const cellW = w / cols;
    const cellH = (h - hudH) / rows;

    ctx.fillStyle = '#080314';
    ctx.fillRect(0, 0, w, h);

    ctx.strokeStyle = 'rgba(0, 240, 255, 0.12)';
    ctx.lineWidth = 1;
    for (let gx = 0; gx <= cols; gx++) {
      ctx.beginPath();
      ctx.moveTo(gx * cellW, hudH);
      ctx.lineTo(gx * cellW, h);
      ctx.stroke();
    }
    for (let gy = 0; gy <= rows; gy++) {
      ctx.beginPath();
      ctx.moveTo(0, hudH + gy * cellH);
      ctx.lineTo(w, hudH + gy * cellH);
      ctx.stroke();
    }

    const fx = (food.x + 0.5) * cellW;
    const fy = hudH + (food.y + 0.5) * cellH;
    ctx.fillStyle = '#ff3b9a';
    ctx.beginPath();
    ctx.arc(fx, fy, Math.min(cellW, cellH) * 0.42, 0, Math.PI * 2);
    ctx.fill();
    ctx.fillStyle = '#ffd93d';
    ctx.beginPath();
    ctx.arc(fx - 1.5, fy - 1.5, Math.min(cellW, cellH) * 0.16, 0, Math.PI * 2);
    ctx.fill();

    for (let i = snake.length - 1; i >= 0; i--) {
      const seg = snake[i]!;
      const sx = seg.x * cellW + 1;
      const sy = hudH + seg.y * cellH + 1;
      ctx.fillStyle = i === 0 ? '#4affb5' : RAINBOW[i % RAINBOW.length]!;
      ctx.beginPath();
      ctx.roundRect(sx, sy, cellW - 2, cellH - 2, 3);
      ctx.fill();
      if (i === 0) {
        ctx.fillStyle = '#090214';
        ctx.fillRect(sx + 2, sy + 2, 2, 2);
        ctx.fillRect(sx + cellW - 6, sy + 2, 2, 2);
      }
    }

    ctx.fillStyle = 'rgba(9, 3, 20, 0.84)';
    ctx.fillRect(0, 0, w, hudH);
    ctx.fillStyle = '#4affb5';
    ctx.font = 'bold 9.5px ui-monospace, monospace';
    ctx.textBaseline = 'middle';
    ctx.fillText(`🐍 NEON SNAKE`, 8, hudH / 2);
    ctx.fillStyle = turboTimer > 0 ? '#ff4da6' : '#ffd93d';
    ctx.textAlign = 'right';
    ctx.fillText(`${turboTimer > 0 ? 'TURBO ' : ''}🍎 ${eaten}`, w - 8, hudH / 2);
    ctx.textAlign = 'left';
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
    if (turboTimer > 0) turboTimer = Math.max(0, turboTimer - dt);

    const stepInterval = turboTimer > 0 ? 0.055 : 0.095;
    moveAccum += dt;
    if (moveAccum >= stepInterval) {
      moveAccum -= stepInterval;
      dir = pickAutoDir();
      const head = snake[0]!;
      const next = { x: head.x + dir.x, y: head.y + dir.y };
      const hitWall = next.x < 0 || next.x >= cols || next.y < 0 || next.y >= rows;
      const hitSelf = snake.slice(0, -1).some((s) => s.x === next.x && s.y === next.y);
      if (hitWall || hitSelf) {
        resetSnake();
      } else {
        snake.unshift(next);
        if (next.x === food.x && next.y === food.y) {
          eaten += 1;
          awardDopamine(3, { kind: 'coin' });
          if (snake.length > 26) snake.pop();
          placeFood();
        } else {
          snake.pop();
        }
      }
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
    } else startLoop();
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
      canvas.removeEventListener('click', onClick);
      document.removeEventListener('visibilitychange', onVis);
    },
  };
}

// ── 5. Neon Frogger ──────────────────────────────────────────────────────────

interface FroggerEntity {
  x: number;
  w: number;
  color: string;
}

interface FroggerLane {
  row: number;
  kind: 'goal' | 'water' | 'safe' | 'road';
  speed: number;
  items: FroggerEntity[];
}

export function createNeonFrogger(canvas: HTMLCanvasElement): CanvasToy {
  let active = false;
  let raf = 0;
  let lastTs = 0;
  let hopCooldown = 0.25;
  let crossings = 0;
  let splashTimer = 0;

  const hudH = 18;
  const totalRows = 7;
  let frogX = 110;
  let frogRow = 6;

  const lanes: FroggerLane[] = [
    { row: 0, kind: 'goal', speed: 0, items: [] },
    {
      row: 1,
      kind: 'water',
      speed: 44,
      items: [
        { x: 10, w: 54, color: '#a855f7' },
        { x: 105, w: 58, color: '#a855f7' },
        { x: 195, w: 48, color: '#a855f7' },
      ],
    },
    {
      row: 2,
      kind: 'water',
      speed: -38,
      items: [
        { x: 25, w: 56, color: '#c084fc' },
        { x: 120, w: 54, color: '#c084fc' },
        { x: 205, w: 52, color: '#c084fc' },
      ],
    },
    { row: 3, kind: 'safe', speed: 0, items: [] },
    {
      row: 4,
      kind: 'road',
      speed: -64,
      items: [
        { x: 20, w: 30, color: '#ff3b9a' },
        { x: 118, w: 34, color: '#ffd93d' },
        { x: 196, w: 26, color: '#00f0ff' },
      ],
    },
    {
      row: 5,
      kind: 'road',
      speed: 52,
      items: [
        { x: 0, w: 28, color: '#00f0ff' },
        { x: 92, w: 32, color: '#ff7b00' },
        { x: 175, w: 28, color: '#ff4da6' },
      ],
    },
    { row: 6, kind: 'safe', speed: 0, items: [] },
  ];

  const laneSafeAt = (row: number, x: number) => {
    const lane = lanes[row];
    if (!lane || lane.kind === 'safe' || lane.kind === 'goal') return true;
    if (lane.kind === 'road') {
      return !lane.items.some((car) => x + 8 > car.x && x - 8 < car.x + car.w);
    }
    return lane.items.some((log) => x >= log.x + 3 && x <= log.x + log.w - 3);
  };

  const hopUp = (manual = false) => {
    if (frogRow > 0) {
      frogRow -= 1;
      if (manual) {
        zoomerSound.play('pop');
        awardDopamine(2, { kind: 'coin' });
      }
      if (frogRow === 0) {
        crossings += 1;
        frogRow = 6;
        frogX = 36 + Math.random() * (canvas.width - 72);
        awardDopamine(8, { kind: 'coin' });
        if (manual) zoomerSound.play('coin');
      }
    }
  };

  const onClick = () => {
    zoomerSound.unlock();
    hopUp(true);
  };
  canvas.addEventListener('click', onClick);

  const draw = () => {
    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    const w = canvas.width;
    const h = canvas.height;
    const rowH = (h - hudH) / totalRows;

    for (const lane of lanes) {
      const y = hudH + lane.row * rowH;
      if (lane.kind === 'goal') {
        ctx.fillStyle = '#073324';
        ctx.fillRect(0, y, w, rowH + 1);
        ctx.fillStyle = '#4affb5';
        for (let lx = 22; lx < w; lx += 44) {
          ctx.beginPath();
          ctx.arc(lx, y + rowH / 2, rowH * 0.36, 0.25, Math.PI * 1.85);
          ctx.fill();
        }
      } else if (lane.kind === 'water') {
        ctx.fillStyle = '#0c1f4a';
        ctx.fillRect(0, y, w, rowH + 1);
        for (const log of lane.items) {
          ctx.fillStyle = log.color;
          ctx.beginPath();
          ctx.roundRect(log.x, y + 2, log.w, rowH - 4, 4);
          ctx.fill();
          ctx.fillStyle = 'rgba(255,255,255,0.28)';
          ctx.fillRect(log.x + 4, y + 3, log.w - 8, 2);
        }
      } else if (lane.kind === 'safe') {
        ctx.fillStyle = '#1e0e3a';
        ctx.fillRect(0, y, w, rowH + 1);
      } else {
        ctx.fillStyle = '#0a0514';
        ctx.fillRect(0, y, w, rowH + 1);
        ctx.strokeStyle = 'rgba(255, 217, 61, 0.3)';
        ctx.setLineDash([6, 6]);
        ctx.beginPath();
        ctx.moveTo(0, y + rowH);
        ctx.lineTo(w, y + rowH);
        ctx.stroke();
        ctx.setLineDash([]);
        for (const car of lane.items) {
          ctx.fillStyle = car.color;
          ctx.beginPath();
          ctx.roundRect(car.x, y + 2, car.w, rowH - 4, 3);
          ctx.fill();
          ctx.fillStyle = '#ffffff';
          const hlX = lane.speed > 0 ? car.x + car.w - 3 : car.x + 1;
          ctx.fillRect(hlX, y + 3, 2, rowH - 6);
        }
      }
    }

    const fy = hudH + (frogRow + 0.5) * rowH;
    ctx.fillStyle = '#4aff6e';
    ctx.beginPath();
    ctx.arc(frogX, fy, Math.min(6, rowH * 0.42), 0, Math.PI * 2);
    ctx.fill();
    ctx.fillStyle = '#ffd93d';
    ctx.fillRect(frogX - 3, fy - 4, 2, 2);
    ctx.fillRect(frogX + 1, fy - 4, 2, 2);

    if (splashTimer > 0) {
      ctx.fillStyle = `rgba(255, 77, 166, ${Math.min(0.4, splashTimer)})`;
      ctx.fillRect(0, hudH, w, h - hudH);
    }

    ctx.fillStyle = 'rgba(9, 3, 20, 0.85)';
    ctx.fillRect(0, 0, w, hudH);
    ctx.fillStyle = '#4aff6e';
    ctx.font = 'bold 9.5px ui-monospace, monospace';
    ctx.textBaseline = 'middle';
    ctx.fillText(`🐸 FROGGER`, 8, hudH / 2);
    ctx.fillStyle = '#00f0ff';
    ctx.textAlign = 'right';
    ctx.fillText(`CROSSED ${crossings}🏆`, w - 8, hudH / 2);
    ctx.textAlign = 'left';
  };

  const step = (ts: number) => {
    raf = 0;
    if (!active || document.hidden || reducedMotion()) return;
    if (ts - lastTs < 34) {
      raf = window.requestAnimationFrame(step);
      return;
    }
    const dt = Math.min(0.05, Math.max(0.016, (ts - (lastTs || ts)) / 1000));
    lastTs = ts;
    if (splashTimer > 0) splashTimer = Math.max(0, splashTimer - dt);

    const w = canvas.width;
    for (const lane of lanes) {
      if (lane.speed === 0) continue;
      for (const item of lane.items) {
        item.x += lane.speed * dt;
        if (lane.speed > 0 && item.x > w + 12) item.x = -item.w - 12;
        if (lane.speed < 0 && item.x + item.w < -12) item.x = w + 12;
      }
    }

    const current = lanes[frogRow];
    if (current?.kind === 'water') {
      frogX += current.speed * dt;
      if (frogX < 10 || frogX > w - 10) {
        frogRow = 6;
        frogX = w * 0.5;
      }
    }

    if (!laneSafeAt(frogRow, frogX)) {
      splashTimer = 0.35;
      frogRow = 6;
      frogX = 36 + Math.random() * (w - 72);
    }

    hopCooldown -= dt;
    if (hopCooldown <= 0) {
      if (frogRow > 0 && laneSafeAt(frogRow - 1, frogX)) {
        hopUp(false);
        hopCooldown = 0.38;
      } else {
        hopCooldown = 0.14;
      }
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
    } else startLoop();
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
      canvas.removeEventListener('click', onClick);
      document.removeEventListener('visibilitychange', onVis);
    },
  };
}
