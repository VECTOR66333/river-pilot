/**
 * Full procedural WebAudio brainrot soundscape & SFX synthesizer for Zoomer Mode
 * — zero bundled audio files, zero external network fetches.
 *
 * One-shot SFX cues (`play`):
 * - `coin`: Subway Surfers metallic dual-tone pickup chime
 * - `boom`: Iconic Vine Boom sub-bass drop + saturated chest thump
 * - `fanfare`: Triple brassy MLG airhorn + rising sparkle arpeggio
 * - `send`: Rocket-launch whoosh + laser chirp
 * - `pop`: Crisp bubble pop for fidgets and UI toggles
 * - `rizz`: Silky Fmaj9 neo-soul synth chord swell
 * - `bruh`: Comedic descending synth trombone ("waaah-waaah-waaaah")
 * - `drop`: Hype pitch riser into a Vine Boom + coin sparkle
 * - `pipe`: Chaotic inharmonic metallic pipe-drop clang with long ring
 * - `alarm`: Urgent dual-tone klaxon sweep
 * - `oneup`: Rapid 6-note nostalgic arcade 1-UP power-up jingle
 * - `crunch`: Satisfying resonant bandpass kinetic-sand / slime ASMR crunch
 * - `thock`: Creamy mechanical keyboard thock on composer typing
 *
 * Continuous procedural soundscape beds (`setBed`):
 * - `phonk`: 140 BPM Drift Phonk (Memphis cowbell, distorted 808 sub, trap hats)
 * - `hyperpop`: 162 BPM Hyperpop/Nightcore (supersaw stabs, octave chiptune arps)
 * - `subway`: 134 BPM Arcade Runner Groove (bouncy square bass, synth lead)
 * - `asmr`: 86 BPM Lofi + Slime ASMR (Rhodes 9th chords, soft crackle & slime bursts)
 * - `off`: SFX-only mode
 *
 * All preferences persist per device; safely no-ops where Web Audio is unavailable.
 */

export type ZoomerCue =
  | 'coin'
  | 'boom'
  | 'fanfare'
  | 'send'
  | 'pop'
  | 'rizz'
  | 'bruh'
  | 'drop'
  | 'pipe'
  | 'alarm'
  | 'oneup'
  | 'crunch'
  | 'thock';

export type SoundscapeBed = 'off' | 'phonk' | 'hyperpop' | 'subway' | 'asmr';

export const SOUNDSCAPE_BEDS: readonly {
  readonly id: SoundscapeBed;
  readonly label: string;
  readonly short: string;
  readonly about: string;
}[] = [
  { id: 'phonk', label: '🔥 Phonk', short: 'Phonk', about: '140 BPM Drift Phonk cowbell & 808s' },
  {
    id: 'hyperpop',
    label: '⚡ Hyperpop',
    short: 'Hyper',
    about: '162 BPM supersaw nightcore arpeggiator',
  },
  {
    id: 'subway',
    label: '🚇 Subway',
    short: 'Subway',
    about: '134 BPM arcade endless runner groove',
  },
  { id: 'asmr', label: '🧪 ASMR', short: 'ASMR', about: '86 BPM cozy lofi chords + slime crackle' },
  { id: 'off', label: '🔇 Off', short: 'Off', about: 'SFX only — no background soundtrack' },
];

export interface ZoomerSound {
  enabled(): boolean;
  setEnabled(on: boolean): void;
  bed(): SoundscapeBed;
  setBed(next: SoundscapeBed): void;
  cycleBed(): SoundscapeBed;
  volume(): number; // 0..1
  setVolume(level: number): void;
  typingEnabled(): boolean;
  setTypingEnabled(on: boolean): void;
  onChange(listener: () => void): () => void;
  setActive(active: boolean): void;
  unlock(): void;
  play(cue: ZoomerCue): void;
  setBedPaused(paused: boolean): void;
  stop(): void;
}

interface Rig {
  ctx: AudioContext;
  sfxBus: GainNode;
  bedBus: GainNode;
  out: GainNode;
  noise: AudioBuffer;
  waking?: { cue: ZoomerCue; by: number }[];
  asleep: boolean;
}

const STORAGE_KEY = 'river-pilot-zoomer-sound';
const BED_KEY = 'river-pilot-zoomer-bed';
const VOL_KEY = 'river-pilot-zoomer-volume';
const TYPING_KEY = 'river-pilot-zoomer-typing';

const LEAD = 0.012;
const IDLE_MS = 20_000;
const STALE_MS = 1200;

const GAP: Record<ZoomerCue, number> = {
  coin: 55,
  boom: 300,
  fanfare: 480,
  send: 150,
  pop: 35,
  rizz: 420,
  bruh: 420,
  drop: 580,
  pipe: 320,
  alarm: 400,
  oneup: 420,
  crunch: 160,
  thock: 26,
};

const db = (level: number) => 10 ** (level / 20);
const midi = (note: number) => 440 * 2 ** ((note - 69) / 12);

