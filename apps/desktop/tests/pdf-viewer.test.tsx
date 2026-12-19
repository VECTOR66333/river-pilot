// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn() }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => () => {}) }));
vi.mock('../src/clipboard', () => ({ copyText: vi.fn(async () => {}) }));
vi.mock('../src/report', () => ({ report: vi.fn() }));

import { PdfViewer } from '../src/PdfViewer';
import { copyText } from '../src/clipboard';
import { report } from '../src/report';
import { fileTab, isDocumentTab, localFilePath } from '../src/workspace';

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

async function flushMicrotasks(rounds = 4) {
  for (let i = 0; i < rounds; i++) {
    await Promise.resolve();
  }
}

let container: HTMLDivElement;
let root: Root;
const originalPlatform = Object.getOwnPropertyDescriptor(window.navigator, 'platform');

function setPlatform(value: string) {
  Object.defineProperty(window.navigator, 'platform', {
    configurable: true,
    value,
  });
}

beforeEach(() => {
  vi.clearAllMocks();
  setPlatform('MacIntel');
  container = document.createElement('div');
  document.body.appendChild(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => {
    root.unmount();
  });
  container.remove();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  if (originalPlatform) {
    Object.defineProperty(window.navigator, 'platform', originalPlatform);
  }
});

describe('PDF workspace tab & native iframe PdfViewer', () => {
  it('maps Preview::Pdf to a restorable document tab with localFilePath support', () => {
    const localTab = fileTab(
      { kind: 'pdf', path: '/repo/docs/design.pdf', revision: 'rev-1' },
      '/repo',
      undefined,
      null,
    );
    expect(localTab).toMatchObject({ kind: 'pdf', revision: 'rev-1' });
    expect(isDocumentTab(localTab)).toBe(true);
    expect(localFilePath(localTab)).toBe('/repo/docs/design.pdf');

    const remoteTab = fileTab(
      { kind: 'pdf', path: '/remote/docs/design.pdf' },
      '/remote',
      undefined,
      'vm-host',
    );
    expect(remoteTab.kind).toBe('pdf');
    expect(isDocumentTab(remoteTab)).toBe(true);
    expect(localFilePath(remoteTab)).toBeUndefined();
  });

  it('opens a river-pilot-page PDF session into an iframe, wires toolbar actions, and closes on unmount', async () => {
    vi.mocked(invoke).mockImplementation(async (cmd) => {
      if (cmd === 'pdf_preview_open') {
        return { session: 'sess123', url: 'river-pilot-page://sess123/document.pdf' };
      }
      if (cmd === 'save_pdf_as') return '/Users/dev/Downloads/design.pdf';
      return null;
    });

    await act(async () => {
      root.render(
        <PdfViewer
          path="/repo/design.pdf"
          cwd="/repo"
          host={null}
          threadId="thread-1"
          fail={vi.fn()}
        />,
      );
      await flushMicrotasks();
    });

    const iframe = container.querySelector<HTMLIFrameElement>('iframe.pdf-frame');
    expect(iframe).not.toBeNull();
    expect(iframe?.getAttribute('src')).toBe('river-pilot-page://sess123/document.pdf');
    expect(iframe?.hasAttribute('sandbox')).toBe(false);

    const openBtn = [...container.querySelectorAll('button')].find(
      (b) => b.textContent === 'Open in default app',
    )!;
    await act(async () => openBtn.click());
    expect(invoke).toHaveBeenCalledWith('open_external_file', {
      path: '/repo/design.pdf',
      cwd: '/repo',
      host: null,
    });

    const saveBtn = [...container.querySelectorAll('button')].find(
      (b) => b.textContent === 'Save',
    )!;
    await act(async () => saveBtn.click());
    expect(invoke).toHaveBeenCalledWith('save_pdf_as', {
      path: '/repo/design.pdf',
      cwd: '/repo',
      host: null,
      name: 'design.pdf',
    });

    const copyBtn = [...container.querySelectorAll('button')].find(
      (b) => b.textContent === 'Copy path',
    )!;
    await act(async () => copyBtn.click());
    expect(copyText).toHaveBeenCalledWith('/repo/design.pdf');

    await act(async () => root.unmount());
    expect(invoke).toHaveBeenCalledWith('page_preview_close', { session: 'sess123' });
  });

  it('keeps failed previews actionable through overflow and drops the menu on resize or deactivation', async () => {
    vi.mocked(invoke).mockImplementation(async (cmd) => {
      if (cmd === 'pdf_preview_open') throw new Error('offline');
      return null;
    });
    const target = document.createElement('div');
    document.body.append(target);
    let width = 180;
    let resize: () => void;
    vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (
      this: HTMLElement,
    ) {
      return new DOMRect(0, 0, this.classList.contains('pdf-toolbar') ? width : 260, 26);
    });
    vi.stubGlobal(
      'ResizeObserver',
      class {
        constructor(private callback: () => void) {}
        observe(element: HTMLElement) {
          if (element.classList.contains('pdf-toolbar')) resize = this.callback;
        }
        disconnect() {}
      },
    );
    const render = (active: boolean) =>
      act(async () =>
        root.render(
          <PdfViewer
            path="/repo/guide.pdf"
            cwd="/repo"
            host={null}
            actionsTarget={active ? target : null}
            fail={vi.fn()}
          />,
        ),
      );
    const openMenu = () => act(async () => target.querySelector('button')!.click());
    const items = () => [...document.querySelectorAll<HTMLButtonElement>('[role="menuitem"]')];
    await render(true);
    expect(container.querySelector('.file-unavailable .actions')?.textContent).toBe('Retry');
    expect(target.querySelectorAll('button')).toHaveLength(1);
    await openMenu();
    expect(items().map((item) => item.textContent)).toEqual([
      'Open in default app',
      'Save',
      'Copy path',
    ]);
    await act(async () => items()[2].click());
    expect(copyText).toHaveBeenCalledWith('/repo/guide.pdf');
    expect(items()).toHaveLength(0);
    for (const event of ['blur', 'resize']) {
      await openMenu();
      expect(items()).toHaveLength(3);
      await act(async () => {
        window.dispatchEvent(new Event(event));
      });
      expect(items()).toHaveLength(0);
    }
    await openMenu();
    width = 400;
    await act(async () => resize());
    expect(items()).toHaveLength(0);
    expect(target.querySelectorAll('button')).toHaveLength(3);
    width = 180;
    await act(async () => resize());
    await openMenu();
    await render(false);
    expect(items()).toHaveLength(0);
    expect(target.childElementCount).toBe(0);
    expect(container.querySelector('.pdf-toolbar')).toBeNull();
    target.remove();
  });

  it('reports failures to threadId, keeps Save available, and retries only for matching peer sync', async () => {
    let syncHandler: ((event: { payload: { host: string } }) => void) | undefined;
    vi.mocked(listen).mockImplementation(async (event, cb) => {
      if (event === 'river-pilot-peer-synced') {
        syncHandler = cb as (event: { payload: { host: string } }) => void;
      }
      return () => {};
    });

    let attempt = 0;
    const errorChanged = vi.fn();
    vi.mocked(invoke).mockImplementation(async (cmd) => {
      if (cmd === 'pdf_preview_open') {
        attempt++;
        if (attempt === 1) throw new Error('EIO raw detail');
        return { session: 'sess456', url: 'river-pilot-page://sess456/document.pdf' };
      }
      return null;
    });

    await act(async () => {
      root.render(
        <PdfViewer
          path="/remote/spec.pdf"
          cwd="/remote"
          host="vm-host"
          threadId="thread-42"
          errorChanged={errorChanged}
          fail={vi.fn()}
        />,
      );
      await flushMicrotasks();
    });

    expect(report).toHaveBeenCalledWith(expect.any(Error), 'thread-42');
    expect(errorChanged).toHaveBeenCalledWith(true);
    const unavailable = container.querySelector('.file-unavailable')?.textContent ?? '';
    expect(unavailable).toContain('This PDF could not be displayed here.');
    expect(unavailable).not.toContain('EIO raw detail');
    expect(
      [...container.querySelectorAll('.file-unavailable button')].some(
        (b) => b.textContent === 'Save',
      ),
    ).toBe(true);
    expect(
      [...container.querySelectorAll('button')].some(
        (b) => b.textContent === 'Open in default app',
      ),
    ).toBe(false);

    await act(async () => {
      syncHandler!({ payload: { host: 'other-host' } });
      await flushMicrotasks();
    });
    expect(attempt).toBe(1);

    await act(async () => {
      syncHandler!({ payload: { host: 'vm-host' } });
      await flushMicrotasks();
    });
    expect(attempt).toBe(2);
    expect(container.querySelector('iframe.pdf-frame')?.getAttribute('src')).toBe(
      'river-pilot-page://sess456/document.pdf',
    );
  });

  it('shows a clean external/save fallback on Linux without invoking pdf_preview_open', async () => {
    setPlatform('Linux x86_64');
    await act(async () => {
      root.render(<PdfViewer path="/repo/manual.pdf" cwd="/repo" host={null} fail={vi.fn()} />);
      await flushMicrotasks();
    });
    expect(invoke).not.toHaveBeenCalled();
    expect(container.querySelector('iframe.pdf-frame')).toBeNull();
    expect([...container.querySelectorAll('button')].map((b) => b.textContent)).toEqual([
      'Open in default app',
      'Save',
      'Copy path',
    ]);
    expect(container.querySelector('.file-unavailable')?.textContent).toContain(
      'Inline PDF viewing isn’t available on Linux.',
    );
  });
});
