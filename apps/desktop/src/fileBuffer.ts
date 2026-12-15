export interface FileDocument {
  path: string;
  content: string;
  hash: string;
  /**
   * Client-stamped provenance: `true` when the serving daemon advertised
   * `canonical_document_paths` across the read/watch/save that produced this
   * snapshot. Absent/false for older or rolled-back daemons and legacy drafts.
   */
  canonicalVerified?: boolean;
}

export type FilePreview =
  | { kind: 'text'; document: FileDocument }
  | { kind: 'pdf'; path: string; revision?: string }
  | { kind: 'image' | 'binary' | 'too_large'; path: string };

/** The most UTF-8 bytes of a file the editor takes and the host saves. */
export const MAX_EDITED_BYTES = 2 * 1024 * 1024;

/** Whether `text` is past what the editor takes; only an HTML page that long is read at all. */
export function tooLargeToEdit(text: string): boolean {
  // A UTF-16 unit is one to three UTF-8 bytes, so most files are settled by their length.
  if (text.length > MAX_EDITED_BYTES) return true;
  if (text.length * 3 <= MAX_EDITED_BYTES) return false;
  return new TextEncoder().encode(text).length > MAX_EDITED_BYTES;
}

export interface FileBuffer {
  text: string;
  retainText?: boolean;
  base: FileDocument;
  disk: FileDocument;
}

export function receiveDocument(buffer: FileBuffer | undefined, disk: FileDocument): FileBuffer {
  if (
    !buffer ||
    (buffer.base.path === disk.path && buffer.text === disk.content) ||
    (!buffer.retainText && buffer.text === buffer.base.content)
  )
    return { text: disk.content, base: disk, disk };
  return { ...buffer, disk };
}

export function savedDocument(buffer: FileBuffer, document: FileDocument): FileBuffer {
  return { ...buffer, retainText: false, base: document, disk: document };
}

export function indentation(text: string): string {
  const lines = text.split(/\r?\n/).slice(0, 1000);
  let tabs = 0;
  const spaces: number[] = [];
  for (const line of lines) {
    if (/^\t+\S/.test(line)) tabs++;
    const match = /^( +)\S/.exec(line);
    if (match) spaces.push(match[1].length);
  }
  if (tabs > spaces.length) return '\t';
  const widths = spaces.filter((width) => width >= 2 && width <= 8);
  return ' '.repeat(widths.length ? Math.min(...widths) : 2);
}
