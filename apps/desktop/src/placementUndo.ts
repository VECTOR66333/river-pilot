import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { useCallback, useEffect, useRef, useState } from 'react';
import { imeKey, isMac } from './keys';
import { reportUnscoped } from './report';
import { type Intent, wasDeleted } from './state';
import type { Action, Thread } from './types';

export const PLACEMENT_UNDO = 'placement_undo';
const WINDOW_MS = 5 * 60_000;
type Placement = Extract<Action, { action: 'place_with_undo' | 'undo_placement' }>;
export type PlacementResult = 'done' | 'refused' | 'expired';

/** Only a receipt from the owner can settle a reversible edit. A forwarding
 * failure or an incomplete response is not proof the move didn't happen. */
export function placementReceipt(thread: string, reply: unknown) {
  const row = reply as Partial<Thread> & { repeated?: boolean; placementRefused?: boolean };
  if (row?.placementRefused === true && Object.keys(row).length === 1) return 'refused';
  if (row?.placementRefused !== undefined) return 'unknown';
  if (row?.repeated === true && (row.id === undefined || row.id === thread)) return 'done';
  if (row?.id === thread && (row.placement || (typeof row.rev === 'number' && row.rev > 0)))
    return 'done';
  return 'unknown';
}

export interface Move {
  id: string;
  token: string;
  title: string;
  host?: string;
  placement: 'retired' | 'backlog';
  beforeRev: number;
  blocked?: boolean;
  expires: number;
  visible: boolean;
  phase: 'moving' | 'done' | 'restoring';
  ready: Promise<PlacementResult>;
  reselect(): void;
}

function editing(target: EventTarget | null) {
  return (
    target instanceof Element &&
    ((target instanceof HTMLElement && target.isContentEditable) ||
      !!target.closest(
        'input, textarea, select, iframe, [contenteditable]:not([contenteditable="false"]), [role="textbox"], .cm-editor, .monaco-editor, [role="dialog"], dialog',
      ))
  );
}

/**
 * Where focus rests in the sidebar when a moved thread's controls went away: the checked tab of
 * the All / Needs you switch where Settings shows it, else the thread list itself.
 */
export function sidebarFocusTarget() {
  return (
    document.querySelector<HTMLElement>('.sidebar-focus [aria-checked="true"]') ??
    document.querySelector<HTMLElement>('.sidebar nav[aria-label="Threads"]')
  );
}

/** WebKit can leave the editor focused after a button or menu command. */
export function focusPlacement() {
  const active = document.activeElement;
  if (!(active instanceof HTMLElement) || !editing(active)) return;
  sidebarFocusTarget()?.focus({ preventScroll: true });
  if (document.activeElement === active) active.blur();
}

/** Native Edit and the webview must agree about who owns Undo. Never try a
 * text undo and fall through to a thread move if it has no more history. */
function useUndoKey(available: boolean, latest: () => boolean) {
  const [text, setText] = useState(() => editing(document.activeElement));
  useEffect(() => {
    let composing = false;
    // Arrow navigation temporarily focuses the header menu. Its Undo still
    // belongs to the control that will regain focus when the menu closes.
    let owner = document.activeElement;
    const blocked = () => {
      const active = document.activeElement;
      if (!active?.closest('.custom-menu-bar, .custom-header-menu')) owner = active;
      return composing || editing(owner);
    };
    const focus = () => setText(blocked());
    const blur = () => queueMicrotask(focus);
    const start = () => {
      composing = true;
      focus();
    };
    const end = () => {
      composing = false;
      focus();
    };
    const key = (event: KeyboardEvent) => {
      if (
        event.defaultPrevented ||
        imeKey(event) ||
        !(isMac() ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey) ||
        event.altKey ||
        event.shiftKey ||
        event.key.toLowerCase() !== 'z' ||
        blocked() ||
        event.composedPath().some(editing)
      )
        return;
      if (latest()) event.preventDefault();
    };
    focus();
    window.addEventListener('keydown', key);
    window.addEventListener('focusin', focus);
    window.addEventListener('focusout', blur);
    window.addEventListener('compositionstart', start);
    window.addEventListener('compositionend', end);
    const stop =
      isMac() &&
      listen('river-pilot-undo-placement', () => {
        // Focus can change again after AppKit has dispatched the menu item.
        // The main document keeps its active element even in the background.
        if (!document.hasFocus()) return;
        if (blocked()) {
          if (!composing) document.execCommand('undo');
        } else latest();
      });
    return () => {
      window.removeEventListener('keydown', key);
      window.removeEventListener('focusin', focus);
      window.removeEventListener('focusout', blur);
      window.removeEventListener('compositionstart', start);
      window.removeEventListener('compositionend', end);
      if (stop) void stop.then((unlisten) => unlisten());
    };
  }, [latest]);
  const enabled = available && !text;
  useEffect(() => {
    if (isMac()) void invoke('set_placement_undo', { enabled }).catch(reportUnscoped);
  }, [enabled]);
  return enabled ? latest : undefined;
}

