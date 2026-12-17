// @vitest-environment jsdom
import { act, StrictMode, useState } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { EditorView } from '@codemirror/view';
import { undo } from '@codemirror/commands';
import { invoke } from '@tauri-apps/api/core';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { Activity } from '../src/Activity';
import { workflow } from '../src/api';
import { BriefList } from '../src/BriefList';
import { resetBriefStateForTest } from '../src/briefState';
import { hasFileDraft, preserveFileDraft } from '../src/fileDrafts';
import { FileList, type FileColumn } from '../src/FileList';
import {
  cancelPrefetchSource,
  prefetchBriefs,
  resetPlanStoreForTest,
  usePlanIndex,
  usePlanReference,
  type PlanIndex,
} from '../src/planStore';
import { RecordPane } from '../src/RecordPane';
import { Timestamp } from '../src/Timestamp';
import {
  defaultConfig,
  type Artifact,
  type PlanSummary,
  type Thread,
  type Warp,
} from '../src/types';
import { fileKey, type WorkspaceState, type WorkspaceTab } from '../src/workspace';
import { workBounds, type WorkReport } from '../src/workLog';

const rowListeners = vi.hoisted(() => new Set<() => void>());

vi.mock('@tauri-apps/api/core', () => ({
  invoke: vi.fn(async (command: string, args?: { path?: string }) => {
    if (command === 'pdf_preview_open') {
      return {
        session: `pdf-${args?.path ?? ''}`,
        url: `river-pilot-page://pdf/${args?.path ?? ''}`,
      };
    }
    if (command === 'read_image') {
      return { mime: 'image/png', data: 'iVBORw0KGgo=' };
    }
    if (command === 'watch_document' || command === 'read_document') {
      const path = args?.path ?? '';
      return { path, content: `// disk ${path}\nline 2\n`, hash: `hash:${path}` };
    }
    return {};
  }),
}));
vi.mock('@tauri-apps/plugin-opener', () => ({
  revealItemInDir: vi.fn(async () => {}),
  openUrl: vi.fn(async () => {}),
}));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => vi.fn()) }));
vi.mock('../src/api', () => ({
  workflow: vi.fn(async () => ({})),
  act: vi.fn(async () => ({})),
  isLinkError: () => false,
}));
vi.mock('../src/rows', async (original) => ({
  ...(await original<typeof import('../src/rows')>()),
  watchRows: vi.fn((_tables: readonly string[], _thread: string | undefined, cb: () => void) => {
    rowListeners.add(cb);
    return () => rowListeners.delete(cb);
  }),
}));

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const emptyReport: WorkReport = {
  from: '2026-12-01T00:00:00Z',
  to: '2026-12-08T00:00:00Z',
  threads: [],
  warps: [],
  outcomes: [],
  merges: [],
  planned: [],
  coverage: 'Complete',
};

const makeThread = (id: string, title = id): Thread => ({
  id,
  title,
  cwd: '/repo',
  model: '',
  effort: '',
  window: 0,
  contextWindow: null,
  instructions: '',
  placement: 'active',
  hold: '',
  position: 0,
  draft: '',
  document: '',
  scroll: 0,
  status: 'idle',
  unread: false,
  untitled: false,
  queuePaused: false,
  warp: null,
});

const summaryOf = (
  id: string,
  threadId: string,
  title: string,
  at: string,
  revision = 1,
): PlanSummary => ({
  id,
  threadId,
  kind: 'brief',
  title,
  summary: `Summary for ${title}`,
  revision,
  at,
  createdAt: at,
});

let root: Root;
let container: HTMLDivElement;