function makeNoise(ctx: AudioContext): AudioBuffer {
  const length = Math.max(1, Math.floor(ctx.sampleRate * 0.9));
  const buffer = ctx.createBuffer(1, length, ctx.sampleRate);
  const data = buffer.getChannelData(0);
  let seed = 0x1337_beef;
  for (let i = 0; i < length; i++) {
    seed = (seed * 1664525 + 1013904223) >>> 0;
    data[i] = (seed / 0xffffffff) * 2 - 1;
  }
  return buffer;
}

function makeDistortionCurve(amount: number): Float32Array<ArrayBuffer> {
  const samples = 256;
  const curve = new Float32Array(new ArrayBuffer(samples * Float32Array.BYTES_PER_ELEMENT));
  for (let i = 0; i < samples; i++) {
    const x = (i * 2) / samples - 1;
    curve[i] = ((3 + amount) * x * 20 * (Math.PI / 180)) / (Math.PI + amount * Math.abs(x));
  }
  return curve;
}

// ── One-shot SFX voices ─────────────────────────────────────────────────────

function playCoin(rig: Rig, t: number) {
  const notes = [
    { freq: 987.77, start: 0, dur: 0.06, gain: db(-14) },
    { freq: 1318.51, start: 0.05, dur: 0.14, gain: db(-12) },
  ];
  for (const note of notes) {
    const osc = rig.ctx.createOscillator();
    const env = rig.ctx.createGain();
    osc.type = 'triangle';
    osc.frequency.setValueAtTime(note.freq, t + note.start);
    env.gain.setValueAtTime(0.0001, t + note.start);
    env.gain.linearRampToValueAtTime(note.gain, t + note.start + 0.005);
    env.gain.exponentialRampToValueAtTime(0.0001, t + note.start + note.dur);
    osc.connect(env).connect(rig.sfxBus);
    osc.start(t + note.start);
    osc.stop(t + note.start + note.dur + 0.01);
  }
}

function playBoom(rig: Rig, t: number) {
  const sub = rig.ctx.createOscillator();
  const shaper = rig.ctx.createWaveShaper();
  const filter = rig.ctx.createBiquadFilter();
  const env = rig.ctx.createGain();

  sub.type = 'sine';
  sub.frequency.setValueAtTime(145, t);
  sub.frequency.exponentialRampToValueAtTime(30, t + 0.48);

  shaper.curve = makeDistortionCurve(42);
  filter.type = 'lowpass';
  filter.frequency.setValueAtTime(420, t);
  filter.frequency.exponentialRampToValueAtTime(75, t + 0.68);

  env.gain.setValueAtTime(0.0001, t);
  env.gain.linearRampToValueAtTime(db(-5), t + 0.006);
  env.gain.exponentialRampToValueAtTime(0.0001, t + 0.78);

  sub.connect(shaper).connect(filter).connect(env).connect(rig.sfxBus);
  sub.start(t);
  sub.stop(t + 0.82);

  const click = rig.ctx.createOscillator();
  const cenv = rig.ctx.createGain();
  click.type = 'triangle';
  click.frequency.setValueAtTime(220, t);
  click.frequency.exponentialRampToValueAtTime(55, t + 0.09);
  cenv.gain.setValueAtTime(db(-8), t);
  cenv.gain.exponentialRampToValueAtTime(0.0001, t + 0.11);
  click.connect(cenv).connect(rig.sfxBus);
  click.start(t);
  click.stop(t + 0.12);

  const src = rig.ctx.createBufferSource();
  src.buffer = rig.noise;
  const nf = rig.ctx.createBiquadFilter();
  nf.type = 'lowpass';
  nf.frequency.setValueAtTime(280, t);
  nf.frequency.exponentialRampToValueAtTime(90, t + 0.55);
  const nenv = rig.ctx.createGain();
  nenv.gain.setValueAtTime(db(-10), t);
  nenv.gain.exponentialRampToValueAtTime(0.0001, t + 0.55);
  src.connect(nf).connect(nenv).connect(rig.sfxBus);
  src.start(t);
  src.stop(t + 0.58);
}

function playFanfare(rig: Rig, t: number) {
  const hits = [
    { start: 0, dur: 0.085 },
    { start: 0.105, dur: 0.085 },
    { start: 0.21, dur: 0.36 },
  ];
  const detunes = [-14, -5, 4, 13];
  for (const hit of hits) {
    for (const detune of detunes) {
      const osc = rig.ctx.createOscillator();
      const filter = rig.ctx.createBiquadFilter();
      const env = rig.ctx.createGain();
      osc.type = 'sawtooth';
      osc.frequency.setValueAtTime(415, t + hit.start);
      osc.frequency.linearRampToValueAtTime(523.25, t + hit.start + 0.025);
      osc.detune.setValueAtTime(detune, t + hit.start);
      filter.type = 'bandpass';
      filter.frequency.setValueAtTime(1550, t + hit.start);
      filter.Q.setValueAtTime(1.5, t + hit.start);
      env.gain.setValueAtTime(0.0001, t + hit.start);
      env.gain.linearRampToValueAtTime(db(-18), t + hit.start + 0.008);
      env.gain.exponentialRampToValueAtTime(0.0001, t + hit.start + hit.dur);
      osc.connect(filter).connect(env).connect(rig.sfxBus);
      osc.start(t + hit.start);
      osc.stop(t + hit.start + hit.dur + 0.02);
    }
  }
  const arp = [523.25, 659.25, 783.99, 1046.5, 1318.51, 1567.98];
  arp.forEach((freq, index) => {
    const start = t + 0.22 + index * 0.04;
    const osc = rig.ctx.createOscillator();
    const env = rig.ctx.createGain();
    osc.type = 'sine';
    osc.frequency.setValueAtTime(freq, start);
    env.gain.setValueAtTime(0.0001, start);
    env.gain.linearRampToValueAtTime(db(-15), start + 0.008);
    env.gain.exponentialRampToValueAtTime(0.0001, start + 0.18);
    osc.connect(env).connect(rig.sfxBus);
    osc.start(start);
    osc.stop(start + 0.2);
  });
}

