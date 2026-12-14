// @vitest-environment jsdom
import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { fileReference } from '../src/fileReference';
import {
  clearHeldAttachmentPreviews,
  heldAttachmentPreview,
  keepAttachmentPreview,
  localAttachmentPreview,
  readAttachmentPreview as fetchAttachmentPreview,
  readBlobAttachmentPreview,
} from '../src/filePreviews';
import { FileHost, Files, type FileAccess } from '../src/hooks';
import { resolveLocalRevealPath } from '../src/linkActions';
import { classifyLink } from '../src/linkClassifier';
import { markdownUrl } from '../src/markdownTree';
import { MessageAttachments } from '../src/MessageAttachments';

vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn(async () => undefined) }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => () => {}) }));

afterEach(() => {
  document.body.innerHTML = '';
  clearHeldAttachmentPreviews();
  vi.mocked(invoke).mockClear();
  vi.unstubAllGlobals();
});

const attachments = [
  { path: '/state/attachments/a1b2.png', name: 'shot.png', mediaType: 'image/png' },
  { path: '/state/attachments/c3d4.pdf', name: 'spec.pdf', mediaType: 'application/pdf' },
  { path: '/state/attachments/e5f6.heic', name: 'photo.heic', mediaType: 'image/heic' },
];

/** The attachments of a message on a thread run by `host`, whose pictures `readImage` reads. */
async function render(
  host: string | null,
  readImage = vi
    .fn<FileAccess['readImage']>()
    .mockResolvedValue({ url: 'data:image/png;base64,AAAA' }),
) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  await act(async () =>
    root.render(
      <Files.Provider value={{ local: true, readImage }}>
        <FileHost value={host}>
          <MessageAttachments attachments={attachments} fail={() => {}} />
        </FileHost>
      </Files.Provider>,
    ),
  );
  return { container, readImage, unmount: () => act(async () => root.unmount()) };
}

/** The menu items a right-click on `target` offers. */
async function menu(target: Element) {
  await act(async () => {
    target.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, clientX: 1, clientY: 1 }));
  });
  const items = [...document.querySelectorAll('[role="menuitem"]')].map((item) => item.textContent);
  await act(async () => {
    document.body.dispatchEvent(new MouseEvent('pointerdown', { bubbles: true }));
  });
  return items;
}

it('shows a picture as a thumbnail that enlarges, and other files as cards', async () => {
  const { container, readImage, unmount } = await render(null);
  expect(readImage).toHaveBeenCalledExactlyOnceWith('/state/attachments/a1b2.png', '', null);
  const thumbnail = container.querySelector('.image-preview-attachment .image-thumbnail')!;
  expect(thumbnail.getAttribute('aria-label')).toBe('Enlarge shot.png');
  expect(thumbnail.getAttribute('title')).toBe('shot.png');
  expect(thumbnail.querySelector('img')?.getAttribute('alt')).toBe('shot.png');
  expect(thumbnail.querySelector('.attachment-file-footer')).toBeNull();
  // A picture the host cannot read as one is a file like any other.
  const cards = [...container.querySelectorAll('.attachment-file')].map((card) => [
    card.querySelector('.attachment-file-name')?.textContent,
    card.querySelector('.attachment-file-kind')?.textContent,
  ]);
  expect(cards).toEqual([
    ['spec.pdf', 'PDF'],
    ['photo.heic', 'HEIC'],
  ]);

  HTMLDialogElement.prototype.showModal = function (this: HTMLDialogElement) {
    this.setAttribute('open', '');
  };
  HTMLDialogElement.prototype.close = function (this: HTMLDialogElement) {
    this.removeAttribute('open');
  };
  await act(async () => (thumbnail as HTMLElement).click());
  expect(document.querySelector('dialog.image-lightbox')?.getAttribute('aria-label')).toBe(
    'shot.png',
  );
  await unmount();
});

it('opens and saves a file here, under its own name rather than its stored one', async () => {
  const { container, unmount } = await render(null);
  const card = container.querySelector<HTMLElement>('button.attachment-file')!;
  expect(card.title).toBe('Open spec.pdf');
  await act(async () => card.click());
  expect(invoke).toHaveBeenCalledWith('open_attachment', { path: '/state/attachments/c3d4.pdf' });
  expect(await menu(card)).toEqual(['Save as…']);
  const picture = container.querySelector('.image-preview-attachment .image-shot')!;
  expect(await menu(picture)).toEqual(['Copy image', 'Save image as…']);
  await unmount();
});

