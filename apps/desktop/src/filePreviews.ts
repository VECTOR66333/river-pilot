import { invoke } from '@tauri-apps/api/core';
import { fileArgs } from './hosts';
import type { Attachment } from './types';

export type AttachmentFilePreview =
  | { kind: 'image'; url: string; path?: string; size?: number }
  | { kind: 'text'; text: string; path?: string; size?: number }
  | { kind: 'binary'; path?: string; size: number };

interface Reply {
  kind?: 'image' | 'text' | 'binary';
  url?: string;
  text?: string;
  path?: string;
  size?: number;
  etag?: string;
  unchanged?: boolean;
}

interface Held {
  preview: AttachmentFilePreview;
  etag?: string;
  chars: number;
}

export type FileVisualCategory =
  'pdf' | 'markdown' | 'code' | 'data' | 'spreadsheet' | 'archive' | 'media' | 'other';

const PREVIEW_HEAD_BYTES = 8192;
const MAX_LINES = 20;
const MAX_LINE_CHARS = 120;
const HELD_CHARS = 16 * 1024 * 1024;
const LOCAL_CHARS = 8 * 1024 * 1024;

const held = new Map<string, Held>();
let heldChars = 0;
const reading = new Map<string, Promise<AttachmentFilePreview>>();

const localPreviews = new Map<string, { preview: AttachmentFilePreview; chars: number }>();
let localChars = 0;

function previewWeight(preview: AttachmentFilePreview): number {
  if (preview.kind === 'image') return preview.url.length;
  if (preview.kind === 'text') return preview.text.length + 32;
  return 32;
}

function normalizePathKey(path: string): string {
  return /^[a-zA-Z]:[\\/]/.test(path) || path.startsWith('\\\\') ? path.replace(/\\/g, '/') : path;
}

function hostKey(path: string, cwd: string, host: string | null): string {
  return `${host ?? ''}\0${cwd}\0${normalizePathKey(path)}`;
}

function localKey(path: string, host: string | null): string {
  return `${host ?? ''}\0${normalizePathKey(path)}`;
}

function hold(
  key: string,
  path: string,
  host: string | null,
  preview: AttachmentFilePreview,
  etag?: string,
) {
  if (etag !== undefined) dropAttachmentPreview(path, host);
  const previous = held.get(key);
  if (previous) heldChars -= previous.chars;
  held.delete(key);
  const chars = previewWeight(preview);
  if (chars > HELD_CHARS) return;
  held.set(key, { preview, etag, chars });
  heldChars += chars;
  for (const [oldest, entry] of held) {
    if (heldChars <= HELD_CHARS) break;
    held.delete(oldest);
    heldChars -= entry.chars;
  }
}

export function heldAttachmentPreview(
  path: string,
  cwd: string,
  host: string | null,
): AttachmentFilePreview | undefined {
  return localAttachmentPreview(path, host) ?? held.get(hostKey(path, cwd, host))?.preview;
}

export function primeHeldAttachmentPreview(
  path: string,
  host: string | null,
  preview: AttachmentFilePreview,
) {
  const key = hostKey(path, '', host);
  if (!held.has(key)) hold(key, path, host, preview);
}

export function keepAttachmentPreview(
  path: string,
  host: string | null,
  preview: AttachmentFilePreview,
) {
  dropAttachmentPreview(path, host);
  const key = localKey(path, host);
  const chars = previewWeight(preview);
  if (chars > LOCAL_CHARS) return;
  localPreviews.set(key, { preview, chars });
  localChars += chars;
  for (const [oldest, entry] of localPreviews) {
    if (localChars <= LOCAL_CHARS || oldest === key) break;
    localPreviews.delete(oldest);
    localChars -= entry.chars;
  }
}

export function localAttachmentPreview(
  path: string,
  host: string | null = null,
): AttachmentFilePreview | undefined {
  return localPreviews.get(localKey(path, host))?.preview;
}

export function dropAttachmentPreview(path: string, host: string | null = null) {
  const key = localKey(path, host);
  const existing = localPreviews.get(key);
  if (!existing) return;
  localPreviews.delete(key);
  localChars -= existing.chars;
}

export function clearHeldAttachmentPreviews() {
  held.clear();
  heldChars = 0;
  reading.clear();
  localPreviews.clear();
  localChars = 0;
}

function parseReply(reply: Reply): AttachmentFilePreview | undefined {
  if (reply.kind === 'image' && typeof reply.url === 'string') {
    return { kind: 'image', url: reply.url, path: reply.path, size: reply.size };
  }
  if (reply.kind === 'text' && typeof reply.text === 'string') {
    return { kind: 'text', text: reply.text, path: reply.path, size: reply.size };
  }
  if (reply.kind === 'binary' && typeof reply.size === 'number') {
    return { kind: 'binary', path: reply.path, size: reply.size };
  }
  return undefined;
}

