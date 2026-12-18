// @vitest-environment jsdom
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { openUrl } from '@tauri-apps/plugin-opener';
import { startFixtureServer } from '../scripts/fixture-server.mjs';
import { prepareBriefHtml } from '../src/briefHtml';
import { discardsOnLeave } from '../src/closeThread';
import { legacyFailedSends, setComposeHosts } from '../src/composerDrafts';
import { documentCacheKey } from '../src/documentCache';
import { orphanEditorDrafts } from '../src/editorDrafts';
import { hasFileDraft, recoverFileDraft } from '../src/fileDrafts';
import { answerFind, findSession, textMatcher, type FindRequest } from '../src/findInChat';
import { setHostsForTest } from '../src/hosts';
import { matches, parseChord } from '../src/keys';
import { classifyLink } from '../src/linkClassifier';
import {
  clearLeakedGlobalViews,
  createNavigation,
  GLOBAL_VIEWS_CLEARED_KEY,
} from '../src/navigation';
import { openExternalUrl, openLink } from '../src/openLink';
import {
  answerSnapshot,
  beginFlagChange,
  confirmFlagChange,
  failFlagChange,
  FlagChangeFailed,
  loadOutbox,
  oneSendAtATime,
  submissionSettled,
  submitAnswer,
} from '../src/outbox';
import { rememberSavedPlan, resetPlanStoreForTest } from '../src/planStore';
import { LinkProblem, parseRiverPilotLink } from '../src/riverPilotLinks';
import { applyEvent, loadDeferred, showingHost, type Intent } from '../src/state';
import { parseJson, readJsonArray, readJsonObject } from '../src/storageJson';
import { csvTable, markdownTable, tsvTable } from '../src/tableExport';
import { composerText, mentionToken } from '../src/threadMentions';
import { threadReferences, valuesAt } from '../src/threadRefs';
import {
  applyTranscriptEvent,
  createTranscriptCache,
  type TranscriptPage,
} from '../src/transcripts';
import type { Item, Snapshot, Thread } from '../src/types';
import { cornerInset, watchWindow } from '../src/windowWatch';
import { savedWorkspace } from '../src/workspace';
import { createWorkspacePaneStore } from '../src/workspacePane';

vi.mock('@tauri-apps/plugin-opener', () => ({
  openUrl: vi.fn().mockResolvedValue(undefined),
}));

vi.mock('@tauri-apps/api/core', () => ({
  invoke: vi.fn().mockResolvedValue(undefined),
}));

vi.mock('@tauri-apps/api/event', () => ({
  listen: vi.fn(() => Promise.resolve(() => {})),
}));

function makeItem(seq: number, patch: Partial<Item> = {}): Item {
  return {
    id: `item-${seq}`,
    seq,
    threadId: 't1',
    kind: 'assistant',
    state: 'complete',
    text: `Message ${seq}`,
    ...patch,
  };
}

function makeThread(id: string, patch: Partial<Thread> = {}): Thread {
  return {
    id,
    title: id,
    cwd: '/repo',
    status: 'idle',
    placement: 'active',
    ...patch,
  } as Thread;
}