function playSend(rig: Rig, t: number) {
  const osc = rig.ctx.createOscillator();
  const env = rig.ctx.createGain();
  osc.type = 'sine';
  osc.frequency.setValueAtTime(340, t);
  osc.frequency.exponentialRampToValueAtTime(1480, t + 0.16);
  env.gain.setValueAtTime(0.0001, t);
  env.gain.linearRampToValueAtTime(db(-13), t + 0.012);
  env.gain.exponentialRampToValueAtTime(0.0001, t + 0.18);
  osc.connect(env).connect(rig.sfxBus);
  osc.start(t);
  osc.stop(t + 0.2);

  const src = rig.ctx.createBufferSource();
  src.buffer = rig.noise;
  const filter = rig.ctx.createBiquadFilter();
  filter.type = 'bandpass';
  filter.frequency.setValueAtTime(600, t);
  filter.frequency.exponentialRampToValueAtTime(3600, t + 0.18);
  filter.Q.setValueAtTime(2.5, t);
  const nenv = rig.ctx.createGain();
  nenv.gain.setValueAtTime(0.0001, t);
  nenv.gain.linearRampToValueAtTime(db(-17), t + 0.025);
  nenv.gain.exponentialRampToValueAtTime(0.0001, t + 0.2);
  src.connect(filter).connect(nenv).connect(rig.sfxBus);
  src.start(t);
  src.stop(t + 0.22);
}

function playPop(rig: Rig, t: number) {
  const osc = rig.ctx.createOscillator();
  const env = rig.ctx.createGain();
  osc.type = 'sine';
  osc.frequency.setValueAtTime(420, t);
  osc.frequency.exponentialRampToValueAtTime(1020, t + 0.045);
  env.gain.setValueAtTime(0.0001, t);
  env.gain.linearRampToValueAtTime(db(-12), t + 0.005);
  env.gain.exponentialRampToValueAtTime(0.0001, t + 0.055);
  osc.connect(env).connect(rig.sfxBus);
  osc.start(t);
  osc.stop(t + 0.065);
}

function playRizz(rig: Rig, t: number) {
  const chord = [174.61, 220.0, 261.63, 329.63, 392.0, 440.0];
  chord.forEach((freq, idx) => {
    const start = t + idx * 0.032;
    const osc = rig.ctx.createOscillator();
    const filter = rig.ctx.createBiquadFilter();
    const env = rig.ctx.createGain();
    osc.type = 'triangle';
    osc.frequency.setValueAtTime(freq * 0.985, start);
    osc.frequency.exponentialRampToValueAtTime(freq, start + 0.06);
    filter.type = 'lowpass';
    filter.frequency.setValueAtTime(1800, start);
    env.gain.setValueAtTime(0.0001, start);
    env.gain.linearRampToValueAtTime(db(-17), start + 0.07);
    env.gain.exponentialRampToValueAtTime(0.0001, start + 0.72);
    osc.connect(filter).connect(env).connect(rig.sfxBus);
    osc.start(start);
    osc.stop(start + 0.76);
  });
}

function playBruh(rig: Rig, t: number) {
  const notes = [
    { f0: 293.66, f1: 280, start: 0, dur: 0.16 },
    { f0: 277.18, f1: 262, start: 0.18, dur: 0.16 },
    { f0: 246.94, f1: 185, start: 0.36, dur: 0.34 },
  ];
  for (const n of notes) {
    const osc = rig.ctx.createOscillator();
    const filter = rig.ctx.createBiquadFilter();
    const env = rig.ctx.createGain();
    osc.type = 'sawtooth';
    osc.frequency.setValueAtTime(n.f0, t + n.start);
    osc.frequency.exponentialRampToValueAtTime(n.f1, t + n.start + n.dur);
    filter.type = 'lowpass';
    filter.frequency.setValueAtTime(950, t + n.start);
    filter.frequency.exponentialRampToValueAtTime(320, t + n.start + n.dur);
    env.gain.setValueAtTime(0.0001, t + n.start);
    env.gain.linearRampToValueAtTime(db(-13), t + n.start + 0.015);
    env.gain.exponentialRampToValueAtTime(0.0001, t + n.start + n.dur);
    osc.connect(filter).connect(env).connect(rig.sfxBus);
    osc.start(t + n.start);
    osc.stop(t + n.start + n.dur + 0.02);
  }
}

