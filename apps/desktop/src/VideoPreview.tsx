import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import {
  useCallback,
  useContext,
  useEffect,
  useRef,
  useState,
  type KeyboardEvent as ReactKeyboardEvent,
  type MouseEvent,
  type ReactNode,
  type SyntheticEvent,
} from 'react';
import { ActionMenu, atPointer, type MenuAction, type MenuPlace } from './ActionMenu';
import { fileReference } from './fileReference';
import { Files } from './hooks';
import { showInfoDialog } from './inputModality';
import { report } from './report';
import { saveMediaAs } from './saveFile';
import { showToast } from './Toast';
import { usePeerRead } from './usePeerRead';
import { documentBasename, isLocalAbsolutePath } from './workspace';

const HAVE_CURRENT_DATA = 2;

export function formatVideoDuration(durationMs: number): string {
  const totalSecs = Math.max(0, Math.round(durationMs / 1000));
  const hours = Math.floor(totalSecs / 3600);
  const mins = Math.floor((totalSecs % 3600) / 60);
  const secs = totalSecs % 60;
  const pad = (n: number) => String(n).padStart(2, '0');
  return hours > 0 ? `${hours}:${pad(mins)}:${pad(secs)}` : `${mins}:${pad(secs)}`;
}

function nudgeFirstFrame(video: HTMLVideoElement) {
  if (
    !video.autoplay &&
    video.paused &&
    !video.seeking &&
    video.currentTime === 0 &&
    video.readyState < HAVE_CURRENT_DATA &&
    Number.isFinite(video.duration) &&
    video.duration > 0
  ) {
    try {
      video.currentTime = 0;
    } catch {
      // Leave the preview usable if the engine refuses a zero seek.
    }
  }
}

export function VideoPlayBadge() {
  return (
    <span className="video-play-badge" aria-hidden="true">
      <svg viewBox="0 0 24 24">
        <path d="M8.5 6.8c0-.8.88-1.28 1.56-.85l8.4 5.2c.64.4.64 1.3 0 1.7l-8.4 5.2c-.68.43-1.56-.05-1.56-.85V6.8Z" />
      </svg>
    </span>
  );
}

/**
 * Video preview matching `ImagePreview`'s geometry (`120px` below chat bubbles, `96px` in
 * `.turn-images`, `56×56` in `.tray`, and inline in Markdown). Renders frame 0 and duration
 * natively via `<video preload="metadata">` over `<url_scheme>-media:` HTTP `206` ranges,
 * and opens `VideoLightbox` on click.
 */
