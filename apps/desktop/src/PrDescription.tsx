import {
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type FocusEvent,
  type MouseEvent,
} from 'react';
import remarkGfm from 'remark-gfm';
import remarkParse from 'remark-parse';
import { unified } from 'unified';
import { visit } from 'unist-util-visit';
import { Markdown } from './Markdown';
import { copyRichSelection } from './richCopy';

const commentParser = unified().use(remarkParse).use(remarkGfm);

const INTERACTIVE_DESCENDANT = 'a, button, input, summary, [role="button"]';

const RAW_TEXT_TAGS = new Set([
  'script',
  'style',
  'textarea',
  'title',
  'xmp',
  'iframe',
  'noembed',
  'noframes',
  'plaintext',
]);

function asciiLower(text: string): string {
  return text.replace(/[A-Z]/g, (char) => char.toLowerCase());
}

function findRawTextClose(
  source: string,
  lowerSource: string,
  from: number,
  tagName: string,
): number {
  const needle = `</${tagName}`;
  let search = from;
  while (search < source.length) {
    const idx = lowerSource.indexOf(needle, search);
    if (idx === -1) return -1;
    const after = source[idx + needle.length];
    if (!after || /[\s>/]/.test(after)) {
      const closeGt = source.indexOf('>', idx + needle.length);
      return closeGt === -1 ? -1 : closeGt + 1;
    }
    search = idx + needle.length;
  }
  return -1;
}

function collectHtmlComments(
  source: string,
  getLower: () => string,
  sliceStart: number,
  sliceEnd: number,
  out: Array<[number, number]>,
): number {
  let pos = sliceStart;
  while (pos < sliceEnd) {
    const lt = source.indexOf('<', pos);
    if (lt === -1 || lt >= sliceEnd) break;

    if (source.startsWith('<!--', lt)) {
      if (source.startsWith('<!-->', lt) && lt + 5 <= sliceEnd) {
        out.push([lt, lt + 5]);
        pos = lt + 5;
        continue;
      }
      if (source.startsWith('<!--->', lt) && lt + 6 <= sliceEnd) {
        out.push([lt, lt + 6]);
        pos = lt + 6;
        continue;
      }
      const close = source.indexOf('-->', lt + 4);
      if (close === -1 || close + 3 > sliceEnd) break;
      out.push([lt, close + 3]);
      pos = close + 3;
      continue;
    }

    if (source.startsWith('<![CDATA[', lt)) {
      const close = source.indexOf(']]>', lt + 9);
      if (close === -1 || close + 3 > sliceEnd) break;
      pos = close + 3;
      continue;
    }

    if (source.startsWith('<?', lt)) {
      const close = source.indexOf('?>', lt + 2);
      if (close === -1 || close + 2 > sliceEnd) break;
      pos = close + 2;
      continue;
    }

    // HTML tag / declaration (`<div ...>`, `</div>`, `<!DOCTYPE ...>`): skip quoted attributes
    // and raw-text element bodies (including across inline AST nodes) so literal `<!--` delimiters
    // inside them are preserved.
    const next = source[lt + 1];
    if (next && /[a-zA-Z/!]/.test(next)) {
      let tagName = '';
      if (/[a-zA-Z]/.test(next)) {
        let nameEnd = lt + 1;
        while (nameEnd < sliceEnd && /[a-zA-Z0-9-]/.test(source[nameEnd])) nameEnd += 1;
        tagName = asciiLower(source.slice(lt + 1, nameEnd));
      }
      let i = lt + 2;
      let quote: '"' | "'" | null = null;
      while (i < sliceEnd) {
        const ch = source[i];
        if (quote) {
          if (ch === quote) quote = null;
        } else if (ch === '"' || ch === "'") {
          quote = ch;
        } else if (ch === '>') {
          break;
        }
        i += 1;
      }
      if (i >= sliceEnd) break;
      const selfClosing = source[i - 1] === '/';
      pos = i + 1;

      if (tagName && !selfClosing && RAW_TEXT_TAGS.has(tagName)) {
        const closeEnd = findRawTextClose(source, getLower(), pos, tagName);
        if (closeEnd === -1) return source.length;
        if (closeEnd > sliceEnd) return closeEnd;
        pos = closeEnd;
      }
      continue;
    }

    pos = lt + 1;
  }
  return pos;
}

function trimBlankLines(text: string): string {
  const trimmed = text.replace(/^(?:[ \t]*\n)+/, '').replace(/(?:\n[ \t]*)+$/, '');
  return /\S/.test(trimmed) ? trimmed : '';
}

/**
 * Strips HTML comments (such as bot markers or PR template hints) using the CommonMark/GFM parser
 * so code blocks (fenced, indented, list-nested), inline code spans, link destinations, and
 * escaped text stay intact while the collapsed 2-line preview leads with real description text.
 */
