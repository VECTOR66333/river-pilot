// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, test, vi } from 'vitest';
import { DeliveryMark, readMessages } from '../src/DeliveryMark';
import type { Item } from '../src/types';

const item = (id: string, kind: Item['kind']): Item => ({
  id,
  kind,
  threadId: 'thread',
  state: 'complete',
  text: '',
});

test('a message is read once the agent thinks, calls a tool or replies after it', () => {
  expect(readMessages([item('ask', 'user')])).toEqual(new Set());
  expect(readMessages([item('ask', 'user'), item('think', 'reasoning')])).toEqual(new Set(['ask']));
  expect(
    readMessages([
      item('first', 'user'),
      item('run', 'tool'),
      item('second', 'user'),
      item('reply', 'assistant'),
      item('third', 'user'),
    ]),
  ).toEqual(new Set(['first', 'second']));
  // A notice from the host is not the agent at work.
  expect(readMessages([item('ask', 'user'), item('note', 'system')])).toEqual(new Set());
});

test('a message steered into a model call is read only once a request carrying it is answered', () => {
  const taken = (id: string): Item => ({ ...item(id, 'user'), awaitsRead: true });
  const read = (id: string): Item => ({ ...taken(id), readAt: '2026-12-18T00:00:00Z' });
  // The call in flight when the steer arrived answers after it without having seen it, and a
  // Stop before the steer's own request was answered leaves it so.
  const steered = [
    read('ask'),
    item('think', 'reasoning'),
    taken('steer'),
    item('reply', 'assistant'),
  ];
  expect(readMessages(steered)).toEqual(new Set(['ask']));
  expect(
    readMessages([
      read('ask'),
      item('think', 'reasoning'),
      read('steer'),
      item('reply', 'assistant'),
    ]),
  ).toEqual(new Set(['ask', 'steer']));
  // Each message says for itself, whatever else the loaded page holds.
  expect(readMessages([taken('steer'), item('reply', 'assistant')])).toEqual(new Set());
  // A message an older daemon took goes by what follows it.
  expect(readMessages([read('ask'), item('older', 'user'), item('reply', 'assistant')])).toEqual(
    new Set(['ask', 'older']),
  );
  // After a rollback, a later message read by an older daemon's request carried the steer too.
  expect(
    readMessages([...steered, item('next', 'user'), item('answer', 'assistant'), taken('now')]),
  ).toEqual(new Set(['ask', 'steer', 'next']));
});

let container: HTMLElement;
let root: Root;
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  container = document.body.appendChild(document.createElement('div'));
  root = createRoot(container);
});
afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  vi.unstubAllGlobals();
});

test('received is one check and read is two', async () => {
  const strokes = async (receipt: 'received' | 'read') => {
    await act(async () => root.render(<DeliveryMark receipt={receipt} />));
    const mark = container.querySelector('.delivery-mark')!;
    return { label: mark.getAttribute('aria-label'), paths: mark.querySelectorAll('path').length };
  };
  expect(await strokes('received')).toEqual({ label: 'Received by the host', paths: 1 });
  expect(await strokes('read')).toEqual({ label: 'Read by the agent', paths: 2 });
});