function playDrop(rig: Rig, t: number) {
  const riser = rig.ctx.createOscillator();
  const renv = rig.ctx.createGain();
  riser.type = 'sawtooth';
  riser.frequency.setValueAtTime(180, t);
  riser.frequency.exponentialRampToValueAtTime(1600, t + 0.26);
  renv.gain.setValueAtTime(0.0001, t);
  renv.gain.linearRampToValueAtTime(db(-15), t + 0.24);
  renv.gain.exponentialRampToValueAtTime(0.0001, t + 0.28);
  riser.connect(renv).connect(rig.sfxBus);
  riser.start(t);
  riser.stop(t + 0.3);

  playBoom(rig, t + 0.28);
  playCoin(rig, t + 0.31);
}

function playMetalPipe(rig: Rig, t: number) {
  // Chaotic inharmonic metallic clang partials + sharp impact crack
  const partials = [487, 731, 1188, 1692, 2345, 3190, 4120];
  partials.forEach((freq, i) => {
    const osc = rig.ctx.createOscillator();
    const env = rig.ctx.createGain();
    osc.type = i % 2 === 0 ? 'square' : 'triangle';
    osc.frequency.setValueAtTime(freq, t);
    osc.frequency.exponentialRampToValueAtTime(freq * 0.992, t + 0.9);
    const dur = Math.max(0.28, 1.05 - i * 0.11);
    env.gain.setValueAtTime(0.0001, t);
    env.gain.linearRampToValueAtTime(db(-16 - i * 1.4), t + 0.004);
    env.gain.exponentialRampToValueAtTime(0.0001, t + dur);
    osc.connect(env).connect(rig.sfxBus);
    osc.start(t);
    osc.stop(t + dur + 0.02);
  });

  // Metallic impact transient
  const src = rig.ctx.createBufferSource();
  src.buffer = rig.noise;
  const hp = rig.ctx.createBiquadFilter();
  hp.type = 'bandpass';
  hp.frequency.setValueAtTime(2800, t);
  hp.Q.setValueAtTime(3.2, t);
  const nenv = rig.ctx.createGain();
  nenv.gain.setValueAtTime(db(-8), t);
  nenv.gain.exponentialRampToValueAtTime(0.0001, t + 0.14);
  src.connect(hp).connect(nenv).connect(rig.sfxBus);
  src.start(t);
  src.stop(t + 0.16);
}

function playAlarm(rig: Rig, t: number) {
  for (let i = 0; i < 2; i++) {
    const start = t + i * 0.22;
    const osc = rig.ctx.createOscillator();
    const env = rig.ctx.createGain();
    osc.type = 'sawtooth';
    osc.frequency.setValueAtTime(660, start);
    osc.frequency.linearRampToValueAtTime(1120, start + 0.11);
    osc.frequency.linearRampToValueAtTime(660, start + 0.2);
    const filter = rig.ctx.createBiquadFilter();
    filter.type = 'bandpass';
    filter.frequency.setValueAtTime(1200, start);
    filter.Q.setValueAtTime(1.6, start);
    env.gain.setValueAtTime(0.0001, start);
    env.gain.linearRampToValueAtTime(db(-14), start + 0.015);
    env.gain.exponentialRampToValueAtTime(0.0001, start + 0.2);
    osc.connect(filter).connect(env).connect(rig.sfxBus);
    osc.start(start);
    osc.stop(start + 0.22);
  }
}

function playOneUp(rig: Rig, t: number) {
  // Rapid 6-note rising arcade 1-UP arpeggio (E5 G5 E6 C6 D6 G6)
  const notes = [659.25, 783.99, 1318.51, 1046.5, 1174.66, 1567.98];
  notes.forEach((freq, idx) => {
    const start = t + idx * 0.068;
    const osc = rig.ctx.createOscillator();
    const env = rig.ctx.createGain();
    osc.type = 'square';
    const filter = rig.ctx.createBiquadFilter();
    filter.type = 'lowpass';
    filter.frequency.setValueAtTime(2600, start);
    osc.frequency.setValueAtTime(freq, start);
    env.gain.setValueAtTime(0.0001, start);
    env.gain.linearRampToValueAtTime(db(-16), start + 0.006);
    env.gain.exponentialRampToValueAtTime(0.0001, start + 0.085);
    osc.connect(filter).connect(env).connect(rig.sfxBus);
    osc.start(start);
    osc.stop(start + 0.095);
  });
}

function playCrunch(rig: Rig, t: number) {
  // Satisfying ASMR kinetic-sand / slime bubble crunch bursts
  for (let i = 0; i < 4; i++) {
    const start = t + i * 0.036;
    const src = rig.ctx.createBufferSource();
    src.buffer = rig.noise;
    const bp = rig.ctx.createBiquadFilter();
    bp.type = 'bandpass';
    bp.frequency.setValueAtTime(1400 + i * 480, start);
    bp.Q.setValueAtTime(4.5, start);
    const env = rig.ctx.createGain();
    env.gain.setValueAtTime(0.0001, start);
    env.gain.linearRampToValueAtTime(db(-13), start + 0.006);
    env.gain.exponentialRampToValueAtTime(0.0001, start + 0.042);
    src.connect(bp).connect(env).connect(rig.sfxBus);
    src.start(start, (i * 0.13) % 0.4, 0.05);
  }
}

