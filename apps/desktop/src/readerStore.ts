import { useSyncExternalStore } from 'react';
import { workflow } from './api';
import { isHtmlBrief } from './briefHtml';
import type { PrContext } from './githubRepositories';
import { rememberSavedPlan } from './planStore';
import { report } from './report';
import type { Artifact } from './types';

export const OPEN_READER_DOCUMENT = 'river-pilot-open-reader-document';

/** A long or structured transcript reply opened in the workspace Document Reader. */
export interface ReaderDocument {
  threadId: string;
  itemId: string;
  title: string;
  text: string;
  at?: string;
  /** Calling thread ID when this reply answered a peer request. */
  recipientId?: string;
  cwd?: string;
  /** The host the reply's workspace lives on; `null` for this machine. */
  host: string | null;
  repoUrl?: string;
  repositories?: readonly string[];
  prs?: PrContext;
  listed?: readonly string[];
}

const MAX_READER_DOCUMENTS = 32;
const documents = new Map<string, ReaderDocument>();
const savingDocuments = new Set<string>();
let savedBriefs: ReadonlyMap<string, Artifact> = new Map();
const listeners = new Set<() => void>();

const notify = () => listeners.forEach((listener) => listener());
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};

function clearSavedBrief(key: string) {
  if (!savedBriefs.has(key)) return;
  const next = new Map(savedBriefs);
  next.delete(key);
  savedBriefs = next;
}

export function readerKey(threadId: string, itemId: string): string {
  return `${threadId}:${itemId}`;
}

export function getReaderDocument(threadId: string, itemId: string): ReaderDocument | undefined {
  return documents.get(readerKey(threadId, itemId));
}

export function hasReaderDocument(threadId: string, itemId: string): boolean {
  return documents.has(readerKey(threadId, itemId));
}

function setBounded<V>(map: Map<string, V>, key: string, value: V) {
  map.delete(key);
  map.set(key, value);
  while (map.size > MAX_READER_DOCUMENTS) {
    const oldest = map.keys().next().value;
    if (oldest === undefined) break;
    map.delete(oldest);
  }
}

export function setReaderDocument(document: ReaderDocument): void {
  const key = readerKey(document.threadId, document.itemId);
  clearSavedBrief(key);
  setBounded(documents, key, document);
  notify();
}

export function deleteReaderDocument(threadId: string, itemId: string): void {
  const key = readerKey(threadId, itemId);
  const removedSaved = savedBriefs.has(key);
  clearSavedBrief(key);
  const removed = documents.delete(key);
  if (savingDocuments.delete(key) || removed || removedSaved) notify();
}

/** Saves `doc` unchanged via `create_brief`, caches it, and notifies the workspace pane to open it. */
export function saveReaderAsBrief(doc: ReaderDocument, fallbackTitle: string): void {
  const key = readerKey(doc.threadId, doc.itemId);
  if (!doc.text.trim() || isHtmlBrief(doc.text) || savingDocuments.has(key) || savedBriefs.has(key))
    return;
  const title = (doc.title || fallbackTitle).trim() || 'Reply';
  savingDocuments.add(key);
  notify();
  void workflow<Artifact>(doc.threadId, 'create_brief', {
    title,
    summary: readerSummary(doc.text, title),
    text: doc.text,
  })
    .then((brief) => {
      rememberSavedPlan(brief);
      const next = new Map(savedBriefs);
      setBounded(next, key, brief);
      savedBriefs = next;
      notify();
    })
    .catch((error) => void report(error, doc.threadId))
    .finally(() => {
      if (savingDocuments.delete(key)) notify();
    });
}

/** Opens `document` in the workspace pane's Document Reader tab. */
export function openInReader(document: ReaderDocument): void {
  setReaderDocument(document);
  if (typeof window !== 'undefined') {
    window.dispatchEvent(
      new CustomEvent<ReaderDocument>(OPEN_READER_DOCUMENT, { detail: document }),
    );
  }
}

export function useReaderDocument(threadId: string, itemId: string): ReaderDocument | undefined {
  return useSyncExternalStore(subscribe, () => documents.get(readerKey(threadId, itemId)));
}

export function useReaderSaving(threadId: string, itemId: string): boolean {
  return useSyncExternalStore(subscribe, () => savingDocuments.has(readerKey(threadId, itemId)));
}

export const useSavedReaderBriefs = () => useSyncExternalStore(subscribe, () => savedBriefs);

/** Strips fenced code blocks so `# comments` or pipe characters inside code do not trigger document heuristics. */
function stripFencedCode(text: string): string {
  return text.replace(/^[ \t]*(`{3,}|~{3,})[^\r\n]*\r?\n[\s\S]*?^[ \t]*\1[ \t]*\r?$/gm, '');
}

/** Structural check for whether a reply warrants an "Open in Reader" action. */
export function shouldOfferReader(text: string): boolean {
  const trimmed = text.trim();
  if (!trimmed) return false;
  if (trimmed.length >= 600) return true;
  const prose = stripFencedCode(trimmed);
  if (/^#{1,3}\s+\S/m.test(prose)) return true;
  if (/^\|.+\|\s*\n\|[\s:|-]+\|/m.test(prose)) return true;
  return false;
}

/** Extracts a concise tab/header title from the first Markdown heading, or falls back cleanly. */
export function readerTitle(text: string, fallback: string): string {
  const match = /^#{1,3}\s+(.+)$/m.exec(stripFencedCode(text));
  if (match) {
    const cleaned = match[1]
      .replace(/\[([^\]]+)\]\([^)]+\)/g, '$1')
      .replace(/[*_`~]/g, '')
      .replace(/\s+#+\s*$/, '')
      .replace(/\s+/g, ' ')
      .trim();
    if (cleaned) return cleaned.length > 64 ? `${cleaned.slice(0, 63).trimEnd()}…` : cleaned;
  }
  const cleanFallback = fallback.trim();
  return cleanFallback || 'Reply';
}

/** Extracts a concise single-line summary from the first prose line of a reply, or falls back to `fallback`. */
export function readerSummary(text: string, fallback: string): string {
  for (const raw of stripFencedCode(text).split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || /^#{1,6}\s|^(?:[-*_=]\s*){3,}$|^\|/.test(line)) continue;
    const cleaned = line
      .replace(/^(?:>\s*|[-*+]\s+|\d+[.)]\s+)+/, '')
      .replace(/!?\[([^\]]*)\]\([^)]+\)/g, '$1')
      .replace(/`([^`]*)`|[*~]+|(?<!\w)_+|_+(?!\w)/g, (_, code: string | undefined) => code ?? '')
      .replace(/\s+/g, ' ')
      .trim();
    if (!cleaned) continue;
    const chars = Array.from(cleaned);
    return chars.length > 140 ? `${chars.slice(0, 139).join('').trimEnd()}…` : cleaned;
  }
  return fallback.trim() || 'Reply';
}
