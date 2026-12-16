// @vitest-environment jsdom
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { FileHost, Files, type FileAccess } from '../src/hooks';
import { TURN_IMAGES_SHOWN, TurnImages, turnImages } from '../src/TurnImages';
import type { Item } from '../src/types';

vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn(async () => undefined) }));

afterEach(() => {
  document.body.innerHTML = '';
  vi.unstubAllGlobals();
});

const video = (n: number) => ({
  path: `/state/captures/t/made-${n}.mp4`,
  name: `frame-${n}.mp4`,
  mediaType: 'video/mp4',
});

function tool(id: string, attachments: Item['attachments'], name = 'bash'): Item {
  return {
    id,
    threadId: 't',
    kind: 'tool',
    text: '',
    state: 'complete',
    tool: { name, arguments: {}, output: '' },
    attachments,
  };
}

it('takes each video a tool call kept, once, in order, and nothing else', () => {
  const items: Item[] = [
    tool('a', [video(1)]),
    {
      id: 'u',
      threadId: 't',
      kind: 'user',
      text: 'look',
      state: 'complete',
      attachments: [video(9)],
    },
    tool('b', [video(2), { path: '/x.pdf', name: 'x.pdf', mediaType: 'application/pdf' }]),
    tool('c', [video(1)]),
    tool('d', undefined),
  ];
  expect(turnImages(items).map((image) => image.name)).toEqual(['frame-1.mp4', 'frame-2.mp4']);
});

async function render(items: Item[], observer?: typeof IntersectionObserver) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      disconnect() {}
    },
  );
  if (observer) vi.stubGlobal('IntersectionObserver', observer);
  const readImage = vi
    .fn<FileAccess['readImage']>()
    .mockResolvedValue({ url: 'data:image/png;base64,AAAA' });
  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  await act(async () =>
    root.render(
      <Files.Provider value={{ local: true, readImage }}>
        <FileHost value={null}>
          <TurnImages items={items} />
        </FileHost>
      </Files.Provider>,
    ),
  );
  return { container, readImage };
}

it('shows the latest videos as thumbnails that enlarge, and counts the earlier ones', async () => {
  const count = TURN_IMAGES_SHOWN + 2;
  const items = Array.from({ length: count }, (_, n) => tool(`c${n}`, [video(n)]));
  const { container, readImage } = await render(items);
  const thumbnails = [...container.querySelectorAll('.image-thumbnail')];
  expect(thumbnails).toHaveLength(TURN_IMAGES_SHOWN);
  expect(thumbnails[0].getAttribute('aria-label')).toBe('Play video: frame-2.mp4');
  expect(readImage).not.toHaveBeenCalled();
  expect(container.querySelector('[data-image-gallery]')).not.toBeNull();
  expect(container.textContent).toContain('2 earlier videos in this work');
});

it('mounts a video preview only when its place comes near the viewport', async () => {
  let near: ((records: { isIntersecting: boolean; target: Element }[]) => void) | undefined;
  const watched: Element[] = [];
  class Observer {
    constructor(callback: typeof near) {
      near = callback;
    }
    observe(element: Element) {
      watched.push(element);
    }
    unobserve() {}
    disconnect() {}
  }
  const { container } = await render(
    [tool('a', [video(1)])],
    Observer as unknown as typeof IntersectionObserver,
  );
  expect(container.querySelector('.video-thumbnail')).toBeNull();
  expect(container.querySelector('.turn-image-place')).not.toBeNull();
  await act(async () => near?.([{ isIntersecting: true, target: watched[0] }]));
  expect(watched).toHaveLength(1);
  expect(container.querySelector('.image-thumbnail')).not.toBeNull();
});

it('neither displays nor reads pictures from older shell calls or view_image', async () => {
  const picture = { path: '/captures/a.png', name: 'a.png', mediaType: 'image/png' };
  const { container, readImage } = await render([
    tool('a', [picture]),
    tool('b', [{ ...picture, path: '/captures/b.png' }], 'view_image'),
  ]);
  expect(readImage).not.toHaveBeenCalled();
  expect(container.innerHTML).toBe('');
});
