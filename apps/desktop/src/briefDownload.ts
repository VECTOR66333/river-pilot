import { briefFileHtml, briefHtmlSource, currentDocumentTheme, type BriefTheme } from './briefHtml';
import { loadedPlan, readPlan } from './planStore';
import { report } from './report';
import { saveFile } from './saveFile';
import { hideToast, keepToast, showToast } from './Toast';
import type { Artifact, PlanSummary } from './types';

/** Longest title part of a download's file name, in UTF-8 bytes. */
const MAX_SLUG_BYTES = 80;

const utf8 = new TextEncoder();

/**
 * `title` as a file name part: lowercase letters, marks, and digits of any
 * script, with each run of anything else made one hyphen, cut at a whole
 * character to stay within `MAX_SLUG_BYTES`.
 */
export function briefSlug(title: string): string {
  const slug = title
    .normalize('NFC')
    .toLowerCase()
    .replace(/[^\p{L}\p{M}\p{N}]+/gu, '-')
    .replace(/^-+|-+$/g, '');
  let kept = '';
  let bytes = 0;
  for (const { segment } of new Intl.Segmenter(undefined, { granularity: 'grapheme' }).segment(
    slug,
  )) {
    bytes += utf8.encode(segment).length;
    if (bytes > MAX_SLUG_BYTES) break;
    kept += segment;
  }
  return kept.replace(/-+$/, '');
}

/** The local calendar date of `at` as `YYYY-MM-DD`, or `''` when `at` is not a time. */
function localDate(at: string): string {
  const date = new Date(at);
  if (Number.isNaN(date.getTime())) return '';
  const pad = (value: number) => String(value).padStart(2, '0');
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}`;
}

/** The file name a brief downloads as: its date, then its title, such as `2026-12-17-weekly-report.md`. */
export function briefFileName(title: string, at: string, extension: 'md' | 'html'): string {
  const name = [localDate(at), briefSlug(title)].filter(Boolean).join('-') || 'brief';
  return `${name}.${extension}`;
}

/**
 * What a brief saves as. A Markdown brief is its own Markdown. An HTML brief
 * is a static page that opens offline in any browser (`briefFileHtml`): its
 * markup and styles with the reader's base styles in `theme`, running no
 * script and loading nothing from outside the file.
 */
export async function briefFile(
  brief: Pick<Artifact, 'kind' | 'title' | 'at' | 'text' | 'html'>,
  theme: BriefTheme,
): Promise<{ name: string; content: string }> {
  const html = briefHtmlSource(brief);
  if (html !== undefined) {
    return {
      name: briefFileName(brief.title, brief.at, 'html'),
      content: await briefFileHtml(html, brief.title, theme),
    };
  }
  return { name: briefFileName(brief.title, brief.at, 'md'), content: brief.text };
}

/**
 * Saves `brief` where the user chooses in the save dialog. When only its
 * summary is here and its body is not loaded, it reads the body from its
 * owner first, saying `Loading…` at `anchor` until the read ends. Confirms a
 * save with a toast at `anchor`; a cancelled dialog saves nothing and says
 * nothing.
 */
export async function downloadBrief(
  brief: Artifact | PlanSummary,
  anchor: HTMLElement | null,
  fail: (error: unknown) => void = report,
): Promise<void> {
  try {
    let full = 'text' in brief ? brief : (loadedPlan(brief) ?? null);
    if (!full) {
      const loading = showToast('Loading…', anchor);
      // A toast lasts a moment; a slow read keeps it up until the read ends.
      const keep = setInterval(() => keepToast(loading), 1000);
      try {
        full = await readPlan(brief);
      } finally {
        clearInterval(keep);
        hideToast(loading);
      }
    }
    if (!full) throw new Error(`The brief “${brief.title}” no longer exists`);
    const { name, content } = await briefFile(full, currentDocumentTheme());
    if (await saveFile(name, content)) showToast('Saved', anchor);
  } catch (error) {
    fail(error);
  }
}