describe('hardening unit regressions', () => {
  beforeEach(() => {
    localStorage.clear();
    vi.clearAllMocks();
  });

  describe('documentCacheKey Windows paths', () => {
    it('does not treat Windows drive prefixes as SSH remotes and canonicalizes mixed spellings', () => {
      const absBackslash = documentCacheKey(null, 'C:\\repo', 'C:\\repo\\src\\a.ts');
      const absSlash = documentCacheKey(null, 'c:/repo', 'c:/repo/src/a.ts');
      const rel = documentCacheKey(null, 'C:\\repo', 'src/a.ts');
      const relDotDot = documentCacheKey(null, 'C:\\repo\\sub', '../src/a.ts');
      expect(absBackslash).toBe(absSlash);
      expect(rel).toBe(absBackslash);
      expect(relDotDot).not.toBe(absBackslash);
      expect(absBackslash).not.toContain('C:C:');

      expect(documentCacheKey(null, '\\\\server\\share\\repo', 'a.ts')).toBe(
        documentCacheKey(null, '\\\\server\\share\\repo', '\\\\server\\share\\repo\\a.ts'),
      );

      expect(documentCacheKey(null, 'box:/repo', '/repo/a.ts')).not.toBe(
        documentCacheKey(null, '/repo', '/repo/a.ts'),
      );
    });
  });

  describe('transcripts cache & item merge regressions', () => {
    it('preserves the older before cursor on a reread that reaches the last read, and resets it past one', async () => {
      const fetch = vi
        .fn<(threadId: string, before?: number) => Promise<TranscriptPage>>()
        .mockResolvedValueOnce({ threadId: 't1', items: [makeItem(11), makeItem(12)], before: 11 })
        .mockResolvedValueOnce({ threadId: 't1', items: [makeItem(6), makeItem(7)], before: 6 })
        .mockResolvedValueOnce({ threadId: 't1', items: [makeItem(12), makeItem(13)], before: 12 })
        .mockResolvedValueOnce({ threadId: 't1', items: [makeItem(1), makeItem(2)], before: null })
        .mockResolvedValueOnce({ threadId: 't1', items: [makeItem(13), makeItem(14)], before: 13 })
        .mockResolvedValueOnce({ threadId: 't1', items: [makeItem(14), makeItem(15)], before: 14 })
        .mockResolvedValueOnce({ threadId: 't1', items: [makeItem(20), makeItem(21)], before: 20 });

      const cache = createTranscriptCache(fetch);
      const stop = cache.subscribe('t1', vi.fn());
      await cache.ensure('t1');
      await cache.earlier('t1');
      expect(cache.get('t1').before).toBe(6);

      cache.reread(['t1']);
      await cache.ensure('t1');
      expect(fetch).toHaveBeenCalledTimes(3);
      expect(cache.get('t1').items.map((i) => i.seq)).toEqual([6, 7, 11, 12, 13]);
      expect(cache.get('t1').before).toBe(6);

      await cache.earlier('t1');
      expect(fetch).toHaveBeenLastCalledWith('t1', 6);
      expect(cache.get('t1').before).toBeNull();

      cache.reread(['t1']);
      await cache.ensure('t1');
      expect(fetch).toHaveBeenCalledTimes(5);
      expect(cache.get('t1').items.at(-1)?.seq).toBe(14);
      expect(cache.get('t1').before).toBeNull();

      // A rebuild whose page reaches back to the last read continues the range.
      cache.reread(['t1'], true);
      await cache.ensure('t1');
      expect(fetch).toHaveBeenCalledTimes(6);
      expect(cache.get('t1').before).toBeNull();
      expect(cache.get('t1').items.map((i) => i.seq)).toEqual([1, 2, 6, 7, 11, 12, 13, 14, 15]);

      // One whose page starts past it may skip a hole, so it resets the cursor.
      cache.reread(['t1'], true);
      await cache.ensure('t1');
      expect(fetch).toHaveBeenCalledTimes(7);
      expect(cache.get('t1').before).toBe(20);
      expect(cache.get('t1').items.map((i) => i.seq)).toEqual([20, 21]);
      stop();
    });

    it.each([false, true])(
      'keeps a missing page reachable after rereading an initially empty transcript: %s',
      async (initiallyEmpty) => {
        const fetch = vi
          .fn<(threadId: string, before?: number) => Promise<TranscriptPage>>()
          .mockResolvedValueOnce({
            threadId: 't1',
            items: initiallyEmpty ? [] : [makeItem(1), makeItem(2)],
            before: null,
          })
          .mockResolvedValueOnce({ threadId: 't1', items: [makeItem(4), makeItem(5)], before: 4 })
          .mockResolvedValueOnce({
            threadId: 't1',
            items: [makeItem(1), makeItem(2), makeItem(3)],
            before: null,
          });
        const cache = createTranscriptCache(fetch);
        const stop = cache.subscribe('t1', vi.fn());
        await cache.ensure('t1');
        await cache.ensure('t1', [makeItem(5)]);
        cache.reread(['t1']);
        await cache.ensure('t1');
        expect(cache.get('t1').before).toBe(4);
        await cache.earlier('t1');
        expect(fetch).toHaveBeenLastCalledWith('t1', 4);
        expect(cache.get('t1').items.map((item) => item.seq)).toEqual([1, 2, 3, 4, 5]);
        expect(cache.get('t1').before).toBeNull();
        stop();
      },
    );

    it('never regresses complete or running items back to pending and keeps array identity on no-ops', () => {
      const items = [
        makeItem(1, { kind: 'tool', state: 'complete', text: 'done' }),
        makeItem(2, { kind: 'tool', state: 'running', text: 'working' }),
      ];
      const stalePending1 = applyTranscriptEvent(items, {
        kind: 'item',
        threadId: 't1',
        item: makeItem(1, { kind: 'tool', state: 'pending', text: 'old' }),
      });
      expect(stalePending1).toBe(items);

      const stalePending2 = applyTranscriptEvent(items, {
        kind: 'item',
        threadId: 't1',
        item: makeItem(2, { kind: 'tool', state: 'pending', text: 'old' }),
      });
      expect(stalePending2).toBe(items);

      expect(
        applyTranscriptEvent(items, { kind: 'retry', threadId: 't1', discarded: ['nonexistent'] }),
      ).toBe(items);
      expect(
        applyTranscriptEvent(items, {
          kind: 'thread',
          threadId: 't1',
          items: [makeItem(999)],
        }),
      ).toBe(items);
      const settledOnly = [makeItem(1, { state: 'complete' })];
      expect(
        applyTranscriptEvent(settledOnly, { kind: 'status', threadId: 't1', status: 'idle' }),
      ).toBe(settledOnly);
    });

    it('clears deleted item tombstones on thread deletion and cache reset', async () => {
      const cache = createTranscriptCache(async (threadId) => ({
        threadId,
        items: [makeItem(1, { threadId })],
        before: null,
      }));
      const stop = cache.subscribe('t1', vi.fn());
      await cache.ensure('t1');
      cache.applyRows({
        threads: [],
        deletedThreads: [],
        items: [],
        deletedItems: [{ threadId: 't1', id: 'item-2' }],
        queued: [],
        events: [],
        touched: new Map(),
      });
      cache.applyLive('t1', makeItem(2, { state: 'running' }));
      expect(cache.get('t1').items.map((i) => i.id)).toEqual(['item-1']);

      cache.reset();
      await vi.waitFor(() => expect(cache.get('t1').loaded).toBe(true));
      cache.applyLive('t1', makeItem(2, { state: 'running' }));
      expect(cache.get('t1').items.map((i) => i.id)).toEqual(['item-1', 'item-2']);
      stop();
    });
  });

  describe('outbox concurrent submitAnswer and flagGate serialization', () => {
    beforeEach(() => {
      loadOutbox([], []);
      setComposeHosts(['local']);
    });

    it('keeps newer submitAnswer saving state intact when an older concurrent submitAnswer finishes', async () => {
      const { invoke } = await import('@tauri-apps/api/core');
      const { loadCompose } = await import('../src/compose');
      let resolveFirst: (() => void) | undefined;
      let resolveSecond: (() => void) | undefined;
      vi.mocked(invoke).mockImplementation((cmd: string) => {
        if (cmd === 'launch_committed') return Promise.resolve(true);
        if (cmd === 'compose_load')
          return Promise.resolve({ drafts: [], pending: [], answers: [] });
        if (cmd === 'compose_answer') {
          if (!resolveFirst) {
            return new Promise<void>((r) => {
              resolveFirst = r;
            });
          }
          return new Promise<void>((r) => {
            resolveSecond = r;
          });
        }
        return Promise.resolve({ pending: [], answers: [] });
      });
      await loadCompose();

      const p1 = submitAnswer('t1', 'q1', { a: { selected: ['first'], text: '' } });
      const p2 = submitAnswer('t1', 'q1', { a: { selected: ['second'], text: '' } });
      expect(answerSnapshot('t1', 'q1')).toEqual({
        state: 'saving',
        answers: { a: { selected: ['second'], text: '' } },
      });

      await vi.waitFor(() => expect(resolveSecond).toBeTypeOf('function'));
      loadOutbox(
        [],
        [
          {
            id: 'older-refused-id',
            threadId: 't1',
            question: 'q1',
            answers: { a: { selected: ['old'], text: '' } },
            createdAt: '2026-12-01T00:00:00Z',
            failed: 'stale',
            host: 'local',
          },
        ],
      );
      expect(answerSnapshot('t1', 'q1')).toEqual({
        state: 'saving',
        answers: { a: { selected: ['second'], text: '' } },
      });

      resolveFirst!();
      await p1;

      expect(answerSnapshot('t1', 'q1')).toEqual({
        state: 'saving',
        answers: { a: { selected: ['second'], text: '' } },
      });

      resolveSecond!();
      await p2;
      loadOutbox([], []);
      expect(answerSnapshot('t1', 'q1')).toBeUndefined();
    });

    it.each([false, true])(
      'refuses a queued send when a flag captured at press time is %s',
      async (atPress) => {
        const threadId = `t-queued-flag-${atPress}`;
        let releaseFirst!: () => void;
        const first = oneSendAtATime(
          threadId,
          () =>
            new Promise<void>((resolve) => {
              releaseFirst = resolve;
            }),
        );
        if (atPress) beginFlagChange(threadId, 'private');
        const send = vi.fn(async () => {});
        const second = oneSendAtATime(threadId, send);
        const refused = expect(second).rejects.toBeInstanceOf(FlagChangeFailed);
        if (atPress) failFlagChange(threadId, 'private', true, new Error('refused'));
        else beginFlagChange(threadId, 'private');
        releaseFirst();
        await first;
        await Promise.resolve();
        await Promise.resolve();
        if (!atPress) failFlagChange(threadId, 'private', true, new Error('refused'));
        await refused;
        expect(send).not.toHaveBeenCalled();
        await submissionSettled(threadId);
      },
    );

    it('keeps submitting locked across a queued follow-up flagGate wait', async () => {
      const order: string[] = [];
      let releaseFirst!: () => void;
      let releaseSecond!: () => void;

      const s1 = oneSendAtATime(
        't-gate',
        () =>
          new Promise<void>((resolve) => {
            order.push('start-1');
            releaseFirst = () => {
              order.push('end-1');
              resolve();
            };
          }),
      );

      beginFlagChange('t-gate', 'flag-1');
      const s2 = oneSendAtATime(
        't-gate',
        () =>
          new Promise<void>((resolve) => {
            order.push('start-2');
            releaseSecond = () => {
              order.push('end-2');
              resolve();
            };
          }),
      );

      releaseFirst();
      await s1;
      await Promise.resolve();
      await Promise.resolve();

      let settledEarly = false;
      const settled = submissionSettled('t-gate').then(() => {
        settledEarly = true;
      });
      const s3 = oneSendAtATime('t-gate', async () => {
        order.push('start-3');
      });
      await Promise.resolve();
      await Promise.resolve();
      expect(settledEarly).toBe(false);
      expect(order).toEqual(['start-1', 'end-1']);

      confirmFlagChange('t-gate', 'flag-1');
      await vi.waitFor(() => expect(releaseSecond).toBeTypeOf('function'));
      expect(order).toEqual(['start-1', 'end-1', 'start-2']);

      releaseSecond();
      await Promise.all([s2, s3, settled]);
      expect(settledEarly).toBe(true);
      expect(order).toEqual(['start-1', 'end-1', 'start-2', 'end-2', 'start-3']);
    });
  });

  describe('state.ts alert floor, showingHost order, and loadDeferred validation', () => {
    it('never stores negative alert counts when resolving an already-absent alert', () => {
      const base: Snapshot = {
        threads: [makeThread('t1')],
        items: [makeItem(1, { kind: 'system', state: 'pending' })],
        queued: [],
        alerts: {},
        activity: {},
      };
      const next = applyEvent(base, {
        kind: 'item',
        threadId: 't1',
        item: makeItem(1, { kind: 'system', state: 'resolved' }),
      });
      expect(next.alerts).toEqual({});
      expect(next.alerts.t1).toBeUndefined();
    });

    it('replays pending intents in chronological `at` order in showingHost', () => {
      const hostRow = makeThread('t1', { title: 'Host' });
      const state: Snapshot = {
        threads: [hostRow],
        items: [],
        queued: [],
        alerts: {},
        activity: {},
      };
      const held = new Map([['t1', hostRow]]);
      const pending = new Map<string, Intent>([
        [
          'later',
          {
            id: 'later',
            threadId: 't1',
            action: { action: 'set_title', id: 't1', title: 'Second' },
            at: 200,
          },
        ],
        [
          'earlier',
          {
            id: 'earlier',
            threadId: 't1',
            action: { action: 'set_title', id: 't1', title: 'First' },
            at: 100,
          },
        ],
      ]);
      const result = showingHost(state, held, pending, 't1');
      expect(result.threads[0].title).toBe('Second');
    });

    it('rejects corrupt or non-array JSON in loadDeferred', () => {
      for (const bad of [
        '{broken',
        'null',
        '{"a":1}',
        '42',
        '["not-an-intent", null, {"id":"x"}]',
      ]) {
        localStorage.setItem('river-pilot-pending-intents:local', bad);
        expect(loadDeferred(localStorage, undefined)).toEqual([]);
      }
    });
  });

  describe('threadRefs prototype-safety', () => {
    it('ignores inherited Object.prototype keys in threadReferences and valuesAt', () => {
      expect(threadReferences('toString', {})).toEqual([]);
      expect(threadReferences('constructor', {})).toEqual([]);
      expect(threadReferences('__proto__', {})).toEqual([]);
      expect(threadReferences('act', { action: { action: 'toString' } })).toEqual([]);
      expect(threadReferences('backend', { method: 'valueOf', params: {} })).toEqual([]);
      expect(valuesAt({}, 'toString', true)).toEqual([]);
      expect(valuesAt({ action: {} }, 'action.constructor', true)).toEqual([]);
    });
  });

  describe('URL, link, mention, table, and HTML security regressions', () => {
    it('rejects empty contact URLs and control characters in web/contact links', async () => {
      for (const bad of [
        'mailto:',
        'mailto:   ',
        'tel:',
        'tel:   ',
        'mailto:ada@example.com\r\nBcc:evil@example.com',
        'tel:+1415\u00005550199',
        'https://example.com/\u0000path',
        'https://example.com/\r\nfoo',
        'http://example.com/\u001b[31m',
      ]) {
        expect(classifyLink(bad)).toEqual({ kind: 'unsupported', href: bad });
        await expect(openExternalUrl(bad)).rejects.toThrow('Unsupported external URL');
        await expect(openLink(bad, {})).rejects.toThrow('Unsupported or malformed link');
      }
      expect(openUrl).not.toHaveBeenCalled();
    });

    it('rejects whitespace-only percent-encoded thread IDs in parseRiverPilotLink', () => {
      for (const raw of ['river-pilot://thread/%20%20', 'river-pilot://thread/%09']) {
        let caught: unknown;
        try {
          parseRiverPilotLink(raw);
        } catch (error) {
          caught = error;
        }
        expect(caught).toBeInstanceOf(LinkProblem);
        expect((caught as Error).message).toBe(
          'Not a thread link: expected river-pilot://thread/<id>.',
        );
        expect((caught as Error).message.length).toBeLessThanOrEqual(60);
      }
    });

    it('blocks formula injection with leading spaces, newlines, and TSV tabs and keeps Markdown rows single-line', () => {
      expect(tsvTable([['\t=1+1', ' =CMD()', '\n+SUM(1,2)']])).toBe(
        "'\x20=1+1\t' =CMD()\t' +SUM(1,2)",
      );
      expect(csvTable([[' =1+1', '\n=CMD()']])).toBe(`' =1+1,"'\n=CMD()"\r\n`);
      const md = markdownTable([['Col'], ['line1\nline2\r\nline3']]);
      expect(md.split('\n')).toHaveLength(3);
      expect(md).toContain('line1 line2 line3');
    });

    it('sanitizes newlines and backslashes in mentionToken so chips always parse back', () => {
      const token = mentionToken({ id: 't-1', title: 'Line1\nLine2\\end\\' });
      expect(token).not.toContain('\n');
      expect(token).not.toContain('\\');
      const parsed = composerText(`Check ${token} now`);
      expect(parsed.mentions).toHaveLength(1);
      expect(parsed.mentions[0].id).toBe('t-1');
    });

    it('blocks control-char obfuscated remote URLs on SVG <use> and <image> in prepareBriefHtml', () => {
      const html =
        '<svg><use href="ht&#x09;tp://evil.example/sprite.svg#a"></use><image href="  &#x0a;//evil.example/p.png"></image></svg>';
      const out = prepareBriefHtml(html, 'light');
      expect(out).not.toContain('evil.example');
    });
  });

  describe('keys, windowWatch, findInChat, and fixture-server regressions', () => {
    it('does not pull Object.prototype methods into key matches', () => {
      const event = new KeyboardEvent('keydown', { key: 'constructor', shiftKey: true });
      expect(matches(parseChord('shift+a'), event)).toBeNull();
    });

    it('handles non-finite cornerInset values and idempotent watchWindow disposal', async () => {
      expect(cornerInset(Number.NaN)).toBe(0);
      expect(cornerInset(Number.POSITIVE_INFINITY)).toBe(0);
      expect(cornerInset(Number.NEGATIVE_INFINITY)).toBe(0);

      const unlisten = vi.fn();
      const dispose = watchWindow(
        [async () => unlisten],
        async () => 'ok',
        () => {},
        () => {},
      );
      await Promise.resolve();
      dispose();
      dispose();
      expect(unlisten).toHaveBeenCalledTimes(1);
    });

    it('wraps findSession.step on large negative deltas and cancels active worker search on clear()', async () => {
      const terminated = vi.fn();
      let mode: 'hang' | 'throw' | 'reply' = 'hang';
      class FakeWorker {
        onmessage: ((ev: MessageEvent) => void) | null = null;
        onerror: ((ev: ErrorEvent) => void) | null = null;
        onmessageerror: (() => void) | null = null;
        private held = new Map<number, string>();
        postMessage = (req: FindRequest) => {
          if (mode === 'throw') throw new Error('clone failed');
          if (mode === 'reply') {
            const { found, held } = answerFind(req, this.held);
            this.held = held;
            queueMicrotask(() => {
              this.onmessage?.({ data: { id: req.id, found } } as MessageEvent);
            });
          }
        };
        terminate = terminated;
      }
      vi.stubGlobal('Worker', FakeWorker);
      const origCheckVisibility = Element.prototype.checkVisibility;
      const origGetBoundingClientRect = Range.prototype.getBoundingClientRect;
      Element.prototype.checkVisibility = () => true;
      Range.prototype.getBoundingClientRect = () => new DOMRect();
      try {
        const emptyIndex = { text: 'foo', nodes: [], starts: [], lengths: [], data: [], maps: [] };
        const matcher = textMatcher();
        const pending = matcher.find(/foo/g, [{ key: 1, index: emptyIndex }]);
        matcher.cancel();
        expect(await pending).toBeNull();
        expect(terminated).toHaveBeenCalledTimes(1);

        mode = 'throw';
        await expect(matcher.find(/foo/g, [{ key: 1, index: emptyIndex }])).rejects.toThrow(
          'clone failed',
        );

        mode = 'reply';
        const session = findSession();
        const root = document.createElement('div');
        const row = document.createElement('p');
        row.textContent = 'foo bar foo baz foo';
        root.appendChild(row);
        document.body.appendChild(root);
        const view = { viewport: root, cover: () => 0 };
        const status = await session.search(root, /foo/g, view);
        expect(status).toEqual({ count: 3, current: 2, more: false });
        expect(session.step(-10, view)).toBe(1);
        expect(session.step(-1, view)).toBe(0);
        expect(session.step(-100, view)).toBe(2);

        mode = 'hang';
        const hangPromise = session.search(root, /bar/g, view);
        await Promise.resolve();
        session.clear();
        expect(await hangPromise).toBeNull();
        session.dispose();
        root.remove();
      } finally {
        Element.prototype.checkVisibility = origCheckVisibility;
        Range.prototype.getBoundingClientRect = origGetBoundingClientRect;
        vi.unstubAllGlobals();
      }
    });

    it('rejects promptly instead of hanging when startFixtureServer fails with ENOENT', async () => {
      await expect(
        startFixtureServer('/definitely/does/not/exist/river-pilot-test-bin', [], { timeout: 500 }),
      ).rejects.toThrow(/Starting fixture server/);
    });
  });

  describe('corrupt localStorage resilience across stores', () => {
    it('storageJson helpers reject corrupt JSON and mismatched shapes', () => {
      expect(parseJson('{bad')).toBeUndefined();
      localStorage.setItem('k-obj', '[1,2]');
      localStorage.setItem('k-arr', '{"a":1}');
      expect(readJsonObject(localStorage, 'k-obj')).toBeUndefined();
      expect(readJsonArray(localStorage, 'k-arr')).toEqual([]);
    });

    it('planStore recovers from corrupt localStorage and reloads when daemon self.id changes', () => {
      resetPlanStoreForTest();
      setHostsForTest({ self: { id: 'daemon-a', name: 'A' } });
      localStorage.setItem('river-pilot-plans:daemon-a', '{corrupt');
      const planA = {
        id: 'p1',
        threadId: 't1',
        kind: 'plan' as const,
        title: 'Plan A',
        text: 'body',
        revision: 1,
        at: '2026-12-01T00:00:00Z',
        summary: 'summary',
      };
      expect(() => rememberSavedPlan(planA)).not.toThrow();
      expect(JSON.parse(localStorage.getItem('river-pilot-plans:daemon-a')!)).toHaveProperty('p1');

      setHostsForTest({ self: { id: 'daemon-b', name: 'B' } });
      localStorage.setItem(
        'river-pilot-plans:daemon-b',
        JSON.stringify({ p2: { ...planA, id: 'p2' } }),
      );
      rememberSavedPlan({ ...planA, id: 'p3' });
      const storedB = JSON.parse(localStorage.getItem('river-pilot-plans:daemon-b')!) as Record<
        string,
        unknown
      >;
      expect(Object.keys(storedB).sort()).toEqual(['p2', 'p3']);
    });

    it('survives corrupt localStorage in composerDrafts, editorDrafts, closeThread, fileDrafts, workspace, workspacePane, and navigation', () => {
      setComposeHosts(['local']);
      localStorage.setItem('river-pilot-compose-migrated-failed-sends', '{bad');
      localStorage.setItem('river-pilot-failed-sends-t1', '{"not":"array"}');
      expect(legacyFailedSends()).toEqual([]);

      localStorage.setItem('river-pilot-instructions-draft-t1', '{bad');
      localStorage.setItem('river-pilot-plan-draft-t2-new', 'null');
      expect(orphanEditorDrafts(new Set())).toEqual([]);
      expect(discardsOnLeave({ id: 't1', untitled: true })).toBe(true);

      localStorage.setItem('river-pilot-file-draft-a.ts', '{bad');
      localStorage.setItem('river-pilot-file-draft-legacy.ts', '{"missing":"base"}');
      expect(recoverFileDraft('a.ts', localStorage)).toBeUndefined();
      expect(hasFileDraft('a.ts', localStorage)).toBe(false);
      expect(recoverFileDraft('target.ts', localStorage, 'legacy.ts')).toBeUndefined();
      expect(localStorage.getItem('river-pilot-file-draft-target.ts')).toBeNull();

      expect(savedWorkspace('{bad').tabs).toEqual([]);
      expect(savedWorkspace('{"tabs":"nope"}').tabs).toEqual([]);
      expect(savedWorkspace('{"tabs":[null,{},[],{"id":"ok","kind":"needs"}]}').tabs).toEqual([
        { id: 'ok', kind: 'needs' },
      ]);

      localStorage.setItem('river-pilot-workspace-t1', '{bad');
      const paneStore = createWorkspacePaneStore(localStorage);
      expect(paneStore.shown('t1')).toBe(false);

      localStorage.setItem('river-pilot-navigation', '{"back":"bad"}');
      const nav = createNavigation({ thread: 'fallback' }, localStorage);
      expect(nav.getState().current.location).toEqual({ thread: 'fallback' });

      localStorage.setItem(GLOBAL_VIEWS_CLEARED_KEY, '{bad');
      localStorage.setItem(
        'river-pilot-workspace-t1',
        JSON.stringify({
          active: 'x',
          tabs: [null, { id: 'n', kind: 'needs' }, { id: 'x', kind: 'plan', planId: 'p1' }],
        }),
      );
      expect(clearLeakedGlobalViews('host-1', [{ id: 't1' }])).toBe(true);
      expect(JSON.parse(localStorage.getItem('river-pilot-workspace-t1')!)).toEqual({
        active: 'x',
        tabs: [{ id: 'x', kind: 'plan', planId: 'p1' }],
      });
    });
  });
});
