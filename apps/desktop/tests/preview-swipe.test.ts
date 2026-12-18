// @vitest-environment node
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { deliverPagePreview, onPreviewSwipe } from '../src/pagePreview';

/** The real isolated-world script of `page_preview.rs`, run in a page of `contentType`. */
function frame(html: string, contentType = 'text/html') {
  const rs = fs.readFileSync(
    path.resolve(import.meta.dirname, '../src-tauri/src/page_preview.rs'),
    'utf8',
  );
  const script = /const PREVIEW_WORLD_SCRIPT_TEMPLATE: &str = r#"([\s\S]*?)"#;/
    .exec(rs)![1]
    .replace('__RIVER_PILOT_PAGE_SCHEME__', 'river-pilot-page');
  const { JSDOM } = createRequire(import.meta.url)('jsdom') as {
    JSDOM: new (
      html: string,
      options: { url: string; runScripts: 'outside-only' },
    ) => { window: Window & { eval(code: string): unknown; close(): void } };
  };
  const dom = new JSDOM(html, {
    url: 'river-pilot-page://session-1/__riverPilot_index__.html',
    runScripts: 'outside-only',
  });
  // jsdom loads no PDF: the document says it is one, as WebKit's does.
  Object.defineProperty(dom.window.document, 'contentType', { value: contentType });
  const win = dom.window as unknown as {
    webkit: unknown;
    performance: { now(): number };
    EventTarget: typeof EventTarget;
  };
  const sent: Record<string, unknown>[] = [];
  win.webkit = {
    messageHandlers: {
      riverPilotPreview: { postMessage: (raw: string) => sent.push(JSON.parse(raw)) },
    },
  };
  let time = 0;
  win.performance.now = () => time;
  let wheel: ((event: unknown) => void) | undefined;
  const add = win.EventTarget.prototype.addEventListener;
  win.EventTarget.prototype.addEventListener = function (
    this: EventTarget,
    type: string,
    listener: EventListenerOrEventListenerObject | null,
    options?: boolean | AddEventListenerOptions,
  ) {
    if (this === (dom.window as unknown) && type === 'wheel' && typeof listener === 'function')
      wheel = listener as (event: unknown) => void;
    return add.call(this, type, listener, options);
  };
  dom.window.eval(script);
  /** One swipe: `steps` wheel events 16 ms apart, after a pause. */
  const swipe = (
    total: number,
    patch: Record<string, unknown> = {},
    target: unknown = dom.window.document.body,
  ) => {
    time += 1_000;
    for (let index = 0; index < 10; index++) {
      time += 16;
      wheel?.({
        isTrusted: true,
        deltaX: total / 10,
        deltaY: 0,
        deltaMode: 0,
        ctrlKey: false,
        defaultPrevented: false,
        target,
        ...patch,
      });
    }
  };
  return { dom, sent, swipe, hasWheel: () => !!wheel };
}

const swipes = (sent: Record<string, unknown>[]) => sent.filter((each) => each.kind === 'swipe');

let close: (() => void) | undefined;
afterEach(() => close?.());

describe('a swipe over a preview frame', () => {
  it('tells the window to go Back or Forward, once per swipe', () => {
    const { dom, sent, swipe } = frame('<!doctype html><body><p>Page</p></body>');
    close = () => dom.window.close();
    swipe(-300);
    swipe(300);
    expect(swipes(sent)).toEqual([
      { kind: 'swipe', session: 'session-1', back: true },
      { kind: 'swipe', session: 'session-1', back: false },
    ]);
  });

  it('ignores a page script’s own wheel events, vertical scrolls and pinches', () => {
    const { dom, sent, swipe } = frame('<!doctype html><body><p>Page</p></body>');
    close = () => dom.window.close();
    swipe(-300, { isTrusted: false });
    swipe(-300, { deltaY: 400 });
    swipe(-300, { ctrlKey: true });
    swipe(-300, { defaultPrevented: true });
    expect(swipes(sent)).toEqual([]);
  });

  it('leaves the swipe to something in the page that can scroll sideways', () => {
    const { dom, sent, swipe } = frame(
      '<!doctype html><body><div id="wide" style="overflow-x: auto"><span id="cell">Cell</span></div></body>',
    );
    close = () => dom.window.close();
    const wide = dom.window.document.getElementById('wide')!;
    Object.defineProperties(wide, {
      scrollWidth: { value: 400 },
      clientWidth: { value: 200 },
      scrollLeft: { value: 0 },
    });
    const cell = dom.window.document.getElementById('cell');
    // At its left edge it scrolls right (fingers left); fingers right reach past its edge.
    swipe(300, {}, cell);
    expect(swipes(sent)).toEqual([]);
    swipe(-300, {}, cell);
    expect(swipes(sent)).toEqual([{ kind: 'swipe', session: 'session-1', back: true }]);
  });

  it('watches a PDF too, which the rest of the script leaves alone', () => {
    const { dom, sent, swipe, hasWheel } = frame('<!doctype html><body></body>', 'application/pdf');
    close = () => dom.window.close();
    expect(hasWheel()).toBe(true);
    swipe(-300);
    expect(sent).toEqual([{ kind: 'swipe', session: 'session-1', back: true }]);
  });
});

describe('the window', () => {
  it('hears a swipe from any preview, as the app checked its session', () => {
    const heard: boolean[] = [];
    const stop = onPreviewSwipe((back) => heard.push(back));
    expect(deliverPagePreview({ kind: 'swipe', session: 'pdf-session', back: true })).toBe(true);
    stop();
    deliverPagePreview({ kind: 'swipe', session: 'pdf-session', back: false });
    expect(heard).toEqual([true]);
  });
});
