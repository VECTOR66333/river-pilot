import { PALETTE_CHOSEN_EVENT } from '../colorTheme';
import {
  createGeometrySurfer,
  createGtaMegaRamp,
  createMinecraftParkour,
  createNeonFrogger,
  createNeonSnake,
} from './arcade';
import {
  awardDopamine,
  dopamineSnapshot,
  onDopamine,
  showZoomerBanner,
  triggerBurst,
  triggerReactionStream,
  triggerScreenShake,
} from './dopamine';
import {
  autoOpenSideBrowser,
  BRAINROT_PRESETS,
  closeZoomerBrowserTabs,
  hasSideBrowserPane,
  launchSideBrowserPreset,
  saveCustomUrl,
  savedCustomUrl,
  setAutoOpenSideBrowser,
} from './presets';
import { createDvdBounce, createSlimeKaraoke, createSubwayRunner } from './runner';
import { SOUNDSCAPE_BEDS, zoomerSound, type SoundscapeBed, type ZoomerCue } from './sound';
import {
  chooseZoomerVersion,
  onZoomerVersion,
  ZOOMER_VERSIONS,
  zoomerVersion,
  type ZoomerVersion,
} from './version';

/**
 * Zoomer Mode's live chrome & Split-Screen Stimulation Dock:
 *
 * 1. Title-bar control strip (`.zoomer-controls`): `MAX BRAINROT` / `MILD SLOP`
 *    toggle, live Dopamine XP/Level/Combo pill, `💀` instant Vine Boom button,
 *    `🚇 Stim` dock toggle, and `🌐 Subway` side-browser launcher.
 * 2. AI-slop marquee hype ticker (`.zoomer-marquee`): ultra-slim neon ribbon
 *    beneath the title bar (only in `MAX BRAINROT`).
 * 3. Floating Split-Screen Stimulation Dock (`.zoomer-dock`): collapsible,
 *    left/right-snappable stimulation card with live XP + Attention Span gauges
 *    and five tabs:
 *    - `🧠 MAX`: simultaneous split-screen (Subway Surfers runner on top +
 *      rainbow kinetic-slime slicer & bouncing TikTok/AI-slop karaoke on bottom)
 *    - `🔊 SFX`: 6-button Brainrot Soundboard (Vine Boom, Airhorn, Coin, Bruh,
 *      Rizz, Bass Drop)
 *    - `🫧 Pop`: 4x4 rainbow Pop-It bubble grid + synergy clicker
 *    - `📀 DVD`: bouncing neon AI-slop DVD logo with corner-hit celebrations
 *    - `🌐 Web`: side-browser presets (Subway Surfers, Minecraft Parkour,
 *      Kinetic Sand & Slime) + custom URL input
 */

type DockTab = 'max' | 'sfx' | 'popit' | 'dvd' | 'browser';

const DOCK_OPEN_KEY = 'river-pilot-zoomer-dock-open';
const DOCK_SIDE_KEY = 'river-pilot-zoomer-dock-side';
const DOCK_TAB_KEY = 'river-pilot-zoomer-dock-tab';
const SURROUND_KEY = 'river-pilot-zoomer-surround';

const MARQUEE_COPY =
  '💀 SKIBIDI SYNERGY DETECTED 🚀 10X PROMPT ENGINEER ENERGY ✨ NO CAP FR FR 💯 LET HIM COOK 🍳 DELVE INTO AGENTIC PARADIGMS 🧠 RIZZ-DRIVEN DEVELOPMENT 🔥 CHAT IS THIS REAL?! 😭 LOCKED IN MODE ACTIVATED 💎 ABSOLUTE CINEMA 🎬 ZERO THOUGHTS JUST TOKENS 🫧 SHIPPED AT LIGHTSPEED ⚡ ';

const SOUNDBOARD_BUTTONS: readonly {
  cue: ZoomerCue;
  label: string;
  tag: string;
  shake?: boolean;
  confetti?: boolean;
  banner: string;
}[] = [
  { cue: 'boom', label: '💀 VINE BOOM', tag: 'THUD', shake: true, banner: 'VINE BOOM 💀' },
  {
    cue: 'pipe',
    label: '🔩 METAL PIPE',
    tag: 'CLANG',
    shake: true,
    banner: 'METAL PIPE FALLING 🔩',
  },
  {
    cue: 'fanfare',
    label: '📣 AIRHORN',
    tag: 'MLG',
    shake: true,
    confetti: true,
    banner: 'ABSOLUTE CINEMA 📣',
  },
  {
    cue: 'drop',
    label: '🚀 BASS DROP',
    tag: 'HYPE',
    shake: true,
    confetti: true,
    banner: '10X DROP 🚀',
  },
  { cue: 'rizz', label: '🎷 UNSPOKEN RIZZ', tag: 'CHORD', banner: 'RIZZ +100 ✨' },
  { cue: 'bruh', label: '🎺 BRUH MOMENT', tag: 'FAIL', shake: true, banner: 'BRUH MOMENT 😭' },
  { cue: 'alarm', label: '🚨 RED ALERT', tag: 'SIREN', shake: true, banner: 'PROD ALERT 🚨' },
  { cue: 'oneup', label: '✨ 1-UP JINGLE', tag: 'XP+', confetti: true, banner: '1-UP GAINED ✨' },
  { cue: 'crunch', label: '🫧 SLIME ASMR', tag: 'CRUNCH', banner: 'ASMR CRUNCH 🫧' },
  { cue: 'coin', label: '🪙 SUBWAY COIN', tag: 'DING', banner: '+10 COINS 🪙' },
];

let stop: (() => void) | undefined;

