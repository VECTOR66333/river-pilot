// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { prepareBriefHtml } from '../src/briefHtml';
import {
  emptyDelivered,
  reduceDelivered,
  SETTLED_KEPT,
  type DeliveredEvent,
} from '../src/deliveredState';
import { documentCacheKey } from '../src/documentCache';
import { bareFileCandidate, fileReference, inlineFileReference } from '../src/fileReference';
import { classifyLink } from '../src/linkClassifier';
import { safeWebUrl } from '../src/openLink';
import type { PendingSend } from '../src/outbox';
import { canonicalPagePath, parsePageMessage } from '../src/pageBridge';
import { LinkProblem, parseRiverPilotLink } from '../src/riverPilotLinks';
import {
  applyEvent,
  applyIntent,
  receiveAnswer,
  receiveRow,
  refuse,
  showingHost,
  type Intent,
} from '../src/state';
import { csvTable, markdownTable, tsvTable } from '../src/tableExport';
import {
  applyShownEdit,
  briefMentionToken,
  composerText,
  mentionToken,
  snapSelection,
} from '../src/threadMentions';
import { threadReferences, valuesAt } from '../src/threadRefs';
import { createTranscriptCache, type TranscriptPage } from '../src/transcripts';
import type { Item, Snapshot, Thread } from '../src/types';

function mulberry32(seed: number) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function int(rng: () => number, min: number, max: number): number {
  return min + Math.floor(rng() * (max - min + 1));
}

function pick<T>(rng: () => number, items: readonly T[]): T {
  return items[Math.floor(rng() * items.length)];
}

const FUZZ_FRAGMENTS = [
  '',
  ' ',
  '\t',
  '\r\n',
  '\n',
  '\u0000',
  '\u001b',
  '\u007f',
  '\u0085',
  '=',
  '+',
  '-',
  '@',
  '\\',
  '/',
  '..',
  '.',
  '[',
  ']',
  '(',
  ')',
  '<',
  '>',
  '"',
  "'",
  '|',
  ',',
  ';',
  ':',
  '%',
  '%20',
  '%E0%A4%A',
  'C:\\repo\\sub',
  'c:/repo/sub',
  '\\\\server\\share\\dir',
  'box:/remote/path',
  'https://',
  'http://user:pass@evil.example/',
  'javascript:',
  'vbscript:',
  'data:text/html,',
  'mailto:',
  'tel:',
  'river-pilot://thread/',
  'toString',
  'constructor',
  '__proto__',
  'valueOf',
  '日本語/設定.json',
  '🚀\u202Ertl',
  '123.45',
  '-42%',
  '=SUM(A1)',
];

function fuzzString(rng: () => number, maxParts = 6): string {
  const parts = int(rng, 0, maxParts);
  let out = '';
  for (let i = 0; i < parts; i++) out += pick(rng, FUZZ_FRAGMENTS);
  return out;
}

