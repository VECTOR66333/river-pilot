// @vitest-environment jsdom
import { act, useState } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  PEER_ARTIFACT_SHARES_CAPABILITY,
  requestShareOpen,
  resetArtifactSharesForTest,
  setActiveShareKey,
  useAllArtifactShares,
  type ArtifactShare,
  type ShareProviderInfo,
  type ShareTargetKind,
} from '../src/artifactShares';
import { CommandPalette } from '../src/CommandPalette';
import '../src/FileEditor';
import { DaemonCapabilities, SharedClient } from '../src/hooks';
import { setHostsForTest } from '../src/hosts';
import { KeyConfig } from '../src/keys';
import { resetPlanStoreForTest } from '../src/planStore';
import { RecordPane } from '../src/RecordPane';
import { ShareTrigger } from '../src/SharePopover';
import { defaultConfig, type Artifact, type Thread } from '../src/types';
import { fileKey, type WorkspaceState } from '../src/workspace';

const mocks = vi.hoisted(() => ({
  workflow:
    vi.fn<
      (threadId: string, operation: string, input?: Record<string, unknown>) => Promise<unknown>
    >(),
  actApi: vi.fn<(action: unknown) => Promise<unknown>>(),
  invoke: vi.fn<(command: string, args?: Record<string, unknown>) => Promise<unknown>>(),
}));

vi.mock('@tauri-apps/api/core', () => ({ invoke: mocks.invoke }));
vi.mock('@tauri-apps/plugin-opener', () => ({ revealItemInDir: vi.fn(async () => {}) }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => vi.fn()) }));
vi.mock('../src/api', () => ({
  workflow: mocks.workflow,
  act: mocks.actApi,
  isLinkError: () => false,
}));
vi.mock('../src/clipboard', () => ({ copyText: vi.fn(async () => {}) }));

class IdleWorker {
  onmessage: ((event: { data: unknown }) => void) | null = null;
  onerror = null;
  postMessage() {}
  terminate() {
    this.onmessage = null;
  }
}

const PROVIDER: ShareProviderInfo = {
  id: 'team-docs',
  label: 'Team Docs',
  audienceKind: 'org',
  audienceLabel: 'Your organization',
  capabilities: {
    browserUrl: true,
    authGated: true,
    liveUpdates: true,
    offlineDurable: true,
    supportsEmailAcl: false,
  },
  status: { kind: 'ready' },
};

function makeThread(id: string, extra: Partial<Thread> = {}): Thread {
  return {
    id,
    title: `Thread ${id}`,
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
    ...extra,
  };
}

function makeArtifact(id: string, kind: 'plan' | 'brief', extra: Partial<Artifact> = {}): Artifact {
  return {
    id,
    threadId: 'owner',
    kind,
    title: kind === 'brief' ? 'Weekly Brief' : 'Rollout Plan',
    summary: 'Summary',
    text: `# ${id}\n\nBody`,
    revision: 1,
    at: '2026-12-14T10:00:00Z',
    ...extra,
  };
}

function makeShare(extra: Partial<ArtifactShare> = {}): ArtifactShare {
  return {
    id: 'share-1',
    host: 'host-local',
    threadId: 'owner',
    provider: 'team-docs',
    providerLabel: 'Team Docs',
    targetKind: 'brief',
    targetRef: 'brief-1',
    title: 'Weekly Brief',
    url: 'https://share.example.test/brief/brief-1',
    audienceKind: 'org',
    audienceLabel: 'Your organization',
    audienceEmails: [],
    liveSync: false,
    revision: 1,
    sha256: 'abc123',
    localChanged: false,
    state: 'active',
    updatedAt: '2026-12-14T10:00:00Z',
    ...extra,
  };
}

let container: HTMLDivElement;
let root: Root;
let artifactsById: Map<string, Artifact>;
let createdShares: Array<{ threadId: string; input: Record<string, unknown> }>;

