// @vitest-environment jsdom
import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { act, type ReactNode } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ComposerAttachments } from '../src/ComposerAttachments';
import { Files } from '../src/hooks';
import { Markdown } from '../src/Markdown';
import { MessageAttachments } from '../src/MessageAttachments';
import { TurnImages, turnImages } from '../src/TurnImages';
import type { Item } from '../src/types';
import { formatVideoDuration, VideoPreview } from '../src/VideoPreview';

vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn(async () => undefined) }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => () => {}) }));

let mountedRoot: Root | undefined;

async function mount(node: ReactNode): Promise<HTMLElement> {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const host = document.createElement('div');
  document.body.appendChild(host);
  mountedRoot = createRoot(host);
  await act(async () => {
    mountedRoot!.render(node);
  });
  return host;
}

async function flush() {
  for (let i = 0; i < 4; i += 1) {
    await act(async () => {
      await Promise.resolve();
    });
  }
}

beforeEach(() => {
  vi.mocked(invoke).mockReset();
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  );
  HTMLDialogElement.prototype.showModal = function (this: HTMLDialogElement) {
    this.setAttribute('open', '');
  };
  HTMLDialogElement.prototype.close = function (this: HTMLDialogElement) {
    this.removeAttribute('open');
  };
});

afterEach(() => {
  if (mountedRoot) {
    act(() => mountedRoot!.unmount());
    mountedRoot = undefined;
  }
  document.body.innerHTML = '';
  vi.unstubAllGlobals();
});

it('renders sent video as a pure metadata-preloaded preview with play badge and opens streaming lightbox', async () => {
  vi.mocked(invoke).mockImplementation(async (cmd: string) => {
    if (cmd === 'open_media_stream') {
      return 'river-pilot-media://0123456789abcdef0123456789abcdef/media.mp4';
    }
    if (cmd === 'read_attachment_preview') {
      return { kind: 'text', text: '# Notes', size: 7, etag: 't1' };
    }
    throw new Error(`unexpected invoke: ${cmd}`);
  });

  const container = await mount(
    <Files.Provider
      value={{
        local: true,
        readImage: async () => ({ url: '' }),
      }}
    >
      <MessageAttachments
        attachments={[
          { path: '/att/demo.mp4', name: 'demo.mp4', mediaType: 'video/mp4' },
          { path: '/att/notes.md', name: 'notes.md', mediaType: 'text/markdown' },
        ]}
        fail={() => {}}
      />
    </Files.Provider>,
  );
  await flush();

  const playButton = container.querySelector<HTMLButtonElement>('button.video-thumbnail');
  expect(playButton).not.toBeNull();
  const thumbVideo = playButton?.querySelector<HTMLVideoElement>('video.video-thumbnail-frame');
  expect(thumbVideo?.getAttribute('src')).toBe(
    'river-pilot-media://0123456789abcdef0123456789abcdef/media.mp4',
  );
  expect(thumbVideo?.getAttribute('preload')).toBe('metadata');
  expect(playButton?.querySelector('.attachment-file-footer')).toBeNull();

  await act(async () => {
    playButton!.click();
  });
  await flush();

  const player = document.querySelector<HTMLVideoElement>('dialog.video-lightbox video');
  expect(player).not.toBeNull();
  expect(player?.getAttribute('src')).toBe(
    'river-pilot-media://0123456789abcdef0123456789abcdef/media.mp4',
  );
});

it('renders video previews in composer tray, TurnImages, and inline Markdown', async () => {
  vi.mocked(invoke).mockResolvedValue(
    'river-pilot-media://0123456789abcdef0123456789abcdef/media.webm',
  );

  expect(formatVideoDuration(65_000)).toBe('1:05');
  expect(formatVideoDuration(3_725_000)).toBe('1:02:05');

  const items: Item[] = [
    {
      id: 'tool-1',
      threadId: 't1',
      kind: 'tool',
      text: 'bash ffmpeg',
      state: 'complete',
      attachments: [{ path: '/cap/made-1.mp4', name: 'demo.mp4', mediaType: 'video/mp4' }],
    },
  ];
  expect(turnImages(items)).toHaveLength(1);

  const container = await mount(
    <div>
      <ComposerAttachments
        attachments={[]}
        uploading={[
          {
            id: 'up-1',
            name: 'recording.mov',
            mediaType: 'video/quicktime',
          },
        ]}
        locked={false}
        remove={() => {}}
        fail={() => {}}
      />
      <TurnImages items={items} />
      <Markdown text="Watch ![walkthrough](out/clip.webm)" cwd="/repo" host={null} />
    </div>,
  );
  await flush();

  expect(container.querySelector('.video-upload-thumb .video-play-badge')).not.toBeNull();
  const buttons = Array.from(container.querySelectorAll('button.video-thumbnail'));
  expect(buttons.some((b) => b.getAttribute('aria-label')?.includes('walkthrough'))).toBe(true);
});

