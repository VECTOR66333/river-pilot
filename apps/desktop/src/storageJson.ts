/** Safe JSON parsing helpers for web-storage reads that must survive corrupt or truncated entries. */

export type StorageReader = Pick<Storage, 'getItem'>;

/** Parses `raw` as JSON, returning `undefined` when missing or malformed. */
export function parseJson(raw: string | null | undefined): unknown {
  if (!raw) return undefined;
  try {
    return JSON.parse(raw) as unknown;
  } catch {
    return undefined;
  }
}

/** Reads a non-null, non-array JSON object from `storage` at `key`, or `undefined`. */
export function readJsonObject(
  storage: StorageReader,
  key: string,
): Record<string, unknown> | undefined {
  let raw: string | null;
  try {
    raw = storage.getItem(key);
  } catch {
    return undefined;
  }
  const parsed = parseJson(raw);
  return parsed !== null && typeof parsed === 'object' && !Array.isArray(parsed)
    ? (parsed as Record<string, unknown>)
    : undefined;
}

/** Reads a JSON array from `storage` at `key`, falling back to `[]` on missing or corrupt entries. */
export function readJsonArray(storage: StorageReader, key: string): unknown[] {
  let raw: string | null;
  try {
    raw = storage.getItem(key);
  } catch {
    return [];
  }
  const parsed = parseJson(raw);
  return Array.isArray(parsed) ? parsed : [];
}
