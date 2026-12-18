import { useCallback, useEffect, useEffectEvent, useSyncExternalStore } from 'react';
import type { Item } from './types';
import type { TranscriptCache } from './transcripts';

export function useTranscript(
  cache: TranscriptCache,
  threadId: string,
  initial: Item[],
  pause = false,
) {
  const subscribe = useCallback(
    (listener: () => void) => cache.subscribe(threadId, listener),
    [cache, threadId],
  );
  const get = useCallback(() => cache.get(threadId), [cache, threadId]);
  const state = useSyncExternalStore(subscribe, get);
  const ensure = useEffectEvent(() => cache.ensure(threadId, initial));
  useEffect(() => {
    if (threadId && !pause) void ensure();
  }, [cache, threadId, pause]);
  const load = useCallback(
    (beforeCommit?: () => void) =>
      pause
        ? Promise.resolve()
        : state.loaded
          ? cache.earlier(threadId, beforeCommit)
          : cache.ensure(threadId, initial),
    [cache, threadId, initial, pause, state.loaded],
  );
  return { ...state, load };
}