it('recovers when streaming finishes and open_media_stream returns the same URL', async () => {
  const sameUrl = 'river-pilot-media://0123456789abcdef0123456789abcdef/media.mp4';
  vi.mocked(invoke).mockResolvedValue(sameUrl);

  const container = await mount(
    <VideoPreview src="out/demo.mp4" alt="demo" cwd="/repo" host={null} streaming />,
  );
  await flush();

  const initialVideo = container.querySelector<HTMLVideoElement>('video.video-thumbnail-frame');
  expect(initialVideo).not.toBeNull();

  // Simulate <video> failing while the file is still being written during streaming.
  await act(async () => {
    initialVideo!.dispatchEvent(new Event('error'));
  });
  expect(container.querySelector('video.video-thumbnail-frame')).toBeNull();

  // Finish streaming: `open_media_stream` returns the exact same URL, and a fresh <video> mounts.
  await act(async () => {
    mountedRoot!.render(
      <VideoPreview src="out/demo.mp4" alt="demo" cwd="/repo" host={null} streaming={false} />,
    );
  });
  await flush();

  const recoveredVideo = container.querySelector<HTMLVideoElement>('video.video-thumbnail-frame');
  expect(recoveredVideo).not.toBeNull();
  expect(recoveredVideo?.getAttribute('src')).toBe(sameUrl);
  expect(recoveredVideo).not.toBe(initialVideo);
});

it('recovers after river-pilot-peer-synced when a remote peer video failed while offline', async () => {
  const sameUrl = 'river-pilot-media://0123456789abcdef0123456789abcdef/media.mp4';
  vi.mocked(invoke).mockResolvedValue(sameUrl);
  const listeners: Array<(event: { payload: { host: string } }) => void> = [];
  vi.mocked(listen).mockImplementation(async (event, handler) => {
    if (event === 'river-pilot-peer-synced') {
      listeners.push(handler as (event: { payload: { host: string } }) => void);
    }
    return () => {};
  });

  const container = await mount(
    <VideoPreview src="/att/demo.mp4" alt="demo" host="peer-vm" variant="attachment" />,
  );
  await flush();

  const initialVideo = container.querySelector<HTMLVideoElement>('video.video-thumbnail-frame');
  expect(initialVideo).not.toBeNull();

  await act(async () => {
    initialVideo!.dispatchEvent(new Event('error'));
  });
  await flush();
  expect(container.querySelector('video.video-thumbnail-frame')).toBeNull();

  await act(async () => {
    for (const cb of listeners) {
      cb({ payload: { host: 'peer-vm' } });
    }
  });
  await flush();

  const recoveredVideo = container.querySelector<HTMLVideoElement>('video.video-thumbnail-frame');
  expect(recoveredVideo).not.toBeNull();
  expect(recoveredVideo?.getAttribute('src')).toBe(sameUrl);
  expect(recoveredVideo).not.toBe(initialVideo);
});

it('dispatches open_media_file and save_media_as with cwd for workspace Markdown and captured clips', async () => {
  const calls: Array<{ cmd: string; args: unknown }> = [];
  vi.mocked(invoke).mockImplementation(async (cmd: string, args?: unknown) => {
    calls.push({ cmd, args });
    if (cmd === 'open_media_stream') {
      return 'river-pilot-media://0123456789abcdef0123456789abcdef/media.mp4';
    }
    if (cmd === 'save_media_as') {
      return '/saved/clip.mp4';
    }
    return undefined;
  });

  const items: Item[] = [
    {
      id: 'tool-cap',
      threadId: 't1',
      kind: 'tool',
      text: 'bash ffmpeg',
      state: 'complete',
      attachments: [{ path: '/cap/t1/made-demo.mp4', name: 'made-demo.mp4', mediaType: 'video/mp4' }],
    },
  ];

  const container = await mount(
    <Files.Provider value={{ local: true, readImage: async () => ({ url: '' }) }}>
      <div>
        <Markdown text="Watch ![walkthrough](out/clip.mp4)" cwd="/repo" host={null} />
        <TurnImages items={items} />
      </div>
    </Files.Provider>,
  );
  await flush();

  const buttons = Array.from(container.querySelectorAll<HTMLButtonElement>('button.video-thumbnail'));
  expect(buttons).toHaveLength(2);

  await act(async () => {
    buttons[0]!.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true }));
  });
  await flush();
  const mdMenuItems = Array.from(document.querySelectorAll<HTMLButtonElement>('[role="menuitem"]'));
  expect(mdMenuItems.map((el) => el.textContent)).toEqual(['Open externally', 'Save as…']);
  await act(async () => {
    mdMenuItems[0]!.click();
  });
  await flush();
  expect(calls).toContainEqual({
    cmd: 'open_media_file',
    args: { path: 'out/clip.mp4', cwd: '/repo' },
  });

  await act(async () => {
    buttons[0]!.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true }));
  });
  await flush();
  const mdMenuItemsSave = Array.from(
    document.querySelectorAll<HTMLButtonElement>('[role="menuitem"]'),
  );
  await act(async () => {
    mdMenuItemsSave[1]!.click();
  });
  await flush();
  expect(calls).toContainEqual({
    cmd: 'save_media_as',
    args: { path: 'out/clip.mp4', cwd: '/repo', host: null, name: 'clip.mp4' },
  });

  await act(async () => {
    buttons[1]!.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true }));
  });
  await flush();
  const capMenuItems = Array.from(document.querySelectorAll<HTMLButtonElement>('[role="menuitem"]'));
  await act(async () => {
    capMenuItems[0]!.click();
  });
  await flush();
  expect(calls).toContainEqual({
    cmd: 'open_media_file',
    args: { path: '/cap/t1/made-demo.mp4', cwd: '' },
  });
});
