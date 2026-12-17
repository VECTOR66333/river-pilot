import { useEffect, useRef, useState } from 'react';

/** A run of a line's text with the class it renders in. */
export interface LinePart {
  text: string;
  className?: string;
}

/** How long the old line takes to roll out and the new one to roll in. */
export const ROLL_MS = 180;
/** The least time a call's line stays before the next call's line replaces it. */
export const DWELL_MS = 600;

interface Shown {
  id: string;
  key: string;
  parts: readonly LinePart[];
  leaving?: readonly LinePart[];
}

/**
 * One line naming the call `id`. A new call's line rolls up into place over
 * the old one, no sooner than `DWELL_MS` after the last, so a burst of calls
 * shows only the latest. The same call's line changes in place. Under reduced
 * motion the line swaps without rolling.
 */
export function ActionLine({ id, parts }: { id: string; parts: readonly LinePart[] }) {
  const key = JSON.stringify(parts);
  const [shown, setShown] = useState<Shown>({ id, key, parts });
  const since = useRef(0);
  if (shown.id === id && shown.key !== key) setShown({ ...shown, key, parts });

  useEffect(() => {
    since.current = performance.now();
  }, []);

  useEffect(() => {
    if (id === shown.id) return;
    const wait = Math.max(0, since.current + DWELL_MS - performance.now());
    const timer = setTimeout(() => {
      since.current = performance.now();
      const still = matchMedia('(prefers-reduced-motion: reduce)').matches;
      setShown((previous) => ({
        id,
        key,
        parts: JSON.parse(key) as LinePart[],
        leaving: still ? undefined : previous.parts,
      }));
    }, wait);
    return () => clearTimeout(timer);
  }, [id, key, shown.id]);

  useEffect(() => {
    if (!shown.leaving) return;
    const timer = setTimeout(
      () => setShown((previous) => ({ ...previous, leaving: undefined })),
      ROLL_MS,
    );
    return () => clearTimeout(timer);
  }, [shown.leaving]);

  return (
    <span className="action-line">
      {shown.leaving && (
        <span key={`leaving-${shown.id}`} className="action-line-leave" aria-hidden="true">
          {render(shown.leaving)}
        </span>
      )}
      <span key={shown.id} className={shown.leaving ? 'action-line-enter' : undefined}>
        {render(shown.parts)}
      </span>
    </span>
  );
}

function render(parts: readonly LinePart[]) {
  return parts.map(({ text, className }, index) =>
    className ? (
      <span key={index} className={className}>
        {text}
      </span>
    ) : (
      text
    ),
  );
}
