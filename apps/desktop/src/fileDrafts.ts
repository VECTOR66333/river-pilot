import type { FileBuffer } from './fileBuffer';
import { parseJson } from './storageJson';

const drafts = new Map<string, FileBuffer>();
const storedDirtyCache = new Map<string, { raw: string; dirty: boolean }>();
export const unsavedDraftErrors = new Map<string, string>();

function parseFileBuffer(raw: string | null): FileBuffer | undefined {
  const parsed = parseJson(raw);
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return undefined;
  const candidate = parsed as Partial<FileBuffer>;
  if (
    typeof candidate.text !== 'string' ||
    !candidate.base ||
    typeof candidate.base !== 'object' ||
    typeof candidate.base.content !== 'string'
  ) {
    return undefined;
  }
  return candidate as FileBuffer;
}

/**
 * The draft kept for `path`, from memory or storage. `legacy` is the key a
 * window from before hosts kept the same file's draft under (the attached
 * host's ssh label in place of its id); a draft found there moves to `path`.
 */
export function recoverFileDraft(
  path: string,
  storage: Pick<Storage, 'getItem' | 'setItem' | 'removeItem'>,
  legacy?: string,
): FileBuffer | undefined {
  const memory = drafts.get(path);
  if (memory) return memory;
  const text = storage.getItem(`river-pilot-file-draft-${path}`);
  if (text) return parseFileBuffer(text);
  if (!legacy || legacy === path) return undefined;
  const moved = storage.getItem(`river-pilot-file-draft-${legacy}`);
  if (!moved) return undefined;
  const parsed = parseFileBuffer(moved);
  if (!parsed) return undefined;
  storage.setItem(`river-pilot-file-draft-${path}`, moved);
  storage.removeItem(`river-pilot-file-draft-${legacy}`);
  return parsed;
}

function isDirtyFileBuffer(buffer: FileBuffer | undefined): boolean {
  return !!buffer && (!!buffer.retainText || buffer.text !== buffer.base.content);
}

/**
 * Whether `path` (or its `legacy` pre-host key) currently holds an unsaved file draft
 * in memory or recovery storage, without mutating storage or mounting an editor.
 */
export function hasFileDraft(
  path: string,
  storage: Pick<Storage, 'getItem'>,
  legacy?: string,
): boolean {
  const memory = drafts.get(path);
  if (memory) return isDirtyFileBuffer(memory);
  const storedDirty = (key: string) => {
    const storageKey = `river-pilot-file-draft-${key}`;
    const raw = storage.getItem(storageKey);
    if (!raw) {
      storedDirtyCache.delete(storageKey);
      return false;
    }
    const cached = storedDirtyCache.get(storageKey);
    if (cached && cached.raw === raw) return cached.dirty;
    const dirty = isDirtyFileBuffer(parseFileBuffer(raw));
    storedDirtyCache.set(storageKey, { raw, dirty });
    return dirty;
  };
  return storedDirty(path) || (!!legacy && legacy !== path && storedDirty(legacy));
}

export function preserveFileDraft(
  path: string,
  buffer: FileBuffer,
  storage: Pick<Storage, 'setItem' | 'removeItem'>,
): string {
  const dirty = isDirtyFileBuffer(buffer);
  const storageKey = `river-pilot-file-draft-${path}`;
  if (dirty) drafts.set(path, buffer);
  else drafts.delete(path);
  storedDirtyCache.delete(storageKey);
  try {
    if (dirty) {
      const serialized = JSON.stringify(buffer);
      storage.setItem(storageKey, serialized);
      storedDirtyCache.set(storageKey, { raw: serialized, dirty: true });
    } else {
      storage.removeItem(storageKey);
    }
    unsavedDraftErrors.delete(path);
    return '';
  } catch (error) {
    const message = `Could not preserve the file draft: ${String(error)}. Your edits remain in memory; save before closing River Pilot.`;
    if (dirty) unsavedDraftErrors.set(path, message);
    else unsavedDraftErrors.delete(path);
    return message;
  }
}

/** Throw while any dirty file editor's text exists only in memory. */
export function requireDurableFileDrafts() {
  if (!unsavedDraftErrors.size) return;
  const paths = [...unsavedDraftErrors.keys()].join(', ');
  throw new Error(
    `Unsaved edits to ${paths} exist only in memory because their recovery copy could not be written. Save or revert them before quitting or updating River Pilot.`,
  );
}