it('reads a peer thread’s pictures from its host, and offers nothing for a file that is not here', async () => {
  const { container, readImage, unmount } = await render('f80eac92');
  expect(readImage).toHaveBeenCalledExactlyOnceWith('/state/attachments/a1b2.png', '', 'f80eac92');
  expect(container.querySelector('button.attachment-file')).toBeNull();
  const card = container.querySelector<HTMLElement>('.attachment-file')!;
  expect(card.title).toBe("spec.pdf is on the thread's host");
  expect(await menu(card)).toEqual([]);
  await unmount();
});

it('shows a picture it cannot read or decode as a card, which still opens and saves the file', async () => {
  // The host refuses to read it as an image.
  const unread = await render(
    null,
    vi.fn<FileAccess['readImage']>().mockRejectedValue(new Error('not a supported image')),
  );
  const names = (container: Element) =>
    [...container.querySelectorAll('button.attachment-file .attachment-file-name')].map(
      (name) => name.textContent,
    );
  expect(unread.container.querySelector('.image-preview')).toBeNull();
  expect(names(unread.container)).toEqual(['shot.png', 'spec.pdf', 'photo.heic']);
  const card = unread.container.querySelector<HTMLElement>('button.attachment-file')!;
  await act(async () => card.click());
  expect(invoke).toHaveBeenCalledWith('open_attachment', { path: '/state/attachments/a1b2.png' });
  expect(await menu(card)).toEqual(['Save as…']);
  await unread.unmount();

  // The host reads it, but the window cannot decode it.
  const undecoded = await render(null);
  await act(async () => {
    undecoded.container
      .querySelector('.image-preview-attachment img')!
      .dispatchEvent(new Event('error'));
  });
  expect(undecoded.container.querySelector('.image-preview')).toBeNull();
  expect(names(undecoded.container)).toEqual(['shot.png', 'spec.pdf', 'photo.heic']);
  await undecoded.unmount();
});

it('shows a Windows-path image attachment without needing a workspace cwd', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const winAttachment = String.raw`C:\Users\ada\AppData\Local\river-pilot\attachments\50038285.png`;
  const readImage = vi
    .fn<FileAccess['readImage']>()
    .mockResolvedValue({ path: winAttachment, url: 'data:image/png;base64,AAAA' });
  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  await act(async () =>
    root.render(
      <Files.Provider value={{ local: true, readImage }}>
        <FileHost value={null}>
          <MessageAttachments
            attachments={[{ path: winAttachment, name: 'shot.png', mediaType: 'image/png' }]}
            fail={() => {}}
          />
        </FileHost>
      </Files.Provider>,
    ),
  );
  expect(readImage).toHaveBeenCalledExactlyOnceWith(winAttachment, '', null);
  expect(container.querySelector('.image-preview-attachment img')?.getAttribute('src')).toBe(
    'data:image/png;base64,AAAA',
  );
  await act(async () => root.unmount());
});

