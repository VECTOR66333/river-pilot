import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { useContext, useEffect, useRef, useState, type MouseEvent } from 'react';
import { ActionMenu, atPointer, type MenuPlace } from './ActionMenu';
import { fileKind, isPicture, isVideo, pathReference } from './attachmentPreviews';
import {
  type AttachmentFilePreview,
  type FileVisualCategory,
  classifyAttachmentFile,
  formatAttachmentSize,
  localAttachmentPreview,
  parseTabularPreview,
  tabularDelimiter,
} from './filePreviews';
import { FileHost, Files } from './hooks';
import { ImagePreview } from './ImagePreview';
import { report } from './report';
import { saveAttachmentAs } from './saveFile';
import { showToast } from './Toast';
import type { Attachment } from './types';
import { VideoPreview } from './VideoPreview';

const nearCallbacks = new Map<Element, () => void>();
let nearObserver: IntersectionObserver | undefined;
let nearObserverCtor: typeof IntersectionObserver | undefined;

function observeNear(element: Element, onNear: () => void): () => void {
  if (!nearObserver || nearObserverCtor !== IntersectionObserver) {
    nearObserverCtor = IntersectionObserver;
    nearObserver = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (!entry.isIntersecting) continue;
          nearCallbacks.get(entry.target)?.();
          nearCallbacks.delete(entry.target);
          nearObserver?.unobserve(entry.target);
        }
      },
      { rootMargin: '100% 0px' },
    );
  }
  nearCallbacks.set(element, onNear);
  nearObserver.observe(element);
  return () => {
    nearCallbacks.delete(element);
    nearObserver?.unobserve(element);
  };
}

/**
 * A message's attachments: a thumbnail of each picture, which enlarges like
 * any image in the thread, and a thumbnail-sized preview card for each other
 * file and for a picture that cannot be shown.
 */
export function MessageAttachments({
  attachments,
  fail,
}: {
  attachments: Attachment[];
  fail(error: unknown): void;
}) {
  const files = useContext(Files);
  // A thread's attachments are saved on the host that runs it.
  const host = useContext(FileHost);
  const [menu, setMenu] = useState<{ at: MenuPlace; attachment: Attachment }>();
  if (!attachments.length) return null;
  // Opening and saving use the file itself, so they are offered only for one here.
  const here = files.local && host === null;
  const card = (attachment: Attachment) => (
    <FileCard
      key={attachment.path}
      attachment={attachment}
      title={here ? `Open ${attachment.name}` : `${attachment.name} is on the thread's host`}
      open={
        here
          ? () => void invoke('open_attachment', { path: attachment.path }).catch(fail)
          : undefined
      }
      menu={
        here
          ? (event) => setMenu({ at: atPointer(event, event.currentTarget), attachment })
          : undefined
      }
    />
  );
  return (
    <div className="message-attachments" aria-label="Attachments">
      {attachments.map((attachment) =>
        isPicture(attachment.mediaType) ? (
          <ImagePreview
            key={attachment.path}
            src={pathReference(attachment.path)}
            alt={attachment.name}
            name={attachment.name}
            host={host}
            variant="attachment"
            // A picture that cannot be shown is still a file to open or save.
            fallback={card(attachment)}
          />
        ) : isVideo(attachment.mediaType) ? (
          <VideoPreview
            key={attachment.path}
            src={pathReference(attachment.path)}
            alt={attachment.name}
            name={attachment.name}
            host={host}
            variant="attachment"
            fallback={card(attachment)}
          />
        ) : (
          card(attachment)
        ),
      )}
      {menu && (
        <ActionMenu
          at={menu.at}
          label="Attachment actions"
          actions={[
            {
              label: 'Save as…',
              run: () => {
                const anchor = menu.at.from as HTMLElement;
                void saveAttachmentAs(menu.attachment.path, menu.attachment.name).then(
                  (saved) => saved && showToast('Saved', anchor),
                  report,
                );
              },
            },
          ]}
          close={() => setMenu(undefined)}
        />
      )}
    </div>
  );
}

