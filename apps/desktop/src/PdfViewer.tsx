import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import { ActionMenu, belowEnd, type MenuPlace } from './ActionMenu';
import { copyText } from './clipboard';
import { isLinux } from './keys';
import { report } from './report';
import { savePdfAs } from './saveFile';
import { showToast } from './Toast';
import { documentBasename } from './workspace';

interface PdfPreviewSession {
  session: string;
  url: string;
}

interface PdfLoadState {
  key: string;
  url: string | null;
  failed: boolean;
}

interface PdfAction {
  label: string;
  title: string;
  run(anchor: HTMLElement): void;
}

function PdfToolbar({ actions }: { actions: PdfAction[] }) {
  const toolbar = useRef<HTMLDivElement>(null);
  const buttons = useRef<HTMLDivElement>(null);
  const toggle = useRef<HTMLButtonElement>(null);
  const [compact, setCompact] = useState(false);
  const [menu, setMenu] = useState<MenuPlace>();

  useLayoutEffect(() => {
    if (typeof ResizeObserver !== 'function') return;
    const bar = toolbar.current!;
    const row = buttons.current!;
    // The pane and the labels can resize independently, including when fonts change.
    const resize = () => {
      setCompact(row.getBoundingClientRect().width > bar.getBoundingClientRect().width);
      setMenu(undefined);
    };
    resize();
    const observer = new ResizeObserver(resize);
    observer.observe(bar);
    observer.observe(row);
    return () => observer.disconnect();
  }, []);

  useEffect(() => {
    if (!menu) return;
    // Clicks inside the PDF iframe bypass the document's outside-click listener.
    const dismiss = () => setMenu(undefined);
    window.addEventListener('blur', dismiss);
    window.addEventListener('resize', dismiss);
    return () => {
      window.removeEventListener('blur', dismiss);
      window.removeEventListener('resize', dismiss);
    };
  }, [menu]);

  return (
    <div ref={toolbar} className="pdf-toolbar" role="toolbar" aria-label="PDF actions">
      <div className="pdf-tool-buttons" ref={buttons} inert={compact}>
        {actions.map(({ label, title, run }) =>
          compact ? (
            <span key={label} className="pdf-tool-btn">
              {label}
            </span>
          ) : (
            <button
              key={label}
              type="button"
              className="pdf-tool-btn"
              title={title}
              onClick={(event) => run(event.currentTarget)}
            >
              {label}
            </button>
          ),
        )}
      </div>
      {compact && (
        <button
          ref={toggle}
          type="button"
          className="pdf-tool-btn"
          aria-label="More PDF actions"
          title="More PDF actions"
          aria-haspopup="menu"
          aria-expanded={!!menu}
          onClick={(event) => setMenu(menu ? undefined : belowEnd(event.currentTarget))}
        >
          •••
        </button>
      )}
      {menu && (
        <ActionMenu
          at={menu}
          label="PDF actions"
          className="pdf-action-menu"
          actions={actions.map(({ label, run }) => ({ label, run: () => run(toggle.current!) }))}
          toggle={toggle}
          close={() => setMenu(undefined)}
        />
      )}
    </div>
  );
}

/**
 * Displays a PDF inline via the OS WebView's native PDF viewer (PDFKit on macOS,
 * Chromium PDFium on Windows) served from an isolated `river-pilot-page:` session.
 * On Linux (WebKitGTK has no built-in PDF viewer), offers external open and save.
 */