it('renders Windows attachment thumbnails without cwd and classifies Windows attachment links', async () => {
  const hash = 'a'.repeat(64);
  const winPath = `C:\\Users\\dev\\AppData\\Local\\river-pilot\\attachments\\${hash}.png`;
  const winSlash = `C:/Users/dev/AppData/Local/river-pilot/attachments/${hash}.png`;
  const winEncoded = `C:%5CUsers%5Cdev%5CAppData%5CLocal%5Criver-pilot%5Cattachments%5C${hash}.png`;
  const readImage = vi
    .fn<FileAccess['readImage']>()
    .mockResolvedValue({ url: 'data:image/png;base64,AAAA', path: winPath });

  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  await act(async () =>
    root.render(
      <Files.Provider value={{ local: true, readImage }}>
        <FileHost value={null}>
          <MessageAttachments
            attachments={[{ path: winPath, name: 'win.png', mediaType: 'image/png' }]}
            fail={() => {}}
          />
        </FileHost>
      </Files.Provider>,
    ),
  );
  expect(readImage).toHaveBeenCalledExactlyOnceWith(winPath, '', null);
  expect(container.querySelector('.image-preview-attachment img')?.getAttribute('alt')).toBe(
    'win.png',
  );
  await act(async () => root.unmount());

  expect(markdownUrl(winSlash, 'href')).toBe(winSlash);
  expect(markdownUrl(winPath, 'href')).toBe(winPath);
  expect(markdownUrl(winEncoded, 'href')).toBe(winEncoded);
  expect(fileReference(winSlash)).toEqual({ path: winSlash, location: undefined });
  expect(fileReference(winEncoded)).toEqual({ path: winPath, location: undefined });
  expect(fileReference(`file:///${winSlash}`)).toEqual({ path: winSlash, location: undefined });
  expect(classifyLink(winSlash)).toEqual({
    kind: 'file',
    reference: { path: winSlash, location: undefined },
  });
  expect(await resolveLocalRevealPath(winPath, '')).toBe(winPath);
  expect(await resolveLocalRevealPath('src/app.ts', 'C:\\Users\\dev\\repo')).toBe(
    'C:\\Users\\dev\\repo\\src\\app.ts',
  );
  // POSIX paths preserve literal backslashes in directory and file names.
  expect(await resolveLocalRevealPath('shot.png', '/tmp/work\\')).toBe('/tmp/work\\/shot.png');
  expect(await resolveLocalRevealPath('.\\shot.png', '/tmp/work')).toBe('/tmp/work/.\\shot.png');
});

it('renders miniature previews and category icons for markdown, pdf, csv, code, data, and archive files', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const varied = [
    { path: '/state/attachments/md1.md', name: 'hello.md', mediaType: 'text/markdown' },
    {
      path: '/state/attachments/pdf1.pdf',
      name: 'invoice-template.pdf',
      mediaType: 'application/pdf',
    },
    { path: '/state/attachments/csv1.csv', name: 'sales.csv', mediaType: 'text/csv' },
    { path: '/state/attachments/rs1.rs', name: 'main.rs', mediaType: 'text/plain' },
    { path: '/state/attachments/json1.json', name: 'config.json', mediaType: 'application/json' },
    { path: '/state/attachments/zip1.zip', name: 'bundle.zip', mediaType: 'application/zip' },
  ];
  const readAttachmentPreview = vi.fn<NonNullable<FileAccess['readAttachmentPreview']>>(
    async (path) => {
      if (path.endsWith('.md')) {
        return { kind: 'text', text: '# Summary of Today\n- Built file cards', size: 120 };
      }
      if (path.endsWith('.pdf')) {
        return { kind: 'image', url: 'data:image/png;base64,BBBB', size: 24_000 };
      }
      if (path.endsWith('.csv')) {
        return { kind: 'text', text: 'Item,Qty,Total\nWidget,2,$20.00', size: 64 };
      }
      if (path.endsWith('.rs')) {
        return { kind: 'text', text: 'fn main() {\n  println!("hi");\n}', size: 42 };
      }
      if (path.endsWith('.json')) {
        return { kind: 'text', text: '{\n  "ok": true\n}', size: 20 };
      }
      return { kind: 'binary', size: 2_516_582 };
    },
  );
  const readImage = vi.fn<FileAccess['readImage']>();
  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  await act(async () =>
    root.render(
      <Files.Provider value={{ local: true, readImage, readAttachmentPreview }}>
        <FileHost value={null}>
          <MessageAttachments attachments={varied} fail={() => {}} />
        </FileHost>
      </Files.Provider>,
    ),
  );

  const categories = [...container.querySelectorAll('.attachment-file')].map((el) =>
    el.getAttribute('data-file-category'),
  );
  expect(categories).toEqual(['markdown', 'pdf', 'spreadsheet', 'code', 'data', 'archive']);
  expect(container.querySelector('.attachment-snippet-heading')?.textContent).toBe(
    '# Summary of Today',
  );
  expect(container.querySelector('.attachment-file-page')?.getAttribute('src')).toBe(
    'data:image/png;base64,BBBB',
  );
  const cells = [...container.querySelectorAll('.attachment-table-cell')].map(
    (el) => el.textContent,
  );
  expect(cells).toEqual(['Item', 'Qty', 'Total', 'Widget', '2', '$20.00']);
  expect(container.querySelector('.attachment-binary-size')?.textContent).toBe('2.4 MB');

  // If a rendered PDF page image fails to decode, the card falls back to the PDF sheet layout.
  await act(async () => {
    container.querySelector('.attachment-file-page')!.dispatchEvent(new Event('error'));
  });
  expect(container.querySelector('.attachment-file-page')).toBeNull();
  expect(container.querySelector('.attachment-sheet-pdf')).not.toBeNull();

  await act(async () => root.unmount());
});

