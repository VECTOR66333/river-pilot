// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ActionLine, DWELL_MS, ROLL_MS } from '../src/ActionLine';

let container: HTMLDivElement;
let root: Root;
let reduced = false;
beforeEach(() => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'performance'] });
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('matchMedia', () => ({ matches: reduced }));
  reduced = false;
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});
afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

const show = (id: string, text: string) =>
  act(async () => root.render(<ActionLine id={id} parts={[{ text }]} />));
const advance = (ms: number) => act(async () => vi.advanceTimersByTime(ms));
const current = () => container.querySelector('.action-line > span:last-child')?.textContent;
const leaving = () => container.querySelector('.action-line-leave')?.textContent;

describe('action line', () => {
  it('changes the same call in place', async () => {
    await show('plan', 'Planning · Rev');
    await show('plan', 'Planning · Reviewer trials warp');
    expect(current()).toBe('Planning · Reviewer trials warp');
    expect(leaving()).toBeUndefined();
  });

  it('rolls a new call in over the old one, then leaves only the new one', async () => {
    await show('read', 'Read · README.md');
    await advance(DWELL_MS);
    await show('skill', 'Loaded skill · warp-captain-policy');
    await advance(0);
    expect(current()).toBe('Loaded skill · warp-captain-policy');
    expect(leaving()).toBe('Read · README.md');
    await advance(ROLL_MS);
    expect(leaving()).toBeUndefined();
  });

  it('holds each line for the dwell and shows only the latest of a burst', async () => {
    await show('a', 'Read · a.ts');
    await advance(DWELL_MS);
    await show('b', 'Read · b.ts');
    await advance(0);
    await show('c', 'Read · c.ts');
    await advance(DWELL_MS / 3);
    await show('d', 'Read · d.ts');
    await advance(DWELL_MS / 3);
    expect(current()).toBe('Read · b.ts');
    await advance(DWELL_MS);
    expect(current()).toBe('Read · d.ts');
  });

  it('swaps without rolling under reduced motion', async () => {
    reduced = true;
    await show('read', 'Read · README.md');
    await advance(DWELL_MS);
    await show('skill', 'Loaded skill · warp-captain-policy');
    await advance(0);
    expect(current()).toBe('Loaded skill · warp-captain-policy');
    expect(leaving()).toBeUndefined();
  });
});
