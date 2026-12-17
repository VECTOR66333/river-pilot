import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { isMac } from './keys';
import { nextMove, type Move } from './placementUndo';
import './placementUndo.css';

const LIFETIME = 8000;

function summary(moves: Move[]) {
  if (moves.length === 0) return 'Thread unchanged';
  if (moves.length === 1 && moves[0].phase === 'moving')
    return moves[0].placement === 'retired' ? 'Retiring…' : 'Moving to Backlog…';
  if (moves.some((item) => item.phase === 'moving')) return `Moving ${moves.length} threads…`;
  const retired = moves.filter((move) => move.placement === 'retired').length;
  if (moves.length === 1) return retired ? 'Retired' : 'Moved to Backlog';
  return [
    retired && `${retired} retired`,
    moves.length > retired && `${moves.length - retired} in Backlog`,
  ]
    .filter(Boolean)
    .join(' · ');
}

export function PlacementUndoBar({
  moves,
  countdown,
  message,
  retry,
  unanswered,
  undo,
  dismiss,
}: {
  moves: Move[];
  countdown: number;
  message?: string;
  retry(id: string): void;
  unanswered: ReadonlySet<string>;
  undo(moves: Move[]): void;
  dismiss(): void;
}) {
  const [open, expand] = useState(false);
  const [hover, hovering] = useState(false);
  const [focus, focused] = useState(false);
  const rows = useRef<HTMLDivElement>(null);
  const scroll = useRef(0);
  const multi = moves.length > 1;
  const expanded = open && multi;
  const paused = expanded || hover || focus;
  const remaining = useRef(LIFETIME);
  useEffect(() => {
    remaining.current = LIFETIME;
  }, [countdown]);
  useEffect(() => {
    if (paused) return;
    const start = performance.now();
    const timer = setTimeout(dismiss, remaining.current);
    return () => {
      clearTimeout(timer);
      remaining.current -= performance.now() - start;
    };
  }, [paused, countdown, dismiss]);
  useLayoutEffect(() => {
    if (expanded && rows.current) rows.current.scrollTop = scroll.current;
  }, [expanded]);
  if (open && !multi) expand(false);
  const latest = nextMove(moves);
  const waiting = moves.find((move) => move.phase !== 'done' && unanswered.has(move.id));
  const first = new Map(moves.toReversed().map((move) => [move.id, move.token]));
  const hint = isMac() ? '⌘Z' : 'Ctrl+Z';
  const caption = (move: Move) => (
    <div className="undo-caption">
      <span title={move.title}>{move.title}</span>
      <small>{move.phase === 'restoring' ? 'Undoing…' : summary([move])}</small>
    </div>
  );
  return (
    <section
      className="placement-undo"
      aria-label="Recent thread moves"
      onMouseEnter={() => hovering(true)}
      onMouseLeave={() => hovering(false)}
      onFocus={() => focused(true)}
      onBlur={(event) => focused(event.currentTarget.contains(event.relatedTarget))}
      onMouseDown={(event) => event.preventDefault()}
      onClick={(event) => event.stopPropagation()}
    >
      <div className="undo-head">
        <svg viewBox="0 0 16 16" aria-hidden="true">
          <path d="M1 5l7-4 7 4-7 4z M1 8l7 4 7-4M1 11l7 4 7-4" />
        </svg>
        <strong role="status">{summary(moves)}</strong>
        {multi && (
          <button
            aria-expanded={expanded}
            aria-label={expanded ? 'Collapse moves' : 'Show moves'}
            onClick={() => {
              // WebKit may not have delivered the last scroll event yet.
              if (rows.current) scroll.current = rows.current.scrollTop;
              expand(!expanded);
            }}
          >
            <svg viewBox="0 0 16 16" aria-hidden="true">
              <path d={expanded ? 'm4 6 4 4 4-4' : 'm4 10 4-4 4 4'} />
            </svg>
          </button>
        )}
        <button aria-label="Dismiss thread moves" onClick={dismiss}>
          <svg viewBox="0 0 16 16" aria-hidden="true">
            <path d="m4 4 8 8m0-8-8 8" />
          </svg>
        </button>
      </div>
      {message && <p role="status">{message}</p>}
      {waiting && (
        <div className="undo-row">
          Waiting for the host…<button onClick={() => retry(waiting.id)}>Retry</button>
        </div>
      )}
      {expanded && (
        <div className="undo-rows" ref={rows}>
          {moves.map((move) => (
            <div className="undo-row" key={move.token}>
              {caption(move)}
              <button
                className={move === latest ? 'primary' : undefined}
                disabled={move.phase === 'restoring' || first.get(move.id) !== move.token}
                aria-label={`Undo move of ${move.title}`}
                onClick={() => undo([move])}
              >
                Undo{move === latest && <kbd>{hint}</kbd>}
              </button>
            </div>
          ))}
        </div>
      )}
      {moves.length > 0 && (
        <div className="undo-foot">
          {!expanded && caption(latest ?? moves[0])}
          <button
            className={expanded ? 'undo-all' : 'primary'}
            disabled={!latest}
            onClick={() => undo(expanded ? moves : latest ? [latest] : [])}
          >
            {expanded ? `Undo all ${moves.length}` : multi ? 'Undo last' : 'Undo'}
            {!expanded && latest && <kbd>{hint}</kbd>}
          </button>
        </div>
      )}
      <div
        key={countdown}
        className="undo-time"
        style={{
          animationDuration: `${LIFETIME}ms`,
          animationPlayState: paused ? 'paused' : 'running',
        }}
      />
    </section>
  );
}