beforeEach(() => {
  rowListeners.clear();
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  if (typeof globalThis.CSS === 'undefined' || typeof globalThis.CSS.escape !== 'function') {
    vi.stubGlobal('CSS', { escape: (value: string) => value.replace(/["\\]/g, '\\$&') });
  }
  if (typeof Range !== 'undefined' && typeof Range.prototype.getClientRects !== 'function') {
    Range.prototype.getClientRects = () =>
      ({ length: 0, item: () => null }) as unknown as DOMRectList;
    Range.prototype.getBoundingClientRect = () => new DOMRect();
  }
  localStorage.clear();
  resetBriefStateForTest();
  resetPlanStoreForTest();
  vi.mocked(invoke).mockClear();
  vi.mocked(workflow).mockReset();
  vi.mocked(workflow).mockResolvedValue(emptyReport);
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  vi.unstubAllGlobals();
});

const tabButton = (id: string) =>
  container.querySelector<HTMLButtonElement>(
    `.editor-tab[data-tab="${CSS.escape(id)}"] [role="tab"]`,
  )!;
const tabEl = (id: string) =>
  container.querySelector<HTMLElement>(`.editor-tab[data-tab="${CSS.escape(id)}"]`)!;
const panelFor = (id: string) =>
  [...container.querySelectorAll<HTMLElement>('.workspace-panel')].find(
    (panel) => panel.id === `panel-${id}`,
  )!;

function setSearchInput(value: string) {
  const input = container.querySelector<HTMLInputElement>('input[type="search"]')!;
  const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!;
  act(() => {
    setter.call(input, value);
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  return input;
}

describe('Deferred workspace tab initialization', () => {
  it('issues zero open/watch/activity IPC calls for inactive restored PDF, FileEditor, ImagePreview, and Work Log tabs until activated', async () => {
    const thread = makeThread('t-lazy', 'Lazy thread');
    const pdfTabs: WorkspaceTab[] = Array.from({ length: 8 }, (_, i) => ({
      id: `pdf:${fileKey('/repo', `/repo/docs/paper-${i}.pdf`)}`,
      kind: 'pdf',
      path: `/repo/docs/paper-${i}.pdf`,
      cwd: '/repo',
      host: null,
    }));
    const fileTabs: WorkspaceTab[] = Array.from({ length: 3 }, (_, i) => ({
      id: `file:${fileKey('/repo', `/repo/src/mod-${i}.ts`)}`,
      kind: 'file',
      path: `/repo/src/mod-${i}.ts`,
      cwd: '/repo',
      host: null,
    }));
    const imageTab: WorkspaceTab = {
      id: `image:${fileKey('/repo', '/repo/assets/diagram.png')}`,
      kind: 'image',
      path: '/repo/assets/diagram.png',
      cwd: '/repo',
      host: null,
    };
    const workTab: WorkspaceTab = { id: 'work', kind: 'work' };
    const instructionsTab: WorkspaceTab = { id: 'instructions', kind: 'instructions' };

    // Pre-seed an unsaved draft on an unopened restored file tab to verify its dirty badge renders immediately.
    const dirtyDraftKey = fileKey('/repo', '/repo/src/mod-1.ts');
    preserveFileDraft(
      dirtyDraftKey,
      {
        text: '// unsaved edit on mod-1\n',
        base: {
          path: '/repo/src/mod-1.ts',
          content: '// disk /repo/src/mod-1.ts\nline 2\n',
          hash: 'hash:/repo/src/mod-1.ts',
        },
        disk: {
          path: '/repo/src/mod-1.ts',
          content: '// disk /repo/src/mod-1.ts\nline 2\n',
          hash: 'hash:/repo/src/mod-1.ts',
        },
      },
      localStorage,
    );

    const workspace: WorkspaceState = {
      tabs: [instructionsTab, ...pdfTabs, ...fileTabs, imageTab, workTab],
      active: instructionsTab.id,
      document: '',
    };
    localStorage.setItem(`river-pilot-workspace-${thread.id}`, JSON.stringify(workspace));

    try {
      await act(async () => {
        root.render(
          <RecordPane
            key={thread.id}
            save={vi.fn()}
            finish={vi.fn()}
            actionsTarget={document.body as HTMLDivElement}
            config={defaultConfig}
            warps={[]}
            threads={[thread]}
            reveal={() => {}}
            thread={thread}
            openPalette={() => {}}
            fail={() => {}}
            select={() => {}}
            dates={{ from: '2026-12-01', to: '2026-12-07' }}
            setDates={() => {}}
          />,
        );
      });

      // Zero open/watch/image/activity calls for the 13 inactive restored tabs.
      expect(
        vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'pdf_preview_open'),
      ).toHaveLength(0);
      expect(vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'watch_document')).toHaveLength(
        0,
      );
      expect(vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'read_image')).toHaveLength(0);
      expect(vi.mocked(workflow).mock.calls.filter(([, op]) => op === 'activity')).toHaveLength(0);

      // Unopened restored dirty file tab still displays its unsaved-changes indicator.
      expect(tabEl(fileTabs[1].id).querySelector('.close-tab.dirty')).not.toBeNull();
      expect(tabEl(fileTabs[0].id).querySelector('.close-tab.dirty')).toBeNull();

      // Activate one PDF tab -> exactly 1 pdf_preview_open call (not 8).
      await act(async () => tabButton(pdfTabs[3].id).click());
      await vi.waitFor(() => {
        const calls = vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'pdf_preview_open');
        expect(calls).toHaveLength(1);
        expect(calls[0][1]).toMatchObject({ path: '/repo/docs/paper-3.pdf' });
      });
      expect(vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'watch_document')).toHaveLength(
        0,
      );

      // Activate the dirty file tab -> exactly 1 watch_document call, and draft is recovered!
      await act(async () => tabButton(fileTabs[1].id).click());
      await vi.waitFor(
        () => {
          const calls = vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'watch_document');
          expect(calls).toHaveLength(1);
          expect(calls[0][1]).toMatchObject({ path: '/repo/src/mod-1.ts' });
        },
        { timeout: 5000 },
      );
      await vi.waitFor(
        () => {
          const editorDom = panelFor(fileTabs[1].id).querySelector<HTMLElement>('.cm-editor');
          expect(editorDom).not.toBeNull();
          expect(EditorView.findFromDOM(editorDom!)?.state.doc.toString()).toBe(
            '// unsaved edit on mod-1\n',
          );
        },
        { timeout: 5000 },
      );
    } finally {
      // Clear in-memory draft map so later tests start clean.
      preserveFileDraft(
        dirtyDraftKey,
        {
          text: '// disk /repo/src/mod-1.ts\nline 2\n',
          base: {
            path: '/repo/src/mod-1.ts',
            content: '// disk /repo/src/mod-1.ts\nline 2\n',
            hash: 'hash:/repo/src/mod-1.ts',
          },
          disk: {
            path: '/repo/src/mod-1.ts',
            content: '// disk /repo/src/mod-1.ts\nline 2\n',
            hash: 'hash:/repo/src/mod-1.ts',
          },
        },
        localStorage,
      );
    }
  });

  it('preserves live draft, undo stack, and cursor selection when switching away and back, and recovers draft across thread switches', async () => {
    const threadA = makeThread('t-a', 'Thread A');
    const threadB = makeThread('t-b', 'Thread B');
    const fileTab: WorkspaceTab = {
      id: `file:${fileKey('/repo', '/repo/src/stateful.ts')}`,
      kind: 'file',
      path: '/repo/src/stateful.ts',
      cwd: '/repo',
      host: null,
    };
    const otherTab: WorkspaceTab = { id: 'instructions', kind: 'instructions' };
    const draftKey = fileKey('/repo', '/repo/src/stateful.ts');
    localStorage.setItem(
      `river-pilot-workspace-${threadA.id}`,
      JSON.stringify({ tabs: [fileTab, otherTab], active: fileTab.id, document: '' }),
    );
    localStorage.setItem(
      `river-pilot-workspace-${threadB.id}`,
      JSON.stringify({ tabs: [otherTab], active: otherTab.id, document: '' }),
    );

    const renderThread = async (thread: Thread) => {
      await act(async () => {
        root.render(
          <RecordPane
            key={thread.id}
            save={vi.fn()}
            finish={vi.fn()}
            actionsTarget={document.body as HTMLDivElement}
            config={defaultConfig}
            warps={[]}
            threads={[threadA, threadB]}
            reveal={() => {}}
            thread={thread}
            openPalette={() => {}}
            fail={() => {}}
            select={() => {}}
            dates={{ from: '2026-12-01', to: '2026-12-07' }}
            setDates={() => {}}
          />,
        );
      });
    };

    try {
      await renderThread(threadA);
      let editorView!: EditorView;
      await vi.waitFor(() => {
        const el = panelFor(fileTab.id).querySelector<HTMLElement>('.cm-editor');
        expect(el).not.toBeNull();
        editorView = EditorView.findFromDOM(el!)!;
        expect(editorView).toBeTruthy();
      });
      const initialDoc = editorView.state.doc.toString();

      // Edit text and place cursor at offset 12.
      await act(async () => {
        editorView.dispatch({
          changes: { from: 0, to: 0, insert: 'const preserved = true;\n' },
          selection: { anchor: 12 },
        });
      });
      expect(editorView.state.doc.toString()).toBe(`const preserved = true;\n${initialDoc}`);
      expect(editorView.state.selection.main.anchor).toBe(12);

      // Switch to another tab and back: same mounted CodeMirror view keeps cursor & undo stack.
      await act(async () => tabButton(otherTab.id).click());
      await act(async () => tabButton(fileTab.id).click());
      const sameView = EditorView.findFromDOM(
        panelFor(fileTab.id).querySelector<HTMLElement>('.cm-editor')!,
      )!;
      expect(sameView).toBe(editorView);
      expect(sameView.state.selection.main.anchor).toBe(12);
      expect(vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'watch_document')).toHaveLength(
        1,
      );

      // Undo works because the editor was never unmounted on tab switch.
      await act(async () => {
        undo(sameView);
      });
      expect(sameView.state.doc.toString()).toBe(initialDoc);

      // Re-apply an unsaved edit, then switch to Thread B and back to Thread A (re-keying RecordPane).
      await act(async () => {
        sameView.dispatch({
          changes: { from: 0, to: 0, insert: 'const crossThread = 1;\n' },
        });
      });
      await renderThread(threadB);
      await renderThread(threadA);
      await vi.waitFor(() => {
        const recovered = EditorView.findFromDOM(
          panelFor(fileTab.id).querySelector<HTMLElement>('.cm-editor')!,
        );
        expect(recovered?.state.doc.toString()).toBe(`const crossThread = 1;\n${initialDoc}`);
      });
    } finally {
      preserveFileDraft(
        draftKey,
        {
          text: '// disk /repo/src/stateful.ts\nline 2\n',
          base: {
            path: '/repo/src/stateful.ts',
            content: '// disk /repo/src/stateful.ts\nline 2\n',
            hash: 'hash:/repo/src/stateful.ts',
          },
          disk: {
            path: '/repo/src/stateful.ts',
            content: '// disk /repo/src/stateful.ts\nline 2\n',
            hash: 'hash:/repo/src/stateful.ts',
          },
        },
        localStorage,
      );
    }
  });

  it('defers even the active tab when RecordPane mounts with visible={false} and mounts only it upon reveal', async () => {
    const thread = makeThread('t-hidden-pane', 'Hidden pane');
    const pdfTab: WorkspaceTab = {
      id: `pdf:${fileKey('/repo', '/repo/spec.pdf')}`,
      kind: 'pdf',
      path: '/repo/spec.pdf',
      cwd: '/repo',
      host: null,
    };
    const fileTab: WorkspaceTab = {
      id: `file:${fileKey('/repo', '/repo/app.ts')}`,
      kind: 'file',
      path: '/repo/app.ts',
      cwd: '/repo',
      host: null,
    };
    localStorage.setItem(
      `river-pilot-workspace-${thread.id}`,
      JSON.stringify({ tabs: [pdfTab, fileTab], active: pdfTab.id, document: '' }),
    );

    const renderPane = async (visible: boolean) => {
      await act(async () => {
        root.render(
          <RecordPane
            key={thread.id}
            visible={visible}
            save={vi.fn()}
            finish={vi.fn()}
            actionsTarget={document.body as HTMLDivElement}
            config={defaultConfig}
            warps={[]}
            threads={[thread]}
            reveal={() => {}}
            thread={thread}
            openPalette={() => {}}
            fail={() => {}}
            select={() => {}}
            dates={{ from: '2026-12-01', to: '2026-12-07' }}
            setDates={() => {}}
          />,
        );
      });
    };

    await renderPane(false);
    expect(vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'pdf_preview_open')).toHaveLength(
      0,
    );
    expect(vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'watch_document')).toHaveLength(
      0,
    );

    // Revealing the pane mounts only the active PDF tab, not the inactive file tab.
    await renderPane(true);
    await vi.waitFor(() => {
      expect(
        vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'pdf_preview_open'),
      ).toHaveLength(1);
    });
    expect(vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'watch_document')).toHaveLength(
      0,
    );
  });

  it('populates editor context-menu commands when right-clicking an unopened restored file tab without changing selection', async () => {
    const thread = makeThread('t-ctx', 'Context tab');
    const fileTab: WorkspaceTab = {
      id: `file:${fileKey('/repo', '/repo/src/unopened.ts')}`,
      kind: 'file',
      path: '/repo/src/unopened.ts',
      cwd: '/repo',
      host: null,
    };
    const instructionsTab: WorkspaceTab = { id: 'instructions', kind: 'instructions' };
    localStorage.setItem(
      `river-pilot-workspace-${thread.id}`,
      JSON.stringify({
        tabs: [instructionsTab, fileTab],
        active: instructionsTab.id,
        document: '',
      }),
    );

    await act(async () => {
      root.render(
        <RecordPane
          key={thread.id}
          save={vi.fn()}
          finish={vi.fn()}
          actionsTarget={document.body as HTMLDivElement}
          config={defaultConfig}
          warps={[]}
          threads={[thread]}
          reveal={() => {}}
          thread={thread}
          openPalette={() => {}}
          fail={() => {}}
          select={() => {}}
          dates={{ from: '2026-12-01', to: '2026-12-07' }}
          setDates={() => {}}
        />,
      );
    });

    // Not mounted before context menu opens.
    expect(vi.mocked(invoke).mock.calls.filter(([cmd]) => cmd === 'watch_document')).toHaveLength(
      0,
    );

    await act(async () => {
      tabEl(fileTab.id).dispatchEvent(
        new MouseEvent('contextmenu', { bubbles: true, cancelable: true }),
      );
    });

    // Active tab stays Instructions while Rename… and Revert file populate in the menu.
    expect(container.querySelector<HTMLElement>('.editor-tab.active')?.dataset.tab).toBe(
      instructionsTab.id,
    );
    await vi.waitFor(
      () => {
        const labels = [
          ...document.querySelectorAll<HTMLButtonElement>('.editor-tab-menu [role="menuitem"]'),
        ].map((el) => el.textContent?.trim());
        expect(labels).toContain('Rename…');
        expect(labels).toContain('Revert file');
      },
      { timeout: 5000 },
    );
  });

  it('caches persisted draft dirty checks across repeated reads without reparsing unchanged storage entries', () => {
    const key = fileKey('/repo', '/repo/src/persisted-only.ts');
    const storageKey = `river-pilot-file-draft-${key}`;
    localStorage.setItem(
      storageKey,
      JSON.stringify({
        text: 'unsaved change',
        base: { path: '/repo/src/persisted-only.ts', content: 'disk', hash: 'h1' },
        disk: { path: '/repo/src/persisted-only.ts', content: 'disk', hash: 'h1' },
      }),
    );
    const parseSpy = vi.spyOn(JSON, 'parse');
    try {
      expect(hasFileDraft(key, localStorage)).toBe(true);
      expect(hasFileDraft(key, localStorage)).toBe(true);
      expect(hasFileDraft(key, localStorage)).toBe(true);
      expect(parseSpy).toHaveBeenCalledTimes(1);

      localStorage.removeItem(storageKey);
      expect(hasFileDraft(key, localStorage)).toBe(false);
    } finally {
      parseSpy.mockRestore();
    }
  });
});

