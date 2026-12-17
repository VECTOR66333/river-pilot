import { useEffect, useLayoutEffect, useRef, type DragEvent as ReactDragEvent } from 'react';
import { hasFiles } from './dropGuard';
import {
  consumeDeferredDropBatch,
  consumeDeferredFiles,
  isDeferredFile,
  type AttachInput,
  type DeferredDropBatch,
} from './fileDrop';
import { hostOf, hostReady, hostsSnapshot, isLocal, type HostsState } from './hosts';
import type { Thread } from './types';

/** Files or a lazy Linux URI drop batch dropped onto a sidebar thread row. */
export type ThreadDropPayload =
  { kind: 'files'; files: AttachInput[] } | { kind: 'batch'; batch: DeferredDropBatch };

/** A mounted thread chat ready to receive files dropped on its sidebar row. */
export interface ThreadDropRecipient {
  attach(files: AttachInput[]): void;
  attachPending(batch: DeferredDropBatch): void;
  focusComposer(): void;
}

/**
 * Coordinates files dropped on sidebar thread rows with the target thread's
 * mounted `ThreadChat`. Drops onto an already-mounted thread (active or in a
 * split pane) attach immediately; drops onto an unmounted thread queue until
 * that thread's chat mounts after switching, preventing race conditions or
 * attaching to the previously active thread.
 */
export interface ThreadDropBus {
  register(threadId: string, recipient: ThreadDropRecipient): () => void;
  deliver(threadId: string, payload: ThreadDropPayload): void;
  clear(threadId: string): void;
  prune(liveThreadIds: ReadonlySet<string>): void;
  dispose(): void;
}

function cancelPayload(payload: ThreadDropPayload) {
  if (payload.kind === 'files') {
    for (const file of payload.files) {
      if (isDeferredFile(file)) file.cancel();
    }
    return;
  }
  void payload.batch.ready.then((result) => {
    if (result.kind === 'files') {
      for (const file of result.files) file.cancel();
    }
  });
}

function deliverTo(recipient: ThreadDropRecipient, payload: ThreadDropPayload) {
  if (payload.kind === 'batch') {
    recipient.attachPending(payload.batch);
  } else {
    recipient.attach(payload.files);
  }
  recipient.focusComposer();
}

export function createThreadDropBus(): ThreadDropBus {
  const recipients = new Map<string, ThreadDropRecipient>();
  const queued = new Map<string, ThreadDropPayload[]>();

  return {
    register(threadId, recipient) {
      recipients.set(threadId, recipient);
      const pending = queued.get(threadId);
      if (pending) {
        queued.delete(threadId);
        for (const payload of pending) deliverTo(recipient, payload);
      }
      return () => {
        if (recipients.get(threadId) === recipient) recipients.delete(threadId);
      };
    },
    deliver(threadId, payload) {
      const recipient = recipients.get(threadId);
      if (recipient) {
        deliverTo(recipient, payload);
        return;
      }
      const pending = queued.get(threadId) ?? [];
      pending.push(payload);
      queued.set(threadId, pending);
    },
    clear(threadId) {
      const pending = queued.get(threadId);
      if (!pending) return;
      queued.delete(threadId);
      for (const payload of pending) cancelPayload(payload);
    },
    prune(liveThreadIds) {
      if (queued.size === 0) return;
      for (const [threadId, pending] of [...queued.entries()]) {
        if (liveThreadIds.has(threadId)) continue;
        queued.delete(threadId);
        for (const payload of pending) cancelPayload(payload);
      }
    },
    dispose() {
      for (const pending of queued.values()) {
        for (const payload of pending) cancelPayload(payload);
      }
      queued.clear();
      recipients.clear();
    },
  };
}

/**
 * Whether `thread` can accept OS files dropped onto its sidebar row: live,
 * writable on this host, and backed by a reachable daemon.
 */
export function canDropFilesOnThread(
  thread: Pick<Thread, 'deleted' | 'movedTo' | 'placement' | 'provisional' | 'host'>,
  hosts: HostsState = hostsSnapshot(),
  daemonReachable = true,
): boolean {
  if (!daemonReachable) return false;
  if (thread.deleted || thread.movedTo || thread.placement === 'retired') return false;
  if (thread.provisional?.failed !== undefined) return false;
  if (!isLocal(thread, hosts)) {
    const link = hostOf(thread, hosts);
    if (link !== null) return hostReady(link);
    if (hosts.self.id) return false;
  }
  return true;
}

export interface SidebarDropTarget {
  element: HTMLElement;
  threadId: string;
}

/**
 * Resolves the sidebar thread row or split pill under `node`, ignoring inert
 * subtrees and internal sidebar drag previews/ghosts.
 */