function installMocks(artifacts: Artifact[], shares: ArtifactShare[] = []) {
  artifactsById = new Map(artifacts.map((item) => [item.id, item]));
  createdShares = [];
  mocks.invoke.mockImplementation(async (command, args) => {
    if ((command === 'watch_document' || command === 'read_document') && args?.path) {
      return { path: String(args.path), content: `# ${String(args.path)}\n`, hash: 'h1' };
    }
    if (command === 'list_workspace_files') return [];
    return {};
  });
  mocks.workflow.mockImplementation(async (threadId, operation, input = {}) => {
    if (operation === 'plan') {
      return artifactsById.get(String(input.id)) ?? null;
    }
    if (operation === 'plans') {
      return { plans: [...artifactsById.values()], threads: [], warps: [] };
    }
    if (operation === 'share_providers') return { providers: [PROVIDER] };
    if (operation === 'share_list') {
      return {
        shares: shares.filter(
          (item) =>
            (!input.targetKind || item.targetKind === input.targetKind) &&
            (!input.targetRef || item.targetRef === input.targetRef),
        ),
      };
    }
    if (operation === 'share_create') {
      createdShares.push({ threadId, input });
      const targetKind = input.targetKind as ShareTargetKind;
      return {
        share: makeShare({
          id: `share-${createdShares.length}`,
          provider: String(input.provider ?? 'team-docs'),
          targetKind,
          targetRef: String(input.targetRef),
          threadId: threadId || undefined,
          title: String(input.title ?? ''),
          url: `https://share.example.test/${targetKind}/${String(input.targetRef)}`,
          liveSync: Boolean(input.liveSync),
        }),
      };
    }
    return {};
  });
}

function Harness({
  thread,
  threads,
  workspace,
  sharedClient = false,
  initialVisible = true,
  initialPalette = false,
  capabilities = [],
  onReveal,
}: {
  thread?: Thread;
  threads: Thread[];
  workspace: Omit<WorkspaceState, 'document'> & { document?: string };
  sharedClient?: boolean;
  initialVisible?: boolean;
  initialPalette?: boolean;
  capabilities?: readonly string[];
  onReveal?(): void;
}) {
  const [visible, setVisible] = useState(initialVisible);
  const [paletteOpen, setPaletteOpen] = useState(initialPalette);
  const key = thread ? `river-pilot-workspace-${thread.id}` : 'river-pilot-workspace';
  if (localStorage.getItem(key) === null) {
    localStorage.setItem(key, JSON.stringify({ document: '', ...workspace }));
  }
  return (
    <KeyConfig value={defaultConfig}>
      <DaemonCapabilities value={capabilities}>
        <SharedClient value={sharedClient}>
          <div className="app" data-right={visible ? 'shown' : 'hidden'}>
            <button type="button" data-open-palette="" onClick={() => setPaletteOpen(true)}>
              Open palette
            </button>
            <RecordPane
              save={vi.fn(async () => {})}
              finish={vi.fn(async () => {})}
              actionsTarget={null}
              visible={visible}
              config={defaultConfig}
              warps={[]}
              threads={threads}
              reveal={() => {
                onReveal?.();
                setVisible(true);
              }}
              thread={thread}
              openPalette={() => {}}
              fail={() => {}}
              select={() => {}}
              dates={{ from: '', to: '' }}
              setDates={() => {}}
            />
            {paletteOpen && (
              <CommandPalette
                config={defaultConfig}
                threads={threads}
                thread={thread}
                split={false}
                needs={0}
                select={() => {}}
                openSettings={() => {}}
                refreshThread={() => {}}
                refreshAll={() => {}}
                close={() => setPaletteOpen(false)}
              />
            )}
          </div>
        </SharedClient>
      </DaemonCapabilities>
    </KeyConfig>
  );
}

async function renderHarness(props: Parameters<typeof Harness>[0]) {
  await act(async () => {
    root.render(<Harness {...props} />);
  });
  // Flush lazy FileEditor import and async plan/share reads.
  await act(async () => {
    await Promise.resolve();
  });
  await act(async () => {
    await Promise.resolve();
  });
}

async function openPalette() {
  await act(async () => {
    container.querySelector<HTMLButtonElement>('[data-open-palette]')!.click();
  });
}

async function typeInPalette(text: string) {
  const input = document.querySelector<HTMLInputElement>('.commands input')!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, text);
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
}

function paletteCommandOption(name: string): HTMLElement | undefined {
  return [...document.querySelectorAll<HTMLElement>('.commands [role="option"]')].find(
    (row) => row.querySelector('.commands-title')?.textContent === name,
  );
}

function selectTab(tabId: string) {
  const tab = [...container.querySelectorAll<HTMLElement>('.editor-tab')].find(
    (el) => el.dataset.tab === tabId,
  );
  expect(tab, `missing tab ${tabId}`).toBeDefined();
  return act(async () => {
    tab!.querySelector<HTMLButtonElement>('button[role="tab"]')!.click();
  });
}

