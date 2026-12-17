import { useLayoutEffect, useRef, useState, type KeyboardEvent } from 'react';
import { createPortal } from 'react-dom';
import { useDismiss } from './hooks';
import { placeBeside } from './placement';
import type { Thread } from './types';

/** Mark finished also retires a delegated thread. */
export type Departure = 'backlog' | 'retired' | 'finished';

/** Only a return to Active or a move that leaves placement unchanged skips confirmation. */
export function departure(
  from: Thread['placement'],
  to: Departure | 'active',
): Departure | undefined {
  if (to === 'active' || from === to || (to === 'finished' && from === 'retired')) return undefined;
  return to;
}

/** Moving a parent takes its live descendants with it (the host's `family`). */
export function movingSubthreads(threads: readonly Thread[], id: string): Thread[] {
  const family = new Set([id]);
  for (let size = 0; size !== family.size;) {
    size = family.size;
    for (const thread of threads)
      if (thread.parent && family.has(thread.parent)) family.add(thread.id);
  }
  return threads.filter(
    (thread) => thread.id !== id && family.has(thread.id) && thread.placement !== 'retired',
  );
}

/**
 * Where the confirmation for a move of thread `id` points: at `from`, the
 * control that asked, while it is on screen; else at the thread's row in the
 * thread list, when one is in view; else nowhere, and it opens in the middle
 * of the window.
 */
export function anchorFor(from: Element | null | undefined, id: string): DOMRect | undefined {
  const shown = (element: Element) => {
    const rect = element.getBoundingClientRect();
    const frame = element.closest('nav')?.getBoundingClientRect();
    const inside = !frame || (rect.top >= frame.top && rect.bottom <= frame.bottom);
    return element.isConnected && rect.width > 0 && rect.height > 0 && inside ? rect : undefined;
  };
  if (from) {
    const rect = shown(from);
    if (rect) return rect;
  }
  for (const row of document.querySelectorAll<HTMLElement>('.thread-row[data-thread]')) {
    const rect = row.dataset.thread === id ? shown(row) : undefined;
    if (rect) return rect;
  }
  return undefined;
}

const WORDS: Record<Departure, { verb: string; busy: string; effect: string }> = {
  backlog: {
    verb: 'Move to Backlog',
    busy: 'Moving…',
    effect: 'It keeps waking itself. To stop that, use Stop persisting.',
  },
  retired: {
    verb: 'Retire',
    busy: 'Retiring…',
    effect: 'Persistence turns off, so it stops waking itself.',
  },
  finished: {
    verb: 'Mark finished',
    busy: 'Finishing…',
    effect: 'It retires, so it stops waking itself.',
  },
};