function playThock(rig: Rig, t: number) {
  // Creamy mechanical keyboard switch thock (warm low-mid body + tiny top-out click)
  const jitter = 0.94 + Math.random() * 0.12;
  const body = rig.ctx.createOscillator();
  const benv = rig.ctx.createGain();
  body.type = 'triangle';
  body.frequency.setValueAtTime(215 * jitter, t);
  body.frequency.exponentialRampToValueAtTime(92 * jitter, t + 0.038);
  benv.gain.setValueAtTime(0.0001, t);
  benv.gain.linearRampToValueAtTime(db(-17), t + 0.003);
  benv.gain.exponentialRampToValueAtTime(0.0001, t + 0.042);
  body.connect(benv).connect(rig.sfxBus);
  body.start(t);
  body.stop(t + 0.048);

  const src = rig.ctx.createBufferSource();
  src.buffer = rig.noise;
  const bp = rig.ctx.createBiquadFilter();
  bp.type = 'bandpass';
  bp.frequency.setValueAtTime(2400 * jitter, t);
  bp.Q.setValueAtTime(2.4, t);
  const nenv = rig.ctx.createGain();
  nenv.gain.setValueAtTime(db(-22), t);
  nenv.gain.exponentialRampToValueAtTime(0.0001, t + 0.016);
  src.connect(bp).connect(nenv).connect(rig.sfxBus);
  src.start(t, Math.random() * 0.3, 0.02);
}

// ── Procedural Background Soundscape Step Voices ────────────────────────────

function bedKick(rig: Rig, t: number, punch = 135, dur = 0.18, gainDb = -13) {
  const osc = rig.ctx.createOscillator();
  const env = rig.ctx.createGain();
  osc.type = 'sine';
  osc.frequency.setValueAtTime(punch, t);
  osc.frequency.exponentialRampToValueAtTime(38, t + dur);
  env.gain.setValueAtTime(0.0001, t);
  env.gain.linearRampToValueAtTime(db(gainDb), t + 0.004);
  env.gain.exponentialRampToValueAtTime(0.0001, t + dur);
  osc.connect(env).connect(rig.bedBus);
  osc.start(t);
  osc.stop(t + dur + 0.02);
}

function bedHat(rig: Rig, t: number, dur = 0.035, gainDb = -25) {
  const src = rig.ctx.createBufferSource();
  src.buffer = rig.noise;
  const hp = rig.ctx.createBiquadFilter();
  hp.type = 'highpass';
  hp.frequency.setValueAtTime(7200, t);
  const env = rig.ctx.createGain();
  env.gain.setValueAtTime(db(gainDb), t);
  env.gain.exponentialRampToValueAtTime(0.0001, t + dur);
  src.connect(hp).connect(env).connect(rig.bedBus);
  src.start(t, Math.random() * 0.3, dur + 0.01);
}

function bedSnare(rig: Rig, t: number, gainDb = -18) {
  const src = rig.ctx.createBufferSource();
  src.buffer = rig.noise;
  const bp = rig.ctx.createBiquadFilter();
  bp.type = 'bandpass';
  bp.frequency.setValueAtTime(1900, t);
  bp.Q.setValueAtTime(1.2, t);
  const env = rig.ctx.createGain();
  env.gain.setValueAtTime(db(gainDb), t);
  env.gain.exponentialRampToValueAtTime(0.0001, t + 0.11);
  src.connect(bp).connect(env).connect(rig.bedBus);
  src.start(t, Math.random() * 0.2, 0.12);
}

function bedCowbell(rig: Rig, t: number, semitone: number, gainDb = -19) {
  // Iconic Memphis Phonk 808 cowbell (two detuned square partials through bandpass)
  const base = midi(semitone);
  for (const ratio of [1, 1.48]) {
    const osc = rig.ctx.createOscillator();
    const bp = rig.ctx.createBiquadFilter();
    const env = rig.ctx.createGain();
    osc.type = 'square';
    osc.frequency.setValueAtTime(base * ratio, t);
    bp.type = 'bandpass';
    bp.frequency.setValueAtTime(base * 1.4, t);
    bp.Q.setValueAtTime(2.6, t);
    env.gain.setValueAtTime(0.0001, t);
    env.gain.linearRampToValueAtTime(db(gainDb), t + 0.004);
    env.gain.exponentialRampToValueAtTime(0.0001, t + 0.16);
    osc.connect(bp).connect(env).connect(rig.bedBus);
    osc.start(t);
    osc.stop(t + 0.18);
  }
}

function bedSynth(
  rig: Rig,
  t: number,
  note: number,
  dur: number,
  type: OscillatorType,
  cutoff: number,
  gainDb: number,
) {
  const osc = rig.ctx.createOscillator();
  const filter = rig.ctx.createBiquadFilter();
  const env = rig.ctx.createGain();
  osc.type = type;
  osc.frequency.setValueAtTime(midi(note), t);
  filter.type = 'lowpass';
  filter.frequency.setValueAtTime(cutoff, t);
  env.gain.setValueAtTime(0.0001, t);
  env.gain.linearRampToValueAtTime(db(gainDb), t + 0.008);
  env.gain.exponentialRampToValueAtTime(0.0001, t + dur);
  osc.connect(filter).connect(env).connect(rig.bedBus);
  osc.start(t);
  osc.stop(t + dur + 0.02);
}