it('extracts composer blob snippets and revalidates cached host previews by etag', async () => {
  const mdPreview = await readBlobAttachmentPreview(
    new Blob(['\n# Notes\n\t- line 1\n'], { type: 'text/markdown' }),
  );
  expect(mdPreview).toEqual({ kind: 'text', text: '# Notes\n\t- line 1', size: 19 });

  const tsvBlobPreview = await readBlobAttachmentPreview(
    new Blob(['Name\tValue\nalpha\t1\n'], { type: 'text/tab-separated-values' }),
  );
  expect(tsvBlobPreview).toEqual({ kind: 'text', text: 'Name\tValue\nalpha\t1', size: 19 });

  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const tsvContainer = document.createElement('div');
  document.body.append(tsvContainer);
  const tsvRoot = createRoot(tsvContainer);
  await act(async () =>
    tsvRoot.render(
      <Files.Provider
        value={{
          local: true,
          readImage: vi.fn(),
          readAttachmentPreview: async (path) =>
            path.endsWith('.tsv') ? tsvBlobPreview! : mdPreview!,
        }}
      >
        <FileHost value={null}>
          <MessageAttachments
            attachments={[
              {
                path: '/state/attachments/t1.tsv',
                name: 'metrics.tsv',
                mediaType: 'text/tab-separated-values',
              },
              { path: '/state/attachments/m1.md', name: 'notes.md', mediaType: 'text/markdown' },
            ]}
            fail={() => {}}
          />
        </FileHost>
      </Files.Provider>,
    ),
  );
  const tsvCells = [...tsvContainer.querySelectorAll('.attachment-table-cell')].map(
    (el) => el.textContent,
  );
  expect(tsvCells).toEqual(['Name', 'Value', 'alpha', '1']);
  const mdLines = [...tsvContainer.querySelectorAll('.attachment-snippet-line')].map(
    (el) => el.textContent,
  );
  expect(mdLines).toEqual(['# Notes', '  - line 1']);
  await act(async () => tsvRoot.unmount());

  // UTF-8 BOM + multibyte character straddling byte 8192 trims cleanly without misclassifying as binary.
  const bomPrefix = new Uint8Array([0xef, 0xbb, 0xbf]);
  const bomBoundary = new Blob([bomPrefix, 'a'.repeat(8186), '🦀\nafter'], { type: 'text/plain' });
  const bomPreview = await readBlobAttachmentPreview(bomBoundary);
  expect(bomPreview).toEqual({ kind: 'text', text: 'a'.repeat(120), size: 8199 });

  const pdfBlob = await readBlobAttachmentPreview(
    new Blob(['%PDF-1.7\n...'], { type: 'application/pdf' }),
  );
  expect(pdfBlob).toBeUndefined();

  const binBlob = await readBlobAttachmentPreview(
    new Blob([new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0x00, 0x01])]),
  );
  expect(binBlob).toEqual({ kind: 'binary', size: 6 });

  vi.mocked(invoke)
    .mockResolvedValueOnce({ kind: 'text', text: 'cached line', etag: 'e1' })
    .mockResolvedValueOnce({ unchanged: true, etag: 'e1' });
  const first = await fetchAttachmentPreview('/state/attachments/n.md', '', null);
  expect(first).toEqual({ kind: 'text', text: 'cached line', path: undefined, size: undefined });
  const second = await fetchAttachmentPreview('/state/attachments/n.md', '', null);
  expect(second).toEqual(first);
  expect(vi.mocked(invoke).mock.calls[1]?.[1]).toMatchObject({ known: 'e1' });
});