async function openTabMenu(tabId: string) {
  const tab = [...container.querySelectorAll<HTMLElement>('.editor-tab')].find(
    (el) => el.dataset.tab === tabId,
  );
  expect(tab, `missing tab ${tabId}`).toBeDefined();
  await act(async () => {
    tab!.dispatchEvent(
      new MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: 60, clientY: 20 }),
    );
  });
}

function tabMenuItem(label: string): HTMLButtonElement | undefined {
  return [
    ...document.querySelectorAll<HTMLButtonElement>('.editor-tab-menu [role="menuitem"]'),
  ].find((button) => button.textContent?.trim() === label);
}

function popoverButton(label: string): HTMLButtonElement | undefined {
  const dialog = document.body.querySelector<HTMLElement>('.share-popover[role="dialog"]');
  if (!dialog) return undefined;
  return [...dialog.querySelectorAll<HTMLButtonElement>('button')].find(
    (button) => button.textContent?.trim() === label,
  );
}

function shareRpcCalls() {
  return mocks.workflow.mock.calls.filter(([, op]) => op.startsWith('share_'));
}

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('Worker', IdleWorker);
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  Element.prototype.scrollIntoView = vi.fn();
  setHostsForTest({
    self: { id: 'host-local', name: 'local-mac' },
    hosts: [{ id: 'host-remote', name: 'remote-vm', state: 'connected' }],
  });
  localStorage.clear();
  resetArtifactSharesForTest();
  resetPlanStoreForTest();
  mocks.workflow.mockReset();
  mocks.actApi.mockReset();
  mocks.invoke.mockReset();
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  resetArtifactSharesForTest();
  resetPlanStoreForTest();
  vi.unstubAllGlobals();
});