describe('hardening deterministic fuzz & chaos suites', () => {
  describe('chaos: createTranscriptCache under out-of-order, duplicate, stale, and interleaved operations', () => {
    it.each([0x1a2b3c4d, 0xdeadbeef, 0x55aa33cc])(
      'preserves cache invariants across 300 randomized steps (seed 0x%s)',
      async (seed) => {
        const rng = mulberry32(seed);
        const threadIds = ['t0', 't1', 't2', 't3', 't4'];
        const pendingFetches: Array<{
          threadId: string;
          before?: number;
          resolve: (page: TranscriptPage) => void;
          reject: (error: Error) => void;
        }> = [];

        const fetchPage = (threadId: string, before?: number) =>
          new Promise<TranscriptPage>((resolve, reject) => {
            pendingFetches.push({ threadId, before, resolve, reject });
          });

        const budget = { threads: 3, bytes: 100_000 };
        const cache = createTranscriptCache(fetchPage, budget);
        const subs = new Map<string, () => void>();
        const seqCounter = new Map<string, number>(threadIds.map((id) => [id, 50]));

        const nextSeq = (tid: string) => {
          const val = (seqCounter.get(tid) ?? 50) + 1;
          seqCounter.set(tid, val);
          return val;
        };

        const makeItem = (
          tid: string,
          seq: number,
          state: Item['state'],
          kind: Item['kind'] = 'assistant',
          rev?: number,
        ): Item => ({
          id: `${tid}-item-${seq}`,
          seq,
          threadId: tid,
          kind,
          state,
          text: `t-${seq}-${state}`,
          ...(rev !== undefined ? { rev } : {}),
        });

        const assertInvariants = () => {
          for (const tid of threadIds) {
            const state = cache.get(tid);
            const seenIds = new Set<string>();
            let prevSeq = -Infinity;
            for (const entry of state.items) {
              expect(seenIds.has(entry.id)).toBe(false);
              seenIds.add(entry.id);
              if (entry.seq !== undefined) {
                expect(entry.seq).toBeGreaterThanOrEqual(prevSeq);
                prevSeq = entry.seq;
              }
            }
          }
        };

        for (let step = 0; step < 300; step++) {
          const tid = pick(rng, threadIds);
          const action = int(rng, 0, 11);

          if (action === 0) {
            if (!subs.has(tid))
              subs.set(
                tid,
                cache.subscribe(tid, () => {}),
              );
            void cache.ensure(tid).catch(() => {});
          } else if (action === 1) {
            const stop = subs.get(tid);
            if (stop) {
              stop();
              subs.delete(tid);
            }
          } else if (action === 2) {
            void cache.earlier(tid).catch(() => {});
          } else if (action === 3) {
            cache.reread([tid], rng() < 0.25);
          } else if (action === 4 && pendingFetches.length > 0) {
            const idx = int(rng, 0, pendingFetches.length - 1);
            const [req] = pendingFetches.splice(idx, 1);
            const prevState = cache.get(req.threadId);
            if (rng() < 0.15) {
              req.reject(new Error('chaos-net-error'));
            } else {
              const high =
                req.before !== undefined ? Math.max(1, req.before - 1) : nextSeq(req.threadId);
              const count = int(rng, 0, 4);
              const items: Item[] = [];
              for (let k = count - 1; k >= 0; k--) {
                const s = Math.max(1, high - k);
                if (!items.some((x) => x.seq === s)) {
                  items.push(
                    makeItem(req.threadId, s, pick(rng, ['running', 'complete', 'resolved'])),
                  );
                }
              }
              const pageBefore =
                items.length && items[0].seq! > 1 && rng() < 0.7 ? items[0].seq! : null;
              req.resolve({ threadId: req.threadId, items, before: pageBefore });
            }
            await Promise.resolve();
            await Promise.resolve();
            void prevState;
          } else if (action === 5) {
            const seq = int(rng, 1, (seqCounter.get(tid) ?? 50) + 2);
            const st = pick(rng, ['pending', 'running', 'complete', 'resolved'] as const);
            const kind = pick(rng, [
              'assistant',
              'tool',
              'question',
              'approval',
              'system',
            ] as const);
            cache.applyRows({
              threads: [],
              deletedThreads: [],
              items: [makeItem(tid, seq, st, kind, int(rng, 1, 10))],
              deletedItems:
                rng() < 0.2 ? [{ threadId: tid, id: `${tid}-item-${int(rng, 1, 60)}` }] : [],
              queued: [],
              events: [],
              touched: new Map(),
            });
          } else if (action === 6) {
            const beforeItems = new Map(cache.get(tid).items.map((x) => [x.id, x]));
            const seq = int(rng, 1, (seqCounter.get(tid) ?? 50) + 2);
            const st = pick(rng, ['pending', 'running', 'complete'] as const);
            cache.applyLive(tid, makeItem(tid, seq, st, 'assistant', int(rng, 1, 10)));
            const after = cache.get(tid).items.find((x) => x.id === `${tid}-item-${seq}`);
            const prev = beforeItems.get(`${tid}-item-${seq}`);
            if (
              prev &&
              (prev.state === 'complete' || prev.state === 'resolved') &&
              (st === 'pending' || st === 'running')
            ) {
              expect(after?.state).toBe(prev.state);
            }
          } else if (action === 7) {
            const seq = int(rng, 1, (seqCounter.get(tid) ?? 50) + 2);
            const st = pick(rng, ['pending', 'running', 'complete', 'resolved'] as const);
            const beforeItems = new Map(cache.get(tid).items.map((x) => [x.id, x]));
            cache.apply({
              kind: 'item',
              threadId: tid,
              item: makeItem(tid, seq, st, 'tool', int(rng, 1, 10)),
            });
            const prev = beforeItems.get(`${tid}-item-${seq}`);
            const after = cache.get(tid).items.find((x) => x.id === `${tid}-item-${seq}`);
            if (
              prev &&
              (prev.state === 'complete' || prev.state === 'resolved') &&
              (st === 'pending' || st === 'running')
            ) {
              expect(after?.state).toBe(prev.state);
            }
          } else if (action === 8) {
            cache.apply({
              kind: 'status',
              threadId: tid,
              status: pick(rng, ['idle', 'failed', 'disconnected', 'killed']),
            });
          } else if (action === 9) {
            cache.reconcileControls(
              [tid],
              rng() < 0.5 ? [makeItem(tid, int(rng, 1, 10), 'pending', 'question')] : [],
            );
          } else if (action === 10) {
            cache.applyRows({
              threads: [],
              deletedThreads: [tid],
              items: [],
              deletedItems: [],
              queued: [],
              events: [],
              touched: new Map(),
            });
          } else if (action === 11 && step % 50 === 0) {
            cache.reset();
          }

          assertInvariants();
        }

        while (pendingFetches.length) {
          pendingFetches.pop()!.reject(new Error('shutdown'));
        }
        for (const stop of subs.values()) stop();
        await Promise.resolve();
        await Promise.resolve();
        assertInvariants();
      },
    );
  });

  describe('chaos: deliveredState reducer and state.ts alert/intent invariants', () => {
    it('maintains bounded settled set, disjoint messages/settled, and threadsGone cleanup over 1,000 events', () => {
      const rng = mulberry32(0xc0ffee01);
      const threads = ['t0', 't1', 't2', 't3'];
      let state = emptyDelivered;
      let nextMsg = 0;

      const makeSend = (id: string, threadId: string): PendingSend => ({
        item: { id, threadId, kind: 'user', state: 'complete', text: id },
        state: 'delivered',
        delivery: 'queue',
      });

      for (let i = 0; i < 1000; i++) {
        const tid = pick(rng, threads);
        const id = rng() < 0.7 ? `m-${int(rng, 0, Math.max(5, nextMsg))}` : `m-${++nextMsg}`;
        const op = int(rng, 0, 8);
        let event: DeliveredEvent;
        if (op === 0) {
          event = { kind: 'delivered', id, send: makeSend(id, tid), at: i * 100 };
        } else if (op === 1) {
          event = {
            kind: 'listed',
            sends: [makeSend(id, tid)],
            sending: new Set(rng() < 0.5 ? [id] : []),
            unloaded: rng() < 0.3 ? new Set([tid]) : undefined,
          };
        } else if (op === 2) {
          event = {
            kind: 'listedIds',
            ids: [id],
            unloaded: rng() < 0.3 ? new Set([tid]) : undefined,
          };
        } else if (op === 3) {
          const burst =
            i % 100 === 0 ? Array.from({ length: 150 }, (_, k) => `burst-${i}-${k}`) : [id];
          event = { kind: 'received', ids: burst };
        } else if (op === 4) {
          event = { kind: 'canceled', ids: [id] };
        } else if (op === 5) {
          event = { kind: 'threadsGone', threads: [tid] };
        } else if (op === 6) {
          event = {
            kind: 'capability',
            threadId: tid,
            settling: pick(rng, ['signal', 'legacy', undefined]),
          };
        } else if (op === 7) {
          event = { kind: 'expired', id };
        } else {
          event = {
            kind: 'outcomes',
            threadId: tid,
            outcomes: { [id]: pick(rng, ['queued', 'accepted', 'canceled', 'gone']) },
            accepted: rng() < 0.5,
            at: i * 100,
            grace: 500,
          };
        }

        state = reduceDelivered(state, event);

        expect(state.settled.size).toBeLessThanOrEqual(SETTLED_KEPT);
        for (const msgId of state.messages.keys()) {
          expect(state.settled.has(msgId)).toBe(false);
        }
        if (event.kind === 'threadsGone') {
          for (const entry of state.messages.values()) {
            expect(event.threads).not.toContain(entry.send.item.threadId);
          }
          for (const gone of event.threads) {
            expect(state.modes.has(gone)).toBe(false);
          }
        }
      }
    });

    it('keeps state.ts alerts non-negative and showingHost chronologically ordered over 500 steps', () => {
      const rng = mulberry32(0xbeef1234);
      const makeThread = (id: string): Thread =>
        ({ id, title: id, cwd: '/repo', status: 'idle', placement: 'active', rev: 1 }) as Thread;

      let snap: Snapshot = {
        threads: [makeThread('t0'), makeThread('t1')],
        items: [],
        queued: [],
        alerts: {},
        activity: {},
      };
      const held = new Map(snap.threads.map((t) => [t.id, t]));
      const pending = new Map<string, Intent>();

      for (let i = 0; i < 500; i++) {
        const tid = pick(rng, ['t0', 't1']);
        const op = int(rng, 0, 4);
        if (op === 0) {
          const itemId = `sys-${int(rng, 0, 5)}`;
          const st = pick(rng, ['pending', 'resolved'] as const);
          snap = applyEvent(snap, {
            kind: 'item',
            threadId: tid,
            item: { id: itemId, threadId: tid, kind: 'system', state: st, text: 'alert' },
          });
        } else if (op === 1) {
          const action = { action: 'set_title' as const, id: tid, title: `title-${i}` };
          const intent: Intent = {
            id: `intent-${i}`,
            threadId: tid,
            action,
            at: int(rng, 1, 1000),
          };
          snap = applyIntent(snap, action);
          pending.set(intent.id, intent);
        } else if (op === 2 && pending.size > 0) {
          const id = pick(rng, [...pending.keys()]);
          const intent = pending.get(id)!;
          snap = refuse(snap, held, pending, intent);
        } else if (op === 3) {
          const nextRow = {
            ...held.get(tid)!,
            rev: (held.get(tid)!.rev ?? 0) + 1,
            title: `host-${i}`,
          };
          if (pending.size > 0 && rng() < 0.5) {
            const answered = pick(rng, [...pending.values()]);
            receiveAnswer(held, pending, answered, { id: answered.threadId, rev: nextRow.rev });
          }
          receiveRow(held, pending, nextRow);
          snap = showingHost(snap, held, pending, tid);
        } else {
          const shown = showingHost(snap, held, pending, tid);
          const expectedTitle = [...pending.values()]
            .filter((x) => x.threadId === tid && x.action.action === 'set_title')
            .sort((a, b) => a.at - b.at)
            .at(-1);
          if (expectedTitle && expectedTitle.action.action === 'set_title') {
            expect(shown.threads.find((t) => t.id === tid)?.title).toBe(expectedTitle.action.title);
          }
        }

        for (const count of Object.values(snap.alerts)) {
          expect(Number.isInteger(count)).toBe(true);
          expect(count).toBeGreaterThan(0);
        }
      }
    });
  });

  describe('fuzz: parsers, sanitizers, link classifiers, tables, mentions, paths, and page messages', () => {
    it('maintains safety invariants across 300 seeded adversarial inputs', () => {
      const rng = mulberry32(0x7777aaaa);

      for (let i = 0; i < 300; i++) {
        const s = fuzzString(rng, 8);
        const s2 = fuzzString(rng, 5);

        const classified = classifyLink(s);
        if (classified.kind === 'web' || classified.kind === 'contact') {
          for (let c = 0; c < s.length; c++) {
            const code = s.charCodeAt(c);
            expect(code > 0x1f && code !== 0x7f && !(code >= 0x80 && code <= 0x9f)).toBe(true);
          }
        }
        const safe = safeWebUrl(s);
        if (safe !== undefined) {
          const parsed = new URL(safe);
          expect(['http:', 'https:']).toContain(parsed.protocol);
          expect(parsed.username).toBe('');
          expect(parsed.password).toBe('');
          expect(parsed.hostname.length).toBeGreaterThan(0);
        }

        try {
          const link = parseRiverPilotLink(s);
          expect(link.threadId.trim().length).toBeGreaterThan(0);
          if (link.questionId !== undefined)
            expect(link.questionId.trim().length).toBeGreaterThan(0);
          if (link.needId !== undefined) expect(link.needId.trim().length).toBeGreaterThan(0);
        } catch (err) {
          expect(err).toBeInstanceOf(LinkProblem);
          expect((err as Error).message).not.toContain('\n');
        }

        expect(() => fileReference(s)).not.toThrow();
        expect(() => inlineFileReference(s)).not.toThrow();
        expect(() => bareFileCandidate(s)).not.toThrow();
        expect(() => canonicalPagePath(s)).not.toThrow();
        expect(() => documentCacheKey(rng() < 0.5 ? null : s2, s, s2)).not.toThrow();

        expect(
          Array.isArray(threadReferences(s, { action: { action: s2 }, method: s2, operation: s2 })),
        ).toBe(true);
        expect(Array.isArray(valuesAt({ [s]: s2 }, s2 || 'a', rng() < 0.5))).toBe(true);

        const mTok = mentionToken({ id: `t-${i}`, title: s });
        const bTok = briefMentionToken({ id: `b-${i}`, title: s });
        const mView = composerText(`prefix ${mTok} ${bTok} suffix`);
        expect(mView.mentions.length).toBe(2);
        expect(mView.mentions[0].id).toBe(`t-${i}`);
        expect(mView.mentions[1].id).toBe(`b-${i}`);
        let prevEnd = 0;
        for (const m of mView.mentions) {
          expect(m.shownStart).toBeGreaterThanOrEqual(prevEnd);
          expect(m.shownEnd).toBeGreaterThan(m.shownStart);
          expect(m.shownEnd).toBeLessThanOrEqual(mView.shown.length);
          prevEnd = m.shownEnd;
        }
        const edit = applyShownEdit(
          `prefix ${mTok} suffix`,
          mView.shown.slice(0, int(rng, 0, mView.shown.length)),
          int(rng, 0, mView.shown.length),
        );
        expect(edit.shownCaret).toBeGreaterThanOrEqual(0);
        expect(edit.shownCaret).toBeLessThanOrEqual(edit.shown.length);
        const [snapStart, snapEnd] = snapSelection(
          mView,
          int(rng, 0, mView.shown.length),
          int(rng, 0, mView.shown.length),
          [0, 0],
        );
        expect(snapStart).toBeLessThanOrEqual(snapEnd);

        const rows = [
          ['H1', 'H2'],
          [s, s2],
        ];
        const md = markdownTable(rows);
        expect(md.split('\n')).toHaveLength(3);
        const tsv = tsvTable(rows);
        expect(tsv.split('\n')).toHaveLength(2);
        for (const line of tsv.split('\n')) {
          for (const cell of line.split('\t')) {
            if (!cell.startsWith('"') && !/^[-+]?\d[\d,]*(?:\.\d+)?%?$/.test(cell)) {
              expect(/^\s*[=+\-@]/.test(cell)).toBe(false);
            }
          }
        }
        expect(() => csvTable(rows)).not.toThrow();

        expect(() =>
          parsePageMessage(
            pick(rng, [
              null,
              undefined,
              s,
              42,
              [],
              { type: s, text: s2 },
              { type: 'river-pilot.reply', text: s, data: { nested: { [s2]: s } } },
              Object.create({ type: 'river-pilot.open', url: 'https://example.com' }),
            ]),
          ),
        ).not.toThrow();
      }
    });

    it('prepareBriefHtml strips dangerous schemes and remote SVG URLs across 60 adversarial HTML payloads', () => {
      const rng = mulberry32(0x1337c0de);
      const schemes = [
        'javascript:alert(1)',
        '  java\tscript:alert(1)',
        'vbscript:msgbox(1)',
        'data:text/html,<script>alert(1)</script>',
        'ht\ttp://evil.invalid/a.svg#x',
        '\nhttps://evil.invalid/b.png',
        '  //evil.invalid/c.svg',
      ];
      for (let i = 0; i < 60; i++) {
        const url = pick(rng, schemes);
        const payload = `<a href="${url}">x</a><script src="https://evil.invalid/s.js"></script><svg><use href="${url}"></use><image xlink:href="${url}"></image></svg><iframe srcdoc="<script>1</script>"></iframe>`;
        const clean = prepareBriefHtml(payload, i % 2 === 0 ? 'light' : 'dark');
        expect(clean).not.toMatch(/<script[^>]*evil\.invalid/i);
        expect(clean).not.toMatch(/<use[^>]*evil\.invalid/i);
        expect(clean).not.toMatch(/<image[^>]*evil\.invalid/i);
        expect(clean).not.toMatch(/javascript:/i);
        expect(clean).not.toMatch(/vbscript:/i);
        expect(clean).not.toMatch(/data:text\/html/i);
        expect(clean).not.toMatch(/<iframe/i);
      }
    });
  });
});