// 16-step pattern runners per bed
const PHONK_COWBELL = [72, 0, 75, 0, 79, 0, 75, 77, 72, 0, 75, 0, 70, 0, 72, 0];
const PHONK_BASS = [36, 0, 0, 36, 0, 0, 39, 0, 36, 0, 0, 34, 0, 36, 0, 0];
const HYPER_ARP = [72, 76, 79, 84, 74, 77, 81, 86, 71, 74, 79, 83, 69, 72, 76, 81];
const SUBWAY_BASS = [48, 0, 48, 55, 53, 0, 51, 55, 46, 0, 46, 53, 55, 53, 51, 48];
const SUBWAY_LEAD = [72, 0, 75, 77, 79, 0, 75, 0, 77, 75, 72, 0, 79, 0, 84, 0];
const ASMR_CHORDS: readonly (readonly number[])[] = [
  [53, 57, 60, 64, 67], // Fmaj9
  [52, 55, 59, 62, 67], // Em7
  [50, 53, 57, 60, 64], // Dm9
  [48, 52, 55, 59, 62], // Cmaj9
];

function scheduleBedStep(rig: Rig, bed: SoundscapeBed, step: number, t: number) {
  const s = step % 16;
  if (bed === 'phonk') {
    if (s === 0 || s === 6 || s === 8 || s === 13) bedKick(rig, t, 155, 0.22, -12);
    if (s === 4 || s === 12) bedSnare(rig, t, -18);
    if (s % 2 === 0 || s === 7 || s === 15) bedHat(rig, t, 0.03, s === 7 || s === 15 ? -23 : -26);
    const bell = PHONK_COWBELL[s]!;
    if (bell) bedCowbell(rig, t, bell, -20);
    const bass = PHONK_BASS[s]!;
    if (bass) bedSynth(rig, t, bass, 0.26, 'sawtooth', 240, -17);
  } else if (bed === 'hyperpop') {
    if (s % 4 === 0) bedKick(rig, t, 165, 0.14, -14);
    if (s === 4 || s === 12) bedSnare(rig, t, -19);
    bedHat(rig, t, 0.025, s % 2 === 0 ? -26 : -29);
    const note = HYPER_ARP[s]!;
    bedSynth(rig, t, note, 0.11, 'sawtooth', 2800, -24);
    if (s % 4 === 0) {
      bedSynth(rig, t, note - 24, 0.28, 'square', 650, -22);
    }
  } else if (bed === 'subway') {
    if (s === 0 || s === 4 || s === 8 || s === 12) bedKick(rig, t, 140, 0.14, -14);
    if (s === 4 || s === 12) bedSnare(rig, t, -19);
    if (s % 2 === 1) bedHat(rig, t, 0.03, -26);
    const bass = SUBWAY_BASS[s]!;
    if (bass) bedSynth(rig, t, bass, 0.13, 'square', 750, -22);
    const lead = SUBWAY_LEAD[s]!;
    if (lead) bedSynth(rig, t, lead, 0.14, 'triangle', 3200, -22);
  } else if (bed === 'asmr') {
    if (s === 0 || s === 10) bedKick(rig, t, 105, 0.18, -18);
    if (s === 4 || s === 12) bedSnare(rig, t, -25);
    if (s === 0) {
      const chord = ASMR_CHORDS[Math.floor(step / 16) % ASMR_CHORDS.length]!;
      for (const n of chord) bedSynth(rig, t, n, 1.4, 'sine', 1200, -28);
    }
    // Gentle ASMR slime/kinetic-sand crackle texture
    if (s % 3 === 1) {
      const src = rig.ctx.createBufferSource();
      src.buffer = rig.noise;
      const bp = rig.ctx.createBiquadFilter();
      bp.type = 'bandpass';
      bp.frequency.setValueAtTime(1600 + (s % 5) * 420, t);
      bp.Q.setValueAtTime(5.2, t);
      const env = rig.ctx.createGain();
      env.gain.setValueAtTime(db(-28), t);
      env.gain.exponentialRampToValueAtTime(0.0001, t + 0.055);
      src.connect(bp).connect(env).connect(rig.bedBus);
      src.start(t, Math.random() * 0.4, 0.06);
    }
  }
}

const BED_STEP_SEC: Record<Exclude<SoundscapeBed, 'off'>, number> = {
  phonk: 60 / 140 / 4,
  hyperpop: 60 / 162 / 4,
  subway: 60 / 134 / 4,
  asmr: 60 / 86 / 4,
};

