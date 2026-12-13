// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  deleteByoShareProvider,
  resetArtifactSharesForTest,
  saveByoShareProvider,
  SHARES_CHANGED_EVENT,
  type ByoHttpProviderView,
  type ShareProviderInfo,
} from '../src/artifactShares';
import { ByoShareSettings, validateByoHttpUrl } from '../src/ByoShareSettings';
import { DaemonCapabilities } from '../src/hooks';
import { Settings } from '../src/Settings';
import { ShareTrigger } from '../src/SharePopover';
import { defaultConfig } from '../src/types';
import type { Updates } from '../src/UpdateControls';

const mocks = vi.hoisted(() => {
  const eventHandlers = new Map<string, Set<(event: { payload: unknown }) => void>>();
  return {
    eventHandlers,
    workflow:
      vi.fn<
        (threadId: string, operation: string, input?: Record<string, unknown>) => Promise<unknown>
      >(),
    backend: vi.fn<(method: string, params?: Record<string, unknown>) => Promise<unknown>>(),
    actApi: vi.fn<(action: unknown) => Promise<unknown>>(),
    invoke: vi.fn<(command: string, args?: Record<string, unknown>) => Promise<unknown>>(),
  };
});

vi.mock('@tauri-apps/api/core', () => ({ invoke: mocks.invoke }));
vi.mock('@tauri-apps/api/event', () => ({
  listen: vi.fn(async (name: string, handler: (event: { payload: unknown }) => void) => {
    let set = mocks.eventHandlers.get(name);
    if (!set) {
      set = new Set();
      mocks.eventHandlers.set(name, set);
    }
    set.add(handler);
    return () => {
      set?.delete(handler);
    };
  }),
  emit: vi.fn(async () => {}),
}));
vi.mock('../src/api', () => ({
  workflow: mocks.workflow,
  backend: mocks.backend,
  act: mocks.actApi,
  isLinkError: () => false,
}));
vi.mock('../src/WorkingFolder', () => ({ WorkingFolder: () => null }));
vi.mock('../src/EditorFontSetting', () => ({ EditorFontSetting: () => null }));
vi.mock('../src/WorktreeSettings', () => ({ WorktreeSettings: () => null }));
vi.mock('../src/PhoneSettings', () => ({ PhoneSettings: () => null }));
vi.mock('../src/HostsSettings', () => ({ HostsSettings: () => null }));

function emitEvent(name: string, payload: unknown) {
  for (const handler of [...(mocks.eventHandlers.get(name) ?? [])]) {
    handler({ payload });
  }
}

function setInputValue(input: HTMLInputElement, value: string) {
  Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, value);
  input.dispatchEvent(new Event('input', { bubbles: true }));
}

function inputByLabel(root: ParentNode, text: string): HTMLInputElement {
  const label = [...root.querySelectorAll('label')].find(
    (el) => el.querySelector('span')?.textContent?.trim() === text,
  );
  if (!label) throw new Error(`Missing label ${text}`);
  const input = label.querySelector('input');
  if (!input) throw new Error(`Missing input for label ${text}`);
  return input;
}

function buttonByText(root: ParentNode, text: string): HTMLButtonElement | undefined {
  return [...root.querySelectorAll<HTMLButtonElement>('button')].find(
    (btn) => btn.textContent?.trim() === text,
  );
}

const dummyUpdates: Updates = {
  status: null,
  open: false,
  setOpen: vi.fn(),
  dismiss: vi.fn(),
  saving: false,
  phase: 'idle',
  progress: null,
  busy: false,
  changingChannel: false,
  checking: false,
  checked: false,
  error: '',
  check: vi.fn(),
  setChannel: vi.fn(),
  install: vi.fn(),
  checksEnded: 0,
  failure: { shown: null, dismiss: vi.fn() },
  goingBack: null,
  goBack: vi.fn(),
  cancelGoBack: vi.fn(),
  restart: {
    sequence: null,
    failure: null,
    start: vi.fn(),
    cancel: vi.fn(),
    clearFailure: vi.fn(),
  },
};

const SAVED_PROVIDER: ByoHttpProviderView = {
  id: 'team-srv',
  kind: 'http',
  label: 'Team Server',
  url: 'https://shares.example.com',
  authHeader: 'Authorization',
  authScheme: 'Bearer',
  authGated: true,
  audienceLabel: 'Engineering',
  effectiveAudienceLabel: 'Engineering',
  hasSecret: true,
};

let container: HTMLDivElement;
let root: Root;

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  resetArtifactSharesForTest();
  mocks.eventHandlers.clear();
  mocks.workflow.mockReset();
  mocks.backend.mockReset();
  mocks.actApi.mockReset();
  mocks.invoke.mockReset();
  mocks.backend.mockResolvedValue({ models: [], errors: [], sounds: [] });
  mocks.actApi.mockResolvedValue(undefined);
  Element.prototype.scrollIntoView = vi.fn();
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => {
    root.unmount();
  });
  container.remove();
  resetArtifactSharesForTest();
  vi.unstubAllGlobals();
});

async function renderNode(node: React.ReactNode) {
  await act(async () => {
    root.render(node);
  });
}

