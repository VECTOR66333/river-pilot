import { useState } from 'react';
import { resumeThread } from './SessionRestore';
import type { Thread } from './types';

/**
 * The daemon capability Retry needs (`link::RESUME_OUTAGE`): one from before it may
 * queue the same turn again for each press.
 */
export const RESUME_OUTAGE = 'resume_outage';

/**
 * Whether the thread's last turn failed only because a server could not be
 * reached, so Retry can pick it up without waiting for River Pilot's next probe.
 */
export function canRetry(thread: Thread): boolean {
  return (
    thread.status === 'failed' &&
    !!thread.failedOn &&
    thread.placement !== 'retired' &&
    !thread.movedTo &&
    !thread.hold &&
    (!thread.sleep || !!thread.sleep.tick) &&
    !thread.setup &&
    thread.delegation !== 'finished'
  );
}

/** Retry, on the error of a turn that could not reach its server: continues that turn now. */
export function RetryTurn({ threadId, fail }: { threadId: string; fail(error: unknown): void }) {
  const [retrying, setRetrying] = useState(false);
  return (
    <button
      type="button"
      className="retry-turn"
      title="Try again now and continue where this turn stopped"
      disabled={retrying}
      aria-busy={retrying}
      onClick={(event) => {
        event.preventDefault();
        setRetrying(true);
        void resumeThread(threadId)
          .catch(fail)
          .finally(() => setRetrying(false));
      }}
    >
      {retrying ? 'Retrying…' : 'Retry'}
    </button>
  );
}