describe('Hidden FileList timestamp avoidance', () => {
  it('does not re-render 300 row timestamps on parent rerenders while hidden, and refreshes with preserved query on reveal', () => {
    interface Row {
      id: string;
      title: string;
      at: string;
    }
    const rows: Row[] = Array.from({ length: 300 }, (_, i) => ({
      id: `row-${i}`,
      title: `Item ${i}`,
      at: `2026-12-07T${String(i % 24).padStart(2, '0')}:${String(i % 60).padStart(2, '0')}:00Z`,
    }));

    let timestampCellCalls = 0;
    let triggerParentRerender!: () => void;
    let setHiddenState!: (hidden: boolean) => void;

    function Host() {
      const [tick, setTick] = useState(0);
      const [hidden, setHidden] = useState(false);
      triggerParentRerender = () => setTick((n) => n + 1);
      setHiddenState = setHidden;
      const columns: FileColumn<Row>[] = [
        { id: 'title', label: 'Title', value: (r) => r.title, cell: (r) => r.title },
        {
          id: 'at',
          label: 'Time',
          descending: true,
          value: (r) => Date.parse(r.at),
          cell: (r) => {
            timestampCellCalls++;
            return <Timestamp at={r.at} format="datetime" />;
          },
        },
      ];
      return (
        <div data-tick={tick}>
          <FileList
            label="Items"
            hidden={hidden}
            rows={rows}
            columns={columns}
            preferenceKey="test-hidden-filelist"
            defaultSort="at"
            rowKey={(r) => r.id}
            rowLabel={(r) => r.title}
            searchText={(r) => r.title}
            open={() => {}}
            empty="Empty"
          />
        </div>
      );
    }

    act(() => root.render(<Host />));
    expect(timestampCellCalls).toBe(300);

    // Type a filter query while visible, then hide.
    setSearchInput('Item 299');
    expect(container.querySelectorAll('.file-list-entry')).toHaveLength(1);

    timestampCellCalls = 0;
    act(() => setHiddenState(true));
    expect(timestampCellCalls).toBe(0);

    // Five unrelated parent rerenders while hidden must render 0 timestamps.
    for (let i = 0; i < 5; i++) {
      act(() => triggerParentRerender());
    }
    expect(timestampCellCalls).toBe(0);

    // Reveal again: query is preserved and only the matching row renders.
    act(() => setHiddenState(false));
    expect(container.querySelector<HTMLInputElement>('input[type="search"]')!.value).toBe(
      'Item 299',
    );
    expect(container.querySelectorAll('.file-list-entry')).toHaveLength(1);
    expect(timestampCellCalls).toBe(1);
  });
});