export function readAttachmentPreview(
  path: string,
  cwd: string,
  host: string | null,
): Promise<AttachmentFilePreview> {
  const key = hostKey(path, cwd, host);
  const running = reading.get(key);
  if (running) return running;
  const known = held.get(key);
  const pending = invoke<Reply>('read_attachment_preview', {
    path,
    ...fileArgs(cwd, host === null ? null : { host }),
    ...(known?.etag ? { known: known.etag } : {}),
  })
    .then((reply) => {
      if (reply.unchanged && known) {
        hold(key, path, host, known.preview, known.etag);
        return known.preview;
      }
      const parsed = parseReply(reply);
      if (!parsed) {
        throw new Error(
          `read_attachment_preview for ${path} on ${host ?? 'this machine'} returned an invalid payload`,
        );
      }
      hold(key, path, host, parsed, reply.etag);
      return parsed;
    })
    .finally(() => reading.delete(key));
  reading.set(key, pending);
  return pending;
}

function trimIncompleteUtf8(bytes: Uint8Array, truncatedAtLimit: boolean): Uint8Array {
  if (!truncatedAtLimit) return bytes;
  let i = bytes.length - 1;
  const min = Math.max(0, bytes.length - 3);
  while (i >= min && (bytes[i]! & 0xc0) === 0x80) i -= 1;
  if (i < min) return bytes;
  const lead = bytes[i]!;
  if (lead < 0x80) return bytes;
  const needed =
    (lead & 0xe0) === 0xc0 ? 2 : (lead & 0xf0) === 0xe0 ? 3 : (lead & 0xf8) === 0xf0 ? 4 : 1;
  return bytes.length - i < needed ? bytes.subarray(0, i) : bytes;
}

function normalizeSnippet(raw: string): string | undefined {
  let total = 0;
  let controls = 0;
  for (const ch of raw) {
    total += 1;
    const code = ch.charCodeAt(0);
    if (
      (code < 0x20 || code === 0x7f) &&
      ch !== '\n' &&
      ch !== '\r' &&
      ch !== '\t' &&
      ch !== '\f'
    ) {
      controls += 1;
    }
  }
  if (total > 0 && controls * 50 > total) return undefined;
  const lines = raw.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
  const out: string[] = [];
  let started = false;
  let prevBlank = false;
  for (const line of lines) {
    const blank = line.trim().length === 0;
    if (!started && blank) continue;
    started = true;
    if (blank && prevBlank) continue;
    prevBlank = blank;
    out.push([...line].slice(0, MAX_LINE_CHARS).join(''));
    if (out.length === MAX_LINES) break;
  }
  while (out.length > 0 && out[out.length - 1]!.trim().length === 0) {
    out.pop();
  }
  return out.join('\n');
}

function startsWithPdfMagic(bytes: Uint8Array): boolean {
  return (
    bytes.length >= 5 &&
    bytes[0] === 0x25 &&
    bytes[1] === 0x50 &&
    bytes[2] === 0x44 &&
    bytes[3] === 0x46 &&
    bytes[4] === 0x2d
  );
}

/**
 * Reads a bounded preview from a composer `Blob` without loading the entire file:
 * text/code/CSV files yield their opening lines at once, binaries record their size,
 * and PDFs return `undefined` so the saved host file supplies a rendered page thumbnail.
 */
export async function readBlobAttachmentPreview(
  file: Blob,
): Promise<AttachmentFilePreview | undefined> {
  const head = new Uint8Array(await file.slice(0, PREVIEW_HEAD_BYTES).arrayBuffer());
  if (startsWithPdfMagic(head)) return undefined;
  if (head.includes(0)) return { kind: 'binary', size: file.size };
  const truncatedAtLimit = head.length === PREVIEW_HEAD_BYTES;
  const body =
    head.length >= 3 && head[0] === 0xef && head[1] === 0xbb && head[2] === 0xbf
      ? head.subarray(3)
      : head;
  try {
    const decoded = new TextDecoder('utf-8', { fatal: true }).decode(
      trimIncompleteUtf8(body, truncatedAtLimit),
    );
    const snippet = normalizeSnippet(decoded);
    if (snippet !== undefined) return { kind: 'text', text: snippet, size: file.size };
  } catch {
    // Non-UTF-8 binary payload.
  }
  return { kind: 'binary', size: file.size };
}

const CODE_EXTENSIONS = new Set([
  'rs',
  'ts',
  'tsx',
  'js',
  'jsx',
  'mjs',
  'cjs',
  'py',
  'go',
  'swift',
  'kt',
  'kts',
  'java',
  'c',
  'cc',
  'cpp',
  'cxx',
  'h',
  'hh',
  'hpp',
  'cs',
  'rb',
  'php',
  'sh',
  'bash',
  'zsh',
  'fish',
  'ps1',
  'bat',
  'html',
  'htm',
  'css',
  'scss',
  'less',
  'vue',
  'svelte',
  'dart',
  'lua',
  'zig',
  'scala',
  'ex',
  'exs',
  'erl',
  'clj',
  'hs',
  'nim',
  'r',
  'm',
  'mm',
]);

const CODE_FILENAMES = new Set(['dockerfile', 'makefile', 'justfile', 'cmakelists.txt']);