describe('Share discoverability (⌘K, tab context menu, clearer trigger)', () => {
  it('opens SharePopover from ⌘K for the active file, plan, standalone brief, and inline brief', async () => {
    const owner = makeThread('owner');
    const plan = makeArtifact('plan-1', 'plan', { title: 'Rollout Plan' });
    const brief = makeArtifact('brief-1', 'brief', { title: 'Weekly Brief' });
    const inlineBrief = makeArtifact('brief-2', 'brief', { title: 'Daily Digest' });
    const filePath = '/repo/notes.md';
    const fileTabId = `file:${fileKey('/repo', filePath)}`;
    installMocks([plan, brief, inlineBrief]);

    await renderHarness({
      thread: owner,
      threads: [owner],
      workspace: {
        active: fileTabId,
        tabs: [
          { id: fileTabId, kind: 'file', path: filePath, cwd: '/repo', host: null },
          {
            id: 'plan:plan-1',
            kind: 'plan',
            artifactId: 'plan-1',
            threadId: 'owner',
            artifactKind: 'plan',
          },
          {
            id: 'plan:brief-1',
            kind: 'plan',
            artifactId: 'brief-1',
            threadId: 'owner',
            artifactKind: 'brief',
          },
          { id: 'briefs', kind: 'briefs', briefId: 'brief-2', briefThreadId: 'owner' },
        ],
      },
    });

    const cases: Array<{ tabId: string; kind: string; ref: string }> = [
      { tabId: fileTabId, kind: 'file', ref: filePath },
      { tabId: 'plan:plan-1', kind: 'plan', ref: 'plan-1' },
      { tabId: 'plan:brief-1', kind: 'brief', ref: 'brief-1' },
      { tabId: 'briefs', kind: 'brief', ref: 'brief-2' },
    ];

    for (const item of cases) {
      await selectTab(item.tabId);
      await openPalette();
      await typeInPalette('share');
      const shareOption = paletteCommandOption('Share');
      expect(shareOption, `⌘K Share missing for ${item.kind}`).toBeDefined();

      await act(async () => {
        shareOption!.click();
      });
      expect(
        document.body.querySelector('.share-popover[role="dialog"]'),
        `SharePopover did not open for ${item.kind}`,
      ).not.toBeNull();

      await act(async () => {
        popoverButton('Create link')!.click();
      });
      const last = createdShares.at(-1);
      expect(last?.input).toMatchObject({ targetKind: item.kind, targetRef: item.ref });

      // Escape closes popover cleanly before the next artifact case.
      await act(async () => {
        window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
      });
      expect(document.body.querySelector('.share-popover')).toBeNull();
    }
  });

  it('keeps SharePopover open when ⌘K Share is triggered while it is already open', async () => {
    const owner = makeThread('owner');
    const brief = makeArtifact('brief-open', 'brief');
    installMocks([brief]);

    await renderHarness({
      thread: owner,
      threads: [owner],
      workspace: {
        active: 'plan:brief-open',
        tabs: [
          {
            id: 'plan:brief-open',
            kind: 'plan',
            artifactId: 'brief-open',
            threadId: 'owner',
            artifactKind: 'brief',
          },
        ],
      },
    });

    await openPalette();
    await typeInPalette('share');
    await act(async () => paletteCommandOption('Share')!.click());
    expect(document.body.querySelector('.share-popover[role="dialog"]')).not.toBeNull();

    // Opening ⌘K via button/shortcut and running Share again keeps the popover open.
    await openPalette();
    await typeInPalette('share');
    await act(async () => paletteCommandOption('Share')!.click());
    expect(document.body.querySelector('.share-popover[role="dialog"]')).not.toBeNull();
  });

  it('opens SharePopover for the right artifact from the workspace tab context menu on active and inactive tabs', async () => {
    const owner = makeThread('owner');
    const plan = makeArtifact('plan-menu', 'plan', { title: 'Menu Plan' });
    const brief = makeArtifact('brief-menu', 'brief', { title: 'Menu Brief' });
    const inlineBrief = makeArtifact('brief-inline', 'brief', { title: 'Inline Brief' });
    const filePath = '/repo/readme.md';
    const fileTabId = `file:${fileKey('/repo', filePath)}`;
    installMocks([plan, brief, inlineBrief]);

    await renderHarness({
      thread: owner,
      threads: [owner],
      workspace: {
        active: 'work',
        tabs: [
          { id: 'work', kind: 'work' },
          { id: fileTabId, kind: 'file', path: filePath, cwd: '/repo', host: null },
          {
            id: 'plan:plan-menu',
            kind: 'plan',
            artifactId: 'plan-menu',
            threadId: 'owner',
            artifactKind: 'plan',
          },
          {
            id: 'plan:brief-menu',
            kind: 'plan',
            artifactId: 'brief-menu',
            threadId: 'owner',
            artifactKind: 'brief',
          },
          { id: 'briefs', kind: 'briefs', briefId: 'brief-inline', briefThreadId: 'owner' },
        ],
      },
    });

    // Non-shareable tab hides Share in both tab menu and ⌘K.
    await openTabMenu('work');
    expect(tabMenuItem('Share')).toBeUndefined();
    await openPalette();
    await typeInPalette('share');
    expect(paletteCommandOption('Share')).toBeUndefined();
    await act(async () => {
      window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
    });

    // Clicking Share on each inactive tab activates it and opens SharePopover for that exact artifact.
    const targets: Array<{ tabId: string; kind: string; ref: string }> = [
      { tabId: 'plan:plan-menu', kind: 'plan', ref: 'plan-menu' },
      { tabId: 'plan:brief-menu', kind: 'brief', ref: 'brief-menu' },
      { tabId: fileTabId, kind: 'file', ref: filePath },
      { tabId: 'briefs', kind: 'brief', ref: 'brief-inline' },
    ];
    for (const target of targets) {
      await openTabMenu(target.tabId);
      const item = tabMenuItem('Share');
      expect(item, `tab menu Share missing for ${target.tabId}`).toBeDefined();
      await act(async () => {
        item!.click();
      });
      await act(async () => {
        await Promise.resolve();
      });

      expect(container.querySelector<HTMLElement>('.editor-tab.active')?.dataset.tab).toBe(
        target.tabId,
      );
      expect(document.body.querySelector('.share-popover[role="dialog"]')).not.toBeNull();
      await act(async () => {
        popoverButton('Create link')!.click();
      });
      expect(createdShares.at(-1)?.input).toMatchObject({
        targetKind: target.kind,
        targetRef: target.ref,
      });
      await act(async () => {
        window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
      });
      expect(document.body.querySelector('.share-popover')).toBeNull();
    }
  });

  it('reveals a collapsed takeover pane when Share is chosen from the tab context menu, and hides ⌘K Share while hidden', async () => {
    const owner = makeThread('owner');
    const brief = makeArtifact('brief-takeover', 'brief');
    const revealSpy = vi.fn();
    installMocks([brief]);

    await renderHarness({
      thread: owner,
      threads: [owner],
      initialVisible: false,
      onReveal: revealSpy,
      workspace: {
        active: 'plan:brief-takeover',
        tabs: [
          {
            id: 'plan:brief-takeover',
            kind: 'plan',
            artifactId: 'brief-takeover',
            threadId: 'owner',
            artifactKind: 'brief',
          },
        ],
      },
    });

    // While pane is hidden, ⌘K does not offer Share.
    await openPalette();
    await typeInPalette('share');
    expect(paletteCommandOption('Share')).toBeUndefined();
    await act(async () => {
      window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
    });

    // Choosing Share from the visible tab strip reveals the pane and opens SharePopover.
    await openTabMenu('plan:brief-takeover');
    await act(async () => tabMenuItem('Share')!.click());
    expect(revealSpy).toHaveBeenCalledOnce();
    expect(document.body.querySelector('.share-popover[role="dialog"]')).not.toBeNull();
  });

  it('hides Share everywhere (button, tab menu, ⌘K) in shared-client windows with zero share RPCs', async () => {
    const owner = makeThread('owner');
    const brief = makeArtifact('brief-sc', 'brief');
    const filePath = '/repo/doc.md';
    const fileTabId = `file:${fileKey('/repo', filePath)}`;
    installMocks([brief]);

    await renderHarness({
      thread: owner,
      threads: [owner],
      sharedClient: true,
      workspace: {
        active: 'plan:brief-sc',
        tabs: [
          {
            id: 'plan:brief-sc',
            kind: 'plan',
            artifactId: 'brief-sc',
            threadId: 'owner',
            artifactKind: 'brief',
          },
          { id: fileTabId, kind: 'file', path: filePath, cwd: '/repo', host: null },
        ],
      },
    });

    expect(container.querySelector('.share-trigger-button')).toBeNull();
    await openTabMenu('plan:brief-sc');
    expect(tabMenuItem('Share')).toBeUndefined();
    await openTabMenu(fileTabId);
    expect(tabMenuItem('Share')).toBeUndefined();
    await openPalette();
    await typeInPalette('share');
    expect(paletteCommandOption('Share')).toBeUndefined();
    expect(shareRpcCalls()).toHaveLength(0);
  });

  it('hides ⌘K and tab menu Share on private, restricted, withheld, and deleted threads with zero share RPCs', async () => {
    const privateOwner = makeThread('priv', { flags: ['private'] });
    const restrictedOwner = makeThread('restr', { flags: ['restricted'] });
    const deletedOwner = makeThread('gone', { deleted: true });
    const privateBrief = makeArtifact('brief-priv', 'brief', { threadId: 'priv' });
    const restrictedPlan = makeArtifact('plan-restr', 'plan', { threadId: 'restr' });
    const withheldBrief = makeArtifact('brief-withheld', 'brief', { threadId: 'withheld-owner' });
    const deletedBrief = makeArtifact('brief-deleted', 'brief', { threadId: 'gone' });
    const filePath = '/repo/secret.md';
    const fileTabId = `file:${fileKey('/repo', filePath)}`;
    installMocks([privateBrief, restrictedPlan, withheldBrief, deletedBrief]);

    await renderHarness({
      thread: privateOwner,
      threads: [privateOwner, restrictedOwner, deletedOwner],
      workspace: {
        active: fileTabId,
        tabs: [
          { id: fileTabId, kind: 'file', path: filePath, cwd: '/repo', host: null },
          {
            id: 'plan:brief-priv',
            kind: 'plan',
            artifactId: 'brief-priv',
            threadId: 'priv',
            artifactKind: 'brief',
          },
          {
            id: 'plan:plan-restr',
            kind: 'plan',
            artifactId: 'plan-restr',
            threadId: 'restr',
            artifactKind: 'plan',
          },
          {
            id: 'plan:brief-withheld',
            kind: 'plan',
            artifactId: 'brief-withheld',
            threadId: 'withheld-owner',
            artifactKind: 'brief',
          },
          {
            id: 'plan:brief-deleted',
            kind: 'plan',
            artifactId: 'brief-deleted',
            threadId: 'gone',
            artifactKind: 'brief',
          },
        ],
      },
    });

    for (const tabId of [
      fileTabId,
      'plan:brief-priv',
      'plan:plan-restr',
      'plan:brief-withheld',
      'plan:brief-deleted',
    ]) {
      await openTabMenu(tabId);
      expect(tabMenuItem('Share'), `Share must be hidden in tab menu for ${tabId}`).toBeUndefined();
    }

    await openPalette();
    await typeInPalette('share');
    expect(paletteCommandOption('Share')).toBeUndefined();
    expect(shareRpcCalls()).toHaveLength(0);

    // Restricted flag keeps ShareTrigger disabled with clear tooltip.
    await selectTab('plan:plan-restr');
    const restrictedTrigger = container.querySelector<HTMLButtonElement>(
      '.document-file-actions button.share-trigger-button',
    );
    expect(restrictedTrigger?.disabled).toBe(true);
    expect(restrictedTrigger?.title).toBe('Restricted threads cannot be shared');
    expect(shareRpcCalls()).toHaveLength(0);
  });

  it('hides ⌘K and tab menu Share on unsupported remote computers, trashed artifacts, new plans, and Briefs list', async () => {
    const remoteOwner = makeThread('remote-owner', { host: 'host-remote' });
    const localOwner = makeThread('local-owner');
    const remoteBrief = makeArtifact('brief-remote', 'brief', {
      threadId: 'remote-owner',
      host: 'host-remote',
    });
    const remotePlan = makeArtifact('plan-remote', 'plan', { threadId: 'remote-owner' });
    const trashedPlan = makeArtifact('plan-trashed', 'plan', {
      threadId: 'local-owner',
      trashed: true,
    });
    const remoteFile = '/srv/app.md';
    const remoteFileId = `file:${fileKey('/srv', remoteFile, 'host-remote')}`;
    installMocks([remoteBrief, remotePlan, trashedPlan]);

    await renderHarness({
      thread: remoteOwner,
      threads: [remoteOwner, localOwner],
      workspace: {
        active: remoteFileId,
        tabs: [
          { id: remoteFileId, kind: 'file', path: remoteFile, cwd: '/srv', host: 'host-remote' },
          {
            id: 'plan:brief-remote',
            kind: 'plan',
            artifactId: 'brief-remote',
            threadId: 'remote-owner',
            artifactKind: 'brief',
          },
          {
            id: 'plan:plan-remote',
            kind: 'plan',
            artifactId: 'plan-remote',
            threadId: 'remote-owner',
            artifactKind: 'plan',
          },
          {
            id: 'plan:plan-trashed',
            kind: 'plan',
            artifactId: 'plan-trashed',
            threadId: 'local-owner',
            artifactKind: 'plan',
          },
          { id: 'new-plan:local-owner', kind: 'new-plan', threadId: 'local-owner' },
          { id: 'briefs', kind: 'briefs' },
        ],
      },
    });

    for (const tabId of [
      remoteFileId,
      'plan:brief-remote',
      'plan:plan-remote',
      'plan:plan-trashed',
      'new-plan:local-owner',
      'briefs',
    ]) {
      await openTabMenu(tabId);
      expect(tabMenuItem('Share'), `Share must be hidden in tab menu for ${tabId}`).toBeUndefined();
    }

    await openPalette();
    await typeInPalette('share');
    expect(paletteCommandOption('Share')).toBeUndefined();
    expect(shareRpcCalls()).toHaveLength(0);
  });

  it('renders a visible Share label and artifact-specific tooltip on ShareTrigger', async () => {
    const activeShare = makeShare({
      id: 'share-live',
      targetKind: 'brief',
      targetRef: 'brief-live',
      title: 'Live Brief',
      url: 'https://share.example.test/b/live',
      liveSync: true,
    });
    installMocks([], [activeShare]);

    await act(async () => {
      root.render(
        <KeyConfig value={defaultConfig}>
          <DaemonCapabilities value={[]}>
            <div>
              <div data-unshared="">
                <ShareTrigger
                  threadId="owner"
                  targetKind="file"
                  targetRef="/repo/a.md"
                  cwd="/repo"
                  title="a.md"
                />
              </div>
              <div data-live="">
                <ShareTrigger
                  threadId="owner"
                  targetKind="brief"
                  targetRef="brief-live"
                  title="Live Brief"
                />
              </div>
            </div>
          </DaemonCapabilities>
        </KeyConfig>,
      );
    });

    const unsharedBtn = container.querySelector<HTMLButtonElement>(
      '[data-unshared] button.share-trigger-button[aria-label="Share"]',
    )!;
    expect(unsharedBtn.textContent?.trim()).toBe('Share');
    expect(unsharedBtn.title).toBe('Share file link');

    const liveBtn = container.querySelector<HTMLButtonElement>(
      '[data-live] button.share-trigger-button[aria-label="Share"]',
    )!;
    expect(liveBtn.textContent?.trim()).toBe('Share');
    expect(liveBtn.title).toBe('Shared (Live sync on) — copy or manage');
  });

  it('keeps tab-switch active/pending share UI signals isolated from unrelated share-data subscribers', async () => {
    installMocks([]);
    let renders = 0;
    function AllSharesProbe() {
      renders += 1;
      useAllArtifactShares(true);
      return null;
    }

    await act(async () => {
      root.render(<AllSharesProbe />);
    });
    const baseline = renders;

    await act(async () => {
      setActiveShareKey('brief:b-1');
      requestShareOpen('brief:b-1');
      setActiveShareKey('plan:p-1');
      setActiveShareKey(null);
    });
    expect(renders).toBe(baseline);
  });

  it('disables FileEditor ShareTrigger on a deleted owning thread with zero share RPCs', async () => {
    const deletedOwner = makeThread('deleted-owner', { deleted: true });
    const filePath = '/repo/deleted.md';
    const fileTabId = `file:${fileKey('/repo', filePath)}`;
    installMocks([]);

    await renderHarness({
      thread: deletedOwner,
      threads: [deletedOwner],
      workspace: {
        active: fileTabId,
        tabs: [{ id: fileTabId, kind: 'file', path: filePath, cwd: '/repo', host: null }],
      },
    });

    const trigger = container.querySelector<HTMLButtonElement>(
      '.document-file-actions button.share-trigger-button[aria-label="Share"]',
    );
    expect(trigger?.disabled).toBe(true);
    expect(trigger?.title).toBe('Deleted threads cannot be shared');
    await openTabMenu(fileTabId);
    expect(tabMenuItem('Share')).toBeUndefined();
    expect(shareRpcCalls()).toHaveLength(0);
  });

  it('resolves plan owner from newer summary metadata so a delegated private plan hides Share', async () => {
    const publicOwner = makeThread('pub-owner');
    const privateOwner = makeThread('priv-owner', { flags: ['private'] });
    const stalePlan = makeArtifact('plan-delegated', 'plan', {
      threadId: 'pub-owner',
      revision: 1,
    });
    const newerPrivateSummary = makeArtifact('plan-delegated', 'plan', {
      threadId: 'priv-owner',
      revision: 2,
    });
    installMocks([stalePlan]);
    mocks.workflow.mockImplementation(async (_threadId, operation, input = {}) => {
      if (operation === 'plan' && input.id === 'plan-delegated') return stalePlan;
      if (operation === 'plans') {
        return { plans: [newerPrivateSummary], threads: [publicOwner, privateOwner], warps: [] };
      }
      if (operation === 'share_providers') return { providers: [PROVIDER] };
      if (operation === 'share_list') return { shares: [] };
      return {};
    });

    await renderHarness({
      thread: publicOwner,
      threads: [publicOwner, privateOwner],
      workspace: {
        active: 'plans',
        tabs: [
          { id: 'plans', kind: 'plans' },
          {
            id: 'plan:plan-delegated',
            kind: 'plan',
            artifactId: 'plan-delegated',
            threadId: 'pub-owner',
            artifactKind: 'plan',
          },
        ],
      },
    });

    await selectTab('plan:plan-delegated');
    await openTabMenu('plan:plan-delegated');
    expect(tabMenuItem('Share')).toBeUndefined();
    await openPalette();
    await typeInPalette('share');
    expect(paletteCommandOption('Share')).toBeUndefined();
    expect(shareRpcCalls()).toHaveLength(0);
  });

  it('drops a missed open request on a hidden pane so it never fires on a later remount', async () => {
    installMocks([]);
    function HiddenPaneProbe({ hidden, nonce }: { hidden: boolean; nonce: number }) {
      return (
        <KeyConfig value={defaultConfig}>
          <DaemonCapabilities value={[]}>
            <div className="app" data-right={hidden ? 'hidden' : 'shown'}>
              <ShareTrigger
                key={nonce}
                threadId="owner"
                targetKind="brief"
                targetRef="brief-missed"
                title="Missed Brief"
              />
            </div>
          </DaemonCapabilities>
        </KeyConfig>
      );
    }

    await act(async () => {
      root.render(<HiddenPaneProbe hidden={true} nonce={1} />);
    });
    await act(async () => {
      requestShareOpen('brief:brief-missed');
    });
    expect(document.body.querySelector('.share-popover')).toBeNull();

    // Unhiding and remounting ShareTrigger later must NOT replay the missed open request.
    await act(async () => {
      root.render(<HiddenPaneProbe hidden={false} nonce={2} />);
    });
    expect(document.body.querySelector('.share-popover')).toBeNull();
  });

  it('enables ⌘K and tab menu Share for supported remote personal computers when both daemons advertise peer_artifact_shares', async () => {
    setHostsForTest({
      self: { id: 'host-local', name: 'local-box' },
      hosts: [
        {
          id: 'host-remote',
          name: 'remote-box',
          state: 'connected',
          daemon: { host: 'host-remote', capabilities: [PEER_ARTIFACT_SHARES_CAPABILITY] },
        },
      ],
      config: { defaultHost: '', hosts: [] },
    });
    const remoteOwner = makeThread('remote-owner', { host: 'host-remote' });
    const remoteBrief = makeArtifact('brief-remote', 'brief', {
      threadId: 'remote-owner',
      host: 'host-remote',
    });
    installMocks([remoteBrief]);

    await renderHarness({
      thread: remoteOwner,
      threads: [remoteOwner],
      capabilities: [PEER_ARTIFACT_SHARES_CAPABILITY],
      workspace: {
        active: 'plan:brief-remote',
        tabs: [
          {
            id: 'plan:brief-remote',
            kind: 'plan',
            artifactId: 'brief-remote',
            threadId: 'remote-owner',
            artifactKind: 'brief',
          },
        ],
      },
    });

    await openTabMenu('plan:brief-remote');
    expect(tabMenuItem('Share')).toBeDefined();

    await openPalette();
    await typeInPalette('share');
    expect(paletteCommandOption('Share')).toBeDefined();
  });

  it('hides ⌘K and tab menu Share when local hub supports peer_artifact_shares but the remote computer is legacy, offline, or shared', async () => {
    for (const hostEntry of [
      {
        id: 'host-remote',
        name: 'legacy-box',
        state: 'connected' as const,
        daemon: { host: 'host-remote', capabilities: [] },
      },
      {
        id: 'host-remote',
        name: 'offline-box',
        state: 'reconnecting' as const,
        daemon: { host: 'host-remote', capabilities: [PEER_ARTIFACT_SHARES_CAPABILITY] },
      },
      {
        id: 'host-remote',
        name: 'shared-box',
        state: 'connected' as const,
        shared: true,
        daemon: {
          host: 'host-remote',
          shared: true,
          capabilities: [PEER_ARTIFACT_SHARES_CAPABILITY],
        },
      },
    ]) {
      await act(async () => {
        root.render(null);
      });
      resetArtifactSharesForTest();
      localStorage.clear();
      mocks.workflow.mockClear();
      setHostsForTest({
        self: { id: 'host-local', name: 'local-box' },
        hosts: [hostEntry],
        config: { defaultHost: '', hosts: [] },
      });
      const remoteOwner = makeThread('remote-owner', { host: 'host-remote' });
      const remoteBrief = makeArtifact('brief-remote', 'brief', {
        threadId: 'remote-owner',
        host: 'host-remote',
      });
      installMocks([remoteBrief]);

      await renderHarness({
        thread: remoteOwner,
        threads: [remoteOwner],
        capabilities: [PEER_ARTIFACT_SHARES_CAPABILITY],
        workspace: {
          active: 'plan:brief-remote',
          tabs: [
            {
              id: 'plan:brief-remote',
              kind: 'plan',
              artifactId: 'brief-remote',
              threadId: 'remote-owner',
              artifactKind: 'brief',
            },
          ],
        },
      });

      await openTabMenu('plan:brief-remote');
      expect(tabMenuItem('Share'), `Share must be hidden for ${hostEntry.name}`).toBeUndefined();
      await openPalette();
      await typeInPalette('share');
      expect(
        paletteCommandOption('Share'),
        `⌘K Share must be hidden for ${hostEntry.name}`,
      ).toBeUndefined();
      expect(shareRpcCalls()).toHaveLength(0);
    }
  });
});