function createZoomerSound(): ZoomerSound {
  let rig: Rig | undefined;
  let idleTimer: ReturnType<typeof setTimeout> | undefined;
  let bedTimer: ReturnType<typeof setInterval> | undefined;
  let bedStep = 0;
  let nextStepTime = 0;
  let bedPaused = false;
  let modeActive = false;
  const lastAt = new Map<ZoomerCue, number>();
  const listeners = new Set<() => void>();

  const isModeAllowed = () =>
    modeActive &&
    typeof document !== 'undefined' &&
    document.documentElement.dataset.palette === 'zoomer';

  const notify = () => {
    for (const l of listeners) l();
  };

  const isEnabled = () => {
    try {
      return localStorage.getItem(STORAGE_KEY) !== 'off';
    } catch {
      return true;
    }
  };

  const readBed = (): SoundscapeBed => {
    try {
      const saved = localStorage.getItem(BED_KEY);
      if (
        saved === 'off' ||
        saved === 'phonk' ||
        saved === 'hyperpop' ||
        saved === 'subway' ||
        saved === 'asmr'
      ) {
        return saved;
      }
    } catch {
      // Storage unavailable.
    }
    return 'phonk';
  };

  const readVolume = (): number => {
    try {
      const saved = localStorage.getItem(VOL_KEY);
      if (saved !== null && saved !== '') {
        const raw = Number(saved);
        if (Number.isFinite(raw) && raw >= 0 && raw <= 1) return raw;
      }
    } catch {
      // Storage unavailable.
    }
    return 0.85;
  };

  const readTyping = (): boolean => {
    try {
      return localStorage.getItem(TYPING_KEY) !== 'off';
    } catch {
      return true;
    }
  };

  const syncGains = () => {
    if (!rig) return;
    const vol = isEnabled() ? readVolume() : 0;
    rig.out.gain.setValueAtTime(vol, rig.ctx.currentTime);
    const activeBed = readBed() !== 'off' && !bedPaused;
    rig.bedBus.gain.setValueAtTime(activeBed ? 0.78 : 0, rig.ctx.currentTime);
  };

  const ensureRig = (): Rig | undefined => {
    if (!isModeAllowed()) return undefined;
    if (rig) return rig;
    const AudioCtx =
      typeof window !== 'undefined'
        ? (window.AudioContext ??
          (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext)
        : undefined;
    if (!AudioCtx) return undefined;
    try {
      const ctx = new AudioCtx();
      const sfxBus = ctx.createGain();
      const bedBus = ctx.createGain();
      const limiter = ctx.createDynamicsCompressor();
      limiter.threshold.value = -9;
      limiter.knee.value = 6;
      limiter.ratio.value = 18;
      limiter.attack.value = 0.002;
      limiter.release.value = 0.09;
      const out = ctx.createGain();
      sfxBus.connect(limiter);
      bedBus.connect(limiter);
      limiter.connect(out).connect(ctx.destination);
      rig = { ctx, sfxBus, bedBus, out, noise: makeNoise(ctx), asleep: false };
      syncGains();
      return rig;
    } catch {
      return undefined;
    }
  };

  const stopBedLoop = () => {
    if (bedTimer !== undefined) {
      clearInterval(bedTimer);
      bedTimer = undefined;
    }
  };

  const MAX_STEPS_PER_TICK = 4;

  const startBedLoop = () => {
    stopBedLoop();
    const currentBed = readBed();
    if (!isModeAllowed() || !isEnabled() || currentBed === 'off' || bedPaused || !rig) return;
    if (rig.ctx.state !== 'running') return;
    clearTimeout(idleTimer);
    nextStepTime = rig.ctx.currentTime + 0.04;
    bedTimer = setInterval(() => {
      if (!isModeAllowed() || !rig || rig.ctx.state !== 'running' || bedPaused || !isEnabled()) {
        stopBedLoop();
        return;
      }
      const activeBed = readBed();
      if (activeBed === 'off') {
        stopBedLoop();
        return;
      }
      const stepSec = BED_STEP_SEC[activeBed];
      const now = rig.ctx.currentTime;
      // Drop expired steps arithmetically if the main thread or audio clock jumped.
      if (nextStepTime < now - stepSec * 2) {
        const skipped = Math.floor((now - nextStepTime) / stepSec);
        bedStep += Math.max(0, skipped);
        nextStepTime = now + LEAD;
      }
      const lookahead = now + 0.14;
      let scheduled = 0;
      while (nextStepTime < lookahead && scheduled < MAX_STEPS_PER_TICK) {
        scheduleBedStep(rig, activeBed, bedStep, nextStepTime);
        bedStep += 1;
        nextStepTime += stepSec;
        scheduled += 1;
      }
    }, 55);
  };

  const scheduleSleep = () => {
    if (readBed() !== 'off' && !bedPaused && isEnabled()) return;
    clearTimeout(idleTimer);
    idleTimer = setTimeout(() => {
      if (!rig || rig.ctx.state !== 'running') return;
      if (readBed() !== 'off' && !bedPaused && isEnabled()) return;
      rig.asleep = true;
      void rig.ctx.suspend().catch(() => undefined);
    }, IDLE_MS);
  };

  const emit = (active: Rig, cue: ZoomerCue) => {
    const t = active.ctx.currentTime + LEAD;
    switch (cue) {
      case 'coin':
        playCoin(active, t);
        break;
      case 'boom':
        playBoom(active, t);
        break;
      case 'fanfare':
        playFanfare(active, t);
        break;
      case 'send':
        playSend(active, t);
        break;
      case 'pop':
        playPop(active, t);
        break;
      case 'rizz':
        playRizz(active, t);
        break;
      case 'bruh':
        playBruh(active, t);
        break;
      case 'drop':
        playDrop(active, t);
        break;
      case 'pipe':
        playMetalPipe(active, t);
        break;
      case 'alarm':
        playAlarm(active, t);
        break;
      case 'oneup':
        playOneUp(active, t);
        break;
      case 'crunch':
        playCrunch(active, t);
        break;
      case 'thock':
        playThock(active, t);
        break;
    }
    scheduleSleep();
  };

  const wakeAndPlay = (active: Rig, cue: ZoomerCue) => {
    if (active.ctx.state === 'running') {
      emit(active, cue);
      if (readBed() !== 'off' && !bedPaused && bedTimer === undefined) startBedLoop();
      return;
    }
    const deadline = performance.now() + STALE_MS;
    if (active.waking) {
      active.waking.push({ cue, by: deadline });
      return;
    }
    active.waking = [{ cue, by: deadline }];
    active.asleep = false;
    void active.ctx
      .resume()
      .then(() => {
        if (!isModeAllowed() || !rig || rig !== active) return;
        const queued = active.waking ?? [];
        active.waking = undefined;
        const now = performance.now();
        for (const item of queued) {
          if (now <= item.by && isEnabled()) emit(active, item.cue);
        }
        startBedLoop();
      })
      .catch(() => {
        if (active.waking) active.waking = undefined;
      });
  };

  return {
    enabled: isEnabled,
    setEnabled(on) {
      try {
        localStorage.setItem(STORAGE_KEY, on ? 'on' : 'off');
      } catch {
        // Storage unavailable.
      }
      syncGains();
      if (on) {
        const active = ensureRig();
        if (active && active.ctx.state === 'running') startBedLoop();
      } else {
        stopBedLoop();
      }
      notify();
    },
    bed: readBed,
    setBed(next) {
      try {
        localStorage.setItem(BED_KEY, next);
      } catch {
        // Storage unavailable.
      }
      bedStep = 0;
      syncGains();
      if (next === 'off') {
        stopBedLoop();
        scheduleSleep();
      } else if (isModeAllowed() && isEnabled() && !bedPaused) {
        const active = ensureRig();
        if (active) {
          if (active.ctx.state === 'running') startBedLoop();
          else {
            void active.ctx
              .resume()
              .then(() => {
                if (isModeAllowed() && rig === active) startBedLoop();
              })
              .catch(() => undefined);
          }
        }
      }
      notify();
    },
    cycleBed() {
      const order: SoundscapeBed[] = ['phonk', 'hyperpop', 'subway', 'asmr', 'off'];
      const cur = readBed();
      const next = order[(order.indexOf(cur) + 1) % order.length]!;
      this.setBed(next);
      return next;
    },
    volume: readVolume,
    setVolume(level) {
      const clamped = Math.max(0, Math.min(1, level));
      try {
        localStorage.setItem(VOL_KEY, clamped.toFixed(2));
      } catch {
        // Storage unavailable.
      }
      syncGains();
      notify();
    },
    typingEnabled: readTyping,
    setTypingEnabled(on) {
      try {
        localStorage.setItem(TYPING_KEY, on ? 'on' : 'off');
      } catch {
        // Storage unavailable.
      }
      notify();
    },
    onChange(listener) {
      listeners.add(listener);
      return () => {
        listeners.delete(listener);
      };
    },
    setActive(active) {
      modeActive = active;
      if (!active) {
        this.stop();
      }
    },
    unlock() {
      if (!isModeAllowed() || !isEnabled()) return;
      const active = ensureRig();
      if (!active) return;
      if (active.ctx.state === 'suspended') {
        active.asleep = false;
        void active.ctx
          .resume()
          .then(() => {
            if (isModeAllowed() && rig === active) startBedLoop();
          })
          .catch(() => undefined);
      } else if (bedTimer === undefined && readBed() !== 'off' && !bedPaused) {
        startBedLoop();
      }
    },
    play(cue) {
      if (!isModeAllowed() || !isEnabled()) return;
      const now = performance.now();
      if (now - (lastAt.get(cue) ?? -1e9) < GAP[cue]) return;
      lastAt.set(cue, now);
      const active = ensureRig();
      if (!active) return;
      wakeAndPlay(active, cue);
    },
    setBedPaused(paused) {
      bedPaused = paused;
      syncGains();
      if (paused) {
        stopBedLoop();
      } else if (isEnabled() && readBed() !== 'off' && rig?.ctx.state === 'running') {
        startBedLoop();
      }
    },
    stop() {
      stopBedLoop();
      clearTimeout(idleTimer);
      idleTimer = undefined;
      if (!rig) return;
      const active = rig;
      rig = undefined;
      active.waking = undefined;
      void active.ctx.close().catch(() => undefined);
    },
  };
}

export const zoomerSound: ZoomerSound = createZoomerSound();
