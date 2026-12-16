import {
  type ReactNode,
  type RefObject,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react';
import { backend } from './api';
import { copyText } from './clipboard';
import { claimEscape } from './hooks';
import { imeKey } from './keys';
import { PLATFORMS } from './phoneText';
import { allowPhones, restPhones } from './phonesSwitch';
import type { PhoneAttempt, PhoneOfferState, PhonePairing, PhoneStatus } from './types';

/** How a code ended, as the sheet says it. */
export type Outcome =
  | { kind: 'paired'; name: string }
  | { kind: 'denied' }
  | { kind: 'expired' }
  | { kind: 'leaked' }
  | { kind: 'cancelled'; name?: string }
  | { kind: 'replaced' }
  | { kind: 'closed' }
  /** Phones could not be let in at all, so no code was made: why. */
  | { kind: 'unready'; error: string }
  /** An Allow or Deny the daemon refused, after which the code closed: its word. */
  | { kind: 'failed'; choice: 'allow' | 'deny'; error: string };

/** A pairing code shown now: its secret part goes the moment a phone presents it or it ends. */
interface Session {
  /** Which press of Pair a phone this is; a reply for another is stale. */
  id: number;
  offer?: string;
  /** The link and QR code: the password itself. Dropped once a phone presents it, its time is up, or it ends. */
  secret?: Pick<PhonePairing, 'link' | 'svg'>;
  /** Seconds the code has left, by the daemon's clock, as its latest answer said. */
  remaining?: number;
  /** The daemon said the code's time is up; its next answer says how it ended. */
  up?: boolean;
  /** The phone waiting for Allow, as the latest answer showed it. */
  waiting?: PhoneAttempt;
  /** The phone waiting reconnected since it was first shown, so its digits changed. */
  reattached?: boolean;
  /** Allow or Deny, sent for `waiting` and not yet answered. */
  answering?: 'allow' | 'deny';
  outcome?: Outcome;
  copy?: 'copying' | 'copied';
}

/** How often the sheet asks what became of its code; the countdown moves with the answers. */
const POLL_MS = 1000;

/** How often a code asked for before phones could connect looks whether they can now, and how long it waits. */
const READY_POLL_MS = 400;
const READY_WAIT_MS = 20_000;

/** "418 207": the digits as both ends show them. */
export function spaced(digits: string) {
  return digits.length === 6 ? `${digits.slice(0, 3)} ${digits.slice(3)}` : digits;
}

/** Opens a code; with `rests`, the daemon turns phones off again once it ends, if none is paired. */
const openCode = (rests: boolean) =>
  backend<PhonePairing>('phone_pair', rests ? { rest: true } : {});

/** Whether phones are off now, by the daemon's word. */
const turnedOff = async () => !(await backend<PhoneStatus>('phones', {})).connections?.phones;

/** An error's own words, never an object's dump. */
function words(error: unknown) {
  const text = error instanceof Error ? error.message : String(error);
  return text.replace(/^Error: /, '').trim() || 'the daemon refused it';
}

/**
 * Pair a phone: lets phones connect where they can't yet, opens a one-time
 * code and shows it until a phone presents it. Then it asks the user to Allow that phone, naming the exact attempt it
 * answers, until it is allowed, denied, the sheet closes, or the code ends.
 * Whether the code has expired is the daemon's to say, by its own clock: the
 * window counts down only what the daemon tells it is left. Every call goes
 * to this window's own host, so a code opened on a linked host's Settings is
 * answered here, in the window that opened it.
 */
export function PairPhone({
  ready,
  off = false,
  rests,
  fallback,
  fail,
}: {
  ready: boolean;
  /** Phones can't connect until one is paired: a code lets them first. */
  off?: boolean;
  /**
   * The daemon turns phones off by itself (`PhoneStatus.rests`). Where it
   * doesn't, the user has the switch, and a code never turns phones on.
   */
  rests: boolean;
  /** Where focus goes when the sheet closes while Pair a phone is disabled. */
  fallback: RefObject<HTMLElement | null>;
  fail(error: unknown): void;
}) {
  const [session, setSession] = useState<Session>();
  const [expanded, setExpanded] = useState(false);
  // The session that may still change what shows, and its code while that
  // code is still open, which closing, unmounting or the window going away
  // cancels. Replies for any other session are stale.
  // One `left` behind as the window went away never asks for phones again.
  const current = useRef<{ id: number; offer?: string; left?: boolean }>(undefined);
  const sessions = useRef(0);
  const trigger = useRef<HTMLButtonElement>(null);
  const panel = useRef<HTMLDialogElement>(null);
  const heading = useRef<HTMLHeadingElement>(null);
  const restore = useRef(false);
  const report = useRef(fail);
  const resting = useRef(rests);
  useEffect(() => {
    report.current = fail;
    resting.current = rests;
  }, [fail, rests]);

  const rest = (after?: Promise<unknown>) => {
    if (resting.current) restPhones(after);
  };
  const cancel = (offer: string) => {
    rest(backend('phone_pair_cancel', { offer }).catch((error: unknown) => report.current(error)));
  };
  // A code left open when Settings goes away, or the window does, stops
  // working, and refuses a phone that waits on it. The window going away
  // cancels it as best it can.
  useEffect(() => {
    const leave = () => {
      const open = current.current;
      current.current = open && { id: open.id, left: true };
      if (open?.offer) cancel(open.offer);
      else if (open) rest();
    };
    window.addEventListener('pagehide', leave);
    return () => {
      window.removeEventListener('pagehide', leave);
      leave();
      current.current = undefined;
    };
    // `cancel` and `rest` read only refs.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  /** Ends the session: its code is closed already, by the daemon or by this sheet. */
  const end = (id: number, outcome: Outcome | ((shown: Session) => Outcome)) => {
    if (current.current?.id !== id) return;
    current.current = { id };
    setSession((shown) =>
      shown?.id === id
        ? { id, outcome: typeof outcome === 'function' ? outcome(shown) : outcome }
        : shown,
    );
  };

  /**
   * Shows what the daemon says became of the session's code. Says whether
   * to ask again at once: its time is up, and the daemon has still to say
   * how it ended.
   */
  const apply = (id: number, next: PhoneOfferState): boolean => {
    if (current.current?.id !== id) return false;
    switch (next.state) {
      case 'open': {
        const up = next.remaining !== undefined && next.remaining <= 0;
        setSession((shown) =>
          shown?.id === id && !shown.outcome
            ? {
                ...shown,
                remaining: next.remaining,
                // Its time is up: off the screen now, before the daemon says so.
                ...(up ? { secret: undefined, up: true, copy: undefined } : {}),
              }
            : shown,
        );
        return up;
      }
      case 'pairing':
        // Only the older `wss://` path, which pairs no phone any more.
        return false;
      case 'awaitingApproval':
        setSession((shown) =>
          shown?.id === id
            ? {
                id,
                offer: shown.offer,
                remaining: next.remaining,
                waiting: next,
                reattached:
                  !!shown.waiting && (shown.waiting.attempt !== next.attempt || !!shown.reattached),
                answering: shown.waiting?.attempt === next.attempt ? shown.answering : undefined,
              }
            : shown,
        );
        return false;
      case 'paired':
        end(id, { kind: 'paired', name: next.name });
        return false;
      case 'cancelled':
        end(id, (shown) => ({ kind: 'cancelled', name: shown.waiting?.name }));
        return false;
      default:
        end(id, { kind: next.state });
        return false;
    }
  };

  const offer = session?.offer;
  const sessionId = session?.id;
  const live = session !== undefined && session.outcome === undefined;
  // One status request in flight per code: the first as it opens, the next
  // a second after each answer, or at once when the code's time is up, so
  // the daemon says how it ended: expired, or a phone that came in time.
  useEffect(() => {
    if (sessionId === undefined || !offer || !live) return;
    let active = true;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let reported = false;
    // Asked at once, once, when the code's time is up; then as before.
    let hurried = false;
    const ask = () => {
      void backend<PhoneOfferState>('phone_pair_state', { offer })
        .then((next) => {
          if (!active) return;
          if (apply(sessionId, next) && !hurried) {
            hurried = true;
            ask();
            return;
          }
          timer = setTimeout(ask, POLL_MS);
        })
        .catch((error: unknown) => {
          if (!active) return;
          if (!reported) report.current(error);
          reported = true;
          timer = setTimeout(ask, POLL_MS * 2);
        });
    };
    ask();
    return () => {
      active = false;
      if (timer) clearTimeout(timer);
    };
    // `apply` reads only refs and setters.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [sessionId, offer, live]);

  // Focus follows the sheet: into it when it opens or changes, while focus
  // was in it or on nothing; back to Pair a phone when it closes. A prompt
  // whose digits changed takes focus off Allow, so it is clicked again only
  // for the digits shown now.
  const phase = !session
    ? 'none'
    : session.outcome
      ? session.outcome.kind
      : session.waiting
        ? `approve:${session.waiting.attempt}`
        : session.up
          ? 'up'
          : session.secret
            ? 'code'
            : 'opening';
  useLayoutEffect(() => {
    if (phase === 'none') {
      if (restore.current) {
        const target =
          trigger.current && !trigger.current.disabled ? trigger.current : fallback.current;
        target?.focus();
      }
      restore.current = false;
      return;
    }
    const focused = document.activeElement;
    if (
      !focused ||
      focused === document.body ||
      focused === trigger.current ||
      panel.current?.contains(focused)
    )
      heading.current?.focus();
  }, [phase, fallback]);

  /** Whether the session still wants its code: not closed, replaced or left. */
  const wanted = (id: number) => current.current?.id === id && !current.current.left;

  /**
   * Lets phones connect, waits until they can, and opens the code; nothing
   * where the sheet closed meanwhile. Why they can't is the daemon's word.
   * A code closed in another window may turn phones off before this one
   * opens, so it asks for them again whenever it finds them off. Never once
   * the sheet closed, whose rest has been asked for already: each answer is
   * followed by that check before anything turns phones on.
   */
  const openOnceReady = async (id: number): Promise<PhonePairing | undefined> => {
    if (!wanted(id)) return undefined;
    await allowPhones();
    const until = Date.now() + READY_WAIT_MS;
    for (;;) {
      if (!wanted(id)) return undefined;
      const { connections, endpoint } = await backend<PhoneStatus>('phones', {});
      if (!wanted(id)) return undefined;
      if (!connections?.phones) await allowPhones();
      else if (endpoint.state === 'ready') {
        try {
          return await openCode(true);
        } catch (error) {
          if (!(await turnedOff())) throw error;
        }
      } else if (endpoint.state === 'failed') throw new Error(endpoint.error);
      if (Date.now() > until) throw new Error('this computer is not ready for phones yet');
      await new Promise((resolve) => setTimeout(resolve, READY_POLL_MS));
    }
  };

  const start = () => {
    const previous = current.current;
    if (previous?.offer) cancel(previous.offer);
    const id = ++sessions.current;
    current.current = { id };
    setSession({ id });
    let first = off;
    const opening = off
      ? openOnceReady(id)
      : openCode(rests).catch(async (error: unknown) => {
          // The last code's end turned them off since this window heard.
          if (!rests || !(await turnedOff())) throw error;
          first = true;
          return openOnceReady(id);
        });
    void opening
      .then((opened) => {
        if (!opened) return;
        if (!wanted(id)) {
          // Closed, replaced or unmounted while it was made: it never shows.
          cancel(opened.offer);
          return;
        }
        current.current = { id, offer: opened.offer };
        setSession({
          id,
          offer: opened.offer,
          secret: { link: opened.link, svg: opened.svg },
        });
      })
      .catch((error: unknown) => {
        if (current.current?.id !== id) return;
        if (first) {
          end(id, { kind: 'unready', error: words(error) });
          rest();
          return;
        }
        current.current = undefined;
        restore.current = true;
        setExpanded(false);
        setSession(undefined);
        report.current(error);
      });
  };
  const pair = () => {
    setExpanded(false);
    start();
  };
  const again = () => {
    start();
  };
  // Closing refuses a phone that waits, and closes the code.
  const close = () => {
    const open = current.current;
    current.current = undefined;
    if (open?.offer) cancel(open.offer);
    else rest();
    restore.current = true;
    setExpanded(false);
    setSession(undefined);
  };
  const copy = () => {
    const shown = session;
    if (!shown?.secret) return;
    const { id } = shown;
    setSession({ ...shown, copy: 'copying' });
    void copyText(shown.secret.link)
      .then(() =>
        setSession((now) => (now?.id === id && now.secret ? { ...now, copy: 'copied' } : now)),
      )
      .catch((error: unknown) => {
        setSession((now) => (now?.id === id ? { ...now, copy: undefined } : now));
        report.current(error);
      });
  };

  /**
   * An Allow or a Deny that did nothing: the attempt it named may no longer
   * be the one waiting (the phone reconnected, or the code ended), so the
   * sheet shows what the daemon says now. A code the refusal closed says
   * the daemon's own words; only a refusal of the attempt still waiting is
   * a failure to report.
   */
  const unanswered = (
    id: number,
    offer: string,
    attempt: string,
    choice: 'allow' | 'deny',
    error: unknown,
  ) => {
    void backend<PhoneOfferState>('phone_pair_state', { offer })
      .then((next) => {
        if (current.current?.id !== id) return;
        setSession((shown) =>
          shown?.id === id && shown.waiting?.attempt === attempt
            ? { ...shown, answering: undefined }
            : shown,
        );
        if (next.state === 'awaitingApproval' && next.attempt === attempt) report.current(error);
        if (next.state === 'closed') end(id, { kind: 'failed', choice, error: words(error) });
        else apply(id, next);
      })
      .catch(() => {
        if (current.current?.id !== id) return;
        setSession((shown) => (shown?.id === id ? { ...shown, answering: undefined } : shown));
        report.current(error);
      });
  };
  const answer = (choice: 'allow' | 'deny') => {
    const shown = session;
    if (!shown?.waiting || !shown.offer || shown.answering) return;
    const { id, offer } = shown;
    const { attempt } = shown.waiting;
    setSession({ ...shown, answering: choice });
    const sent =
      choice === 'allow'
        ? backend<{ device: string; name: string }>('phone_allow', { attempt }).then((paired) =>
            end(id, { kind: 'paired', name: paired.name }),
          )
        : backend('phone_deny', { attempt }).then(() => end(id, { kind: 'denied' }));
    sent.catch((error: unknown) => {
      if (current.current?.id === id) unanswered(id, offer, attempt, choice, error);
    });
  };
  const allow = () => {
    answer('allow');
  };
  const deny = () => {
    answer('deny');
  };

  const showingQr = !!session?.secret && !session.waiting && !session.outcome && !session.up;

  return (
    <>
      <p>
        <button
          ref={trigger}
          type="button"
          disabled={(!ready && !off) || session !== undefined}
          title={ready || off ? undefined : 'Wait until phones can connect'}
          onClick={pair}
        >
          Pair a phone
        </button>
      </p>
      {session && (
        <PhonePairingDialog
          dialogRef={panel}
          headingRef={heading}
          title={session.waiting && !session.outcome ? 'Allow this phone?' : 'Pair a phone'}
          expanded={showingQr && expanded}
          onClose={close}
        >
          <PairingBody
            session={session}
            expanded={expanded}
            onToggleExpand={() => setExpanded((now) => !now)}
            onCopy={copy}
            onNew={again}
            onClose={close}
            onAllow={allow}
            onDeny={deny}
          />
        </PhonePairingDialog>
      )}
    </>
  );
}

/**
 * Modal popup shell for pairing a phone: opens over Settings in the top layer
 * with a centered heading, top-right close button, backdrop dismissal, and
 * capture-phase Escape handling so Escape closes only this popup and leaves
 * Settings open.
 */
export function PhonePairingDialog({
  dialogRef,
  headingRef,
  title,
  expanded = false,
  onClose,
  children,
}: {
  dialogRef: RefObject<HTMLDialogElement | null>;
  headingRef: RefObject<HTMLHeadingElement | null>;
  title: string;
  expanded?: boolean;
  onClose(): void;
  children: ReactNode;
}) {
  const latestClose = useRef(onClose);
  useEffect(() => {
    latestClose.current = onClose;
  }, [onClose]);

  useEffect(() => {
    // Escape belongs to the pairing popup while open: run in capture phase
    // before Settings' bubbling Escape listener.
    const onKey = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && !imeKey(event) && claimEscape(event)) latestClose.current();
    };
    window.addEventListener('keydown', onKey, true);
    return () => window.removeEventListener('keydown', onKey, true);
  }, []);

  // Open in layout phase before the parent's focus effect focuses the heading,
  // so showModal() cannot steal focus onto the top-right close button.
  useLayoutEffect(() => {
    const element = dialogRef.current;
    if (!element) return;
    if (typeof element.showModal === 'function' && !element.open) element.showModal();
    else element.setAttribute('open', '');
    return () => {
      if (typeof element.close === 'function' && element.open) element.close();
      else element.removeAttribute('open');
    };
  }, [dialogRef]);

  return (
    <dialog
      ref={dialogRef}
      className={`modal phone-pairing${expanded ? ' phone-pairing-expanded' : ''}`}
      aria-labelledby="phone-pairing-heading"
      onCancel={(event) => event.preventDefault()}
      onClick={(event) => {
        // A click on the dimmed backdrop outside the popup card closes it.
        if (event.target === event.currentTarget) latestClose.current();
      }}
    >
      <div className="phone-pairing-sheet">
        <button type="button" className="phone-pairing-close" aria-label="Close" onClick={onClose}>
          <svg viewBox="0 0 16 16" aria-hidden="true">
            <path d="M4 4l8 8M12 4l-8 8" />
          </svg>
        </button>
        <div className="phone-pairing-content">
          <h2 id="phone-pairing-heading" ref={headingRef} tabIndex={-1}>
            {title}
          </h2>
          {children}
        </div>
      </div>
    </dialog>
  );
}

/** Framed QR code card with bottom-right expand/shrink icon control. */
export function PhonePairingQrCard({
  svg,
  expanded,
  onToggleExpand,
}: {
  svg: string;
  expanded: boolean;
  onToggleExpand(): void;
}) {
  const size = expanded ? 280 : 216;
  return (
    <div className="phone-pairing-qr-card">
      <img
        alt="Pairing code: scan it with the River Pilot app"
        src={`data:image/svg+xml;utf8,${encodeURIComponent(svg)}`}
        width={size}
        height={size}
      />
      <div className="phone-pairing-qr-tools">
        <button
          type="button"
          className="phone-pairing-icon-btn"
          aria-label="Enlarge pairing code"
          aria-pressed={expanded}
          title={expanded ? 'Shrink code' : 'Enlarge code'}
          onClick={onToggleExpand}
        >
          {expanded ? (
            <svg viewBox="0 0 16 16" aria-hidden="true">
              <path d="M6 2.5V6H2.5M10 13.5V10h3.5M10 2.5V6h3.5M6 13.5V10H2.5" />
            </svg>
          ) : (
            <svg viewBox="0 0 16 16" aria-hidden="true">
              <path d="M2.5 6V2.5H6M13.5 10v3.5H10M10 2.5h3.5V6M6 13.5H2.5V10" />
            </svg>
          )}
        </button>
      </div>
    </div>
  );
}

/**
 * What the sheet asks of a phone waiting for Allow: its name as the daemon
 * cleaned it, and its model, each isolated so a right-to-left name cannot
 * reorder the sentence around it.
 */
export function Ask({ waiting }: { waiting: PhoneAttempt }) {
  const model = waiting.model || PLATFORMS[waiting.platform] || 'Phone';
  return (
    <>
      A phone that calls itself “<bdi>{waiting.name}</bdi>” (<bdi>{model}</bdi>) wants to connect.
      Allow it only if you just scanned this code, and it shows {spaced(waiting.digits)}.
    </>
  );
}

/** What an ended code's sheet says, a phone's name isolated as in the prompt. */
export function OutcomeText({ outcome }: { outcome: Outcome }): ReactNode {
  switch (outcome.kind) {
    case 'paired':
      return (
        <>
          Paired with <bdi>{outcome.name}</bdi>.
        </>
      );
    case 'denied':
      return 'Denied. The phone was refused, and this code no longer works.';
    case 'expired':
      return 'This code expired. Make a new code.';
    case 'leaked':
      return 'Two phones used this code. It may have been seen by someone else. Make a new code.';
    case 'cancelled':
      return outcome.name ? (
        <>
          <bdi>{outcome.name}</bdi> cancelled. Make a new code to pair it.
        </>
      ) : (
        'The phone cancelled. Make a new code to pair it.'
      );
    case 'replaced':
      return 'A newer code replaced this one.';
    case 'closed':
      return 'This code no longer works. Make a new code.';
    case 'unready':
      return `Phones can’t connect to this computer yet: ${outcome.error}.`;
    case 'failed':
      return outcome.choice === 'allow'
        ? `Couldn’t pair the phone: ${outcome.error}. Make a new code to try again.`
        : `Couldn’t answer the phone: ${outcome.error}. Make a new code to try again.`;
  }
}

function PairingBody({
  session,
  expanded,
  onToggleExpand,
  onCopy,
  onNew,
  onClose,
  onAllow,
  onDeny,
}: {
  session: Session;
  expanded: boolean;
  onToggleExpand(): void;
  onCopy(): void;
  onNew(): void;
  onClose(): void;
  onAllow(): void;
  onDeny(): void;
}) {
  const { outcome, secret, waiting } = session;
  if (outcome)
    return (
      <div className="phone-pairing-state">
        <p role="status" className={`phone-outcome phone-outcome-${outcome.kind}`}>
          <OutcomeText outcome={outcome} />
        </p>
        <div className="phone-pairing-actions">
          {outcome.kind !== 'paired' && (
            <button type="button" onClick={onNew}>
              {outcome.kind === 'unready' ? 'Try again' : 'New code'}
            </button>
          )}
          <button
            type="button"
            className={outcome.kind === 'paired' ? 'primary' : undefined}
            onClick={onClose}
          >
            {outcome.kind === 'paired' ? 'Done' : 'Close'}
          </button>
        </div>
      </div>
    );
  if (waiting)
    return (
      <div className="phone-approval">
        {/* Always here, the same size, whatever the name around it: the place to compare. */}
        <output className="phone-digits" aria-hidden="true">
          {spaced(waiting.digits)}
        </output>
        <p role="status" className="phone-ask">
          <Ask waiting={waiting} />
        </p>
        {session.reattached && (
          <p className="phone-warning">
            The phone reconnected, so its digits changed. Check them again.
          </p>
        )}
        <div className="phone-pairing-actions">
          <button type="button" disabled={!!session.answering} onClick={onDeny}>
            {session.answering === 'deny' ? 'Denying…' : 'Deny'}
          </button>
          <button
            type="button"
            className="primary"
            disabled={!!session.answering}
            onClick={onAllow}
          >
            {session.answering === 'allow' ? 'Allowing…' : 'Allow'}
          </button>
        </div>
      </div>
    );
  if (session.up)
    return (
      <div className="phone-pairing-state">
        <p role="status">This code’s 10 minutes are up…</p>
        <div className="phone-pairing-actions">
          <button type="button" onClick={onClose}>
            Close
          </button>
        </div>
      </div>
    );
  if (!secret)
    return (
      <div className="phone-pairing-state">
        <div className="phone-pairing-loading">
          <span className="add-provider-spinner" aria-hidden="true" />
          <p role="status">Making a code…</p>
        </div>
        <div className="phone-pairing-actions">
          <button type="button" onClick={onClose}>
            Cancel
          </button>
        </div>
      </div>
    );
  const left = session.remaining;
  return (
    <>
      <PhonePairingQrCard svg={secret.svg} expanded={expanded} onToggleExpand={onToggleExpand} />
      <p className="phone-once">
        <strong>Works once, for 10 minutes</strong>
        {left !== undefined && (
          <span className="muted">
            {' '}
            ({Math.floor(left / 60)}:{String(Math.floor(left % 60)).padStart(2, '0')} left)
          </span>
        )}
      </p>
      <p className="phone-pairing-hint muted">
        Scan this with your phone’s camera or the River Pilot app, or open the link on the phone.
        Treat it like a password: this computer then asks you to allow the phone.
      </p>
      <div className="phone-pairing-link">
        <input
          aria-label="Pairing link"
          readOnly
          value={secret.link}
          onFocus={(event) => event.currentTarget.select()}
        />
        <button type="button" disabled={session.copy === 'copying'} onClick={onCopy}>
          {session.copy === 'copying'
            ? 'Copying…'
            : session.copy === 'copied'
              ? 'Copied'
              : 'Copy link'}
        </button>
      </div>
      <div className="phone-pairing-actions">
        <button type="button" onClick={onClose}>
          Cancel
        </button>
      </div>
    </>
  );
}