describe('BriefList + planStore indexed search, chip isolation, and hidden suspension', () => {
  it('indexes planStore summaries in O(N), avoids quadratic lookups on cold search, and never wakes unrelated PlanReference chips', async () => {
    async function measureColdSearch(count: number) {
      resetBriefStateForTest();
      resetPlanStoreForTest();
      vi.mocked(workflow).mockReset();

      let indexSummaryIdReads = 0;
      let unrelatedChipRenders = 0;

      const storePlans: PlanSummary[] = Array.from({ length: count }, (_, i) => {
        const id = `brief-${String(i).padStart(4, '0')}`;
        const plan: PlanSummary = {
          id,
          threadId: 'chief',
          kind: 'brief',
          title: `Brief ${i}`,
          summary: `Summary ${i}`,
          revision: 1,
          at: `2026-12-07T00:${String(i % 60).padStart(2, '0')}:00Z`,
        };
        Object.defineProperty(plan, 'id', {
          enumerable: true,
          get() {
            indexSummaryIdReads++;
            return id;
          },
        });
        return plan;
      });
      const listPlans: PlanSummary[] = Array.from({ length: count }, (_, i) =>
        summaryOf(
          `brief-${String(i).padStart(4, '0')}`,
          'chief',
          `Brief ${i}`,
          `2026-12-07T00:${String(i % 60).padStart(2, '0')}:00Z`,
        ),
      );
      const unrelatedPlan: PlanSummary = {
        id: 'unrelated-plan-id',
        threadId: 'chief',
        kind: 'plan',
        title: 'Unrelated Plan',
        summary: '',
        revision: 1,
        at: '2026-12-07T00:00:00Z',
      };
      const allStorePlans = [...storePlans, unrelatedPlan];
      const pending: Array<() => void> = [];
      let planFetchCount = 0;

      vi.mocked(workflow).mockImplementation((_threadId, method, input) => {
        if (method === 'plans') return Promise.resolve({ plans: allStorePlans });
        if (method === 'plan') {
          planFetchCount++;
          const id = String((input as { id?: string } | undefined)?.id ?? '');
          return new Promise<Artifact>((resolve) => {
            pending.push(() =>
              resolve({
                id,
                threadId: 'chief',
                kind: 'brief',
                title: id,
                summary: '',
                text:
                  id === `brief-${String(count - 1).padStart(4, '0')}`
                    ? 'unique-needle'
                    : 'plain text',
                revision: 1,
                state: 'active',
                at: '2026-12-07T00:00:00Z',
              }),
            );
          });
        }
        return Promise.resolve({});
      });

      const chiefThread = {
        id: 'chief',
        title: 'Chief',
        status: 'idle',
        warp: null,
      } as unknown as Thread;
      const listIndex: PlanIndex = { threads: [chiefThread], warps: [], plans: listPlans };

      function UnrelatedChip() {
        unrelatedChipRenders++;
        const ref = usePlanReference('unrelated-plan-id');
        return <span className="unrelated-chip">{ref?.title ?? ''}</span>;
      }

      function Harness() {
        usePlanIndex(true, [chiefThread], [] as Warp[]);
        return (
          <>
            <UnrelatedChip />
            <BriefList
              index={listIndex}
              error=""
              retry={() => {}}
              threadId="chief"
              open={() => {}}
            />
          </>
        );
      }

      await act(async () => root.render(<Harness />));
      await vi.waitFor(() => {
        expect(container.querySelector('.unrelated-chip')?.textContent).toBe('Unrelated Plan');
      });

      // Initial index load builds summaryById in O(N) (1 read per summary + chip resolution).
      const indexLoadReads = indexSummaryIdReads;
      indexSummaryIdReads = 0;
      unrelatedChipRenders = 0;

      // Run cold search with individually delivered bodies.
      setSearchInput('unique-needle');

      while (pending.length > 0) {
        const next = pending.shift()!;
        await act(async () => next());
      }

      await vi.waitFor(() => {
        expect(container.querySelectorAll('.file-list-entry .brief-title')).toHaveLength(1);
      });
      expect(planFetchCount).toBe(count);

      await act(async () => root.unmount());
      root = createRoot(container);
      return { indexLoadReads, searchStoreReads: indexSummaryIdReads, unrelatedChipRenders };
    }

    const r100 = await measureColdSearch(100);
    const r200 = await measureColdSearch(200);
    const r400 = await measureColdSearch(400);

    // Unrelated reference chips wake 0 times across all 100 / 200 / 400 arriving bodies.
    expect(r100.unrelatedChipRenders).toBe(0);
    expect(r200.unrelatedChipRenders).toBe(0);
    expect(r400.unrelatedChipRenders).toBe(0);

    // Once summaryById is indexed on load, planStore does ZERO linear summary.id scans
    // during cold search (down from 338,354 / 2,686,704 / 21,413,404).
    expect(r100.searchStoreReads).toBe(0);
    expect(r200.searchStoreReads).toBe(0);
    expect(r400.searchStoreReads).toBe(0);

    // Index build itself scales strictly linearly with brief count.
    expect(r100.indexLoadReads).toBeLessThanOrEqual(400);
    expect(r200.indexLoadReads).toBeLessThanOrEqual(800);
    expect(r400.indexLoadReads).toBeLessThanOrEqual(1600);
  });

  it('suspends hidden cold BriefList searches mid-flight and resumes cleanly on reveal without refetching completed bodies', async () => {
    const briefCount = 8;
    const plans: PlanSummary[] = Array.from({ length: briefCount }, (_, i) =>
      summaryOf(`b-${i}`, 'chief', `Brief ${i}`, `2026-12-07T00:0${i}:00Z`),
    );
    const briefIndex: PlanIndex = {
      threads: [{ id: 'chief', title: 'Chief', status: 'idle', warp: null } as unknown as Thread],
      warps: [],
      plans,
    };

    const resolvers = new Map<string, () => void>();
    const fetchedIds: string[] = [];
    vi.mocked(workflow).mockImplementation((_threadId, method, input) => {
      if (method === 'plan') {
        const id = String((input as { id?: string } | undefined)?.id ?? '');
        fetchedIds.push(id);
        return new Promise<Artifact>((resolve) => {
          resolvers.set(id, () =>
            resolve({
              id,
              threadId: 'chief',
              kind: 'brief',
              title: `Brief ${id}`,
              summary: '',
              text: id === 'b-7' ? 'late-resume-needle' : `plain body ${id}`,
              revision: 1,
              state: 'active',
              at: '2026-12-07T00:00:00Z',
            }),
          );
        });
      }
      return Promise.resolve({});
    });

    const renderList = (hidden: boolean) => {
      act(() => {
        root.render(
          <BriefList
            index={briefIndex}
            error=""
            retry={() => {}}
            threadId="chief"
            hidden={hidden}
            open={() => {}}
          />,
        );
      });
    };

    renderList(false);
    setSearchInput('late-resume-needle');

    // Concurrency is 2: first 2 briefs start in flight, remaining 6 are queued.
    await vi.waitFor(() => expect(resolvers.size).toBe(2));
    expect(fetchedIds).toHaveLength(2);

    // Hide BriefList mid-search -> queued items must cancel immediately.
    renderList(true);

    // Settle the 2 already-in-flight requests: NO new requests may start while hidden!
    await act(async () => {
      for (const [id, done] of [...resolvers]) {
        resolvers.delete(id);
        done();
      }
    });
    await act(async () => void (await new Promise((done) => setTimeout(done, 25))));
    expect(fetchedIds).toHaveLength(2);
    expect(resolvers.size).toBe(0);

    // Reveal BriefList: search resumes for the remaining 6 briefs only (total 8, no duplicates).
    renderList(false);
    await vi.waitFor(() => expect(resolvers.size).toBe(2));
    while (resolvers.size > 0) {
      await act(async () => {
        for (const [id, done] of [...resolvers]) {
          resolvers.delete(id);
          done();
        }
      });
    }

    await vi.waitFor(() => {
      const titles = [...container.querySelectorAll('.file-list-entry .brief-title')].map(
        (el) => el.textContent,
      );
      expect(titles).toEqual(['Brief 7']);
    });
    // Every brief fetched at most once (8 total, never re-fetching the first 2).
    expect(fetchedIds).toHaveLength(briefCount);
    expect(new Set(fetchedIds).size).toBe(briefCount);
  });

  it('suspends and resumes cold negative search when switching workspace tabs in RecordPane', async () => {
    const thread = makeThread('chief', 'Chief');
    const plans: PlanSummary[] = Array.from({ length: 6 }, (_, i) =>
      summaryOf(`b-${i}`, 'chief', `Brief ${i}`, `2026-12-07T00:0${i}:00Z`),
    );
    const resolvers = new Map<string, () => void>();
    const fetchedIds: string[] = [];

    vi.mocked(workflow).mockImplementation((_threadId, method, input) => {
      if (method === 'plans') return Promise.resolve({ plans });
      if (method === 'plan') {
        const id = String((input as { id?: string } | undefined)?.id ?? '');
        fetchedIds.push(id);
        return new Promise<Artifact>((resolve) => {
          resolvers.set(id, () =>
            resolve({
              id,
              threadId: 'chief',
              kind: 'brief',
              title: `Brief ${id}`,
              summary: '',
              text: id === 'b-1' || id === 'b-4' ? 'contains excluded-word' : 'clean brief body',
              revision: 1,
              state: 'active',
              at: '2026-12-07T00:00:00Z',
            }),
          );
        });
      }
      return Promise.resolve(emptyReport);
    });

    localStorage.setItem(
      `river-pilot-workspace-${thread.id}`,
      JSON.stringify({
        tabs: [
          { id: 'briefs', kind: 'briefs' },
          { id: 'instructions', kind: 'instructions' },
        ],
        active: 'briefs',
        document: '',
      }),
    );

    await act(async () => {
      root.render(
        <RecordPane
          key={thread.id}
          save={vi.fn()}
          finish={vi.fn()}
          actionsTarget={document.body as HTMLDivElement}
          config={defaultConfig}
          warps={[]}
          threads={[thread]}
          reveal={() => {}}
          thread={thread}
          openPalette={() => {}}
          fail={() => {}}
          select={() => {}}
          dates={{ from: '2026-12-01', to: '2026-12-07' }}
          setDates={() => {}}
        />,
      );
    });

    await vi.waitFor(() => {
      expect(container.querySelectorAll('.file-list-entry')).toHaveLength(6);
    });

    // Start negative search: unloaded briefs stay hidden (fail closed) while first 2 fetch.
    setSearchInput('!excluded-word');
    await vi.waitFor(() => expect(resolvers.size).toBe(2));
    expect(container.querySelectorAll('.file-list-entry')).toHaveLength(0);

    // Switch to Instructions tab -> BriefList becomes hidden and cancels remaining queued fetches.
    await act(async () => tabButton('instructions').click());
    await act(async () => {
      for (const [id, done] of [...resolvers]) {
        resolvers.delete(id);
        done();
      }
    });
    await act(async () => void (await new Promise((done) => setTimeout(done, 25))));
    expect(fetchedIds).toHaveLength(2);

    // Switch back to Briefs tab -> resumes remaining 4 briefs and excludes b-1 and b-4.
    await act(async () => tabButton('briefs').click());
    await vi.waitFor(() => expect(resolvers.size).toBe(2));
    while (resolvers.size > 0) {
      await act(async () => {
        for (const [id, done] of [...resolvers]) {
          resolvers.delete(id);
          done();
        }
      });
    }

    await vi.waitFor(() => {
      const titles = [...container.querySelectorAll('.file-list-entry .brief-title')].map(
        (el) => el.textContent,
      );
      expect(titles).toEqual(['Brief 5', 'Brief 3', 'Brief 2', 'Brief 0']);
    });
    expect(fetchedIds).toHaveLength(6);
  });

  it('retries a same-revision brief after transient failure when it leaves and re-enters the active search rows (archive -> unarchive)', async () => {
    let attempts = 0;
    const target = summaryOf('b-retry', 'chief', 'Retry brief', '2026-12-07T00:00:00Z');
    const makeIndex = (archived: boolean): PlanIndex => ({
      threads: [{ id: 'chief', title: 'Chief', status: 'idle', warp: null } as unknown as Thread],
      warps: [],
      plans: [{ ...target, archived }],
    });

    vi.mocked(workflow).mockImplementation(async (_threadId, method, input) => {
      if (method === 'plan') {
        attempts++;
        if (attempts === 1) throw new Error('transient network error');
        const id = String((input as { id?: string } | undefined)?.id ?? '');
        return {
          id,
          threadId: 'chief',
          kind: 'brief',
          title: 'Retry brief',
          summary: '',
          text: 'recovered-needle-body',
          revision: 1,
          state: 'active',
          at: '2026-12-07T00:00:00Z',
        } satisfies Artifact;
      }
      return {};
    });

    const renderWith = (archived: boolean) =>
      act(() => {
        root.render(
          <BriefList
            index={makeIndex(archived)}
            error=""
            retry={() => {}}
            threadId="chief"
            open={() => {}}
          />,
        );
      });

    renderWith(false);
    setSearchInput('recovered-needle-body');
    await vi.waitFor(() => expect(attempts).toBe(1));
    expect(container.querySelectorAll('.file-list-entry')).toHaveLength(0);

    // Archive removes the brief from All rows, and rowsStore artifacts invalidation clears failure marker;
    // unarchiving returns it to All rows and must retry the same revision.
    renderWith(true);
    const { rowsStore } = await import('../src/rows');
    rowsStore.apply({
      through: 1,
      entries: [{ tbl: 'artifacts', key: 'b-retry', thread: 'chief', seq: 1, row: {} }],
    });
    renderWith(false);

    await vi.waitFor(() => expect(attempts).toBe(2));
    await vi.waitFor(() => {
      const titles = [...container.querySelectorAll('.file-list-entry .brief-title')].map(
        (el) => el.textContent,
      );
      expect(titles).toEqual(['Retry brief']);
    });
  });

  it('revokes legacy fallback permission on shared queued and in-flight prefetches when search cancels', async () => {
    let fullPlansCalls = 0;
    const planRejectors = new Map<string, (err: Error) => void>();
    vi.mocked(workflow).mockImplementation((_threadId, method, input) => {
      if (method === 'plan') {
        const id = String((input as { id?: string } | undefined)?.id ?? '');
        return new Promise<Artifact>((_resolve, reject) => {
          planRejectors.set(id, reject);
        });
      }
      if (method === 'plans') {
        fullPlansCalls++;
        return Promise.resolve({ plans: [] });
      }
      return Promise.resolve({});
    });

    // Warm prefetch starts b-in-flight-1, b-in-flight-2 (concurrency 2) and queues b-shared-queued without fallback.
    prefetchBriefs(
      [
        { id: 'b-in-flight-1', revision: 1, threadId: 'legacy-thread' },
        { id: 'b-in-flight-2', revision: 1, threadId: 'legacy-thread' },
        { id: 'b-shared-queued', revision: 1, threadId: 'legacy-thread' },
      ],
      'warm-source',
    );
    expect(planRejectors.size).toBe(2);

    // Search adds allowLegacyFallback to both the in-flight item and the shared queued item, then cancels.
    prefetchBriefs(
      [
        { id: 'b-in-flight-1', revision: 1, threadId: 'legacy-thread', allowLegacyFallback: true },
        {
          id: 'b-shared-queued',
          revision: 1,
          threadId: 'legacy-thread',
          allowLegacyFallback: true,
        },
      ],
      'search-source',
    );
    cancelPrefetchSource('search-source');

    // Reject in-flight items with Unknown operation -> neither in-flight nor shared queued item may download full plans!
    await act(async () => {
      planRejectors.get('b-in-flight-1')!(new Error('Unknown River Pilot operation: plan'));
      planRejectors.get('b-in-flight-2')!(new Error('Unknown River Pilot operation: plan'));
    });
    await act(async () => void (await new Promise((done) => setTimeout(done, 25))));
    expect(fullPlansCalls).toBe(0);
  });
});