function AttachmentCardFooter({
  category,
  name,
  kind,
}: {
  category: FileVisualCategory;
  name: string;
  kind: string;
}) {
  return (
    <span className="attachment-file-footer">
      <FileTypeIcon category={category} />
      <span className="attachment-file-text">
        <span className="attachment-file-name">{name}</span>
        <span className="attachment-file-kind">{kind}</span>
      </span>
    </span>
  );
}

function FileTypeIcon({ category }: { category: FileVisualCategory }) {
  switch (category) {
    case 'pdf':
      return (
        <svg
          className="attachment-glyph attachment-glyph-pdf"
          viewBox="0 0 20 20"
          aria-hidden="true"
        >
          <path
            className="attachment-glyph-outline"
            d="M4.5 2h7l4 4v4.5M4.5 2A1.5 1.5 0 0 0 3 3.5v7M11.5 2v4h4"
          />
          <text x="9.5" y="17.2" textAnchor="middle" className="attachment-glyph-badge">
            PDF
          </text>
        </svg>
      );
    case 'markdown':
      return (
        <svg
          className="attachment-glyph attachment-glyph-doc"
          viewBox="0 0 20 20"
          aria-hidden="true"
        >
          <path
            className="attachment-glyph-outline"
            d="M5 2.5h10A1.5 1.5 0 0 1 16.5 4v9.2L12.7 17.5H5A1.5 1.5 0 0 1 3.5 16V4A1.5 1.5 0 0 1 5 2.5Z"
          />
          <path className="attachment-glyph-outline" d="M12.5 17.5V13.5h4" />
          <path
            className="attachment-glyph-detail"
            d="M6.5 6.8h2M10.2 6.8h3.3M6.5 10h7M6.5 13.2h4"
          />
        </svg>
      );
    case 'code':
      return (
        <svg
          className="attachment-glyph attachment-glyph-code"
          viewBox="0 0 20 20"
          aria-hidden="true"
        >
          <rect
            className="attachment-glyph-outline"
            x="3"
            y="2.5"
            width="14"
            height="15"
            rx="2.2"
          />
          <path
            className="attachment-glyph-detail"
            d="m8 7.8-2.3 2.2L8 12.2M12 7.8l2.3 2.2L12 12.2M10.7 6.8l-1.4 6.4"
          />
        </svg>
      );
    case 'data':
      return (
        <svg
          className="attachment-glyph attachment-glyph-data"
          viewBox="0 0 20 20"
          aria-hidden="true"
        >
          <rect
            className="attachment-glyph-outline"
            x="3"
            y="2.5"
            width="14"
            height="15"
            rx="2.2"
          />
          <path
            className="attachment-glyph-detail"
            d="M8.3 6.8c-1 0-1.3.5-1.3 1.2v1c0 .6-.4 1-1 1 .6 0 1 .4 1 1v1c0 .7.3 1.2 1.3 1.2M11.7 6.8c1 0 1.3.5 1.3 1.2v1c0 .6.4 1 1 1-.6 0-1 .4-1 1v1c0 .7-.3 1.2-1.3 1.2"
          />
        </svg>
      );
    case 'spreadsheet':
      return (
        <svg
          className="attachment-glyph attachment-glyph-sheet"
          viewBox="0 0 20 20"
          aria-hidden="true"
        >
          <rect className="attachment-glyph-outline" x="3" y="3" width="14" height="14" rx="2" />
          <path className="attachment-glyph-detail" d="M3 7.5h14M3 12h14M8.5 7.5V17" />
        </svg>
      );
    case 'archive':
      return (
        <svg
          className="attachment-glyph attachment-glyph-archive"
          viewBox="0 0 20 20"
          aria-hidden="true"
        >
          <rect
            className="attachment-glyph-outline"
            x="3.5"
            y="2.5"
            width="13"
            height="15"
            rx="2"
          />
          <path className="attachment-glyph-detail" d="M9 5h2M9 7.5h2M9 10h2M8.5 12.5h3v2.5h-3z" />
        </svg>
      );
    case 'media':
    case 'other':
      return (
        <svg
          className={`attachment-glyph attachment-glyph-${category}`}
          viewBox="0 0 20 20"
          aria-hidden="true"
        >
          <path
            className="attachment-glyph-outline"
            d="M5 2.5h6.8l4.7 4.7V16A1.5 1.5 0 0 1 15 17.5H5A1.5 1.5 0 0 1 3.5 16V4A1.5 1.5 0 0 1 5 2.5Z"
          />
          <path className="attachment-glyph-outline" d="M11.8 2.5v4.7h4.7" />
        </svg>
      );
  }
}