describe('ByoShareSettings and live share-sheet refresh', () => {
  it('validates HTTPS-only URLs (allowing loopback HTTP) and rejects credentials, query, and fragment', () => {
    for (const bad of [
      '',
      'http://example.com',
      'http://evil.localhost.example.com',
      'https://u:p@example.com',
      'https://example.com?a=1',
      'https://example.com#frag',
      'https://example.com/with space',
      'https://example.com/\u00a0nbsp',
      'https://example.com/\u0085nel',
    ]) {
      expect(validateByoHttpUrl(bad), bad).not.toBeNull();
    }
    for (const ok of [
      'https://shares.example.com',
      'https://shares.example.com/api/v1',
      'http://127.0.0.1:8787',
      'http://localhost:8787',
      'http://[::1]:8787',
    ]) {
      expect(validateByoHttpUrl(ok), ok).toBeNull();
    }
  });

  it('supports add, draft test, edit, saved-row test + retry, and remove (with active-share guidance)', async () => {
    let list: ByoHttpProviderView[] = [];
    let rowTestCalls = 0;
    let blockDelete = true;

    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_providers') return { providers: [] };
      if (op !== 'share_byo') return {};
      const action = input?.action;
      if (action === 'list') return { providers: list };
      if (action === 'test') {
        if (input?.id) {
          rowTestCalls += 1;
          if (rowTestCalls === 1) throw new Error('Share endpoint returned HTTP 503');
          return { ok: true, status: 200 };
        }
        return { ok: true, status: 200 };
      }
      if (action === 'create' || action === 'save') {
        const cfg = input?.config as Record<string, unknown>;
        const view: ByoHttpProviderView = {
          id: String(cfg.id),
          kind: 'http',
          label: String(cfg.label),
          url: String(cfg.url),
          authHeader: String(cfg.authHeader ?? 'Authorization'),
          authScheme: String(cfg.authScheme ?? 'Bearer'),
          authGated: Boolean(cfg.authGated),
          audienceLabel: (cfg.audienceLabel as string | null) ?? null,
          effectiveAudienceLabel:
            (cfg.audienceLabel as string | null) ||
            (cfg.authGated ? 'Restricted' : 'Anyone with the link'),
          hasSecret:
            input?.secret === ''
              ? false
              : typeof input?.secret === 'string' && input.secret.length > 0
                ? true
                : (list.find((p) => p.id === cfg.id)?.hasSecret ?? false),
        };
        list = [...list.filter((p) => p.id !== view.id), view];
        return { provider: view, providers: list };
      }
      if (action === 'delete') {
        if (blockDelete) {
          throw new Error(
            'Revoke active or pending shares for provider "team-srv" before deleting it',
          );
        }
        list = list.filter((p) => p.id !== input?.id);
        return { deleted: input?.id, providers: list };
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    expect(container.textContent).toContain('computer');
    expect(container.textContent?.toLowerCase()).not.toContain('node');
    expect(container.textContent).toContain('No custom HTTP share destinations configured');

    // Open Add form and check client-side ID/label/HTTPS validation before draft Test.
    await act(async () => {
      buttonByText(container, 'Add destination')!.click();
    });
    await act(async () => {
      setInputValue(inputByLabel(container, 'Base URL'), 'https://shares.example.com');
    });
    await act(async () => {
      buttonByText(container, 'Test connection')!.click();
    });
    expect(container.textContent).toContain('Provider ID is required.');
    await act(async () => {
      setInputValue(inputByLabel(container, 'Provider ID'), 'team-srv');
    });
    await act(async () => {
      buttonByText(container, 'Test connection')!.click();
    });
    expect(container.textContent).toContain('Label is required.');
    await act(async () => {
      setInputValue(inputByLabel(container, 'Label'), 'Team Server');
      setInputValue(inputByLabel(container, 'Base URL'), 'http://example.com');
    });
    await act(async () => {
      buttonByText(container, 'Test connection')!.click();
    });
    expect(container.textContent).toContain('HTTPS');
    expect(inputByLabel(container, 'Label').value).toBe('Team Server');
    expect(
      mocks.workflow.mock.calls.some(([, op, inp]) => op === 'share_byo' && inp?.action === 'test'),
    ).toBe(false);

    // Fix URL to loopback HTTP, run draft Test, then Save with token.
    await act(async () => {
      setInputValue(inputByLabel(container, 'Base URL'), 'http://127.0.0.1:8787');
      setInputValue(inputByLabel(container, 'Auth header'), 'X-Share-Key');
      setInputValue(inputByLabel(container, 'Auth scheme'), '');
      inputByLabel(container, 'Auth-gated endpoint').click();
      setInputValue(inputByLabel(container, 'Audience label'), 'Engineering');
      setInputValue(inputByLabel(container, 'Token'), 'secret-tok-123');
    });
    // Uncontrolled password input never writes the token into the DOM `value` attribute or innerHTML.
    expect(inputByLabel(container, 'Token').getAttribute('value')).toBeNull();
    expect(container.innerHTML).not.toContain('secret-tok-123');
    await act(async () => {
      buttonByText(container, 'Test connection')!.click();
    });
    expect(container.textContent).toContain('Connected (HTTP 200)');
    expect(mocks.workflow).toHaveBeenCalledWith('', 'share_byo', {
      action: 'test',
      config: {
        id: 'team-srv',
        label: 'Team Server',
        url: 'http://127.0.0.1:8787',
        authHeader: 'X-Share-Key',
        authScheme: '',
        authGated: true,
        audienceLabel: 'Engineering',
      },
      secret: 'secret-tok-123',
    });

    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    expect(container.textContent).toContain('Team Server');
    expect(container.textContent).toContain('team-srv');
    expect(container.textContent).toContain('Engineering');
    expect(container.textContent).toContain('Token saved');
    expect(container.textContent).not.toContain('secret-tok-123');

    // Saved row Test fails first -> shows error + Retry -> Retry succeeds with HTTP 200.
    const row = container.querySelector<HTMLElement>('[data-byo-provider="team-srv"]')!;
    await act(async () => {
      buttonByText(row, 'Test')!.click();
    });
    expect(row.textContent).toContain('HTTP 503');
    expect(buttonByText(row, 'Retry')).toBeDefined();
    await act(async () => {
      buttonByText(row, 'Retry')!.click();
    });
    expect(row.textContent).toContain('Connected (HTTP 200)');

    // Editing and saving clears stale saved-row test status (Nit #10).
    await act(async () => {
      buttonByText(row, 'Edit')!.click();
    });
    await act(async () => {
      setInputValue(inputByLabel(container, 'Label'), 'Team Server Updated');
    });
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    const updatedRow = container.querySelector<HTMLElement>('[data-byo-provider="team-srv"]')!;
    expect(updatedRow.textContent).toContain('Team Server Updated');
    expect(updatedRow.textContent).not.toContain('Connected (HTTP 200)');

    // Remove blocked by active shares displays actionable inline error pointing to Active Shares.
    await act(async () => {
      buttonByText(updatedRow, 'Remove')!.click();
    });
    expect(updatedRow.textContent).toContain('Active Shares above');

    // Unblock delete -> removes row cleanly.
    blockDelete = false;
    await act(async () => {
      buttonByText(updatedRow, 'Remove')!.click();
    });
    expect(container.querySelector('[data-byo-provider="team-srv"]')).toBeNull();
  });

  it('enforces write-only secret UX, Clear saved token, URL-change hint, and cancel/save clearing', async () => {
    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_providers') return { providers: [] };
      if (op === 'share_byo' && input?.action === 'list') return { providers: [SAVED_PROVIDER] };
      if (op === 'share_byo' && input?.action === 'save') {
        const updated: ByoHttpProviderView = {
          ...SAVED_PROVIDER,
          hasSecret: input.secret === '' ? false : true,
        };
        return { provider: updated, providers: [updated] };
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    await act(async () => {
      buttonByText(container, 'Edit')!.click();
    });

    const idInput = inputByLabel(container, 'Provider ID');
    const urlInput = inputByLabel(container, 'Base URL');
    const tokenInput = inputByLabel(container, 'Token');
    expect(idInput.disabled).toBe(true);
    expect(tokenInput.type).toBe('password');
    expect(tokenInput.getAttribute('autocomplete')).toBe('off');
    expect(tokenInput.getAttribute('spellcheck')).toBe('false');
    expect(tokenInput.value).toBe('');
    expect(container.textContent).toContain('Token saved — leave blank to keep');

    // Canonical-equivalent URL (trailing slash / host case) does NOT false-trigger token-clearing hint.
    await act(async () => {
      setInputValue(urlInput, 'https://SHARES.example.com/');
    });
    expect(container.textContent).not.toContain('Changing the URL clears the saved token');

    // Changing URL with blank token shows the exact token-clearing hint.
    await act(async () => {
      setInputValue(urlInput, 'https://moved.example.com');
    });
    expect(container.textContent).toContain(
      'Changing the URL clears the saved token; enter a token for the new URL if required.',
    );

    // Typing a new token hides the URL-change hint without writing DOM `value` attr; cancelling wipes it.
    await act(async () => {
      setInputValue(tokenInput, 'ephemeral-tok');
    });
    expect(tokenInput.getAttribute('value')).toBeNull();
    expect(container.innerHTML).not.toContain('ephemeral-tok');
    expect(container.textContent).not.toContain('Changing the URL clears the saved token');
    await act(async () => {
      buttonByText(container, 'Cancel')!.click();
    });
    expect(tokenInput.value).toBe('');

    // Reopening Edit shows empty password field; checking "Clear saved token" disables input & sends secret: "".
    await act(async () => {
      buttonByText(container, 'Edit')!.click();
    });
    expect(inputByLabel(container, 'Token').value).toBe('');
    const clearCheck = inputByLabel(container, 'Clear saved token');
    await act(async () => {
      setInputValue(inputByLabel(container, 'Token'), 'will-be-cleared');
    });
    await act(async () => {
      clearCheck.click();
    });
    expect(inputByLabel(container, 'Token').value).toBe('');
    expect(inputByLabel(container, 'Token').disabled).toBe(true);

    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    expect(mocks.workflow).toHaveBeenCalledWith(
      '',
      'share_byo',
      expect.objectContaining({ action: 'save', secret: '' }),
    );
    expect(container.textContent).toContain('No token');
  });

  it('preserves all form fields and focuses Provider ID on retired-ID error, and never blocks Save after failed Test', async () => {
    let failSaveAsRetired = true;
    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_providers') return { providers: [] };
      if (op === 'share_byo' && input?.action === 'list') return { providers: [] };
      if (op === 'share_byo' && input?.action === 'test') {
        throw new Error('Endpoint rejected credentials (HTTP 401)');
      }
      if (op === 'share_byo' && (input?.action === 'create' || input?.action === 'save')) {
        if (failSaveAsRetired) {
          throw new Error(
            'Provider "old-srv" is retired by forgotten shares; choose a new ID instead of re-adding it',
          );
        }
        const cfg = input.config as Record<string, unknown>;
        const view: ByoHttpProviderView = {
          ...SAVED_PROVIDER,
          id: String(cfg.id),
          label: String(cfg.label),
          url: String(cfg.url),
        };
        return { provider: view, providers: [view] };
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    await act(async () => {
      buttonByText(container, 'Add destination')!.click();
    });
    await act(async () => {
      setInputValue(inputByLabel(container, 'Provider ID'), 'old-srv');
      setInputValue(inputByLabel(container, 'Label'), 'Retired Attempt');
      setInputValue(inputByLabel(container, 'Base URL'), 'https://shares.example.com');
      setInputValue(inputByLabel(container, 'Token'), 'keep-this-tok');
    });

    // Failed draft Test connection MUST NOT disable or block Save.
    await act(async () => {
      buttonByText(container, 'Test connection')!.click();
    });
    expect(container.textContent).toContain('Endpoint rejected credentials (HTTP 401)');
    expect(buttonByText(container, 'Save')!.disabled).toBe(false);

    // Retired-ID Save error keeps all inputs intact and focuses Provider ID.
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    const idInput = inputByLabel(container, 'Provider ID');
    expect(document.activeElement).toBe(idInput);
    expect(idInput.value).toBe('old-srv');
    expect(inputByLabel(container, 'Label').value).toBe('Retired Attempt');
    expect(inputByLabel(container, 'Base URL').value).toBe('https://shares.example.com');
    expect(inputByLabel(container, 'Token').value).toBe('keep-this-tok');
    expect(container.textContent).toContain('is retired by forgotten shares');

    // Picking a new ID succeeds immediately even after the earlier failed Test!
    failSaveAsRetired = false;
    await act(async () => {
      setInputValue(idInput, 'new-srv');
    });
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    expect(container.textContent).toContain('new-srv');
  });

  it('shows inline config-load failure banner with working Retry button', async () => {
    let shouldFail = true;
    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_byo' && input?.action === 'list') {
        if (shouldFail) throw new Error('Reading share-providers.toml: file is readable by others');
        return { providers: [SAVED_PROVIDER] };
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    const alert = container.querySelector('[role="alert"]');
    expect(alert?.textContent).toContain('file is readable by others');
    const retry = buttonByText(container, 'Retry');
    expect(retry).toBeDefined();

    shouldFail = false;
    await act(async () => {
      retry!.click();
    });
    expect(container.textContent).toContain('Team Server');
    expect(container.querySelector('[role="alert"]')).toBeNull();
  });

  it('hides Custom Share Destinations in Settings when isSharedClient is true and shows it otherwise', async () => {
    mocks.workflow.mockImplementation(async (_tid, op) => {
      if (op === 'share_list') return { shares: [] };
      if (op === 'share_providers') return { providers: [] };
      if (op === 'share_byo') return { providers: [SAVED_PROVIDER] };
      return {};
    });

    await renderNode(
      <Settings
        config={defaultConfig}
        configPath="/fixture/config.toml"
        updates={dummyUpdates}
        chatgpt={{ status: null, phase: null, error: '', act: vi.fn() }}
        section={{ page: 'sharing' }}
        sharedClient={true}
        close={vi.fn()}
        fail={vi.fn()}
      />,
    );
    expect(container.querySelector('.settings-group[data-group="Active Shares"]')).not.toBeNull();
    expect(
      container.querySelector('.settings-group[data-group="Custom Share Destinations"]'),
    ).toBeNull();
    expect(mocks.workflow.mock.calls.some(([, op]) => op === 'share_byo')).toBe(false);

    await renderNode(
      <Settings
        config={defaultConfig}
        configPath="/fixture/config.toml"
        updates={dummyUpdates}
        chatgpt={{ status: null, phase: null, error: '', act: vi.fn() }}
        section={{ page: 'sharing' }}
        sharedClient={false}
        close={vi.fn()}
        fail={vi.fn()}
      />,
    );
    expect(
      container.querySelector('.settings-group[data-group="Custom Share Destinations"]'),
    ).not.toBeNull();
    expect(container.textContent).toContain('Team Server');
  });

  it('refreshes open SharePopover providers live when SHARES_CHANGED_EVENT carries providerId', async () => {
    const gistProvider: ShareProviderInfo = {
      id: 'github-gist',
      label: 'GitHub · Gist',
      audienceKind: 'anyone_with_link',
      audienceLabel: 'Anyone with the link',
      capabilities: {
        browserUrl: true,
        authGated: false,
        liveUpdates: true,
        offlineDurable: true,
        supportsEmailAcl: false,
      },
      status: { kind: 'ready' },
    };
    const byoProvider: ShareProviderInfo = {
      id: 'team-srv',
      label: 'Team Server',
      audienceKind: 'custom',
      audienceLabel: 'Engineering',
      capabilities: {
        browserUrl: true,
        authGated: true,
        liveUpdates: true,
        offlineDurable: true,
        supportsEmailAcl: false,
      },
      status: { kind: 'ready' },
    };
    let providers: ShareProviderInfo[] = [gistProvider];

    mocks.workflow.mockImplementation(async (_tid, op) => {
      if (op === 'share_providers') return { providers };
      if (op === 'share_list') return { shares: [] };
      return {};
    });

    await renderNode(
      <DaemonCapabilities value={[]}>
        <ShareTrigger threadId="thread-1" targetKind="brief" targetRef="brief-1" title="Brief" />
      </DaemonCapabilities>,
    );

    const trigger = container.querySelector<HTMLButtonElement>('.share-trigger-button')!;
    await act(async () => {
      trigger.click();
    });
    const dialog = document.body.querySelector<HTMLElement>('.share-popover')!;
    expect(dialog.textContent).toContain('GitHub · Gist');
    expect(dialog.textContent).not.toContain('Team Server');

    // Emit SHARES_CHANGED_EVENT with providerId -> SharePopover refreshes live without reopening!
    providers = [gistProvider, byoProvider];
    await act(async () => {
      emitEvent(SHARES_CHANGED_EVENT, { host: 'local-host', providerId: 'team-srv' });
    });
    expect(dialog.textContent).toContain('Team Server');
  });

  it('unlocks Provider ID, preserves fields and typed token, and focuses Provider ID on Edit-mode retired-ID error', async () => {
    let failRetired = true;
    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_byo' && input?.action === 'list') return { providers: [SAVED_PROVIDER] };
      if (op === 'share_byo' && (input?.action === 'create' || input?.action === 'save')) {
        if (failRetired) {
          throw new Error(
            'Provider "team-srv" is retired by forgotten shares; choose a new ID instead of changing its URL',
          );
        }
        const cfg = input.config as Record<string, unknown>;
        const view: ByoHttpProviderView = {
          ...SAVED_PROVIDER,
          id: String(cfg.id),
          label: String(cfg.label),
          url: String(cfg.url),
        };
        return { provider: view, providers: [SAVED_PROVIDER, view] };
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    await act(async () => {
      buttonByText(container, 'Edit')!.click();
    });
    expect(inputByLabel(container, 'Provider ID').disabled).toBe(true);
    await act(async () => {
      setInputValue(inputByLabel(container, 'Label'), 'Team Server Moved');
      setInputValue(inputByLabel(container, 'Base URL'), 'https://moved.example.com');
      setInputValue(inputByLabel(container, 'Token'), 'moved-secret-tok');
    });

    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    const idInput = inputByLabel(container, 'Provider ID');
    expect(idInput.disabled).toBe(false);
    expect(document.activeElement).toBe(idInput);
    expect(idInput.value).toBe('team-srv');
    expect(inputByLabel(container, 'Label').value).toBe('Team Server Moved');
    expect(inputByLabel(container, 'Base URL').value).toBe('https://moved.example.com');
    expect(inputByLabel(container, 'Token').value).toBe('moved-secret-tok');
    expect(inputByLabel(container, 'Token').getAttribute('value')).toBeNull();
    expect(container.textContent).toContain('is retired by forgotten shares');

    failRetired = false;
    await act(async () => {
      setInputValue(idInput, 'team-srv-v2');
    });
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    expect(mocks.workflow).toHaveBeenCalledWith(
      '',
      'share_byo',
      expect.objectContaining({
        action: 'create',
        config: expect.objectContaining({ id: 'team-srv-v2', url: 'https://moved.example.com' }),
        secret: 'moved-secret-tok',
      }),
    );
    expect(container.textContent).toContain('team-srv-v2');
  });

  it('shows clear daemon-update message without Retry loop on older daemons lacking share_byo', async () => {
    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_byo' && input?.action === 'list') {
        throw new Error('Unknown River Pilot operation: share_byo');
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    expect(container.textContent).toContain(
      "Update this computer's River Pilot daemon to manage custom share destinations.",
    );
    expect(container.textContent?.toLowerCase()).not.toContain('node');
    expect(buttonByText(container, 'Retry')).toBeUndefined();
  });

  it('keeps newly opened Edit B form intact when delayed Remove A finishes', async () => {
    const provA: ByoHttpProviderView = { ...SAVED_PROVIDER, id: 'srv-a', label: 'Server A' };
    const provB: ByoHttpProviderView = {
      ...SAVED_PROVIDER,
      id: 'srv-b',
      label: 'Server B',
      url: 'https://b.example.com',
    };
    let resolveDeleteA!: (val: unknown) => void;
    const deleteAPromise = new Promise((res) => {
      resolveDeleteA = res;
    });

    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_byo' && input?.action === 'list') return { providers: [provA, provB] };
      if (op === 'share_byo' && input?.action === 'delete' && input.id === 'srv-a') {
        return deleteAPromise;
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    const rowA = container.querySelector<HTMLElement>('[data-byo-provider="srv-a"]')!;
    const rowB = container.querySelector<HTMLElement>('[data-byo-provider="srv-b"]')!;

    // Open Edit A, start Remove A (in flight), then switch to Edit B and type a draft edit.
    await act(async () => {
      buttonByText(rowA, 'Edit')!.click();
    });
    await act(async () => {
      buttonByText(rowA, 'Remove')!.click();
    });
    await act(async () => {
      buttonByText(rowB, 'Edit')!.click();
    });
    await act(async () => {
      setInputValue(inputByLabel(container, 'Label'), 'Server B Draft');
    });

    // Resolve Remove A -> A disappears, while B's open editor and draft stay intact!
    await act(async () => {
      resolveDeleteA({ deleted: 'srv-a', providers: [provB] });
      await deleteAPromise;
    });
    expect(container.querySelector('[data-byo-provider="srv-a"]')).toBeNull();
    expect(inputByLabel(container, 'Provider ID').value).toBe('srv-b');
    expect(inputByLabel(container, 'Label').value).toBe('Server B Draft');
  });

  it('avoids wasted or duplicate share_providers refreshes on BYO save', async () => {
    let providerFetches = 0;
    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_providers') {
        providerFetches += 1;
        return { providers: [] };
      }
      if (op === 'share_list') return { shares: [] };
      if (op === 'share_byo' && input?.action === 'list') return { providers: [] };
      if (op === 'share_byo' && (input?.action === 'create' || input?.action === 'save')) {
        emitEvent(SHARES_CHANGED_EVENT, { host: 'local-host', providerId: 'team-srv' });
        return { provider: SAVED_PROVIDER, providers: [SAVED_PROVIDER] };
      }
      return {};
    });

    // 1. With no SharePopover / useShareProviders subscriber mounted, save makes 0 share_providers calls.
    await renderNode(<ByoShareSettings />);
    await act(async () => {
      buttonByText(container, 'Add destination')!.click();
    });
    await act(async () => {
      setInputValue(inputByLabel(container, 'Provider ID'), 'team-srv');
      setInputValue(inputByLabel(container, 'Label'), 'Team Server');
      setInputValue(inputByLabel(container, 'Base URL'), 'https://shares.example.com');
    });
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    expect(providerFetches).toBe(0);

    // 2. With SharePopover open and daemon emitting SHARES_CHANGED_EVENT during save, refreshes ONCE (not twice).
    await renderNode(
      <DaemonCapabilities value={[]}>
        <ShareTrigger threadId="thread-1" targetKind="brief" targetRef="brief-1" title="Brief" />
      </DaemonCapabilities>,
    );
    await act(async () => {
      container.querySelector<HTMLButtonElement>('.share-trigger-button')!.click();
    });
    providerFetches = 0;
    await act(async () => {
      await saveByoShareProvider(
        { id: 'team-srv', label: 'Team Server', url: 'https://shares.example.com' },
        undefined,
        true,
      );
    });
    expect(providerFetches).toBe(1);
  });

  it('scopes draft connection tests to the active draft and invalidates stale results on edit or switch', async () => {
    const provA: ByoHttpProviderView = { ...SAVED_PROVIDER, id: 'srv-a', label: 'Server A' };
    const provB: ByoHttpProviderView = {
      ...SAVED_PROVIDER,
      id: 'srv-b',
      label: 'Server B',
      url: 'https://b.example.com',
    };
    let resolveTestA!: (val: unknown) => void;
    let resolveTestB!: (val: unknown) => void;
    let testCalls = 0;

    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_byo' && input?.action === 'list') return { providers: [provA, provB] };
      if (op === 'share_byo' && input?.action === 'test') {
        testCalls += 1;
        if (testCalls === 1) {
          return new Promise((res) => {
            resolveTestA = res;
          });
        }
        if (testCalls === 2) {
          return new Promise((res) => {
            resolveTestB = res;
          });
        }
        return { ok: true, status: 200 };
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    const rowA = container.querySelector<HTMLElement>('[data-byo-provider="srv-a"]')!;
    const rowB = container.querySelector<HTMLElement>('[data-byo-provider="srv-b"]')!;

    // (a) Start draft test on A -> switch to Edit B and start test on B -> resolve A first.
    await act(async () => {
      buttonByText(rowA, 'Edit')!.click();
    });
    await act(async () => {
      buttonByText(container, 'Test connection')!.click();
    });
    expect(buttonByText(container, 'Testing…')).toBeDefined();

    await act(async () => {
      buttonByText(rowB, 'Edit')!.click();
    });
    expect(buttonByText(container, 'Test connection')).toBeDefined();
    await act(async () => {
      buttonByText(container, 'Test connection')!.click();
    });
    expect(buttonByText(container, 'Testing…')).toBeDefined();

    // Resolving A's stale probe must NOT show A's Connected status or clear B's busy state!
    await act(async () => {
      resolveTestA({ ok: true, status: 200 });
    });
    expect(container.textContent).not.toContain('Connected (HTTP 200)');
    expect(buttonByText(container, 'Testing…')).toBeDefined();

    // Resolving B's probe displays B's Connected (HTTP 204) result.
    await act(async () => {
      resolveTestB({ ok: true, status: 204 });
    });
    expect(container.textContent).toContain('Connected (HTTP 204)');

    // (b) Editing URL immediately clears the stale Connected pill.
    await act(async () => {
      setInputValue(inputByLabel(container, 'Base URL'), 'https://b-changed.example.com');
    });
    expect(container.textContent).not.toContain('Connected (HTTP 204)');

    // Run draft test again -> typing/changing Token immediately clears the stale Connected pill.
    await act(async () => {
      buttonByText(container, 'Test connection')!.click();
    });
    expect(container.textContent).toContain('Connected (HTTP 200)');
    await act(async () => {
      setInputValue(inputByLabel(container, 'Token'), 'new-tok');
    });
    expect(container.textContent).not.toContain('Connected (HTTP 200)');
  });

  it('rejects duplicate IDs in Add mode, sends action create vs save (no createOnly), and guides older daemons', async () => {
    const acme: ByoHttpProviderView = { ...SAVED_PROVIDER, id: 'acme', label: 'Acme' };
    let list: ByoHttpProviderView[] = [acme];
    let createMode: 'ok' | 'race' | 'old-daemon' = 'ok';

    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_byo' && input?.action === 'list') return { providers: list };
      if (op === 'share_byo' && (input?.action === 'create' || input?.action === 'save')) {
        if (input.action === 'create' && createMode === 'race') {
          throw new Error(
            'Share provider "raced-id" already exists; choose a new ID or edit the existing destination',
          );
        }
        if (input.action === 'create' && createMode === 'old-daemon') {
          throw new Error('Invalid share_byo request payload');
        }
        const cfg = input.config as Record<string, unknown>;
        const view: ByoHttpProviderView = {
          ...SAVED_PROVIDER,
          id: String(cfg.id).toLowerCase(),
          label: String(cfg.label),
          url: String(cfg.url),
        };
        list = [...list.filter((p) => p.id !== view.id), view];
        return { provider: view, providers: list };
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    await act(async () => {
      buttonByText(container, 'Add destination')!.click();
    });

    // Case-variant duplicate "Acme" is blocked client-side under Provider ID without calling daemon.
    await act(async () => {
      setInputValue(inputByLabel(container, 'Provider ID'), 'Acme');
      setInputValue(inputByLabel(container, 'Label'), 'Acme Dup');
      setInputValue(inputByLabel(container, 'Base URL'), 'https://dup.example.com');
    });
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    const idInput = inputByLabel(container, 'Provider ID');
    expect(document.activeElement).toBe(idInput);
    expect(container.textContent).toContain('already exists');
    expect(
      mocks.workflow.mock.calls.some(
        ([, op, inp]) => op === 'share_byo' && (inp?.action === 'create' || inp?.action === 'save'),
      ),
    ).toBe(false);

    // Changing to a unique ID calls action: 'create' with NO createOnly wire key.
    await act(async () => {
      setInputValue(idInput, 'acme-2');
    });
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    const createCall = mocks.workflow.mock.calls.find(
      ([, op, inp]) => op === 'share_byo' && inp?.action === 'create',
    );
    expect(createCall?.[2]).toEqual(
      expect.objectContaining({
        action: 'create',
        config: expect.objectContaining({ id: 'acme-2' }),
      }),
    );
    expect(createCall?.[2]).not.toHaveProperty('createOnly');

    // Editing an existing destination calls action: 'save' with NO createOnly wire key.
    const rowAcme = container.querySelector<HTMLElement>('[data-byo-provider="acme"]')!;
    await act(async () => {
      buttonByText(rowAcme, 'Edit')!.click();
    });
    await act(async () => {
      setInputValue(inputByLabel(container, 'Label'), 'Acme Renamed');
    });
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    const editCall = mocks.workflow.mock.calls.find(
      ([, op, inp]) => op === 'share_byo' && inp?.action === 'save',
    );
    expect(editCall?.[2]).toEqual(
      expect.objectContaining({
        action: 'save',
        config: expect.objectContaining({ id: 'acme', label: 'Acme Renamed' }),
      }),
    );
    expect(editCall?.[2]).not.toHaveProperty('createOnly');

    // Simulated concurrent-window daemon "already exists" error surfaces under Provider ID + focuses it.
    createMode = 'race';
    await act(async () => {
      buttonByText(container, 'Add destination')!.click();
    });
    await act(async () => {
      setInputValue(inputByLabel(container, 'Provider ID'), 'raced-id');
      setInputValue(inputByLabel(container, 'Label'), 'Raced Destination');
      setInputValue(inputByLabel(container, 'Base URL'), 'https://raced.example.com');
      setInputValue(inputByLabel(container, 'Token'), 'raced-tok');
    });
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    const racedIdInput = inputByLabel(container, 'Provider ID');
    expect(document.activeElement).toBe(racedIdInput);
    expect(racedIdInput.value).toBe('raced-id');
    expect(inputByLabel(container, 'Label').value).toBe('Raced Destination');
    expect(inputByLabel(container, 'Token').value).toBe('raced-tok');
    expect(container.textContent).toContain('already exists');

    // Older daemon rejecting action: 'create' with "Invalid share_byo request payload" shows update guidance
    // mentioning "computer" (never "node"), keeps draft fields intact, and does not alter provider list.
    createMode = 'old-daemon';
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    expect(container.textContent).toContain(
      'Update River Pilot on this computer to add custom share destinations.',
    );
    expect(container.textContent?.toLowerCase()).not.toContain('node');
    expect(inputByLabel(container, 'Provider ID').value).toBe('raced-id');
    expect(inputByLabel(container, 'Label').value).toBe('Raced Destination');
    expect(list.map((p) => p.id)).toEqual(['acme-2', 'acme']);
    expect(
      Array.from(container.querySelectorAll('[data-byo-provider]')).map((el) =>
        el.getAttribute('data-byo-provider'),
      ),
    ).toEqual(['acme-2', 'acme']);
  });

  it('handles daemon delete payload without provider key and rejects create/save response omitting provider', async () => {
    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_byo' && input?.action === 'delete') {
        return { deleted: input.id, providers: [] };
      }
      if (op === 'share_byo' && (input?.action === 'create' || input?.action === 'save')) {
        return { providers: [] };
      }
      return {};
    });

    await expect(deleteByoShareProvider('team-srv')).resolves.toEqual([]);
    await expect(
      saveByoShareProvider({ id: 'x', label: 'X', url: 'https://x.example.com' }, undefined, true),
    ).rejects.toThrow('Share provider save response omitted provider');
  });

  it('invalidates saved-row tests on local Save, SHARES_CHANGED_EVENT providerId, and river-pilot-resync', async () => {
    let acme: ByoHttpProviderView = {
      ...SAVED_PROVIDER,
      id: 'acme',
      label: 'Acme',
      url: 'https://acme-v1.example.com',
    };
    let list: ByoHttpProviderView[] = [acme];
    let resolvePendingProbe!: (val: unknown) => void;
    let deferNextProbe = true;
    let listCalls = 0;

    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_byo' && input?.action === 'list') {
        listCalls += 1;
        return { providers: list };
      }
      if (op === 'share_byo' && input?.action === 'test') {
        if (deferNextProbe) {
          deferNextProbe = false;
          return new Promise((res) => {
            resolvePendingProbe = res;
          });
        }
        return { ok: true, status: 200 };
      }
      if (op === 'share_byo' && input?.action === 'save') {
        const cfg = input.config as Record<string, unknown>;
        acme = { ...acme, label: String(cfg.label), url: String(cfg.url) };
        list = [acme];
        return { provider: acme, providers: list };
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    const row = () => container.querySelector<HTMLElement>('[data-byo-provider="acme"]')!;

    // 1. Start saved-row Test (deferred) -> Edit & Save with new URL -> resolve stale probe -> NO Connected pill!
    await act(async () => {
      buttonByText(row(), 'Test')!.click();
    });
    expect(buttonByText(row(), 'Testing…')).toBeDefined();
    await act(async () => {
      buttonByText(row(), 'Edit')!.click();
    });
    await act(async () => {
      setInputValue(inputByLabel(container, 'Base URL'), 'https://acme-v2.example.com');
    });
    await act(async () => {
      buttonByText(container, 'Save')!.click();
    });
    expect(row().textContent).toContain('https://acme-v2.example.com');
    await act(async () => {
      resolvePendingProbe({ ok: true, status: 200 });
    });
    expect(row().textContent).not.toContain('Connected');

    // 2. Saved-row Test shows Connected (HTTP 200) -> SHARES_CHANGED_EVENT with providerId clears pill & reloads!
    await act(async () => {
      buttonByText(row(), 'Test')!.click();
    });
    expect(row().textContent).toContain('Connected (HTTP 200)');
    const listsBeforeEvent = listCalls;
    await act(async () => {
      emitEvent(SHARES_CHANGED_EVENT, { host: 'local-host', providerId: 'acme' });
    });
    expect(row().textContent).not.toContain('Connected (HTTP 200)');
    expect(listCalls).toBeGreaterThan(listsBeforeEvent);

    // 3. Saved-row Test shows Connected (HTTP 200) -> river-pilot-resync clears pill & reloads!
    await act(async () => {
      buttonByText(row(), 'Test')!.click();
    });
    expect(row().textContent).toContain('Connected (HTTP 200)');
    const listsBeforeResync = listCalls;
    await act(async () => {
      emitEvent('river-pilot-resync', {});
    });
    expect(row().textContent).not.toContain('Connected (HTTP 200)');
    expect(listCalls).toBeGreaterThan(listsBeforeResync);
  });

  it('refreshes ByoShareSettings live when SHARES_CHANGED_EVENT reports a cross-window providerId change', async () => {
    const otherWin: ByoHttpProviderView = {
      ...SAVED_PROVIDER,
      id: 'from-other-window',
      label: 'From Other Window',
      url: 'https://other-window.example.com',
    };
    let list: ByoHttpProviderView[] = [];

    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_byo' && input?.action === 'list') return { providers: list };
      return {};
    });

    await renderNode(<ByoShareSettings />);
    expect(container.textContent).toContain('No custom HTTP share destinations configured');

    list = [otherWin];
    await act(async () => {
      emitEvent(SHARES_CHANGED_EVENT, { host: 'local-host', providerId: 'from-other-window' });
    });
    expect(container.textContent).toContain('From Other Window');
    expect(container.textContent).toContain('from-other-window');
  });

  it('invalidates completed and pending Edit draft tests on providerId events and resync, disables Edit while saving, and drops in-flight row probes across Remove and resync', async () => {
    const acme: ByoHttpProviderView = {
      ...SAVED_PROVIDER,
      id: 'acme',
      label: 'Acme Shares',
      url: 'https://acme.example.com',
    };
    const beta: ByoHttpProviderView = {
      ...SAVED_PROVIDER,
      id: 'beta',
      label: 'Beta Shares',
      url: 'https://beta.example.com',
    };
    let providers: ByoHttpProviderView[] = [acme, beta];
    const pendingProbes: Array<(v: { ok: boolean; status: number }) => void> = [];
    let deferNextProbe = false;
    let resolveDelete!: (v: unknown) => void;
    let resolveSave!: (v: unknown) => void;

    mocks.workflow.mockImplementation(async (_tid, op, input) => {
      if (op === 'share_byo' && input?.action === 'list') return { providers };
      if (op === 'share_byo' && input?.action === 'test') {
        if (deferNextProbe) {
          deferNextProbe = false;
          return await new Promise((resolve) => {
            pendingProbes.push(resolve);
          });
        }
        return { ok: true, status: 200 };
      }
      if (op === 'share_byo' && input?.action === 'delete') {
        return await new Promise((resolve) => {
          resolveDelete = resolve;
        });
      }
      if (op === 'share_byo' && input?.action === 'save') {
        return await new Promise((resolve) => {
          resolveSave = resolve;
        });
      }
      return {};
    });

    await renderNode(<ByoShareSettings />);
    const row = (id: string) =>
      container.querySelector<HTMLElement>(`[data-byo-provider="${id}"]`)!;
    const form = () => container.querySelector<HTMLElement>('form')!;

    // 1. Edit draft reusing saved token: completed AND pending draft probes invalidate on providerId & resync.
    await act(async () => {
      buttonByText(row('acme'), 'Edit')!.click();
    });
    await act(async () => {
      buttonByText(form(), 'Test connection')!.click();
    });
    expect(form().textContent).toContain('Connected (HTTP 200)');
    await act(async () => {
      emitEvent(SHARES_CHANGED_EVENT, { host: 'local-host', providerId: 'acme' });
    });
    expect(form().textContent).not.toContain('Connected');

    deferNextProbe = true;
    await act(async () => {
      buttonByText(form(), 'Test connection')!.click();
    });
    await act(async () => {
      emitEvent(SHARES_CHANGED_EVENT, { host: 'local-host', providerId: 'acme' });
    });
    await act(async () => {
      pendingProbes.shift()!({ ok: true, status: 200 });
    });
    expect(form().textContent).not.toContain('Connected');

    await act(async () => {
      buttonByText(form(), 'Test connection')!.click();
    });
    expect(form().textContent).toContain('Connected (HTTP 200)');
    await act(async () => {
      emitEvent('river-pilot-resync', {});
    });
    expect(form().textContent).not.toContain('Connected');

    deferNextProbe = true;
    await act(async () => {
      buttonByText(form(), 'Test connection')!.click();
    });
    await act(async () => {
      emitEvent('river-pilot-resync', {});
    });
    await act(async () => {
      pendingProbes.shift()!({ ok: true, status: 200 });
    });
    expect(form().textContent).not.toContain('Connected');

    // 2. While Save is in flight, row Edit buttons are disabled so switching editors cannot race Save.
    await act(async () => {
      buttonByText(form(), 'Save')!.click();
    });
    expect(buttonByText(row('beta'), 'Edit')!.disabled).toBe(true);
    await act(async () => {
      resolveSave({ provider: acme, providers });
    });
    expect(buttonByText(row('beta'), 'Edit')!.disabled).toBe(false);

    // 3. In-flight saved-row probe dropped across Remove (both pre-delete & post-delete, no event) AND across resync.
    deferNextProbe = true;
    await act(async () => {
      buttonByText(row('acme'), 'Test')!.click();
    });
    await act(async () => {
      buttonByText(row('acme'), 'Remove')!.click();
    });
    expect(buttonByText(row('acme'), 'Removing…')).toBeDefined();
    // Pre-delete bump: stale probe resolving while Remove is still pending must not overwrite 'deleting'.
    await act(async () => {
      pendingProbes.shift()!({ ok: true, status: 200 });
    });
    expect(buttonByText(row('acme'), 'Removing…')).toBeDefined();
    expect(row('acme').textContent).not.toContain('Connected');
    await act(async () => {
      providers = [beta];
      resolveDelete({ deleted: 'acme', providers });
    });
    expect(container.querySelector('[data-byo-provider="acme"]')).toBeNull();

    // Re-add acme cleanly, then verify in-flight saved-row probe is dropped across river-pilot-resync.
    providers = [{ ...acme, url: 'https://acme-new.example.com' }, beta];
    await act(async () => {
      emitEvent('river-pilot-resync', {});
    });
    deferNextProbe = true;
    await act(async () => {
      buttonByText(row('acme'), 'Test')!.click();
    });
    await act(async () => {
      emitEvent('river-pilot-resync', {});
    });
    await act(async () => {
      pendingProbes.shift()!({ ok: true, status: 200 });
    });
    expect(row('acme').textContent).not.toContain('Connected');
  });
});