export function stripHtmlComments(raw: string): string {
  const text = raw.replace(/\r\n?/g, '\n');
  if (!text.includes('<!--')) return trimBlankLines(text);

  const tree = commentParser.parse(text);
  const removals: Array<[number, number]> = [];
  let lowerCache: string | undefined;
  const getLower = () => (lowerCache ??= asciiLower(text));
  let protectedUntil = 0;
  visit(tree, 'html', (node) => {
    const start = node.position?.start.offset;
    const end = node.position?.end.offset;
    if (start === undefined || end === undefined || end <= protectedUntil) return;
    const sliceStart = Math.max(start, protectedUntil);
    protectedUntil = Math.max(
      protectedUntil,
      collectHtmlComments(text, getLower, sliceStart, end, removals),
    );
  });

  if (!removals.length) return trimBlankLines(text);

  removals.sort((a, b) => a[0] - b[0]);
  let out = '';
  let cursor = 0;
  for (const [start, end] of removals) {
    if (start < cursor) continue;
    out += text.slice(cursor, start);
    let next = end;
    // Drop horizontal space immediately following a comment at line start so prose cannot
    // inadvertently turn into a 4-space indented code block.
    const lineStart = out.lastIndexOf('\n') + 1;
    if (!/[^\t ]/.test(out.slice(lineStart))) {
      while (next < text.length && (text[next] === ' ' || text[next] === '\t')) next += 1;
    }
    cursor = next;
  }
  out += text.slice(cursor);

  return trimBlankLines(out);
}

/**
 * Collapsible Markdown PR description for the PRs tab inspector.
 * Hidden when `body` is absent (`undefined`) so older daemons without body support render cleanly.
 */
export function PrDescription({
  body,
  cwd,
  threadId,
  openDocument,
}: {
  /** PR description Markdown; absent when the daemon predates PR body fetching. */
  body?: string;
  cwd?: string;
  threadId?: string;
  openDocument?(path: string): void;
}) {
  const cleaned = useMemo(() => (typeof body === 'string' ? stripHtmlComments(body) : ''), [body]);
  const bodyId = useId();
  const contentRef = useRef<HTMLDivElement>(null);
  const innerRef = useRef<HTMLDivElement>(null);
  const collapsedHeightRef = useRef(0);
  const pointerFocusRef = useRef(false);
  const pointerTimerRef = useRef<ReturnType<typeof setTimeout>>(undefined);
  const [expanded, setExpanded] = useState(false);
  const [overflows, setOverflows] = useState(false);

  useEffect(() => () => clearTimeout(pointerTimerRef.current), []);

  useLayoutEffect(() => {
    const el = contentRef.current;
    if (!el || !cleaned) {
      setOverflows(false);
      setExpanded(false);
      collapsedHeightRef.current = 0;
      return;
    }
    const measure = () => {
      if (!expanded) {
        if (el.clientHeight > 0) collapsedHeightRef.current = el.clientHeight;
        setOverflows(el.scrollHeight > el.clientHeight + 1);
      } else {
        const lineHeight = parseFloat(getComputedStyle(el).lineHeight);
        const twoLineLimit =
          Number.isFinite(lineHeight) && lineHeight > 0
            ? lineHeight * 2
            : collapsedHeightRef.current;
        if (twoLineLimit > 0) {
          const stillOverflows = el.scrollHeight > twoLineLimit + 1;
          setOverflows(stillOverflows);
          if (!stillOverflows) setExpanded(false);
        }
      }
    };
    measure();
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(measure);
    observer.observe(el);
    if (innerRef.current) observer.observe(innerRef.current);
    return () => observer.disconnect();
  }, [cleaned, expanded]);

  if (typeof body !== 'string') return null;

  const handleMouseDownCapture = (event: MouseEvent<HTMLDivElement>) => {
    if (
      !expanded &&
      overflows &&
      event.target instanceof Element &&
      event.target.closest(INTERACTIVE_DESCENDANT)
    ) {
      pointerFocusRef.current = true;
      clearTimeout(pointerTimerRef.current);
      pointerTimerRef.current = setTimeout(() => {
        pointerFocusRef.current = false;
      }, 0);
    }
  };

  const handleFocusCapture = (event: FocusEvent<HTMLDivElement>) => {
    const fromPointer = pointerFocusRef.current;
    pointerFocusRef.current = false;
    clearTimeout(pointerTimerRef.current);
    if (fromPointer || expanded || !overflows) return;
    if (event.target instanceof Element && event.currentTarget.contains(event.target)) {
      setExpanded(true);
    }
  };

  const handleBodyClick = (event: MouseEvent<HTMLDivElement>) => {
    if (expanded || !overflows) return;
    if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
    if (event.target instanceof Element && event.target.closest(INTERACTIVE_DESCENDANT)) return;
    if (window.getSelection()?.toString()) return;
    setExpanded(true);
  };

  return (
    <div className="thread-prs-desc" aria-label="Description">
      <div className="thread-prs-desc-head">
        <span>Description</span>
      </div>
      {cleaned ? (
        <>
          <div
            id={bodyId}
            ref={contentRef}
            className={`thread-prs-desc-body markdown${!expanded ? ' collapsed' : ''}${overflows ? ' is-overflowing' : ''}`}
            onMouseDownCapture={handleMouseDownCapture}
            onFocusCapture={handleFocusCapture}
            onClick={handleBodyClick}
            onCopy={copyRichSelection}
          >
            <div ref={innerRef} className="thread-prs-desc-inner">
              <Markdown text={cleaned} cwd={cwd} threadId={threadId} openDocument={openDocument} />
            </div>
          </div>
          {overflows && (
            <button
              type="button"
              className="thread-prs-desc-toggle"
              aria-expanded={expanded}
              aria-controls={bodyId}
              onClick={() => setExpanded((open) => !open)}
            >
              {expanded ? 'Show less' : 'Show more'}
            </button>
          )}
        </>
      ) : (
        <p className="thread-prs-note">No description</p>
      )}
    </div>
  );
}