/** Confirms a user's move beside its trigger. Agent actions go directly through the host. */
export function PlacementConfirm({
  thread,
  departure,
  subthreads = [],
  unused,
  anchor,
  returnFocus,
  move,
  close,
}: {
  thread: Pick<Thread, 'title' | 'persistent' | 'status' | 'placement' | 'parent'>;
  departure: Departure;
  subthreads?: readonly Pick<Thread, 'title' | 'persistent'>[];
  /** True confirms an empty thread. False cannot rule out deletion on the owner after retirement. */
  unused?: boolean;
  /** Where the control that asked is (`anchorFor`); absent, the middle of the window. */
  anchor?: DOMRect;
  /** What gets focus back when the popover closes, if it is still there. */
  returnFocus?: Element | null;
  /** Makes the move; the popover closes once it is made and shows why if it is refused. */
  move(): Promise<unknown>;
  close(): void;
}) {
  const box = useRef<HTMLDivElement>(null);
  const [moving, setMoving] = useState(false);
  /** Why the host refused the move; a new object each time, so focus returns to Cancel each time. */
  const [refusal, setRefusal] = useState<{ text: string }>();
  const cancel = useRef<HTMLButtonElement>(null);
  useDismiss(!moving, box, close);
  // Placed on the element itself before the first paint, so Cancel can take
  // focus at once: a hidden element cannot.
  useLayoutEffect(() => {
    const element = box.current!;
    const update = () => {
      const { width, height } = element.getBoundingClientRect();
      const at = placeBeside({ width, height }, anchor, {
        width: window.innerWidth,
        height: window.innerHeight,
      });
      element.style.left = `${at.left}px`;
      element.style.top = `${at.top}px`;
      element.style.setProperty('--caret', `${at.caret}px`);
      element.dataset.side = at.side;
    };
    update();
    const observer = new ResizeObserver(update);
    observer.observe(element);
    window.addEventListener('resize', update);
    return () => {
      observer.disconnect();
      window.removeEventListener('resize', update);
    };
  }, [anchor]);
  const retiring = departure === 'retired';
  const running = thread.status === 'running';
  const blocked = retiring && running;
  // Default to Cancel on open, after a refusal, and when live work disables Retire.
  useLayoutEffect(() => cancel.current!.focus({ preventScroll: true }), [refusal, blocked]);
  // A replacement confirmation takes focus after this cleanup. Don't take
  // it back from an editor the user entered while the move was pending.
  useLayoutEffect(() => {
    const dialog = box.current!;
    return () => {
      const active = document.activeElement;
      if (active && active !== document.body && !dialog.contains(active)) return;
      if (
        returnFocus instanceof HTMLElement &&
        returnFocus.isConnected &&
        returnFocus !== document.body
      ) {
        returnFocus.focus({ preventScroll: true });
        if (document.activeElement === returnFocus) return;
      }
      // The initiating menu may have closed or the move removed its row.
      document
        .querySelector<HTMLElement>('.sidebar-focus [aria-checked="true"]')
        ?.focus({ preventScroll: true });
    };
  }, [returnFocus]);
  // Tab stays on the popover's two buttons while it is open, and on the
  // popover itself while a move waits with both buttons off.
  const trap = (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.key === 'Enter' && event.target instanceof HTMLButtonElement) {
      event.preventDefault();
      if (!event.repeat && !event.nativeEvent.isComposing) event.target.click();
      return;
    }
    if (event.key !== 'Tab') return;
    event.preventDefault();
    const buttons = [...box.current!.querySelectorAll<HTMLButtonElement>('button:enabled')];
    if (!buttons.length) {
      box.current!.focus({ preventScroll: true });
      return;
    }
    const at = buttons.indexOf(document.activeElement as HTMLButtonElement);
    const next = (at + (event.shiftKey ? -1 : 1) + buttons.length) % buttons.length;
    buttons[next].focus();
  };
  const words = WORDS[departure];
  const backlog = departure === 'backlog';
  const persistent = subthreads.filter((child) => child.persistent).map((child) => child.title);
  const others = subthreads.length - persistent.length;
  const one = persistent.length === 1;
  const note = backlog
    ? one
      ? 'Its persistent subthread moves with it and keeps waking itself'
      : `${persistent.length} persistent subthreads move with it and keep waking themselves`
    : one
      ? 'Its persistent subthread retires with it'
      : `${persistent.length} persistent subthreads retire with it`;

  return createPortal(
    <div
      ref={box}
      className="placement-confirm"
      role="dialog"
      aria-labelledby="placement-confirm-title"
      aria-describedby="placement-confirm-description"
      aria-busy={moving || undefined}
      tabIndex={-1}
      onKeyDown={trap}
    >
      <h2 id="placement-confirm-title">{retiring ? 'Retire thread' : words.verb}?</h2>
      <div id="placement-confirm-description">
        <p>
          <strong>“{thread.title}”</strong>{' '}
          {backlog ? (
            <>
              {thread.parent
                ? 'will become an independent thread'
                : `will leave ${thread.placement === 'retired' ? 'Retired' : 'Active'}`}
              .
              <br />
              You can move it to Active anytime.
            </>
          ) : retiring && unused ? (
            'has no saved content. Retiring it will delete it permanently.'
          ) : retiring ? (
            <>
              will leave this list. Threads without saved content are permanently deleted.
              <br />
              You can restore saved threads from Retired.
            </>
          ) : (
            'will move to Retired. You can restore saved threads anytime.'
          )}
        </p>
        {backlog && (running || thread.status === 'delegating') && (
          <p>Work will continue in Backlog.</p>
        )}
        {blocked && (
          <p className="placement-warning">Stop the active turn before retiring this thread.</p>
        )}
        {retiring && thread.status === 'waiting' && (
          <p className="placement-warning">
            Retiring ends the current turn and skips the open question.
          </p>
        )}
        {others > 0 && (
          <p>This move also affects {others === 1 ? '1 subthread' : `${others} subthreads`}.</p>
        )}
        {thread.persistent && <p>{words.effect}</p>}
        {persistent.length > 0 && (
          <p className="placement-confirm-subthreads" title={persistent.join(', ')}>
            {note}: {persistent.join(', ')}
          </p>
        )}
      </div>
      {refusal && <p role="alert">{refusal.text}</p>}
      <div className="placement-confirm-actions">
        <button
          ref={cancel}
          type="button"
          disabled={moving}
          onClick={() => {
            close();
          }}
        >
          Cancel
        </button>
        <button
          type="button"
          className={backlog ? 'primary' : 'danger'}
          disabled={moving || blocked}
          onClick={() => {
            // The button is about to turn off, which would drop focus to the
            // window behind: the popover holds it until the host answers.
            box.current!.focus({ preventScroll: true });
            setMoving(true);
            setRefusal(undefined);
            move().then(close, (failure: unknown) => {
              setMoving(false);
              setRefusal({ text: failure instanceof Error ? failure.message : String(failure) });
            });
          }}
        >
          {moving ? words.busy : words.verb}
        </button>
      </div>
    </div>,
    document.body,
  );
}