export function stopZoomerDock() {
  stop?.();
  stop = undefined;
}

export function startZoomerDock() {
  if (stop) return;
  const root = document.documentElement;

  const readDockOpen = () => {
    const saved = localStorage.getItem(DOCK_OPEN_KEY);
    if (saved === 'open') return true;
    if (saved === 'closed') return false;
    return zoomerVersion() === 'max';
  };
  const readDockSide = (): 'right' | 'left' =>
    localStorage.getItem(DOCK_SIDE_KEY) === 'left' ? 'left' : 'right';
  const readDockTab = (): DockTab => {
    const saved = localStorage.getItem(DOCK_TAB_KEY);
    return saved === 'sfx' || saved === 'popit' || saved === 'dvd' || saved === 'browser'
      ? saved
      : 'max';
  };

  let dockOpen = readDockOpen();
  let dockSide: 'right' | 'left' = readDockSide();
  let activeTab: DockTab = readDockTab();
  let surroundOn = localStorage.getItem(SURROUND_KEY) !== 'off';

  // ── 1. Title-bar control strip ──────────────────────────────────────────
  const strip = document.createElement('div');
  strip.className = 'zoomer-controls';
  strip.setAttribute('role', 'toolbar');
  strip.setAttribute('aria-label', 'Zoomer Mode controls');

  const tabsGroup = document.createElement('div');
  tabsGroup.className = 'zoomer-version-tabs';
  tabsGroup.setAttribute('role', 'tablist');
  tabsGroup.setAttribute('aria-label', 'Zoomer Mode intensity');

  const versionButtons = ZOOMER_VERSIONS.map(({ id, name, about }) => {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.textContent = name;
    btn.title = about;
    btn.setAttribute('role', 'tab');
    btn.addEventListener('click', () => {
      zoomerSound.unlock();
      zoomerSound.play('pop');
      chooseZoomerVersion(id);
    });
    tabsGroup.append(btn);
    return [id, btn] as const;
  });

  const xpPill = document.createElement('button');
  xpPill.type = 'button';
  xpPill.className = 'zoomer-xp-pill';
  xpPill.title = 'Dopamine XP & Combo streak — click for a dopamine burst';
  xpPill.addEventListener('click', (event) => {
    zoomerSound.unlock();
    zoomerSound.play('coin');
    awardDopamine(10, { kind: 'fidget', x: event.clientX, y: event.clientY });
    triggerBurst(14, event.clientX, event.clientY, false);
    triggerReactionStream(4);
  });

  const boomQuickBtn = document.createElement('button');
  boomQuickBtn.type = 'button';
  boomQuickBtn.className = 'zoomer-pill-btn zoomer-boom-btn';
  boomQuickBtn.textContent = '💀';
  boomQuickBtn.title = 'Instant Vine Boom + micro screen-shake';
  boomQuickBtn.setAttribute('aria-label', 'Play Vine Boom');
  boomQuickBtn.addEventListener('click', () => {
    zoomerSound.unlock();
    zoomerSound.play('boom');
    triggerScreenShake();
    triggerReactionStream(5);
    showZoomerBanner('VINE BOOM 💀', 'warn');
  });

  const beatQuickBtn = document.createElement('button');
  beatQuickBtn.type = 'button';
  beatQuickBtn.className = 'zoomer-pill-btn';
  beatQuickBtn.title = 'Cycle live procedural background beat (Phonk, Hyperpop, Subway, ASMR, Off)';
  beatQuickBtn.addEventListener('click', () => {
    zoomerSound.unlock();
    const next = zoomerSound.cycleBed();
    const meta = SOUNDSCAPE_BEDS.find((b) => b.id === next);
    showZoomerBanner(`SOUNDSCAPE: ${meta?.label ?? next}`, 'hype');
  });

  const surroundBtn = document.createElement('button');
  surroundBtn.type = 'button';
  surroundBtn.className = 'zoomer-pill-btn';
  surroundBtn.textContent = '🎮 6X';
  surroundBtn.title =
    'Toggle 6X Peripheral Surround (Minecraft Parkour, Neon Snake, Neon Frogger, Geometry Surfer, GTA Mega-Ramp)';

  const stimBtn = document.createElement('button');
  stimBtn.type = 'button';
  stimBtn.className = 'zoomer-pill-btn';
  stimBtn.textContent = '🧠 Stim';
  stimBtn.title = 'Toggle Split-Screen Stimulation Dock';

  const browserQuickBtn = document.createElement('button');
  browserQuickBtn.type = 'button';
  browserQuickBtn.className = 'zoomer-pill-btn zoomer-pill-accent';
  browserQuickBtn.textContent = '🌐 Subway';
  browserQuickBtn.title = hasSideBrowserPane()
    ? 'Open Subway Surfers in River Pilot side browser tab'
    : 'Open Subway Surfers in browser';

  strip.append(
    tabsGroup,
    xpPill,
    boomQuickBtn,
    beatQuickBtn,
    surroundBtn,
    stimBtn,
    browserQuickBtn,
  );
  document.body.append(strip);

  // ── 2. AI-slop marquee ticker ───────────────────────────────────────────
  const marquee = document.createElement('div');
  marquee.className = 'zoomer-marquee';
  marquee.setAttribute('aria-hidden', 'true');
  const marqueeTrack = document.createElement('div');
  marqueeTrack.className = 'zoomer-marquee-track';
  const spanA = document.createElement('span');
  spanA.textContent = MARQUEE_COPY.repeat(2);
  const spanB = document.createElement('span');
  spanB.textContent = MARQUEE_COPY.repeat(2);
  marqueeTrack.append(spanA, spanB);
  marquee.append(marqueeTrack);
  document.body.append(marquee);

  // ── 3. Floating Split-Screen Stimulation Dock ───────────────────────────
  const dock = document.createElement('section');
  dock.className = 'zoomer-dock';
  dock.setAttribute('aria-label', 'Zoomer Stimulation Dock');
  dock.dataset.side = dockSide;

  const dockHead = document.createElement('header');
  dockHead.className = 'zoomer-dock-head';
  const dockTitle = document.createElement('span');
  dockTitle.className = 'zoomer-dock-title';
  dockTitle.textContent = '🚀 BRAINROT COCKPIT ✨';

  const dockActions = document.createElement('div');
  dockActions.className = 'zoomer-dock-actions';

  const snapBtn = document.createElement('button');
  snapBtn.type = 'button';
  snapBtn.className = 'zoomer-icon-btn';
  snapBtn.title = 'Snap dock to other side';
  snapBtn.setAttribute('aria-label', 'Snap dock to other side');

  const closeBtn = document.createElement('button');
  closeBtn.type = 'button';
  closeBtn.className = 'zoomer-icon-btn';
  closeBtn.textContent = '✕';
  closeBtn.title = 'Hide Stimulation Dock';
  closeBtn.setAttribute('aria-label', 'Hide Stimulation Dock');

  dockActions.append(snapBtn, closeBtn);
  dockHead.append(dockTitle, dockActions);

  // Live XP + Attention Span gauges inside the dock
  const xpMeter = document.createElement('div');
  xpMeter.className = 'zoomer-dock-xp';
  const xpMeta = document.createElement('div');
  xpMeta.className = 'zoomer-dock-xp-meta';
  const xpBarTrack = document.createElement('div');
  xpBarTrack.className = 'zoomer-dock-xp-track';
  const xpBarFill = document.createElement('div');
  xpBarFill.className = 'zoomer-dock-xp-fill';
  xpBarTrack.append(xpBarFill);

  const attnRow = document.createElement('div');
  attnRow.className = 'zoomer-attn-row';
  const attnLabel = document.createElement('span');
  attnLabel.className = 'zoomer-attn-label';
  const attnTrack = document.createElement('div');
  attnTrack.className = 'zoomer-attn-track';
  const attnFill = document.createElement('div');
  attnFill.className = 'zoomer-attn-fill';
  attnTrack.append(attnFill);
  attnRow.append(attnLabel, attnTrack);

  xpMeter.append(xpMeta, xpBarTrack, attnRow);

  // Dock tab bar (5 tabs!)
  const dockTabs = document.createElement('div');
  dockTabs.className = 'zoomer-dock-tabs';
  dockTabs.setAttribute('role', 'tablist');
  const tabDefs: { id: DockTab; label: string }[] = [
    { id: 'max', label: '🧠 MAX' },
    { id: 'sfx', label: '🔊 SFX' },
    { id: 'popit', label: '🫧 Pop' },
    { id: 'dvd', label: '📀 DVD' },
    { id: 'browser', label: '🌐 Web' },
  ];
  const dockTabButtons = new Map<DockTab, HTMLButtonElement>();
  const dockPanels = new Map<DockTab, HTMLDivElement>();

  const dockBody = document.createElement('div');
  dockBody.className = 'zoomer-dock-body';

  // Panel A: Simultaneous MAX STIM Split-Screen (Subway Surfer + Slime/Karaoke!)
  const maxPanel = document.createElement('div');
  maxPanel.className = 'zoomer-panel zoomer-max-panel';

  const surferCanvas = document.createElement('canvas');
  surferCanvas.className = 'zoomer-canvas zoomer-canvas-top';
  surferCanvas.width = 256;
  surferCanvas.height = 172;
  surferCanvas.tabIndex = 0;
  surferCanvas.setAttribute('aria-label', 'Offline Subway Surfer endless runner');

  const surferControls = document.createElement('div');
  surferControls.className = 'zoomer-runner-bar';
  const leftBtn = document.createElement('button');
  leftBtn.type = 'button';
  leftBtn.textContent = '◀';
  leftBtn.title = 'Move left (← / A)';
  const jumpBtn = document.createElement('button');
  jumpBtn.type = 'button';
  jumpBtn.textContent = '▲ JUMP';
  jumpBtn.title = 'Jump (↑ / W / Space)';
  const rightBtn = document.createElement('button');
  rightBtn.type = 'button';
  rightBtn.textContent = '▶';
  rightBtn.title = 'Move right (→ / D)';
  const autoBtn = document.createElement('button');
  autoBtn.type = 'button';
  autoBtn.className = 'zoomer-auto-btn';
  autoBtn.textContent = '🤖 AUTO';
  autoBtn.title = 'Toggle AI Auto-Pilot';
  surferControls.append(leftBtn, jumpBtn, rightBtn, autoBtn);

  const slimeCanvas = document.createElement('canvas');
  slimeCanvas.className = 'zoomer-canvas zoomer-canvas-bottom';
  slimeCanvas.width = 256;
  slimeCanvas.height = 112;
  slimeCanvas.setAttribute('aria-label', 'Kinetic slime slicer and AI-slop karaoke captions');

  maxPanel.append(surferCanvas, surferControls, slimeCanvas);
  dockPanels.set('max', maxPanel);

  const runner = createSubwayRunner(surferCanvas, ({ auto }) => {
    autoBtn.setAttribute('aria-pressed', String(auto));
    autoBtn.textContent = auto ? '🤖 AUTO' : '🎮 PLAY';
  });
  const slime = createSlimeKaraoke(slimeCanvas);
  autoBtn.setAttribute('aria-pressed', 'true');

  leftBtn.addEventListener('click', () => runner.moveLane(-1));
  rightBtn.addEventListener('click', () => runner.moveLane(1));
  jumpBtn.addEventListener('click', () => runner.jump());
  autoBtn.addEventListener('click', () => {
    zoomerSound.unlock();
    zoomerSound.play('pop');
    runner.setAutoPlay(!runner.isAutoPlay());
  });
  surferCanvas.addEventListener('click', (event) => {
    zoomerSound.unlock();
    const rect = surferCanvas.getBoundingClientRect();
    const rel = (event.clientX - rect.left) / Math.max(1, rect.width);
    if (rel < 0.33) runner.moveLane(-1);
    else if (rel > 0.67) runner.moveLane(1);
    else runner.jump();
  });
  surferCanvas.addEventListener('keydown', (event) => {
    if (event.key === 'ArrowLeft' || event.key === 'a' || event.key === 'A') {
      event.preventDefault();
      runner.moveLane(-1);
    } else if (event.key === 'ArrowRight' || event.key === 'd' || event.key === 'D') {
      event.preventDefault();
      runner.moveLane(1);
    } else if (
      event.key === 'ArrowUp' ||
      event.key === 'w' ||
      event.key === 'W' ||
      event.key === ' '
    ) {
      event.preventDefault();
      runner.jump();
    }
  });

  // Panel B: Soundscape Mixer + 10-Pad Brainrot Soundboard
  const sfxPanel = document.createElement('div');
  sfxPanel.className = 'zoomer-panel zoomer-sfx-panel';

  const bedRow = document.createElement('div');
  bedRow.className = 'zoomer-bed-row';
  bedRow.setAttribute('role', 'radiogroup');
  bedRow.setAttribute('aria-label', 'Background beat');
  const bedButtons = new Map<SoundscapeBed, HTMLButtonElement>();
  for (const bedDef of SOUNDSCAPE_BEDS) {
    const b = document.createElement('button');
    b.type = 'button';
    b.className = 'zoomer-bed-btn';
    b.textContent = bedDef.short;
    b.title = bedDef.about;
    b.setAttribute('role', 'radio');
    b.addEventListener('click', () => {
      zoomerSound.unlock();
      zoomerSound.setBed(bedDef.id);
    });
    bedButtons.set(bedDef.id, b);
    bedRow.append(b);
  }

  const volRow = document.createElement('div');
  volRow.className = 'zoomer-vol-row';
  const volLabel = document.createElement('span');
  volLabel.className = 'zoomer-vol-label';
  const volSlider = document.createElement('input');
  volSlider.type = 'range';
  volSlider.min = '0';
  volSlider.max = '100';
  volSlider.className = 'zoomer-vol-slider';
  volSlider.setAttribute('aria-label', 'Zoomer soundscape volume');
  volSlider.addEventListener('input', () => {
    zoomerSound.unlock();
    zoomerSound.setVolume(Number(volSlider.value) / 100);
  });
  volRow.append(volLabel, volSlider);

  const typingRow = document.createElement('label');
  typingRow.className = 'zoomer-auto-row zoomer-typing-row';
  const typingCheck = document.createElement('input');
  typingCheck.type = 'checkbox';
  typingCheck.addEventListener('change', () => {
    zoomerSound.setTypingEnabled(typingCheck.checked);
    if (typingCheck.checked) {
      zoomerSound.unlock();
      zoomerSound.play('thock');
    }
  });
  const typingText = document.createElement('span');
  typingText.textContent = '⌨️ Mechanical keyboard thock SFX';
  typingRow.append(typingCheck, typingText);

  const sfxGrid = document.createElement('div');
  sfxGrid.className = 'zoomer-sfx-grid';
  for (const pad of SOUNDBOARD_BUTTONS) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'zoomer-sfx-pad';
    const title = document.createElement('span');
    title.className = 'zoomer-sfx-label';
    title.textContent = pad.label;
    const tag = document.createElement('span');
    tag.className = 'zoomer-sfx-tag';
    tag.textContent = pad.tag;
    btn.append(title, tag);
    btn.addEventListener('click', (event) => {
      zoomerSound.unlock();
      zoomerSound.play(pad.cue);
      awardDopamine(12, { kind: 'fidget', x: event.clientX, y: event.clientY });
      triggerReactionStream(5);
      if (pad.shake) triggerScreenShake();
      if (pad.confetti) triggerBurst(32, event.clientX, event.clientY, true);
      showZoomerBanner(
        pad.banner,
        pad.cue === 'boom' || pad.cue === 'bruh' || pad.cue === 'pipe' || pad.cue === 'alarm'
          ? 'warn'
          : 'hype',
      );
    });
    sfxGrid.append(btn);
  }
  sfxPanel.append(bedRow, volRow, typingRow, sfxGrid);
  dockPanels.set('sfx', sfxPanel);

  // Panel C: Pop-It fidget grid + synergy clicker
  const popitPanel = document.createElement('div');
  popitPanel.className = 'zoomer-panel zoomer-popit-panel';
  const popGrid = document.createElement('div');
  popGrid.className = 'zoomer-pop-grid';
  const bubbles: HTMLButtonElement[] = [];
  let popResetTimer: number | undefined;
  const checkBoardClear = () => {
    if (bubbles.every((b) => b.dataset.popped === 'true')) {
      zoomerSound.play('fanfare');
      awardDopamine(50, { kind: 'fidget', label: 'POP-IT BOARD CLEARED 🫧', celebrate: true });
      window.clearTimeout(popResetTimer);
      popResetTimer = window.setTimeout(() => {
        popResetTimer = undefined;
        for (const b of bubbles) {
          b.dataset.popped = 'false';
          b.setAttribute('aria-pressed', 'false');
        }
      }, 360);
    }
  };
  for (let i = 0; i < 16; i++) {
    const bubble = document.createElement('button');
    bubble.type = 'button';
    bubble.className = 'zoomer-pop-bubble';
    bubble.dataset.row = String(Math.floor(i / 4));
    bubble.dataset.popped = 'false';
    bubble.setAttribute('aria-pressed', 'false');
    bubble.setAttribute('aria-label', `Fidget bubble ${i + 1}`);
    bubble.addEventListener('click', (event) => {
      zoomerSound.unlock();
      zoomerSound.play('pop');
      const next = bubble.dataset.popped !== 'true';
      bubble.dataset.popped = String(next);
      bubble.setAttribute('aria-pressed', String(next));
      awardDopamine(4, { kind: 'fidget', x: event.clientX, y: event.clientY });
      if (next) checkBoardClear();
    });
    bubbles.push(bubble);
    popGrid.append(bubble);
  }
  const hypeBtn = document.createElement('button');
  hypeBtn.type = 'button';
  hypeBtn.className = 'zoomer-synergy-btn';
  hypeBtn.textContent = '🚀 GENERATE 10X AI SYNERGY ✨';
  hypeBtn.addEventListener('click', (event) => {
    zoomerSound.unlock();
    zoomerSound.play('drop');
    triggerScreenShake();
    awardDopamine(20, { kind: 'fidget', x: event.clientX, y: event.clientY });
    triggerBurst(26, event.clientX, event.clientY, true);
    triggerReactionStream(6);
  });
  popitPanel.append(popGrid, hypeBtn);
  dockPanels.set('popit', popitPanel);

  // Panel D: Bouncing DVD logo
  const dvdPanel = document.createElement('div');
  dvdPanel.className = 'zoomer-panel';
  const dvdCanvas = document.createElement('canvas');
  dvdCanvas.className = 'zoomer-canvas';
  dvdCanvas.width = 256;
  dvdCanvas.height = 240;
  dvdCanvas.setAttribute('aria-label', 'Bouncing AI Slop DVD logo');
  const dvdCaption = document.createElement('p');
  dvdCaption.className = 'zoomer-panel-note';
  dvdCaption.textContent = 'Wait for the corner hit for +250 XP, screen shake & MLG fanfare 💯';
  dvdPanel.append(dvdCanvas, dvdCaption);
  dockPanels.set('dvd', dvdPanel);
  const dvd = createDvdBounce(dvdCanvas);

  // Panel E: Side-Browser Presets + Custom URL
  const browserPanel = document.createElement('div');
  browserPanel.className = 'zoomer-panel zoomer-browser-panel';
  const browserNote = document.createElement('p');
  browserNote.className = 'zoomer-panel-note';
  browserNote.textContent = hasSideBrowserPane()
    ? 'Opens in River Pilot’s native side browser tab beside chat (dock snaps left so the webview stays clear):'
    : 'Opens in your browser (use 🧠 MAX tab for built-in offline split-screen stimulation):';
  browserPanel.append(browserNote);

  const workspacePaneSide = (): 'left' | 'right' => {
    const pane = document.querySelector<HTMLElement>('.document-pane');
    if (pane) {
      const rect = pane.getBoundingClientRect();
      if (rect.width > 0) {
        return rect.left + rect.width / 2 < window.innerWidth / 2 ? 'left' : 'right';
      }
    }
    return document.querySelector('.app')?.getAttribute('data-mirror') === 'true'
      ? 'left'
      : 'right';
  };

  const openPreset = (url: string, silentIfUnaccepted = false): boolean => {
    const accepted = launchSideBrowserPreset(url);
    if (!accepted && silentIfUnaccepted) return false;
    zoomerSound.unlock();
    zoomerSound.play('send');
    if (accepted) {
      awardDopamine(15, { kind: 'fidget', label: 'SIDE BROWSER ENGAGED 🚇' });
      if (hasSideBrowserPane()) {
        const paneSide = workspacePaneSide();
        const opposite: 'left' | 'right' = paneSide === 'left' ? 'right' : 'left';
        if (dockSide !== opposite) setSide(opposite);
        // Clear pods on whichever side holds the workspace pane (including mirrored layouts)
        // so the native macOS side browser webview stays unobstructed.
        const clearRight = paneSide === 'right';
        for (const pod of pods) {
          if (pod.rightSide === clearRight) pod.dismissed = true;
        }
        syncSurround();
      }
    }
    return accepted;
  };

  const presetList = document.createElement('div');
  presetList.className = 'zoomer-preset-list';
  for (const preset of BRAINROT_PRESETS) {
    const item = document.createElement('button');
    item.type = 'button';
    item.className = 'zoomer-preset-btn';
    item.title = preset.about;
    const label = document.createElement('span');
    label.textContent = preset.label;
    const badge = document.createElement('span');
    badge.className = 'zoomer-preset-badge';
    badge.textContent = preset.badge;
    item.append(label, badge);
    item.addEventListener('click', () => openPreset(preset.url));
    presetList.append(item);
  }
  browserPanel.append(presetList);

  const customForm = document.createElement('form');
  customForm.className = 'zoomer-custom-form';
  const customInput = document.createElement('input');
  customInput.type = 'text';
  customInput.className = 'zoomer-custom-input';
  customInput.placeholder = 'Custom brainrot URL…';
  customInput.value = savedCustomUrl();
  customInput.setAttribute('aria-label', 'Custom side browser URL');
  const customGo = document.createElement('button');
  customGo.type = 'submit';
  customGo.className = 'zoomer-custom-go';
  customGo.textContent = 'Go 🚀';
  customForm.append(customInput, customGo);
  customForm.addEventListener('submit', (event) => {
    event.preventDefault();
    const saved = saveCustomUrl(customInput.value);
    if (saved) {
      customInput.value = saved;
      openPreset(saved);
    }
  });
  browserPanel.append(customForm);

  const autoRow = document.createElement('label');
  autoRow.className = 'zoomer-auto-row';
  const autoCheck = document.createElement('input');
  autoCheck.type = 'checkbox';
  autoCheck.checked = autoOpenSideBrowser();
  autoCheck.addEventListener('change', () => setAutoOpenSideBrowser(autoCheck.checked));
  const autoText = document.createElement('span');
  autoText.textContent = 'Auto-open Subway Surfers side tab on switch';
  autoRow.append(autoCheck, autoText);
  browserPanel.append(autoRow);
  dockPanels.set('browser', browserPanel);

  for (const def of tabDefs) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.textContent = def.label;
    btn.setAttribute('role', 'tab');
    btn.addEventListener('click', () => {
      zoomerSound.unlock();
      zoomerSound.play('pop');
      setTab(def.id);
    });
    dockTabButtons.set(def.id, btn);
    dockTabs.append(btn);
    dockBody.append(dockPanels.get(def.id)!);
  }

  dock.append(dockHead, xpMeter, dockTabs, dockBody);
  document.body.append(dock);

  // ── 3b. 4X Peripheral Surround Arcade Pods ──────────────────────────────
  interface SurroundPod {
    el: HTMLElement;
    dismissed: boolean;
    toy: { setActive(on: boolean): void; destroy(): void };
    rightSide: boolean;
    needsTall: boolean;
  }

  const makePod = (
    className: string,
    titleText: string,
    width: number,
    height: number,
    rightSide: boolean,
    needsTall: boolean,
    mountToy: (canvas: HTMLCanvasElement) => { setActive(on: boolean): void; destroy(): void },
  ): SurroundPod => {
    const el = document.createElement('aside');
    el.className = `zoomer-pod ${className}`;
    el.setAttribute('aria-label', titleText);

    const head = document.createElement('div');
    head.className = 'zoomer-pod-head';
    const label = document.createElement('span');
    label.textContent = titleText;
    const dismiss = document.createElement('button');
    dismiss.type = 'button';
    dismiss.className = 'zoomer-pod-close';
    dismiss.textContent = '✕';
    dismiss.title = `Hide ${titleText}`;
    dismiss.setAttribute('aria-label', `Hide ${titleText}`);
    head.append(label, dismiss);

    const canvas = document.createElement('canvas');
    canvas.className = 'zoomer-pod-canvas';
    canvas.width = width;
    canvas.height = height;
    canvas.title = `${titleText} — click to boost/jump`;

    el.append(head, canvas);
    document.body.append(el);

    const toy = mountToy(canvas);
    const pod: SurroundPod = { el, dismissed: false, toy, rightSide, needsTall };
    dismiss.addEventListener('click', () => {
      zoomerSound.unlock();
      zoomerSound.play('pop');
      pod.dismissed = true;
      syncSurround();
    });
    return pod;
  };

  const pods: SurroundPod[] = [
    makePod('zoomer-pod-tr', '⛏️ MINECRAFT PARKOUR', 220, 98, true, false, createMinecraftParkour),
    makePod('zoomer-pod-mr', '🐍 NEON SNAKE', 220, 98, true, true, createNeonSnake),
    makePod('zoomer-pod-ul', '🐸 NEON FROGGER', 220, 98, false, true, createNeonFrogger),
    makePod('zoomer-pod-ml', '🟨 GEOMETRY SURFER', 220, 96, false, false, createGeometrySurfer),
    makePod('zoomer-pod-bl', '🚗 GTA MEGA-RAMP', 220, 98, false, false, createGtaMegaRamp),
  ];

  const OBSCURING_UI =
    '.first-run, dialog[open], [aria-modal="true"], [role="dialog"], .modal-backdrop';
  const isObscured = () => document.querySelector(OBSCURING_UI) !== null;
  const mqNarrow =
    typeof window.matchMedia === 'function' ? window.matchMedia('(max-width: 960px)') : null;
  const mqShort =
    typeof window.matchMedia === 'function' ? window.matchMedia('(max-height: 740px)') : null;

  const overlapsBrowserFrame = (el: HTMLElement): boolean => {
    const eb = el.getBoundingClientRect();
    if (eb.width < 1 || eb.height < 1) return false;
    for (const frame of document.querySelectorAll<HTMLElement>('.browser-frame')) {
      if (frame.closest('[hidden]')) continue;
      const fb = frame.getBoundingClientRect();
      if (fb.width < 1 || fb.height < 1) continue;
      if (eb.left < fb.right && eb.right > fb.left && eb.top < fb.bottom && eb.bottom > fb.top) {
        return true;
      }
    }
    return false;
  };

  function syncSurround() {
    const allowed = zoomerVersion() === 'max' && !isObscured() && !(mqNarrow?.matches ?? false);
    const short = mqShort?.matches ?? false;
    const anyVisible =
      allowed && surroundOn && pods.some((p) => !p.dismissed && !(p.needsTall && short));
    surroundBtn.setAttribute('aria-pressed', String(anyVisible));
    for (const pod of pods) {
      const candidate = allowed && surroundOn && !pod.dismissed && !(pod.needsTall && short);
      pod.el.hidden = !candidate;
      const blocked = candidate && overlapsBrowserFrame(pod.el);
      if (blocked) pod.el.hidden = true;
      pod.toy.setActive(candidate && !blocked);
    }
  }

  // ── 4. State sync helpers ───────────────────────────────────────────────
  const syncCanvases = () => {
    const shown = dockOpen && zoomerVersion() === 'max' && !isObscured();
    runner.setActive(shown && activeTab === 'max');
    slime.setActive(shown && activeTab === 'max');
    dvd.setActive(shown && activeTab === 'dvd');
    syncSurround();
  };

  function setSide(next: 'right' | 'left') {
    dockSide = next;
    localStorage.setItem(DOCK_SIDE_KEY, next);
    dock.dataset.side = next;
    snapBtn.textContent = next === 'right' ? '⇤' : '⇥';
  }

  function setTab(next: DockTab) {
    activeTab = next;
    localStorage.setItem(DOCK_TAB_KEY, next);
    for (const [id, btn] of dockTabButtons) {
      btn.setAttribute('aria-selected', String(id === next));
    }
    for (const [id, panel] of dockPanels) {
      panel.hidden = id !== next;
    }
    syncCanvases();
  }

  function setDockOpen(open: boolean, persist = true) {
    dockOpen = open;
    if (persist) localStorage.setItem(DOCK_OPEN_KEY, open ? 'open' : 'closed');
    dock.hidden = !open;
    stimBtn.setAttribute('aria-pressed', String(open));
    syncCanvases();
  }

  const syncVersion = () => {
    const worn: ZoomerVersion = zoomerVersion();
    for (const [id, btn] of versionButtons) btn.setAttribute('aria-selected', String(id === worn));
    marquee.hidden = worn === 'mild';
    zoomerSound.setBedPaused(worn === 'mild' || document.hidden);
    if (worn === 'mild') {
      dock.hidden = true;
      stimBtn.setAttribute('aria-pressed', 'false');
    } else {
      dock.hidden = !dockOpen;
      stimBtn.setAttribute('aria-pressed', String(dockOpen));
    }
    syncCanvases();
  };

  const syncAudioUi = () => {
    const currentBed = zoomerSound.bed();
    const muted = !zoomerSound.enabled();
    const meta = SOUNDSCAPE_BEDS.find((b) => b.id === currentBed);
    beatQuickBtn.textContent =
      muted || currentBed === 'off' ? '🎵 Off' : `🎵 ${meta?.short ?? 'Beat'}`;
    beatQuickBtn.setAttribute('aria-pressed', String(!muted && currentBed !== 'off'));
    for (const [id, btn] of bedButtons) {
      btn.setAttribute('aria-checked', String(id === currentBed));
    }
    const pct = Math.round(zoomerSound.volume() * 100);
    volSlider.value = String(pct);
    volLabel.textContent = `🔊 ${pct}%`;
    typingCheck.checked = zoomerSound.typingEnabled();
  };

  const syncDopamine = () => {
    const snap = dopamineSnapshot();
    xpPill.textContent = `⚡ LVL ${snap.level} · ${snap.combo}x`;
    xpMeta.textContent = `${snap.rank}  ·  ${snap.xp} XP (${snap.combo}x)`;
    xpBarFill.style.width = `${Math.round(snap.levelProgress * 100)}%`;
    attnLabel.textContent =
      snap.attention >= 75
        ? `🧠 LOCKED IN ${snap.attention}%`
        : snap.attention >= 45
          ? `⚡ ATTENTION ${snap.attention}%`
          : `💀 LOW DOPAMINE ${snap.attention}%`;
    attnFill.style.width = `${snap.attention}%`;
    attnFill.dataset.low = snap.attention < 45 ? 'true' : 'false';
  };

  snapBtn.addEventListener('click', () => {
    zoomerSound.unlock();
    zoomerSound.play('pop');
    setSide(dockSide === 'right' ? 'left' : 'right');
  });
  closeBtn.addEventListener('click', () => {
    zoomerSound.unlock();
    zoomerSound.play('pop');
    setDockOpen(false);
  });
  surroundBtn.addEventListener('click', () => {
    zoomerSound.unlock();
    zoomerSound.play('pop');
    if (zoomerVersion() === 'mild') {
      chooseZoomerVersion('max');
      surroundOn = true;
      for (const pod of pods) pod.dismissed = false;
    } else {
      const anyVisible = surroundOn && pods.some((p) => !p.dismissed);
      surroundOn = !anyVisible;
      if (surroundOn) {
        for (const pod of pods) pod.dismissed = false;
      }
    }
    localStorage.setItem(SURROUND_KEY, surroundOn ? 'on' : 'off');
    syncSurround();
  });
  stimBtn.addEventListener('click', () => {
    zoomerSound.unlock();
    zoomerSound.play('pop');
    if (zoomerVersion() === 'mild') {
      chooseZoomerVersion('max');
      setDockOpen(true);
    } else {
      setDockOpen(!dockOpen);
    }
  });
  browserQuickBtn.addEventListener('click', () => {
    openPreset(savedCustomUrl() || BRAINROT_PRESETS[0]!.url);
  });

  setSide(dockSide);
  setTab(activeTab);
  setDockOpen(dockOpen, false);
  syncVersion();
  syncDopamine();
  syncAudioUi();

  const unversion = onZoomerVersion(syncVersion);
  const undopamine = onDopamine(syncDopamine);
  const unaudio = zoomerSound.onChange(syncAudioUi);

  let didAutoOpen = false;
  const maybeAutoOpenSideBrowser = () => {
    if (
      didAutoOpen ||
      !autoOpenSideBrowser() ||
      !hasSideBrowserPane() ||
      zoomerVersion() !== 'max' ||
      localStorage.getItem('river-pilot-palette') !== 'zoomer'
    ) {
      return;
    }
    // Only mark complete once a mounted RecordPane listener actually accepts (preventDefault) the open.
    if (openPreset(savedCustomUrl() || BRAINROT_PRESETS[0]!.url, true)) {
      didAutoOpen = true;
    }
  };
  const onPaletteChosen = (event: Event) => {
    if ((event as CustomEvent<string>).detail === 'zoomer') {
      maybeAutoOpenSideBrowser();
    }
  };
  window.addEventListener(PALETTE_CHOSEN_EVENT, onPaletteChosen);
  maybeAutoOpenSideBrowser();

  // ── 5. Position title-bar strip cleanly without overlapping buttons ─────
  let side: Element | null = null;
  let leftSide: Element | null = null;
  let titleBar: Element | null = null;
  let soon = 0;
  const watchSide = new MutationObserver(() => schedule());
  const sized =
    typeof ResizeObserver === 'undefined' ? undefined : new ResizeObserver(() => schedule());

  const place = () => {
    soon = 0;
    if (!side?.isConnected || !titleBar?.isConnected || (leftSide && !leftSide.isConnected)) {
      watchSide.disconnect();
      sized?.disconnect();
      sized?.observe(strip);
      titleBar = document.querySelector('.title-bar');
      leftSide = titleBar?.querySelector(':scope > .title-side:not(.end)') ?? null;
      side = titleBar?.querySelector(':scope > .title-side.end') ?? null;
      if (titleBar) sized?.observe(titleBar);
      if (leftSide) {
        watchSide.observe(leftSide, { childList: true, subtree: true });
        sized?.observe(leftSide);
      }
      if (side) {
        watchSide.observe(side, { childList: true, subtree: true });
        sized?.observe(side);
      }
    }
    const first = side?.firstElementChild;
    if (!side || !first) {
      strip.hidden = false;
      root.style.setProperty('--zoomer-controls-wide', `${strip.offsetWidth}px`);
      strip.style.left = '';
      strip.style.right = '';
      strip.style.top = '';
      return;
    }

    // Measure strip width (unhiding momentarily if collapsed) and verify it fits without
    // pushing existing title-bar actions or custom window controls outside the window.
    const wasHidden = strip.hidden;
    if (wasHidden) {
      strip.style.visibility = 'hidden';
      strip.hidden = false;
    }
    const wide = strip.offsetWidth || strip.getBoundingClientRect().width;
    if (wasHidden) {
      strip.hidden = true;
      strip.style.visibility = '';
    }

    const gap = parseFloat(getComputedStyle(side).columnGap) || 0;
    const barStyle = titleBar ? getComputedStyle(titleBar) : null;
    const padRight = barStyle ? parseFloat(barStyle.paddingRight) || 0 : 0;
    const headerRect = titleBar?.getBoundingClientRect();
    const leftRect = leftSide?.getBoundingClientRect();
    let leftRight = leftRect && leftRect.width > 0 ? leftRect.right : (headerRect?.left ?? 0);
    if (leftSide) {
      for (const child of leftSide.children) {
        const cr = child.getBoundingClientRect();
        if (cr.width > 0 && cr.right > leftRight) leftRight = cr.right;
      }
    }
    const children = [...side.children];
    const endButtonsWide = children.reduce(
      (sum, child, idx) => sum + child.getBoundingClientRect().width + (idx > 0 ? gap : 0),
      0,
    );
    const headerRight =
      (headerRect && headerRect.width > 0 ? headerRect.right : window.innerWidth) - padRight;
    const available = headerRight - leftRight - endButtonsWide - 96;
    const fits = !(mqNarrow?.matches ?? false) && wide > 0 && available >= wide + gap;

    if (!fits) {
      strip.hidden = true;
      root.style.setProperty('--zoomer-controls-wide', '0px');
      return;
    }

    strip.hidden = false;
    root.style.setProperty('--zoomer-controls-wide', `${wide}px`);
    const bar = side.getBoundingClientRect();
    const left = Math.max(bar.left, first.getBoundingClientRect().left - gap - wide);
    strip.style.left = `${left}px`;
    strip.style.right = 'auto';
    strip.style.top = `${bar.top + (bar.height - strip.offsetHeight) / 2}px`;
  };

  function schedule() {
    if (!soon) soon = window.requestAnimationFrame(place);
  }

  const looking = window.setInterval(() => {
    if (!side?.isConnected) schedule();
    syncCanvases();
    maybeAutoOpenSideBrowser();
  }, 500);
  const onResize = () => {
    schedule();
    syncCanvases();
  };
  mqNarrow?.addEventListener('change', syncCanvases);
  mqShort?.addEventListener('change', syncCanvases);
  window.addEventListener('resize', onResize);
  place();

  stop = () => {
    unversion();
    undopamine();
    unaudio();
    window.removeEventListener(PALETTE_CHOSEN_EVENT, onPaletteChosen);
    window.clearTimeout(popResetTimer);
    popResetTimer = undefined;
    closeZoomerBrowserTabs();
    runner.destroy();
    slime.destroy();
    dvd.destroy();
    for (const pod of pods) {
      pod.toy.destroy();
      pod.el.remove();
    }
    window.clearInterval(looking);
    window.cancelAnimationFrame(soon);
    mqNarrow?.removeEventListener('change', syncCanvases);
    mqShort?.removeEventListener('change', syncCanvases);
    window.removeEventListener('resize', onResize);
    watchSide.disconnect();
    sized?.disconnect();
    root.style.removeProperty('--zoomer-controls-wide');
    strip.remove();
    marquee.remove();
    dock.remove();
  };
}