const DATA_EXTENSIONS = new Set([
  'json',
  'jsonl',
  'ndjson',
  'yaml',
  'yml',
  'toml',
  'xml',
  'plist',
  'ini',
  'cfg',
  'conf',
  'env',
  'properties',
  'gradle',
  'sql',
  'proto',
  'graphql',
  'gql',
  'tf',
  'tfvars',
  'lock',
]);

const SPREADSHEET_EXTENSIONS = new Set(['csv', 'tsv', 'xlsx', 'xls', 'ods', 'numbers', 'parquet']);

const ARCHIVE_EXTENSIONS = new Set([
  'zip',
  'tar',
  'gz',
  'tgz',
  'bz2',
  'xz',
  'zst',
  '7z',
  'rar',
  'dmg',
  'iso',
  'deb',
  'rpm',
  'apk',
  'ipa',
  'whl',
  'jar',
]);

const DOCUMENT_EXTENSIONS = new Set([
  'md',
  'markdown',
  'mdx',
  'txt',
  'log',
  'rst',
  'adoc',
  'tex',
  'rtf',
  'doc',
  'docx',
  'odt',
  'pages',
]);

const MEDIA_EXTENSIONS = new Set([
  'heic',
  'heif',
  'avif',
  'tiff',
  'tif',
  'bmp',
  'ico',
  'mp3',
  'wav',
  'm4a',
  'flac',
  'ogg',
  'aac',
  'mp4',
  'm4v',
  'mov',
  'webm',
  'mkv',
]);

function extensionOf(name: string): string {
  return /\.([^./\\]+)$/.exec(name)?.[1]?.toLowerCase() ?? '';
}

export function classifyAttachmentFile({
  name,
  mediaType,
}: Pick<Attachment, 'name' | 'mediaType'>): FileVisualCategory {
  const mime = mediaType.trim().toLowerCase();
  const ext = extensionOf(name);
  const lowerName = name.trim().toLowerCase();

  if (mime === 'application/pdf' || ext === 'pdf') return 'pdf';
  if (
    mime === 'text/csv' ||
    mime === 'text/tab-separated-values' ||
    mime.includes('spreadsheet') ||
    mime.includes('excel') ||
    SPREADSHEET_EXTENSIONS.has(ext)
  ) {
    return 'spreadsheet';
  }
  if (CODE_EXTENSIONS.has(ext) || CODE_FILENAMES.has(lowerName)) return 'code';
  if (
    DATA_EXTENSIONS.has(ext) ||
    mime === 'application/json' ||
    mime === 'application/xml' ||
    mime === 'application/yaml' ||
    mime === 'application/x-yaml' ||
    mime === 'application/toml'
  ) {
    return 'data';
  }
  if (
    ARCHIVE_EXTENSIONS.has(ext) ||
    mime === 'application/zip' ||
    mime === 'application/gzip' ||
    mime === 'application/x-tar' ||
    mime.includes('compressed')
  ) {
    return 'archive';
  }
  if (DOCUMENT_EXTENSIONS.has(ext) || mime.startsWith('text/')) return 'markdown';
  if (
    MEDIA_EXTENSIONS.has(ext) ||
    mime.startsWith('image/') ||
    mime.startsWith('audio/') ||
    mime.startsWith('video/')
  ) {
    return 'media';
  }
  return 'other';
}

export function tabularDelimiter({
  name,
  mediaType,
}: Pick<Attachment, 'name' | 'mediaType'>): ',' | '\t' | undefined {
  const mime = mediaType.trim().toLowerCase();
  const ext = extensionOf(name);
  if (mime === 'text/tab-separated-values' || ext === 'tsv') return '\t';
  if (mime === 'text/csv' || ext === 'csv') return ',';
  return undefined;
}

export function parseTabularPreview(
  text: string,
  delimiter: ',' | '\t',
  maxRows = 7,
  maxCols = 4,
): string[][] {
  const rows: string[][] = [];
  for (const rawLine of text.split('\n')) {
    if (!rawLine.trim()) continue;
    const cells: string[] = [];
    let current = '';
    let quoted = false;
    for (let i = 0; i < rawLine.length; i += 1) {
      const ch = rawLine[i]!;
      if (ch === '"') {
        if (quoted && rawLine[i + 1] === '"') {
          current += '"';
          i += 1;
        } else {
          quoted = !quoted;
        }
      } else if (ch === delimiter && !quoted) {
        if (cells.length < maxCols) cells.push(current.trim());
        current = '';
      } else {
        current += ch;
      }
    }
    if (cells.length < maxCols) cells.push(current.trim());
    if (cells.some((cell) => cell.length > 0)) {
      rows.push(cells);
      if (rows.length >= maxRows) break;
    }
  }
  return rows;
}

export function formatAttachmentSize(bytes: number | undefined): string | undefined {
  if (bytes === undefined || !Number.isFinite(bytes) || bytes < 0) return undefined;
  if (bytes < 1024) return `${bytes} B`;
  const kb = bytes / 1024;
  if (kb < 1024) return kb < 10 ? `${kb.toFixed(1)} KB` : `${Math.round(kb)} KB`;
  const mb = kb / 1024;
  return mb < 10 ? `${mb.toFixed(1)} MB` : `${Math.round(mb)} MB`;
}
