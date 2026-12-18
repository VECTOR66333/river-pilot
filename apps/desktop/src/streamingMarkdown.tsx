import { Fragment, type ReactNode } from 'react';
import type { Root } from 'hast';
import type { PluggableList } from 'unified';
import { createMarkdownParser } from './markdownTree';
import { isImageOnlyHastParagraph } from './imageGallery';

// Roughly 64 blocks plus the HAST newlines between them. Smaller groups mean
// more React siblings to reconcile; larger groups reparse more of the tail.
const MIN_NODES = 127;

/** One cache per mounted reply and plugin configuration. No previous revisions. */
export function streamingMarkdown(
  plugins: PluggableList,
  repository: boolean,
  render: (tree: Root) => ReactNode,
) {
  const parse = createMarkdownParser(plugins, { keepBlockPositions: true });
  const blankLine = /\r?\n[ \t]*\r?\n/y;
  let prefix = '';
  let resume = 0;
  let groups: ReactNode[] = [];
  return (text: string) => {
    // A definition can change earlier links or footnotes. PR numbers and SHAs
    // depend on repositories named anywhere, including via character references.
    const global =
      text.includes(']:') ||
      (repository && /#\d|[a-f\d]{7}|&(?:#x[a-f\d]+|[a-z][a-z\d]*);/i.test(text));
    if (global || !text.startsWith(prefix)) {
      prefix = '';
      resume = 0;
      groups = [];
    }
    // Keep the separating blank line in the parser input. Restore the HAST
    // newline between blocks only if the tail contains a visible block.
    const { children } = parse(text.slice(resume));
    if (resume && children.length) children.unshift({ type: 'text', value: '\n' });
    const result = groups.slice();
    let start = 0;
    function emit(end: number) {
      const chunk = children.slice(start, end);
      result.push(
        <Fragment key={result.length}>{render({ type: 'root', children: chunk })}</Fragment>,
      );
      start = end;
    }
    // Only seal after a blank-line-terminated top-level paragraph. A blank
    // line alone can be inside an open list, fence, or other container. Use
    // the same fragment boundaries on a full parse to preserve selection.
    let last = 0;
    let boundary = 0;
    for (let i = MIN_NODES - 1; i < children.length; i++) {
      const node = children[i];
      if (node.type !== 'element' || node.tagName !== 'p' || isImageOnlyHastParagraph(node))
        continue;
      const end = node.position?.end.offset;
      if (end === undefined) continue;
      blankLine.lastIndex = resume + end;
      if (!blankLine.test(text)) continue;
      emit(i + 1);
      last = resume + end;
      boundary = blankLine.lastIndex;
      i += MIN_NODES - 1;
    }
    if (last && !global) {
      resume = last;
      prefix = text.slice(0, boundary);
      groups = result.slice();
    }
    if (start < children.length) emit(children.length);
    return result;
  };
}