function FilePreviewSurface({
  attachment,
  category,
  kind,
  preview,
  brokenUrl,
  onBrokenImage,
}: {
  attachment: Attachment;
  category: FileVisualCategory;
  kind: string;
  preview: AttachmentFilePreview | undefined;
  brokenUrl: string | undefined;
  onBrokenImage(url: string): void;
}) {
  if (preview?.kind === 'image' && brokenUrl !== preview.url) {
    return (
      <img
        className="attachment-file-page"
        src={preview.url}
        alt=""
        onError={() => onBrokenImage(preview.url)}
      />
    );
  }

  const delimiter = tabularDelimiter(attachment);
  if (preview?.kind === 'text' && delimiter) {
    const rows = parseTabularPreview(preview.text, delimiter);
    if (rows.length > 0) {
      const colCount = Math.max(...rows.map((row) => row.length));
      return (
        <span className="attachment-file-table">
          {rows.map((row, rowIndex) => (
            <span
              key={rowIndex}
              className={
                rowIndex === 0
                  ? 'attachment-table-row attachment-table-head'
                  : 'attachment-table-row'
              }
              style={{ gridTemplateColumns: `repeat(${colCount}, minmax(0, 1fr))` }}
            >
              {Array.from({ length: colCount }, (_, colIndex) => (
                <span key={colIndex} className="attachment-table-cell">
                  {row[colIndex] ?? ''}
                </span>
              ))}
            </span>
          ))}
        </span>
      );
    }
  }

  if (preview?.kind === 'text' && preview.text.trim().length > 0) {
    const prose = category === 'markdown';
    const lines = preview.text.split('\n');
    return (
      <span className="attachment-file-snippet" data-prose={prose ? '' : undefined}>
        {lines.map((line, index) => {
          if (line.length === 0) {
            return <span key={index} className="attachment-snippet-gap" />;
          }
          const displayLine = line.replace(/\t/g, '  ');
          const heading = prose && /^#{1,4}\s/.test(displayLine);
          return (
            <span
              key={index}
              className={
                heading
                  ? 'attachment-snippet-line attachment-snippet-heading'
                  : 'attachment-snippet-line'
              }
            >
              {displayLine}
            </span>
          );
        })}
      </span>
    );
  }

  const sizeLabel = formatAttachmentSize(preview?.size);

  if (category === 'pdf') {
    return (
      <span className="attachment-sheet attachment-sheet-pdf">
        <span className="attachment-sheet-title" />
        <span className="attachment-sheet-sub" />
        <span className="attachment-sheet-cols">
          <span />
          <span />
        </span>
        <span className="attachment-sheet-rows">
          <span />
          <span />
          <span />
        </span>
      </span>
    );
  }

  if (category === 'spreadsheet') {
    return (
      <span className="attachment-sheet attachment-sheet-grid">
        <span className="attachment-grid-head" />
        <span className="attachment-grid-body">
          <span />
          <span />
          <span />
          <span />
        </span>
      </span>
    );
  }

  if (category === 'markdown' || category === 'code' || category === 'data') {
    return (
      <span className="attachment-sheet attachment-sheet-lines" data-category={category}>
        <span style={{ width: '68%' }} />
        <span style={{ width: '92%' }} />
        <span style={{ width: '84%' }} />
        <span style={{ width: '54%' }} />
        <span style={{ width: '88%' }} />
        <span style={{ width: '74%' }} />
      </span>
    );
  }

  return (
    <span className="attachment-sheet attachment-sheet-binary">
      <span className="attachment-binary-kind">{kind}</span>
      {sizeLabel && <span className="attachment-binary-size">{sizeLabel}</span>}
    </span>
  );
}