export function PdfViewer({
  path,
  cwd,
  host,
  threadId,
  actionsTarget,
  errorChanged,
  fail,
}: {
  path: string;
  cwd: string;
  /** The host the file is on; `null` for this machine. */
  host: string | null;
  /** Owning thread id so load failures route via `report(error, threadId)`. */
  threadId?: string;
  /** Omit for a standalone viewer. A null target keeps a cached tab's actions unmounted. */
  actionsTarget?: HTMLDivElement | null;
  errorChanged?(failed: boolean): void;
  fail(error: unknown): void;
}) {
  const inlineSupported = !isLinux();
  const threadIdRef = useRef(threadId);
  const errorChangedRef = useRef(errorChanged);
  useEffect(() => {
    threadIdRef.current = threadId;
    errorChangedRef.current = errorChanged;
  });

  const [reloadNonce, setReloadNonce] = useState(0);
  const loadKey = JSON.stringify([path, cwd, host, reloadNonce]);
  const [loadState, setLoadState] = useState<PdfLoadState | null>(null);

  const settled = loadState?.key === loadKey ? loadState : null;
  const url = settled?.url ?? null;
  const failed = settled?.failed ?? false;
  const loading = inlineSupported && settled === null;

  useEffect(() => {
    errorChangedRef.current?.(failed);
    return () => {
      errorChangedRef.current?.(false);
    };
  }, [failed]);

  useEffect(() => {
    if (!inlineSupported) return;
    let cancelled = false;
    let sessionId: string | null = null;

    void invoke<PdfPreviewSession>('pdf_preview_open', { path, cwd, host })
      .then((opened) => {
        if (cancelled) {
          void invoke('page_preview_close', { session: opened.session }).catch(() => {});
          return;
        }
        sessionId = opened.session;
        setLoadState({ key: loadKey, url: opened.url, failed: false });
      })
      .catch((error) => {
        if (cancelled) return;
        report(error, threadIdRef.current);
        setLoadState({ key: loadKey, url: null, failed: true });
      });

    return () => {
      cancelled = true;
      if (sessionId) {
        const closing = sessionId;
        sessionId = null;
        void invoke('page_preview_close', { session: closing }).catch(() => {});
      }
    };
  }, [inlineSupported, path, cwd, host, loadKey]);

  // Recover automatically if this remote linked peer reconnects after a failed load.
  useEffect(() => {
    if (!inlineSupported || host === null || !failed) return;
    let activeListener = true;
    let unlisten: (() => void) | undefined;
    void listen<{ host?: string }>('river-pilot-peer-synced', (event) => {
      if (!activeListener) return;
      if (event.payload?.host === host) {
        setReloadNonce((n) => n + 1);
      }
    })
      .then((stop) => {
        if (activeListener) unlisten = stop;
        else stop();
      })
      .catch(() => {});
    return () => {
      activeListener = false;
      unlisten?.();
    };
  }, [inlineSupported, host, failed]);

  const name = documentBasename(path, cwd);

  const openExternal = () => {
    void invoke('open_external_file', { path, cwd, host }).catch(fail);
  };

  const saveCopy = (anchor: HTMLElement) => {
    void savePdfAs(path, cwd, host, name).then(
      (saved) => saved && showToast('Saved', anchor),
      (err) => report(err, threadIdRef.current),
    );
  };

  const copyPathAction = (anchor: HTMLElement) => {
    void copyText(path).then(() => showToast('Copied', anchor), fail);
  };

  const actions: PdfAction[] = [
    ...(host === null
      ? [{ label: 'Open in default app', title: 'Open in default app', run: openExternal }]
      : []),
    { label: 'Save', title: 'Save a copy', run: saveCopy },
    { label: 'Copy path', title: 'Copy file path', run: copyPathAction },
  ];

  const toolbar = <PdfToolbar key={loadKey} actions={actions} />;
  return (
    <div className="pdf-viewer" aria-label={`PDF viewer for ${name}`}>
      {actionsTarget && createPortal(toolbar, actionsTarget)}
      {actionsTarget === undefined && inlineSupported && !failed && (
        <div className="pdf-toolbar-row">{toolbar}</div>
      )}
      {!inlineSupported || failed ? (
        <div className="file-unavailable">
          <p>
            {inlineSupported
              ? 'This PDF could not be displayed here.'
              : 'Inline PDF viewing isn’t available on Linux.'}
          </p>
          <p className="muted">{path}</p>
          <div className="actions">
            {failed && (
              <button type="button" onClick={() => setReloadNonce((n) => n + 1)}>
                Retry
              </button>
            )}
            {actionsTarget === undefined && toolbar}
          </div>
        </div>
      ) : loading ? (
        <p className="pdf-loading" role="status">
          Opening PDF…
        </p>
      ) : (
        url && <iframe className="pdf-frame" src={url} title={`PDF preview of ${name}`} />
      )}
    </div>
  );
}

export default PdfViewer;
