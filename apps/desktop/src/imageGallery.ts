import type { Element } from 'hast';
import type {
  Blockquote,
  Definition,
  FootnoteDefinition,
  Link,
  LinkReference,
  ListItem,
  Paragraph,
  PhrasingContent,
  Root,
  RootContent,
} from 'mdast';
import type { Plugin } from 'unified';
import { visit } from 'unist-util-visit';

type BlockContainer = Root | Blockquote | ListItem | FootnoteDefinition;

function isBlockContainer(node: Root | RootContent): node is BlockContainer {
  return (
    node.type === 'root' ||
    node.type === 'blockquote' ||
    node.type === 'listItem' ||
    node.type === 'footnoteDefinition'
  );
}

function isStandaloneImageNode(node: PhrasingContent, definitions: ReadonlySet<string>): boolean {
  if (node.type === 'image') return true;
  if (node.type === 'imageReference') return definitions.has(node.identifier);
  return false;
}

/**
 * Extracts standalone images from an image-only `link` / `linkReference` (`[![alt](img)](href)`),
 * stripping separating whitespace/break nodes so the gallery flex container receives only images.
 */
function standaloneImageLink(
  node: Link | LinkReference,
  definitions: ReadonlySet<string>,
): { node: Link | LinkReference; count: number } | undefined {
  if (node.type === 'linkReference' && !definitions.has(node.identifier)) return undefined;
  const kept: PhrasingContent[] = [];
  for (const child of node.children) {
    if (child.type === 'text') {
      if (child.value.trim() !== '') return undefined;
      continue;
    }
    if (child.type === 'break') continue;
    if (isStandaloneImageNode(child, definitions)) {
      kept.push(child);
      continue;
    }
    return undefined;
  }
  if (!kept.length) return undefined;
  return {
    node: kept.length === node.children.length ? node : { ...node, children: kept },
    count: kept.length,
  };
}

/**
 * Returns the standalone image items of `paragraph` if it contains nothing else (only images,
 * image-only links, whitespace, and line breaks), or `undefined` if it contains any prose.
 */
function standaloneImages(
  paragraph: Paragraph,
  definitions: ReadonlySet<string>,
): { items: PhrasingContent[]; count: number } | undefined {
  const items: PhrasingContent[] = [];
  let count = 0;
  for (const child of paragraph.children) {
    if (child.type === 'text') {
      if (child.value.trim() !== '') return undefined;
      continue;
    }
    if (child.type === 'break') continue;
    if (isStandaloneImageNode(child, definitions)) {
      items.push(child);
      count += 1;
      continue;
    }
    if (child.type === 'link' || child.type === 'linkReference') {
      const linked = standaloneImageLink(child, definitions);
      if (!linked) return undefined;
      items.push(linked.node);
      count += linked.count;
      continue;
    }
    return undefined;
  }
  return count > 0 ? { items, count } : undefined;
}

/**
 * Groups runs of 2 or more consecutive standalone images into a single wrapping gallery
 * (`.markdown-image-gallery`), handling both multiple images in one paragraph
 * (`![a](1.png)\n![b](2.png)`) and consecutive image-only paragraphs (`![a](1.png)\n\n![b](2.png)`).
 * Single standalone images and paragraphs mixed with prose are left untouched.
 *
 * Uses `<p class="markdown-image-gallery">` outside list items so a streaming first image
 * keeps its `<p>` parent (no remount, duplicate file read, or dismissed lightbox) when a
 * second image arrives, and `<div class="markdown-image-gallery">` inside list items where
 * `mdast-util-to-hast` would unwrap tight-list paragraphs or prepend task checkboxes into `<p>`.
 */
export const remarkImageGallery: Plugin<[], Root> = () => (tree) => {
  const definitions = new Set<string>();
  visit(tree, 'definition', (node: Definition) => {
    definitions.add(node.identifier);
  });

  function transformContainer(container: BlockContainer) {
    const children = container.children as RootContent[];
    const next: RootContent[] = [];
    let changed = false;

    for (let i = 0; i < children.length;) {
      const child = children[i];
      if (child.type === 'paragraph') {
        const first = standaloneImages(child, definitions);
        if (first) {
          const runItems = [...first.items];
          let runCount = first.count;
          let end = i + 1;
          while (end < children.length) {
            const candidate = children[end];
            if (candidate.type !== 'paragraph') break;
            const extracted = standaloneImages(candidate, definitions);
            if (!extracted) break;
            runItems.push(...extracted.items);
            runCount += extracted.count;
            end += 1;
          }
          if (runCount >= 2) {
            const last = children[end - 1];
            const gallery: Paragraph = {
              type: 'paragraph',
              data: {
                hName: container.type === 'listItem' ? 'div' : 'p',
                hProperties: { className: ['markdown-image-gallery'] },
              },
              children: runItems,
              ...(child.position && last.position
                ? { position: { start: child.position.start, end: last.position.end } }
                : {}),
            };
            next.push(gallery);
            changed = true;
            i = end;
            continue;
          }
        }
      }

      if (isBlockContainer(child)) {
        transformContainer(child);
      } else if ('children' in child && Array.isArray(child.children)) {
        for (const grandchild of child.children) {
          if (isBlockContainer(grandchild as RootContent)) {
            transformContainer(grandchild as BlockContainer);
          }
        }
      }
      next.push(child);
      i += 1;
    }

    if (changed) {
      container.children = next as typeof container.children;
    }
  }

  transformContainer(tree);
};

function isImageOnlyHastLink(node: Element): boolean {
  if (node.tagName !== 'a') return false;
  let hasImage = false;
  for (const child of node.children) {
    if (child.type === 'text') {
      if (child.value.trim() !== '') return false;
    } else if (child.type === 'element' && child.tagName === 'br') {
      continue;
    } else if (child.type === 'element' && child.tagName === 'img') {
      hasImage = true;
    } else {
      return false;
    }
  }
  return hasImage;
}

/**
 * Whether a top-level HAST `<p>` contains only standalone image(s). Used by
 * `streamingMarkdown` to avoid sealing a cached group right after a single-image paragraph
 * when a subsequent image-only paragraph could still arrive and merge with it.
 */
export function isImageOnlyHastParagraph(node: Element): boolean {
  if (node.tagName !== 'p') return false;
  let hasImage = false;
  for (const child of node.children) {
    if (child.type === 'text') {
      if (child.value.trim() !== '') return false;
    } else if (child.type === 'element' && child.tagName === 'br') {
      continue;
    } else if (
      child.type === 'element' &&
      (child.tagName === 'img' || isImageOnlyHastLink(child))
    ) {
      hasImage = true;
    } else {
      return false;
    }
  }
  return hasImage;
}