it('revalidates cached previews when IntersectionObserver fires and isolates local previews by host', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);

  // Local composer previews are scoped to the host where the upload landed.
  keepAttachmentPreview('/shared/attachments/note.md', 'host-a', {
    kind: 'text',
    text: 'host-a local',
  });
  expect(localAttachmentPreview('/shared/attachments/note.md', 'host-a')?.kind).toBe('text');
  expect(localAttachmentPreview('/shared/attachments/note.md', 'host-b')).toBeUndefined();
  expect(localAttachmentPreview('/shared/attachments/note.md', null)).toBeUndefined();
  clearHeldAttachmentPreviews();

  let observerCallback: IntersectionObserverCallback | undefined;
  const observed = new Set<Element>();
  vi.stubGlobal(
    'IntersectionObserver',
    class {
      constructor(cb: IntersectionObserverCallback) {
        observerCallback = cb;
      }
      observe(el: Element) {
        observed.add(el);
      }
      unobserve(el: Element) {
        observed.delete(el);
      }
      disconnect() {
        observed.clear();
      }
    },
  );

  const targetPath = '/state/attachments/editable.md';
  keepAttachmentPreview(targetPath, null, { kind: 'text', text: 'initial cached line' });

  vi.mocked(invoke).mockResolvedValueOnce({
    kind: 'text',
    text: 'edited on disk line',
    etag: 'e2',
  });

  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  await act(async () =>
    root.render(
      <Files.Provider
        value={{
          local: true,
          readImage: vi.fn(),
          readAttachmentPreview: fetchAttachmentPreview,
          heldAttachmentPreview,
        }}
      >
        <FileHost value={null}>
          <MessageAttachments
            attachments={[{ path: targetPath, name: 'editable.md', mediaType: 'text/markdown' }]}
            fail={() => {}}
          />
        </FileHost>
      </Files.Provider>,
    ),
  );

  // Before intersection, the cached preview displays immediately while observation is registered.
  expect(container.querySelector('.attachment-snippet-line')?.textContent).toBe(
    'initial cached line',
  );
  expect(observed.size).toBe(1);
  expect(invoke).not.toHaveBeenCalled();

  const targetElement = [...observed][0]!;
  await act(async () => {
    observerCallback?.(
      [{ target: targetElement, isIntersecting: true } as IntersectionObserverEntry],
      {} as IntersectionObserver,
    );
  });

  expect(invoke).toHaveBeenCalledOnce();
  expect(container.querySelector('.attachment-snippet-line')?.textContent).toBe(
    'edited on disk line',
  );
  // Subsequent mounts read the updated ETag-backed preview rather than the stale initial local one.
  expect(heldAttachmentPreview(targetPath, '', null)).toEqual({
    kind: 'text',
    text: 'edited on disk line',
    path: undefined,
    size: undefined,
  });

  await act(async () => root.unmount());
});

it('retries a remote preview when river-pilot-peer-synced arrives while an in-flight read fails', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  let peerSyncHandler: ((event: { payload: { host: string } }) => void) | undefined;
  vi.mocked(listen).mockImplementationOnce(async (_event, handler) => {
    peerSyncHandler = handler as (event: { payload: { host: string } }) => void;
    return () => {};
  });

  let rejectFirst!: (reason?: unknown) => void;
  const readAttachmentPreview = vi
    .fn<NonNullable<FileAccess['readAttachmentPreview']>>()
    .mockImplementationOnce(
      () =>
        new Promise((_resolve, reject) => {
          rejectFirst = reject;
        }),
    )
    .mockResolvedValueOnce({ kind: 'text', text: 'recovered after sync', size: 20 });

  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  await act(async () =>
    root.render(
      <Files.Provider value={{ local: false, readImage: vi.fn(), readAttachmentPreview }}>
        <FileHost value="remote-vm">
          <MessageAttachments
            attachments={[
              { path: '/remote/attachments/log.md', name: 'log.md', mediaType: 'text/markdown' },
            ]}
            fail={() => {}}
          />
        </FileHost>
      </Files.Provider>,
    ),
  );

  expect(readAttachmentPreview).toHaveBeenCalledTimes(1);
  // Sync arrives while the first read is still pending, before rejection.
  peerSyncHandler?.({ payload: { host: 'remote-vm' } });
  await act(async () => {
    rejectFirst(new Error('peer offline during read'));
  });

  expect(readAttachmentPreview).toHaveBeenCalledTimes(2);
  expect(container.querySelector('.attachment-snippet-line')?.textContent).toBe(
    'recovered after sync',
  );

  await act(async () => root.unmount());
});