describe('Hidden Activity (Work Log) gating', () => {
  it('makes zero fetch requests while hidden across invalidations and refreshes once on reveal', async () => {
    const dates = { from: '2026-12-01', to: '2026-12-07' };
    const renderActivity = async (active: boolean) => {
      await act(async () => {
        root.render(
          <Activity active={active} select={() => {}} dates={dates} setDates={() => {}} />,
        );
      });
    };

    // Mount hidden: 0 fetches on mount.
    await renderActivity(false);
    expect(vi.mocked(workflow).mock.calls.filter(([, op]) => op === 'activity')).toHaveLength(0);

    // Five separate PR/milestone invalidations arrive while hidden: still 0 fetches.
    for (let i = 0; i < 5; i++) {
      await act(async () => {
        for (const listener of rowListeners) listener();
      });
    }
    expect(vi.mocked(workflow).mock.calls.filter(([, op]) => op === 'activity')).toHaveLength(0);

    // Reveal: exactly 1 fetch.
    await renderActivity(true);
    expect(vi.mocked(workflow).mock.calls.filter(([, op]) => op === 'activity')).toHaveLength(1);

    // Hide and reveal again with NO invalidations: 0 redundant refetches.
    await renderActivity(false);
    await renderActivity(true);
    expect(vi.mocked(workflow).mock.calls.filter(([, op]) => op === 'activity')).toHaveLength(1);

    // Hide, deliver 3 separate invalidations while hidden, then reveal: 0 while hidden, 1 on reveal.
    await renderActivity(false);
    for (let i = 0; i < 3; i++) {
      await act(async () => {
        for (const listener of rowListeners) listener();
      });
    }
    expect(vi.mocked(workflow).mock.calls.filter(([, op]) => op === 'activity')).toHaveLength(1);

    await renderActivity(true);
    expect(vi.mocked(workflow).mock.calls.filter(([, op]) => op === 'activity')).toHaveLength(2);
  });

  it('renders cleanly under React StrictMode when initially active', async () => {
    vi.mocked(workflow).mockResolvedValue({
      ...emptyReport,
      coverage: 'StrictMode loaded coverage',
    });
    await act(async () => {
      root.render(
        <StrictMode>
          <Activity
            active
            select={() => {}}
            dates={{ from: '2026-12-01', to: '2026-12-07' }}
            setDates={() => {}}
          />
        </StrictMode>,
      );
    });
    await vi.waitFor(() => {
      expect(container.querySelector('.work-coverage')?.textContent).toBe(
        'StrictMode loaded coverage',
      );
    });
  });

  it('reloads range A when returning from a pending or failed range B', async () => {
    const rangeA = { from: '2026-12-01', to: '2026-12-07' };
    const rangeB = { from: '2026-11-01', to: '2026-11-07' };
    const rangeC = { from: '2026-10-01', to: '2026-10-07' };

    const boundsA = workBounds(rangeA.from, rangeA.to).from;
    const boundsB = workBounds(rangeB.from, rangeB.to).from;

    let resolveB!: (report: WorkReport) => void;
    vi.mocked(workflow).mockImplementation((_threadId, op, input) => {
      if (op !== 'activity') return Promise.resolve({});
      const from = String((input as { from?: string } | undefined)?.from ?? '');
      if (from === boundsA) {
        return Promise.resolve({ ...emptyReport, coverage: 'Range A loaded' });
      }
      if (from === boundsB) {
        return new Promise<WorkReport>((resolve) => {
          resolveB = resolve;
        });
      }
      return Promise.reject(new Error('Invalid range C'));
    });

    const renderRange = async (dates: { from: string; to: string }) => {
      await act(async () => {
        root.render(<Activity active select={() => {}} dates={dates} setDates={() => {}} />);
      });
    };

    // Load A -> switch to pending B -> switch back to A before B resolves.
    await renderRange(rangeA);
    await vi.waitFor(() => {
      expect(container.querySelector('.work-coverage')?.textContent).toBe('Range A loaded');
    });

    await renderRange(rangeB);
    expect(container.querySelector('.work-coverage')).toBeNull();

    await renderRange(rangeA);
    await vi.waitFor(() => {
      expect(container.querySelector('.work-coverage')?.textContent).toBe('Range A loaded');
    });
    // Late resolution of B must not clobber A.
    await act(async () => resolveB({ ...emptyReport, coverage: 'Stale B' }));
    expect(container.querySelector('.work-coverage')?.textContent).toBe('Range A loaded');

    // Switch to failing range C -> switch back to A -> A reloads and clears C's error.
    await renderRange(rangeC);
    await vi.waitFor(() => {
      expect(container.querySelector('[role="alert"]')?.textContent).toContain('Invalid range C');
    });

    await renderRange(rangeA);
    await vi.waitFor(() => {
      expect(container.querySelector('[role="alert"]')).toBeNull();
      expect(container.querySelector('.work-coverage')?.textContent).toBe('Range A loaded');
    });
  });

  it('preserves dirty state if an in-flight refresh for A is cancelled by switching dates away and back while hidden', async () => {
    const rangeA = { from: '2026-12-01', to: '2026-12-07' };
    const rangeB = { from: '2026-11-01', to: '2026-11-07' };
    let callCount = 0;
    let resolveRefresh!: (report: WorkReport) => void;
    vi.mocked(workflow).mockImplementation((_threadId, op) => {
      if (op !== 'activity') return Promise.resolve({});
      callCount++;
      if (callCount === 1) {
        return Promise.resolve({ ...emptyReport, coverage: 'A v1' });
      }
      if (callCount === 2) {
        return new Promise<WorkReport>((resolve) => {
          resolveRefresh = resolve;
        });
      }
      return Promise.resolve({ ...emptyReport, coverage: 'A v3' });
    });

    const renderState = async (active: boolean, dates: { from: string; to: string }) => {
      await act(async () => {
        root.render(
          <Activity active={active} select={() => {}} dates={dates} setDates={() => {}} />,
        );
      });
    };

    // Load A v1, then trigger an invalidation refresh (in-flight call #2).
    await renderState(true, rangeA);
    expect(container.querySelector('.work-coverage')?.textContent).toBe('A v1');
    await act(async () => {
      for (const listener of rowListeners) listener();
    });
    expect(callCount).toBe(2);

    // Hide, switch dates to B (cancels call #2), let call #2 resolve, switch back to A while hidden.
    await renderState(false, rangeA);
    await renderState(false, rangeB);
    await act(async () => resolveRefresh({ ...emptyReport, coverage: 'A v2 dropped' }));
    await renderState(false, rangeA);
    // Still zero new fetches while hidden.
    expect(callCount).toBe(2);

    // Reveal A: must refresh once and display A v3 instead of stale A v1.
    await renderState(true, rangeA);
    await vi.waitFor(() => {
      expect(container.querySelector('.work-coverage')?.textContent).toBe('A v3');
    });
    expect(callCount).toBe(3);
  });
});
