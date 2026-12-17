import { describe, expect, it } from 'vitest';
import { fromTurns, type TurnEntry } from '../src/transcriptView';
import type { Item } from '../src/types';
import { userMessageText } from '../src/userMessage';

const prompt = { kind: 'user', id: 'p', seq: 1, text: 'Ask', state: 'complete' } as const;
const work: TurnEntry = {
  kind: 'work',
  id: 't1',
  seq: 2,
  through: 4,
  events: 3,
  startAt: '2026-11-16T10:00:00Z',
  endAt: '2026-11-16T10:02:00Z',
  unfinished: 0,
  lastTool: 'bash',
};
const reply = { kind: 'assistant', id: 'r', seq: 5, text: 'Cut', state: 'complete' } as const;
const streaming = { kind: 'assistant', id: 's', seq: 6, text: '', state: 'running' } as const;

describe('fromTurns', () => {
  it('shows each entry, a run of work as a closed span, and nothing still open', () => {
    const allow = { kind: 'approval', id: 'x', seq: 7, text: 'cut', state: 'pending' } as const;
    const rows = fromTurns('a', [prompt, work, reply, streaming, allow], []);
    expect(rows.map((row) => row.id)).toEqual(['p', 'collapsed-t1', 'r']);
    expect(rows[0]).toMatchObject({ threadId: 'a', text: 'Ask' });
    expect(rows[1]).toMatchObject({
      kind: 'collapsed',
      itemId: 't1',
      entries: [],
      events: 3,
      active: false,
      lastTool: 'bash',
    });
  });

  it('names the newest work by its last tool, since a row cannot say which held call that is', () => {
    const running: Item = {
      kind: 'tool',
      id: 'older',
      threadId: 'a',
      seq: 2,
      text: '',
      state: 'running',
      tool: { name: 'bash', arguments: { command: 'sleep 60' } },
    };
    const rows = fromTurns('a', [prompt, { ...work, unfinished: 1 }], [running], true);
    expect(rows[1]).toMatchObject({ kind: 'collapsed', lastTool: 'bash' });
    expect(rows[1]).not.toHaveProperty('lastCall');
  });

  it('joins hidden rows to the work they time without crossing a reply', () => {
    const hidden = (seq: number): TurnEntry => ({
      kind: 'work',
      id: `hidden-${seq}`,
      seq,
      through: seq + 63,
      events: 0,
      unfinished: 0,
      startAt: work.startAt,
      endAt: work.endAt,
    });
    const call = { ...work, events: 1, seq: 65, through: 128, startAt: null, endAt: null };
    const tail = { ...hidden(129), unfinished: 1, endAt: '2026-11-16T10:06:00Z' };
    const rows = fromTurns('a', [hidden(1), call, tail, { ...reply, seq: 193 }, hidden(194)], []);
    expect(rows).toMatchObject([
      {
        itemId: 'hidden-1',
        seqs: { seq: 1, through: 192 },
        events: 1,
        active: true,
        lastTool: 'bash',
        startAt: work.startAt,
        endAt: tail.endAt,
      },
      { id: reply.id },
      { events: 0, active: false },
    ]);
    const open: Item = { ...streaming, threadId: 'a', kind: 'reasoning', seq: 129 };
    expect(fromTurns('a', [hidden(1), hidden(65)], [open])).toMatchObject([
      { events: 0, active: true, seqs: { seq: 1, through: 129 } },
    ]);
  });

  it("takes the window's copy of an entry and adds held controls newer than the rows", () => {
    const whole: Item = { ...reply, threadId: 'a', text: 'Cut, then whole' };
    const asked: Item = {
      kind: 'question',
      id: 'q',
      seq: 9,
      threadId: 'a',
      text: '?',
      state: 'pending',
    };
    const tool: Item = {
      kind: 'tool',
      id: 't9',
      seq: 10,
      threadId: 'a',
      text: '',
      state: 'running',
    };
    const old: Item = {
      kind: 'system',
      id: 'o',
      seq: 0,
      threadId: 'a',
      text: '',
      state: 'complete',
    };
    const rows = fromTurns('a', [prompt, work, reply], [whole, asked, tool, old]);
    expect(rows.map((row) => row.id)).toEqual(['p', 'collapsed-t1', 'r', 'q']);
    expect(rows[2]).toBe(whole);
  });

  it('shows a prompt from a row as the daemon serializes it, without the copy in its message', () => {
    const row = JSON.parse(
      '{"entries":[{"kind":"user","id":"p","seq":1,"state":"complete","at":"2026-11-16T10:00:00Z","text":"Ask about turns","message":{"type":"text"}},' +
        '{"kind":"work","id":"t1","seq":2,"through":3,"events":2,"startAt":null,"endAt":null,"unfinished":1,"lastTool":"bash"},' +
        '{"kind":"assistant","id":"r","seq":4,"state":"complete","text":"A reply cut at a KiB","textBytes":4096}]}',
    ) as { entries: TurnEntry[] };
    const rows = fromTurns('a', row.entries, []);
    expect(userMessageText(rows[0] as Item)).toBe('Ask about turns');
    expect(rows[1]).toMatchObject({ kind: 'collapsed', active: true });
    expect(rows[2]).toMatchObject({ text: 'A reply cut at a KiB', textBytes: 4096 });
  });
});