export function sidebarDropTarget(node: EventTarget | null): SidebarDropTarget | null {
  if (!(node instanceof Element)) return null;
  if (document.body.classList.contains('sorting')) return null;
  if (node.closest('.sidebar-preview, .sidebar-drag-ghost, [inert]')) return null;
  const pill = node.closest<HTMLElement>('.split-pill[data-pill-thread]');
  if (pill?.dataset.pillThread) {
    return { element: pill, threadId: pill.dataset.pillThread };
  }
  const row = node.closest<HTMLElement>(
    '.thread-row[data-thread]:not(.split-pair):not(.split-away), .search-thread-row[data-thread]',
  );
  if (row?.dataset.thread) {
    return { element: row, threadId: row.dataset.thread };
  }
  return null;
}

/**
 * Delegated OS file drag-and-drop handlers for the sidebar container.
 * Highlights the hovered row via a `data-file-drop` attribute directly on the
 * DOM element so dragging across rows never triggers React re-renders.
 */
export function useSidebarFileDrop(options: {
  canDrop(threadId: string): boolean;
  onDrop(threadId: string, payload: ThreadDropPayload): void;
}) {
  const latest = useRef(options);
  useLayoutEffect(() => {
    latest.current = options;
  });

  const hovered = useRef<HTMLElement | null>(null);
  const depth = useRef(0);

  const setHovered = (next: HTMLElement | null) => {
    if (hovered.current === next) return;
    if (hovered.current) delete hovered.current.dataset.fileDrop;
    hovered.current = next;
    if (next) next.dataset.fileDrop = 'true';
  };

  const clear = () => {
    depth.current = 0;
    setHovered(null);
  };

  useEffect(() => {
    const reset = () => {
      depth.current = 0;
      if (hovered.current) delete hovered.current.dataset.fileDrop;
      hovered.current = null;
    };
    const onWindowDragEnter = (event: Event) => {
      const current = hovered.current;
      if (!current) return;
      if (event.target instanceof Node && current.contains(event.target)) return;
      reset();
    };
    window.addEventListener('dragenter', onWindowDragEnter);
    window.addEventListener('dragend', reset);
    window.addEventListener('blur', reset);
    window.addEventListener('drop', reset, true);
    return () => {
      reset();
      window.removeEventListener('dragenter', onWindowDragEnter);
      window.removeEventListener('dragend', reset);
      window.removeEventListener('blur', reset);
      window.removeEventListener('drop', reset, true);
    };
  }, []);

  return {
    onDragEnter(event: ReactDragEvent) {
      if (!hasFiles(event)) return;
      const target = sidebarDropTarget(event.target);
      if (!target || !latest.current.canDrop(target.threadId)) {
        clear();
        return;
      }
      if (hovered.current === target.element) {
        depth.current += 1;
      } else {
        setHovered(target.element);
        depth.current = 1;
      }
    },
    onDragOver(event: ReactDragEvent) {
      if (!hasFiles(event)) return;
      const target = sidebarDropTarget(event.target);
      if (!target || !latest.current.canDrop(target.threadId)) {
        clear();
        return;
      }
      event.preventDefault();
      event.dataTransfer.dropEffect = 'copy';
      if (hovered.current !== target.element) {
        setHovered(target.element);
        depth.current = 1;
      }
    },
    onDragLeave(event: ReactDragEvent) {
      if (!hasFiles(event)) return;
      const current = hovered.current;
      if (!current) return;
      if (!(event.target instanceof Node) || !current.contains(event.target)) return;
      const native = event.nativeEvent;
      const leftRow =
        typeof DragEvent !== 'undefined' &&
        native instanceof DragEvent &&
        (event.relatedTarget instanceof Node
          ? !current.contains(event.relatedTarget)
          : event.target === current && event.relatedTarget === null);
      depth.current = leftRow ? 0 : Math.max(0, depth.current - 1);
      if (depth.current === 0) setHovered(null);
    },
    onDropCapture() {
      clear();
    },
    onDrop(event: ReactDragEvent) {
      clear();
      const target = sidebarDropTarget(event.target);
      if (!target || !latest.current.canDrop(target.threadId)) return;
      const batch = consumeDeferredDropBatch(event.nativeEvent);
      if (batch) {
        event.preventDefault();
        latest.current.onDrop(target.threadId, { kind: 'batch', batch });
        return;
      }
      const deferred = consumeDeferredFiles(event.nativeEvent);
      const files: AttachInput[] = deferred ?? Array.from(event.dataTransfer?.files ?? []);
      if (!files.length) return;
      event.preventDefault();
      latest.current.onDrop(target.threadId, { kind: 'files', files });
    },
  };
}