/**
 * A file's thumbnail card: a miniature preview of its contents above its
 * type icon and filename, sized to sit evenly beside picture thumbnails.
 * Renders as a button that opens the file when `open` is given, otherwise a label.
 */
export function FileCard({
  attachment,
  title,
  open,
  menu,
  previewOverride,
}: {
  attachment: Attachment;
  title?: string;
  open?: () => void;
  /** Opens the card's context menu. */
  menu?: (event: MouseEvent<HTMLElement>) => void;
  /** Preview read directly from an uploading composer Blob before `attachment.path` exists. */
  previewOverride?: AttachmentFilePreview;
}) {
  const files = useContext(Files);
  const host = useContext(FileHost);
  const readPreview = files.readAttachmentPreview;
  const heldPreview = files.heldAttachmentPreview;
  const cached =
    previewOverride ??
    (attachment.path
      ? (localAttachmentPreview(attachment.path, host) ?? heldPreview?.(attachment.path, '', host))
      : undefined);

  const cardRef = useRef<HTMLElement | null>(null);
  const [near, setNear] = useState(() => typeof IntersectionObserver === 'undefined');
  const [retryCount, setRetryCount] = useState(0);
  const reqKey = attachment.path ? `${host ?? ''}\0${attachment.path}\0${retryCount}` : '';
  const [fetched, setFetched] = useState<{ key: string; preview: AttachmentFilePreview }>();
  const [brokenUrl, setBrokenUrl] = useState<string>();

  useEffect(() => {
    const element = cardRef.current;
    if (near || previewOverride || !element || !readPreview || !attachment.path) return;
    return observeNear(element, () => setNear(true));
  }, [near, previewOverride, readPreview, attachment.path]);

  useEffect(() => {
    if (!near || !readPreview || !attachment.path) return;
    let active = true;
    let failed = false;
    let synced = false;
    const subscription = host
      ? listen<{ host: string }>('river-pilot-peer-synced', ({ payload }) => {
          if (!active || payload.host !== host) return;
          if (failed) {
            setRetryCount((current) => current + 1);
          } else {
            synced = true;
          }
        }).catch(() => undefined)
      : Promise.resolve(undefined);
    void subscription
      .then(() => readPreview(attachment.path, '', host))
      .then(
        (preview) => {
          if (active) setFetched({ key: reqKey, preview });
        },
        (error: unknown) => {
          if (!active) return;
          failed = true;
          console.debug('attachment preview read failed', attachment.path, error);
          if (synced) {
            setRetryCount((current) => current + 1);
          }
        },
      );
    return () => {
      active = false;
      void subscription.then((unlisten) => unlisten?.());
    };
  }, [near, readPreview, attachment.path, host, reqKey]);

  const shownPreview = (fetched?.key === reqKey ? fetched.preview : undefined) ?? cached;
  const kind = fileKind(attachment);
  const category = classifyAttachmentFile(attachment);

  const body = (
    <>
      <span className="attachment-file-preview" aria-hidden="true">
        <FilePreviewSurface
          attachment={attachment}
          category={category}
          kind={kind}
          preview={shownPreview}
          brokenUrl={brokenUrl}
          onBrokenImage={setBrokenUrl}
        />
      </span>
      <AttachmentCardFooter category={category} name={attachment.name} kind={kind} />
    </>
  );

  return open ? (
    <button
      ref={(node) => {
        cardRef.current = node;
      }}
      type="button"
      className="attachment-file"
      data-file-category={category}
      title={title}
      onClick={() => {
        open();
      }}
      onContextMenu={(event) => {
        if (!menu) return;
        event.preventDefault();
        event.stopPropagation();
        menu(event);
      }}
    >
      {body}
    </button>
  ) : (
    <span
      ref={(node) => {
        cardRef.current = node;
      }}
      className="attachment-file"
      data-file-category={category}
      title={title ?? attachment.name}
    >
      {body}
    </span>
  );
}
