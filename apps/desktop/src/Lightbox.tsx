import { useEffect, useLayoutEffect, useRef, type ReactNode, type RefObject } from 'react';
import { createPortal } from 'react-dom';
import { claimEscape } from './hooks';
import { imeKey } from './keys';
import { showInfoDialog } from './inputModality';

/** Whether `target` is in an open menu, which takes the arrow keys itself. */
export function inMenu(target: EventTarget | null): boolean {
  return target instanceof Element && target.closest('[role="menu"]') !== null;
}

/** Space kept between a lightbox and the edges of the pane it covers. */
const INSET = 12;

/**
 * A modal for content that outgrows its place in the transcript. It covers
 * the pane (`data-lightbox-scope`) that holds its anchor, or the window when
 * no pane holds it. With `bare` it has no frame or header, only its content,
 * centered in the window whatever pane it came from: a click beside it or
 * Escape closes it.
 */
export function Lightbox({
  className,
  label,
  closeLabel,
  anchor,
  actions,
  children,
  copy,
  step,
  bare = false,
  close,
}: {
  className: string;
  label: string;
  /** Names the header's close button; a `bare` lightbox has none. */
  closeLabel?: string;
  anchor: RefObject<Element | null>;
  actions?: ReactNode;
  children: ReactNode;
  /** Copies what the lightbox shows, on Cmd/Ctrl+C when no text is selected. */
  copy?: () => void;
  /** Shows the previous (-1) or next (1) of a series, on the Left and Right arrow keys. */
  step?: (by: -1 | 1) => void;
  /** No frame or header. What it shows closes it on a click beside that. */
  bare?: boolean;
  close(): void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const closeRef = useRef(close);
  useLayoutEffect(() => {
    closeRef.current = close;
  }, [close]);
  useLayoutEffect(() => {
    const element = dialog.current!;
    const scope = anchor.current?.closest('[data-lightbox-scope]');
    if (!scope) return;
    if (!bare) element.dataset.bounded = '';
    // The pane can move without resizing (mirrored layout, swapped split) or
    // be hidden, so follow its box every frame while the lightbox is open.
    let shown = '';
    let frame = 0;
    const place = () => {
      const box = scope.getBoundingClientRect();
      if (box.width <= 2 * INSET || box.height <= 2 * INSET) {
        // The pane was hidden: a modal with nothing to show would only
        // block the window.
        closeRef.current();
        return;
      }
      if (bare) {
        frame = requestAnimationFrame(place);
        return;
      }
      const next = [
        box.left + INSET,
        box.top + INSET,
        box.width - 2 * INSET,
        box.height - 2 * INSET,
      ];
      const key = next.join();
      if (key !== shown) {
        shown = key;
        const [left, top, width, height] = next;
        Object.assign(element.style, {
          left: `${left}px`,
          top: `${top}px`,
          width: `${width}px`,
          height: `${height}px`,
        });
      }
      frame = requestAnimationFrame(place);
    };
    place();
    return () => cancelAnimationFrame(frame);
  }, [anchor, bare]);
  useEffect(() => {
    const element = dialog.current!;
    const previous = document.activeElement;
    showInfoDialog(element);
    return () => {
      element.close();
      if (previous instanceof HTMLElement) previous.focus();
    };
  }, []);
  useEffect(() => {
    // Lightboxes nest (an image inside an expanded table), and modal dialogs
    // stack in document order, so Escape belongs to the last one open.
    const onKey = (e: KeyboardEvent) => {
      const open = document.querySelectorAll('dialog[open]');
      if (open[open.length - 1] !== dialog.current) return;
      if (claimEscape(e)) close();
      else if (
        copy &&
        !e.defaultPrevented &&
        (e.metaKey || e.ctrlKey) &&
        !e.shiftKey &&
        !e.altKey &&
        e.key.toLowerCase() === 'c' &&
        (window.getSelection()?.isCollapsed ?? true)
      ) {
        e.preventDefault();
        copy();
      } else if (
        step &&
        !e.defaultPrevented &&
        (e.key === 'ArrowLeft' || e.key === 'ArrowRight') &&
        !(e.metaKey || e.ctrlKey || e.altKey || e.shiftKey || imeKey(e)) &&
        !inMenu(e.target)
      ) {
        e.preventDefault();
        step(e.key === 'ArrowLeft' ? -1 : 1);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [close, copy, step]);
  return createPortal(
    <dialog
      ref={dialog}
      className={`lightbox ${className}`}
      aria-label={label}
      // A lightbox opened from inside this one stays inside it.
      data-lightbox-scope=""
      data-bare={bare ? '' : undefined}
      onCancel={(event) => {
        event.preventDefault();
        close();
      }}
      onClick={(event) => {
        if (!bare && event.target === event.currentTarget) close();
      }}
    >
      {!bare && (
        <header>
          <span>{label}</span>
          {actions}
          <button
            type="button"
            aria-label={closeLabel}
            onClick={() => {
              close();
            }}
          >
            ✕
          </button>
        </header>
      )}
      {children}
    </dialog>,
    document.body,
  );
}
