import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { useEffect, useRef, useState } from 'react';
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
  errorChanged,
  fail,
}: {
  path: string;
  cwd: string;
  /** The host the file is on; `null` for this machine. */
  host: string | null;
  /** Owning thread id so load failures route via `report(error, threadId)`. */
  threadId?: string;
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

  if (!inlineSupported) {
    return (
      <div className="file-unavailable" aria-label={`PDF viewer for ${name}`}>
        <p>Inline PDF viewing isn’t available on Linux.</p>
        <p className="muted">{path}</p>
        <div className="actions">
          {host === null && (
            <button type="button" onClick={openExternal}>
              Open in default app
            </button>
          )}
          <button type="button" onClick={(event) => saveCopy(event.currentTarget)}>
            Save
          </button>
          <button type="button" onClick={(event) => copyPathAction(event.currentTarget)}>
            Copy path
          </button>
        </div>
      </div>
    );
  }

  return (
    <div className="pdf-viewer" aria-label={`PDF viewer for ${name}`}>
      <div className="pdf-toolbar" role="toolbar" aria-label="PDF actions">
        {host === null && (
          <button
            type="button"
            className="pdf-tool-btn"
            title="Open in default app"
            onClick={openExternal}
          >
            Open in default app
          </button>
        )}
        <button
          type="button"
          className="pdf-tool-btn"
          title="Save a copy"
          onClick={(event) => saveCopy(event.currentTarget)}
        >
          Save
        </button>
        <button
          type="button"
          className="pdf-tool-btn"
          title="Copy file path"
          onClick={(event) => copyPathAction(event.currentTarget)}
        >
          Copy path
        </button>
      </div>
      {failed ? (
        <div className="file-unavailable">
          <p>This PDF could not be displayed here.</p>
          <p className="muted">{path}</p>
          <div className="actions">
            <button type="button" onClick={() => setReloadNonce((n) => n + 1)}>
              Retry
            </button>
            {host === null && (
              <button type="button" onClick={openExternal}>
                Open in default app
              </button>
            )}
            <button type="button" onClick={(event) => saveCopy(event.currentTarget)}>
              Save
            </button>
            <button type="button" onClick={(event) => copyPathAction(event.currentTarget)}>
              Copy path
            </button>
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