const available = (move: Move) =>
  !move.blocked && move.phase !== 'restoring' && move.expires > Date.now();

export function nextMove(moves: Move[]) {
  return moves.find(available);
}

export function usePlacementUndo(
  send: (action: Placement) => Promise<PlacementResult>,
  unanswered: ReadonlySet<string>,
) {
  // Reserve the next token synchronously: two keys in one render must undo two moves.
  const stack = useRef<Move[]>([]);
  const [history, setHistory] = useState<Move[]>([]);
  const [countdown, reset] = useState(0);
  const [message, setMessage] = useState<string>();
  const refused = useCallback((text: string) => {
    setMessage(text);
    reset((n) => n + 1);
  }, []);
  const publish = useCallback((moves: Move[]) => {
    stack.current = moves;
    setHistory(moves);
  }, []);
  const reconcile = useCallback(
    (rows: ReadonlyMap<string, Thread>, pending: Iterable<Intent>) => {
      if (!history.length || history !== stack.current) return;
      // Compare only the newest move per thread, after both the command
      // and its row have arrived. An Undo may also be waiting for its row.
      const seen = new Set<string>();
      for (const { threadId, action } of pending) {
        if (action.action === 'place_with_undo' || action.action === 'undo_placement')
          seen.add(threadId);
      }
      const changed = new Map<string, 'drop' | 'block' | 'allow'>();
      for (const move of history) {
        // A tombstone is conclusive even if the written row never arrived.
        // A linked thread merely missing from a snapshot is not.
        if (move.phase === 'done' && wasDeleted(move.id)) {
          changed.set(move.id, 'drop');
          continue;
        }
        if (seen.has(move.id)) continue;
        seen.add(move.id);
        const row = rows.get(move.id);
        // A repeated receipt need not name a revision. Never take the row
        // from before the gesture as evidence that the thread moved again.
        if (move.phase !== 'done' || !row || (row.rev ?? 0) <= move.beforeRev) continue;
        // Reopening invalidates the whole stack. A move between Backlog and
        // Retired on another device can itself be undone, so keep those tokens.
        const blocked = row.placement !== move.placement;
        if (row.placement === 'active') changed.set(move.id, 'drop');
        else if (blocked !== !!move.blocked) changed.set(move.id, blocked ? 'block' : 'allow');
      }
      if (!changed.size) return;
      publish(
        history.flatMap((move) => {
          const change = changed.get(move.id);
          if (!change || move.phase !== 'done') return [move];
          return change === 'drop' ? [] : [{ ...move, blocked: change === 'block' }];
        }),
      );
    },
    [history, publish],
  );
  const dismiss = useCallback(() => {
    setMessage(undefined);
    publish(stack.current.map((move) => ({ ...move, visible: false })));
  }, [publish]);
  useEffect(() => {
    // The deadline limits new requests. A queued Undo still needs its token,
    // selection and retry controls until the owner answers both commands.
    const oldest = history.findLast((move) => move.phase !== 'restoring');
    if (!oldest) return;
    const timer = setTimeout(
      () =>
        publish(
          stack.current.filter((move) => move.phase === 'restoring' || move.expires > Date.now()),
        ),
      Math.max(0, oldest.expires - Date.now()),
    );
    return () => clearTimeout(timer);
  }, [history, publish]);
  const remove = useCallback(
    (token: string) => publish(stack.current.filter((move) => move.token !== token)),
    [publish],
  );
  const move = useCallback(
    (thread: Thread, placement: Move['placement'], reselect: () => void) => {
      const { id, title, placement: from } = thread;
      setMessage(undefined);
      const token = crypto.randomUUID();
      const ready = send({ action: 'place_with_undo', id, from, placement, token });
      publish([
        {
          id,
          token,
          title,
          host: thread.host,
          beforeRev: thread.rev ?? 0,
          placement,
          ready,
          phase: 'moving',
          expires: Date.now() + WINDOW_MS,
          visible: true,
          reselect,
        },
        ...stack.current,
      ]);
      reset((n) => n + 1);
      void ready.then((result) => {
        if (result !== 'done') {
          remove(token);
          if (result === 'expired') return;
          reselect();
          refused(`“${title}” wasn’t moved. Check the thread and try again.`);
        } else
          publish(
            stack.current.map((entry) =>
              entry.token === token && entry.phase === 'moving'
                ? { ...entry, phase: 'done' }
                : entry,
            ),
          );
      });
    },
    [publish, refused, remove, send],
  );

  // Serialize in request order on each owner. An unanswered command must
  // not hold up other threads, even on the same computer.
  const queue = useRef(new Map<string, { move: Move; started: boolean }>());
  useEffect(() => {
    async function restore({ id, token, title, ready, reselect }: Move) {
      if ((await ready) !== 'done') return;
      const newest = stack.current.find((entry) => entry.id === id);
      const current = newest?.token === token;
      const result = current ? await send({ action: 'undo_placement', id, token }) : 'refused';
      if (result !== 'refused') {
        remove(token);
        if (result === 'done') reselect();
      } else {
        // Don't overwrite a newer move. After a definitive refusal the
        // token can still be retried with a fresh command.
        publish(
          stack.current.map((entry) =>
            entry.token === token
              ? { ...entry, phase: 'done', visible: current || entry.visible }
              : entry,
          ),
        );
        if (current) refused(`“${title}” wasn’t restored. Check its current location.`);
      }
    }
    if (!queue.current.size) return;
    const hosts = new Set<string | undefined>();
    const threads = new Set<string>();
    const active = new Set(
      stack.current.filter((move) => move.phase === 'restoring').map((move) => move.token),
    );
    for (const [token, request] of queue.current) {
      if (!active.has(token)) {
        queue.current.delete(token);
        continue;
      }
      const { id, host } = request.move;
      if (threads.has(id) || hosts.has(host)) continue;
      threads.add(id);
      if (!unanswered.has(id)) hosts.add(host);
      if (!request.started) {
        request.started = true;
        void restore(request.move);
      }
    }
  }, [history, unanswered, publish, refused, remove, send]);
  const undo = useCallback(
    (moves: Move[]) => {
      const chosen = new Set(moves.map((move) => move.token));
      let accepted = false;
      const next = stack.current.map((move): Move => {
        if (!chosen.has(move.token) || !available(move)) return move;
        queue.current.set(move.token, { move, started: false });
        accepted = true;
        return { ...move, phase: 'restoring' };
      });
      if (!accepted) return false;
      setMessage(undefined);
      publish(next);
      return true;
    },
    [publish],
  );
  const latest = useCallback(() => {
    const item = nextMove(stack.current);
    return item ? undo([item]) : false;
  }, [undo]);
  const undoMenu = useUndoKey(!!nextMove(history), latest);
  const protects = useCallback((id: string) => stack.current.some((entry) => entry.id === id), []);
  return {
    move,
    reconcile,
    undoMenu,
    protects,
    refused,
    bar: {
      moves: history.filter((entry) => entry.visible && !entry.blocked),
      message,
      countdown,
      undo,
      dismiss,
    },
  };
}