export function VideoPreview({
  src,
  alt,
  name,
  cwd,
  host,
  variant = 'inline',
  streaming = false,
  fallback,
}: {
  src: string;
  alt: string;
  name?: string;
  cwd?: string;
  host: string | null;
  variant?: 'inline' | 'attachment';
  streaming?: boolean;
  fallback?: ReactNode;
}) {
  const files = useContext(Files);
  const path = fileReference(src)?.path;
  const file = name ?? (path ? documentBasename(path, cwd ?? '') : undefined);
  const label = [alt || 'Video', file && file !== alt && `(${file})`].filter(Boolean).join(' ');

  const [enlarged, setEnlarged] = useState(false);
  const [menu, setMenu] = useState<MenuPlace>();
  const [durationMs, setDurationMs] = useState<number>();
  const [brokenGeneration, setBrokenGeneration] = useState<number>();
  const generationRef = useRef(0);
  const anchorRef = useRef<HTMLButtonElement>(null);

  const loadStream = useCallback(async (): Promise<{ url: string; generation: number }> => {
    const generation = ++generationRef.current;
    const reference = fileReference(src);
    if (!reference) {
      if (/^data:video\//i.test(src)) return { url: src, generation };
      throw new Error(`Unsupported video source: ${src}`);
    }
    const home = reference.path.startsWith('~/') || reference.path.startsWith('~\\');
    if (!cwd && !isLocalAbsolutePath(reference.path) && !home) {
      throw new Error(`No workspace is available to resolve ${reference.path}`);
    }
    const url = await invoke<string>('open_media_stream', {
      path: reference.path,
      cwd: cwd ?? '',
      host,
    });
    return { url, generation };
  }, [src, cwd, host]);

  const streamRead = usePeerRead(host, loadStream);
  const retryAfterStream = useRef(false);
  const { value: stream, error: streamError, retry } = streamRead;
  const streamUrl = stream?.url;
  const isBroken = stream !== undefined && brokenGeneration === stream.generation;
  useEffect(() => {
    if (streaming) {
      retryAfterStream.current = true;
      return;
    }
    if (!retryAfterStream.current) return;
    if (stream !== undefined && !isBroken) {
      retryAfterStream.current = false;
      return;
    }
    if (streamError === 'failed' || isBroken) {
      retryAfterStream.current = false;
      retry();
    }
  }, [streaming, stream, streamError, isBroken, retry]);

  useEffect(() => {
    if (!host || !isBroken) return;
    let active = true;
    const subscription = listen<{ host: string }>('river-pilot-peer-synced', ({ payload }) => {
      if (active && payload.host === host) {
        retry();
      }
    }).catch(() => undefined);
    return () => {
      active = false;
      void subscription.then((unlisten) => unlisten?.());
    };
  }, [host, isBroken, retry]);

  if ((streamError === 'failed' || (stream !== undefined && isBroken)) && fallback !== undefined) {
    return fallback;
  }

  const onLoadedMetadata = (event: SyntheticEvent<HTMLVideoElement>) => {
    const video = event.currentTarget;
    if (Number.isFinite(video.duration) && video.duration > 0) {
      setDurationMs(Math.round(video.duration * 1000));
    }
    nudgeFirstFrame(video);
  };

  const canOpenExternally = files.local && host === null && path !== undefined;
  const actions = (anchor: HTMLElement | null): MenuAction[] => {
    if (!path) return [];
    const displayName = file ?? 'video.mp4';
    const items: MenuAction[] = [];
    if (canOpenExternally) {
      items.push({
        label: 'Open externally',
        run: () => {
          void invoke('open_media_file', { path, cwd: cwd ?? '' }).catch(report);
        },
      });
    }
    items.push({
      label: 'Save as…',
      run: () => {
        void saveMediaAs(path, cwd ?? '', host, displayName).then(
          (saved) => saved && anchor && showToast('Saved', anchor),
          report,
        );
      },
    });
    return items;
  };

  const openContextMenu = (event: MouseEvent<HTMLElement>) => {
    if (!path) return;
    event.preventDefault();
    setMenu(atPointer(event, event.currentTarget));
  };

  return (
    <span
      className={`image-preview video-preview${variant === 'attachment' ? ' image-preview-attachment' : ''}`}
    >
      <span className="image-frame">
        <span className="image-shot">
          <button
            ref={anchorRef}
            type="button"
            className="image-thumbnail video-thumbnail"
            aria-label={`Play video: ${label}`}
            title={label}
            onClick={() => setEnlarged(true)}
            onContextMenu={openContextMenu}
          >
            {stream && !isBroken ? (
              <video
                key={stream.generation}
                className="video-thumbnail-frame"
                src={stream.url}
                preload="metadata"
                muted
                playsInline
                aria-hidden="true"
                tabIndex={-1}
                onLoadedMetadata={onLoadedMetadata}
                onError={() => setBrokenGeneration(stream.generation)}
              />
            ) : (
              <span
                className="video-poster-placeholder"
                style={{ aspectRatio: '16 / 9' }}
                aria-hidden="true"
              />
            )}
            <VideoPlayBadge />
            {durationMs !== undefined && (
              <span className="video-duration-pill" aria-hidden="true">
                {formatVideoDuration(durationMs)}
              </span>
            )}
          </button>
        </span>
      </span>
      {menu && (
        <ActionMenu
          at={menu}
          label="Video actions"
          actions={actions(menu.from as HTMLElement | null)}
          close={() => setMenu(undefined)}
        />
      )}
      {enlarged && streamUrl && (
        <VideoLightbox
          streamUrl={streamUrl}
          label={label}
          close={() => {
            setEnlarged(false);
            anchorRef.current?.focus();
          }}
        />
      )}
    </span>
  );
}

function VideoLightbox({
  streamUrl,
  label,
  close,
}: {
  streamUrl: string;
  label: string;
  close(): void;
}) {
  const dialogRef = useRef<HTMLDialogElement>(null);
  const videoRef = useRef<HTMLVideoElement>(null);
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    const dialog = dialogRef.current;
    if (dialog && !dialog.open) {
      showInfoDialog(dialog);
    }
  }, []);

  const onKeyDown = (event: ReactKeyboardEvent<HTMLDialogElement>) => {
    if (event.key === 'Escape') {
      event.preventDefault();
      close();
      return;
    }
    const video = videoRef.current;
    if (!video) return;
    if (event.key === ' ' && event.target === dialogRef.current) {
      event.preventDefault();
      if (video.paused) void video.play().catch(() => {});
      else video.pause();
    } else if (event.key === 'ArrowLeft') {
      event.preventDefault();
      video.currentTime = Math.max(0, video.currentTime - 5);
    } else if (event.key === 'ArrowRight') {
      event.preventDefault();
      video.currentTime = Math.min(video.duration || Infinity, video.currentTime + 5);
    }
  };

  return (
    <dialog
      ref={dialogRef}
      className="image-lightbox video-lightbox"
      aria-label={label}
      onCancel={(event) => {
        event.preventDefault();
        close();
      }}
      onKeyDown={onKeyDown}
      onClick={(event) => {
        if (event.target === dialogRef.current) close();
      }}
    >
      <div className="video-lightbox-stage">
        <button
          type="button"
          className="video-lightbox-close"
          aria-label="Close video player"
          onClick={close}
        >
          <svg viewBox="0 0 14 14" aria-hidden="true">
            <path d="M3 3l8 8M11 3l-8 8" />
          </svg>
        </button>
        {failed ? (
          <div className="video-lightbox-error">Video stream unavailable</div>
        ) : (
          <video
            ref={videoRef}
            className="video-lightbox-player"
            src={streamUrl}
            controls
            autoPlay
            playsInline
            onError={() => setFailed(true)}
          />
        )}
      </div>
    </dialog>
  );
}
