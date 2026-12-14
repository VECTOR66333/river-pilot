import assert from 'node:assert/strict';
import { Buffer } from 'node:buffer';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { browser, $, $$ } from '@wdio/globals';
import { describe, it } from 'mocha';
import { readTranscript } from './transcript.mjs';

async function invoke(command, args = {}) {
  const result = await browser.executeAsync(
    (command, args, done) => {
      window.__TAURI_INTERNALS__.invoke(command, args).then(
        (value) => done({ value }),
        (error) => done({ error: String(error) }),
      );
    },
    command,
    args,
  );
  if (result.error) throw new Error(result.error);
  return result.value;
}

const png =
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl6WmcAAAAASUVORK5CYII=';

/**
 * Dispatches file drag events on the first element matching `selector`,
 * reusing one DataTransfer per drag, and reports which were handled.
 */
async function drag(selector, steps) {
  return browser.execute(
    (selector, steps, png) => {
      if (!window.__riverPilotDrag) {
        window.__riverPilotDrag = new DataTransfer();
        window.__riverPilotDrag.items.add(
          new window.File(
            [Uint8Array.from(window.atob(png), (char) => char.charCodeAt(0))],
            'dropped.png',
            { type: 'image/png' },
          ),
        );
      }
      const transfer = window.__riverPilotDrag;
      const handled = steps.map((type) => {
        const event = new DragEvent(type, {
          bubbles: true,
          cancelable: true,
          dataTransfer: transfer,
        });
        document.querySelector(selector).dispatchEvent(event);
        return event.defaultPrevented;
      });
      if (steps.includes('drop')) delete window.__riverPilotDrag;
      return handled;
    },
    selector,
    steps,
    png,
  );
}

const ready = () => $('.composer.drop-ready');

describe('Dropping files into a thread', () => {
  it('attaches a file dropped on the transcript and sends it with the message', async () => {
    await $('.sidebar').waitForExist();
    const id = randomUUID();
    await invoke('workflow', {
      threadId: id,
      operation: 'create',
      input: { title: 'Dropped file', cwd: process.env.RIVER_PILOT_TEST_WORKSPACE },
    });
    await $(`.thread-select*=Dropped file`).click();
    await $('.transcript-scroll').waitForDisplayed();

    assert.deepEqual(await drag('.transcript-scroll', ['dragenter']), [false]);
    await ready().waitForExist();
    assert.deepEqual(await drag('.transcript-scroll', ['dragover', 'drop']), [true, true]);
    await ready().waitForExist({ reverse: true });
    await $('button[aria-label="Remove attachment Image 1"]').waitForDisplayed();
    // The thumbnail shows the dropped file itself, read in the window, not back from the host.
    await browser.waitUntil(
      () =>
        browser.execute(() => {
          const image = document.querySelector('.composer .tray img[alt="Image 1"]');
          return !!image?.complete && image.naturalWidth > 0 && image.src.startsWith('data:');
        }),
      { timeoutMsg: 'the dropped picture never showed in the composer' },
    );

    // A picture writes nothing into the text: it waits in the tray as Image 1.
    const message = $('[aria-label="Message"]');
    assert.equal(await message.getValue(), '');
    assert.equal(await $('.composer .attachment-label').getText(), 'Image 1');
    await message.addValue('needs a caption');
    await $('button[aria-label="Send"]').click();
    let sent;
    await browser.waitUntil(async () => {
      sent = (await readTranscript(invoke, id)).find(
        (item) => item.kind === 'user' && item.attachments?.length,
      );
      return !!sent;
    });
    assert.equal(sent.attachments[0].name, 'Image 1');
    assert.equal(sent.attachments[0].mediaType, 'image/png');
    assert.deepEqual(await readFile(sent.attachments[0].path), Buffer.from(png, 'base64'));
    const linkTarget = /^[a-zA-Z]:[\\/]/.test(sent.attachments[0].path)
      ? sent.attachments[0].path.replace(/\\/g, '/')
      : sent.attachments[0].path;
    // Sent, the message links the picture by its name, so any daemon reads which file it is.
    assert.equal(sent.text, `needs a caption\n\n[Image 1](<${linkTarget}>)`);
    assert.ok(
      !sent.text.includes('\u202f') && !sent.text.includes('\u2007'),
      `sent picture message must not contain chip padding: ${JSON.stringify(sent.text)}`,
    );
    // The sent message shows the link as a file chip.
    await browser.waitUntil(
      () =>
        browser.execute(() =>
          [...document.querySelectorAll('.message.user a.file-reference')].some(
            (chip) => chip.textContent.trim() === 'Image 1',
          ),
        ),
      { timeoutMsg: 'the sent message did not show the link as a file chip' },
    );
  });

  it('links pasted files where the caret is, numbering a name another file has', async () => {
    const message = $('[aria-label="Message"]');
    await message.setValue('Compare with');
    /** Pastes a file named image.pdf with `bytes` at `caret`, or at the end. */
    const paste = (bytes, caret) =>
      browser.execute(
        (bytes, caret) => {
          const input = document.querySelector('[aria-label="Message"]');
          input.focus();
          const at = caret ?? input.value.length;
          input.setSelectionRange(at, at);
          const files = new DataTransfer();
          files.items.add(
            new window.File([new Uint8Array(bytes)], 'image.pdf', { type: 'application/pdf' }),
          );
          const event = new window.ClipboardEvent('paste', {
            bubbles: true,
            cancelable: true,
            clipboardData: files,
          });
          input.dispatchEvent(event);
          return event.defaultPrevented;
        },
        bytes,
        caret,
      );
    /** An attachment chip as the composer textarea shows it (`chipText(label, false)`). */
    const chip = (label) => `\u202f${label}\u202f`;
    const shows = (value) =>
      browser.waitUntil(async () => (await message.getValue()) === value, {
        timeoutMsg: `the message box never read ${JSON.stringify(value)}`,
      });
    assert.equal(await paste([...Buffer.from(png, 'base64')], 'Compare'.length), true);
    await shows(`Compare ${chip('image.pdf')} with`);
    assert.equal(await paste([1, 2, 3]), true);
    await shows(`Compare ${chip('image.pdf')} with ${chip('image 2.pdf')} `);
    // The first file again is the same file, so the same link once it lands.
    assert.equal(await paste([...Buffer.from(png, 'base64')]), true);
    await shows(`Compare ${chip('image.pdf')} with ${chip('image 2.pdf')} ${chip('image.pdf')} `);
    // Both land, with their chips in place.
    await browser.waitUntil(
      async () => (await $$('.composer .tray > li:not([aria-busy])')).length === 2,
    );
    await browser.saveScreenshot('test-results/composer-pasted-links.png');
    const draft = await browser.execute(() =>
      [...document.querySelectorAll('.composer .composer-attachment')].map((el) => el.textContent),
    );
    assert.deepEqual(draft, [chip('image.pdf'), chip('image 2.pdf'), chip('image.pdf')]);
    // Deleting a chip keeps a file another chip still links, and takes out
    // the file it was the last link to; undo brings both back.
    const tiles = async () => (await $$('.composer .tray > li')).length;
    await browser.execute(() => {
      const input = document.querySelector('[aria-label="Message"]');
      input.focus();
      input.setSelectionRange(input.value.length, input.value.length);
    });
    await browser.keys(['Backspace', 'Backspace']);
    await shows(`Compare ${chip('image.pdf')} with ${chip('image 2.pdf')} `);
    assert.equal(await tiles(), 2);
    await browser.keys(['Backspace', 'Backspace']);
    await shows(`Compare ${chip('image.pdf')} with `);
    await browser.waitUntil(async () => (await tiles()) === 1, {
      timeoutMsg: 'the file whose last chip was deleted stayed in the tray',
    });
    await browser.keys(['Control', 'z', 'Control']);
    await shows(`Compare ${chip('image.pdf')} with ${chip('image 2.pdf')} ${chip('image.pdf')} `);
    await browser.waitUntil(async () => (await tiles()) === 2, {
      timeoutMsg: 'undo did not bring the file back',
    });
    await $('[aria-label="Remove attachment image.pdf"]').click();
    await shows(`Compare with ${chip('image 2.pdf')} `);
    await $('[aria-label="Remove attachment image.pdf"]').click();
    await shows('Compare with ');
    await message.setValue('');
  });

  it('brings a cut message’s files where it is pasted, in its own thread or another', async () => {
    const gif = 'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';
    const message = $('[aria-label="Message"]');
    const tiles = () =>
      browser.execute(
        () => document.querySelectorAll('.composer .tray > li:not([aria-busy])').length,
      );
    // Two files, each pasted, with a link to each in the text. (A picture writes no link:
    // it waits as Image N and is linked as the message is sent.)
    for (const [bytes, name, type] of [
      [png, 'image.pdf', 'application/pdf'],
      [gif, 'dot.txt', 'text/plain'],
    ])
      await browser.execute(
        (bytes, name, type) => {
          const input = document.querySelector('[aria-label="Message"]');
          input.focus();
          const files = new DataTransfer();
          files.items.add(
            new window.File(
              [Uint8Array.from(window.atob(bytes), (char) => char.charCodeAt(0))],
              name,
              {
                type,
              },
            ),
          );
          input.dispatchEvent(
            new window.ClipboardEvent('paste', {
              bubbles: true,
              cancelable: true,
              clipboardData: files,
            }),
          );
        },
        bytes,
        name,
        type,
      );
    await message.addValue('look alike');
    await browser.waitUntil(async () => (await tiles()) === 2, {
      timeoutMsg: 'the pasted files never landed',
    });
    /** Cuts the whole message the way the browser does, and returns what went on the clipboard. */
    const cut = () =>
      browser.execute(() => {
        let text = '';
        const take = (event) => (text = event.clipboardData.getData('text/plain'));
        window.addEventListener('cut', take);
        const input = document.querySelector('[aria-label="Message"]');
        input.focus();
        input.select();
        document.execCommand('cut');
        window.removeEventListener('cut', take);
        return text;
      });
    /** Pastes `text` the way the browser does: a paste event, then the text where it was not taken. */
    const pasteText = (text) =>
      browser.execute((text) => {
        const input = document.querySelector('[aria-label="Message"]');
        input.focus();
        const data = new DataTransfer();
        data.setData('text/plain', text);
        const event = new window.ClipboardEvent('paste', {
          bubbles: true,
          cancelable: true,
          clipboardData: data,
        });
        input.dispatchEvent(event);
        if (!event.defaultPrevented) document.execCommand('insertText', false, text);
      }, text);
    const text = await cut();
    const paths = [...text.matchAll(/\(<([^<>]+\/attachments\/[0-9a-f]{64}\.\w+)>\)/g)].map(
      (match) => match[1],
    );
    assert.equal(paths.length, 2, text);
    assert.ok(
      !text.includes('\u202f') && !text.includes('\u2007'),
      `cut message must not contain chip padding: ${JSON.stringify(text)}`,
    );
    assert.equal(await message.getValue(), '');
    await browser.waitUntil(async () => (await tiles()) === 0, {
      timeoutMsg: 'the cut message left its files in the tray',
    });
    // Pasted back, the message has its files again.
    await pasteText(text);
    await browser.waitUntil(async () => (await tiles()) === 2, {
      timeoutMsg: 'the message pasted back did not bring its files',
    });
    assert.equal(await cut(), text);

    // Pasted into another thread, it brings them there too.
    const id = randomUUID();
    await invoke('workflow', {
      threadId: id,
      operation: 'create',
      input: { title: 'Pasted message', cwd: process.env.RIVER_PILOT_TEST_WORKSPACE },
    });
    await $(`.thread-select*=Pasted message`).click();
    await browser.waitUntil(async () => (await message.getValue()) === '');
    await pasteText(text);
    await browser.waitUntil(async () => (await tiles()) === 2, {
      timeoutMsg: 'the message pasted into another thread did not bring its files',
    });
    await $('button[aria-label="Send"]').click();
    let sent;
    await browser.waitUntil(async () => {
      sent = (await readTranscript(invoke, id)).find(
        (item) => item.kind === 'user' && item.attachments?.length,
      );
      return !!sent;
    });
    const normalize = (value) =>
      /^[a-zA-Z]:[\\/]/.test(value) ? value.replace(/\\/g, '/') : value;
    assert.equal(sent.text, text);
    assert.ok(
      !sent.text.includes('\u202f') && !sent.text.includes('\u2007'),
      `sent message must not contain chip padding: ${JSON.stringify(sent.text)}`,
    );
    assert.deepEqual(
      sent.attachments.map((file) => [normalize(file.path), file.name, file.mediaType]),
      [
        [paths[0], 'image.pdf', 'application/pdf'],
        [paths[1], 'dot.txt', 'text/plain'],
      ],
    );
    assert.deepEqual(await readFile(paths[1]), Buffer.from(gif, 'base64'));
  });

  it('keeps a large picture to its tile while it uploads and after it lands', async () => {
    // Uploads are held where the window hands them to the app, until released.
    await browser.execute(() => {
      const original = window.fetch;
      const url = window.__TAURI_INTERNALS__.convertFileSrc('save_attachment', 'ipc');
      window.__riverPilotHeldUploads = [];
      window.__riverPilotReleaseUploads = () => {
        window.fetch = original;
        for (const release of window.__riverPilotHeldUploads) release();
      };
      window.fetch = (input, options) =>
        input === url
          ? new Promise((resolve) =>
              window.__riverPilotHeldUploads.push(() => resolve(original(input, options))),
            )
          : original(input, options);
    });
    await browser.execute(async () => {
      const canvas = document.createElement('canvas');
      canvas.width = 1000;
      canvas.height = 600;
      const context = canvas.getContext('2d');
      context.fillStyle = '#2563eb';
      context.fillRect(0, 0, 1000, 600);
      const wide = await new Promise((resolve) => canvas.toBlob(resolve, 'image/png'));
      const files = new DataTransfer();
      files.items.add(new window.File([wide], 'wide.png', { type: 'image/png' }));
      const input = document.querySelector('.composer input[type="file"]');
      input.files = files.files;
      input.dispatchEvent(new Event('change', { bubbles: true }));
    });
    const tile = (busy) =>
      browser.execute((busy) => {
        const item = document.querySelector(
          `.composer .tray > li${busy ? '[aria-busy="true"]' : ':not([aria-busy])'}`,
        );
        // Named Image 1 once it lands; while it uploads it has no name of its own to show.
        const image = item?.querySelector('img');
        if (!image?.complete || image.naturalWidth !== 1000) return null;
        const box = item.getBoundingClientRect();
        return { width: Math.round(box.width), height: Math.round(box.height) };
      }, busy);
    let uploading;
    await browser.waitUntil(async () => !!(uploading = await tile(true)), {
      timeoutMsg: 'the uploading picture never showed',
    });
    assert.deepEqual(uploading, { width: 56, height: 56 });
    await browser.saveScreenshot('test-results/composer-uploading.png');
    assert.ok(await browser.execute(() => window.__riverPilotHeldUploads.length === 1));
    await browser.execute(() => window.__riverPilotReleaseUploads());
    let landed;
    await browser.waitUntil(async () => !!(landed = await tile(false)), {
      timeoutMsg: 'the picture never landed',
    });
    assert.deepEqual(landed, { width: 56, height: 56 });
    await $('[aria-label="Remove attachment Image 1"]').click();
    await $('.composer .tray').waitForExist({ reverse: true });
  });

  it('renders file attachment cards with miniature previews at the same height as image thumbnails', async () => {
    const id = randomUUID();
    await invoke('workflow', {
      threadId: id,
      operation: 'create',
      input: { title: 'File thumbnail cards', cwd: process.env.RIVER_PILOT_TEST_WORKSPACE },
    });
    await $(`.thread-select*=File thumbnail cards`).click();
    await $('.transcript-scroll').waitForDisplayed();

    const invoicePdf = (() => {
      const stream = [
        '0.12 0.12 0.14 rg',
        'BT /F2 22 Tf 44 726 Td (Your Company Name) Tj ET',
        'BT /F2 15 Tf 44 684 Td (INVOICE) Tj ET',
        '0.28 0.28 0.32 rg',
        'BT /F1 9 Tf 44 654 Td (Client Company Name) Tj ET',
        'BT /F1 9 Tf 44 638 Td (Attention: Client Name) Tj ET',
        'BT /F1 9 Tf 44 622 Td (100 Market Street, Suite 400) Tj ET',
        'BT /F1 9 Tf 44 606 Td (San Francisco, CA 94105) Tj ET',
        'BT /F1 9 Tf 330 662 Td (Invoice Date) Tj ET',
        'BT /F1 9 Tf 440 662 Td (Dec 13, 2026) Tj ET',
        'BT /F1 9 Tf 330 644 Td (Invoice Number) Tj ET',
        'BT /F1 9 Tf 440 644 Td (INV-2048) Tj ET',
        'BT /F1 9 Tf 330 626 Td (Reference / PO #) Tj ET',
        'BT /F1 9 Tf 440 626 Td (PO-99102) Tj ET',
        '0.55 0.55 0.58 RG 0.8 w 44 560 m 568 560 l S',
        '0.15 0.15 0.18 rg',
        'BT /F2 9 Tf 48 566 Td (Description) Tj ET',
        'BT /F2 9 Tf 370 566 Td (Qty) Tj ET',
        'BT /F2 9 Tf 430 566 Td (Unit Price) Tj ET',
        'BT /F2 9 Tf 508 566 Td (Total USD) Tj ET',
        '0.93 0.93 0.94 rg 44 516 524 22 re f',
        '0.93 0.93 0.94 rg 44 472 524 22 re f',
        '0.93 0.93 0.94 rg 44 428 524 22 re f',
        '0.15 0.15 0.18 rg',
        'BT /F1 9 Tf 48 544 Td (Platform Architecture Review) Tj 472 0 Td ($0.00) Tj ET',
        'BT /F1 9 Tf 48 523 Td (Thumbnail Renderer Implementation) Tj 472 0 Td ($0.00) Tj ET',
        'BT /F1 9 Tf 48 501 Td (Cross-Host Attachment Confinement) Tj 472 0 Td ($0.00) Tj ET',
        'BT /F1 9 Tf 48 479 Td (End-to-End Desktop Verification) Tj 472 0 Td ($0.00) Tj ET',
        'BT /F1 9 Tf 48 457 Td (Documentation & Release Notes) Tj 472 0 Td ($0.00) Tj ET',
        'BT /F1 9 Tf 48 435 Td (Support Retainer) Tj 472 0 Td ($0.00) Tj ET',
      ].join('\n');
      const objects = [
        '<< /Type /Catalog /Pages 2 0 R >>',
        '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> /Contents 4 0 R >>',
        `<< /Length ${Buffer.byteLength(stream)} >>\nstream\n${stream}\nendstream`,
        '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
        '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>',
      ];
      let out = '%PDF-1.4\n';
      const offsets = [];
      objects.forEach((body, idx) => {
        offsets.push(Buffer.byteLength(out));
        out += `${idx + 1} 0 obj\n${body}\nendobj\n`;
      });
      const xref = Buffer.byteLength(out);
      out += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n`;
      for (const off of offsets) {
        out += `${String(off).padStart(10, '0')} 00000 n \n`;
      }
      out += `trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
      return Buffer.from(out).toString('base64');
    })();

    const markdownText = [
      '# Summary of Today — Dec 13, 2026',
      '',
      '## What We Built Today',
      '### File & Attachment Previews',
      '- Added thumbnail-sized preview cards matching image height (120px)',
      '- Rendered live Markdown, code, and CSV table previews in chat',
      '- Added native first-page PDF rendering with CoreGraphics',
      '',
      '### Validation & Checks',
      '- Verified composer tray and sent message cards side by side',
      '- Checked peer confinement and ETag caching across reloads',
    ].join('\n');

    const csvText = [
      'Service,RPS,P50,P99',
      'gateway,1420,4.2ms,11.8ms',
      'scheduler,890,2.1ms,7.4ms',
      'indexer,640,6.5ms,18.2ms',
      'worker,2310,1.8ms,5.0ms',
      'sync,510,3.4ms,9.1ms',
    ].join('\n');

    const rustText = [
      'pub struct PreviewCard {',
      '  pub name: String,',
      '  pub category: Category,',
      '  pub height_px: u32,',
      '}',
      '',
      'impl PreviewCard {',
      '  pub fn matches_image(&self) -> bool {',
      '    self.height_px == 120',
      '  }',
      '}',
    ].join('\n');

    const jsonText = JSON.stringify(
      {
        thumbnails: { height: 120, radius: 8, pdf: true },
        categories: ['markdown', 'pdf', 'spreadsheet', 'code', 'data', 'archive'],
      },
      null,
      2,
    );

    await browser.execute(
      async ({ invoicePdf, markdownText, csvText, rustText, jsonText }) => {
        const canvas = document.createElement('canvas');
        canvas.width = 320;
        canvas.height = 240;
        const ctx = canvas.getContext('2d');
        const gradient = ctx.createLinearGradient(0, 0, 320, 240);
        gradient.addColorStop(0, '#1e3a8a');
        gradient.addColorStop(0.55, '#2563eb');
        gradient.addColorStop(1, '#38bdf8');
        ctx.fillStyle = gradient;
        ctx.fillRect(0, 0, 320, 240);
        ctx.fillStyle = 'rgba(255, 255, 255, 0.9)';
        ctx.beginPath();
        ctx.arc(248, 66, 26, 0, Math.PI * 2);
        ctx.fill();
        ctx.fillStyle = 'rgba(15, 23, 42, 0.36)';
        ctx.beginPath();
        ctx.moveTo(0, 240);
        ctx.lineTo(96, 138);
        ctx.lineTo(188, 196);
        ctx.lineTo(262, 124);
        ctx.lineTo(320, 168);
        ctx.lineTo(320, 240);
        ctx.closePath();
        ctx.fill();
        const photoBlob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/png'));

        const pdfBytes = Uint8Array.from(window.atob(invoicePdf), (ch) => ch.charCodeAt(0));
        const zipBytes = new Uint8Array(24_576);
        zipBytes.set([0x50, 0x4b, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00]);

        const dt = new DataTransfer();
        dt.items.add(new window.File([photoBlob], 'preview.png', { type: 'image/png' }));
        dt.items.add(new window.File([markdownText], 'hello.md', { type: 'text/markdown' }));
        dt.items.add(
          new window.File([pdfBytes], 'invoice-template-2026.pdf', { type: 'application/pdf' }),
        );
        dt.items.add(new window.File([csvText], 'metrics.csv', { type: 'text/csv' }));
        dt.items.add(new window.File([rustText], 'server.rs', { type: 'text/plain' }));
        dt.items.add(new window.File([jsonText], 'config.json', { type: 'application/json' }));
        dt.items.add(new window.File([zipBytes], 'bundle.zip', { type: 'application/zip' }));

        const input = document.querySelector('.composer input[type="file"]');
        input.files = dt.files;
        input.dispatchEvent(new Event('change', { bubbles: true }));
      },
      { invoicePdf, markdownText, csvText, rustText, jsonText },
    );

    await browser.waitUntil(
      () =>
        browser.execute(
          () => document.querySelectorAll('.composer .tray > li:not([aria-busy])').length === 7,
        ),
      { timeoutMsg: 'all 7 attachments did not finish landing in the composer tray' },
    );

    const trayHeights = await browser.execute(() => {
      const imageHeight = Math.round(
        document.querySelector('.composer .tray .image-frame').getBoundingClientRect().height,
      );
      const fileHeights = [...document.querySelectorAll('.composer .tray .attachment-file')].map(
        (el) => Math.round(el.getBoundingClientRect().height),
      );
      return { imageHeight, fileHeights };
    });
    assert.equal(trayHeights.imageHeight, 56);
    assert.deepEqual(trayHeights.fileHeights, [56, 56, 56, 56, 56, 56]);
    await $('.composer').saveScreenshot('test-results/composer-file-thumbnails.png');

    await $('button[aria-label="Send"]').click();

    await browser.waitUntil(
      () =>
        browser.execute(() => {
          const container = document.querySelector('.message-attachments');
          if (!container) return false;
          const img = container.querySelector('.image-preview-attachment img');
          if (!img?.complete || img.naturalWidth === 0) return false;
          const cards = [...container.querySelectorAll('.attachment-file')];
          if (cards.length !== 6) return false;
          const hasSnippet = !!container.querySelector('.attachment-file-snippet');
          const hasTable = !!container.querySelector('.attachment-file-table');
          const pdfImg = container.querySelector('.attachment-file-page');
          const pdfReady = pdfImg
            ? pdfImg.complete && pdfImg.naturalWidth > 0
            : !!container.querySelector('.attachment-sheet-pdf');
          return hasSnippet && hasTable && pdfReady;
        }),
      { timeoutMsg: 'sent message attachment previews never settled' },
    );

    const messageCheck = await browser.execute(() => {
      const container = document.querySelector('.message.user > .message-attachments');
      const userMessage = container.closest('.message.user');
      const bubble = userMessage.querySelector('.bubble');
      const bubbleRect = bubble.getBoundingClientRect();
      const containerRect = container.getBoundingClientRect();
      const imageThumb = container.querySelector('.image-preview-attachment .image-thumbnail');
      const imageRect = imageThumb.getBoundingClientRect();
      const cards = [...container.querySelectorAll('.attachment-file')].map((card) => {
        const rect = card.getBoundingClientRect();
        return {
          category: card.getAttribute('data-file-category'),
          width: Math.round(rect.width),
          height: Math.round(rect.height),
          name: card.querySelector('.attachment-file-name')?.textContent,
          kind: card.querySelector('.attachment-file-kind')?.textContent,
        };
      });
      return {
        outsideBubble: !bubble.contains(container),
        belowBubble: Math.round(containerRect.top) >= Math.round(bubbleRect.bottom),
        imagePreview: {
          height: Math.round(imageRect.height),
          hasFooter: !!imageThumb.querySelector('.attachment-file-footer'),
        },
        cards,
        hasPdfPage: !!container.querySelector('.attachment-file-page'),
      };
    });
    assert.equal(messageCheck.outsideBubble, true, 'sent attachments must render outside .bubble');
    assert.equal(messageCheck.belowBubble, true, 'sent attachments must render under .bubble');
    assert.deepEqual(messageCheck.imagePreview, {
      height: 120,
      hasFooter: false,
    });
    for (const card of messageCheck.cards) {
      assert.equal(card.width, 128, `card ${card.name} width must match 128px`);
      assert.equal(card.height, 120, `card ${card.name} height must match 120px`);
    }
    assert.deepEqual(
      messageCheck.cards.map((c) => [c.category, c.kind]),
      [
        ['markdown', 'MD'],
        ['pdf', 'PDF'],
        ['spreadsheet', 'CSV'],
        ['code', 'RS'],
        ['data', 'JSON'],
        ['archive', 'ZIP'],
      ],
    );
    if (process.platform === 'darwin') {
      assert.equal(messageCheck.hasPdfPage, true);
    }

    await $('.message.user').saveScreenshot('test-results/message-file-thumbnails.png');
    await browser.saveScreenshot('test-results/window-file-thumbnails.png');
  });

  it('attaches an image via the composer file picker, sends a message, and renders only the image preview below the bubble', async () => {
    const id = randomUUID();
    await invoke('workflow', {
      threadId: id,
      operation: 'create',
      input: { title: 'Send attached image', cwd: process.env.RIVER_PILOT_TEST_WORKSPACE },
    });
    await $('.thread-select*=Send attached image').click();
    await $('.transcript-scroll').waitForDisplayed();

    // Dismiss onboarding popover if present so the full window is clean.
    const notNow = await $('button=Not now');
    if (await notNow.isExisting()) {
      await notNow.click();
    }

    await browser.execute(async () => {
      const canvas = document.createElement('canvas');
      canvas.width = 640;
      canvas.height = 420;
      const ctx = canvas.getContext('2d');
      const grad = ctx.createLinearGradient(0, 0, 640, 420);
      grad.addColorStop(0, '#0f172a');
      grad.addColorStop(0.55, '#1d4ed8');
      grad.addColorStop(1, '#38bdf8');
      ctx.fillStyle = grad;
      ctx.fillRect(0, 0, 640, 420);
      ctx.fillStyle = 'rgba(255, 255, 255, 0.92)';
      ctx.beginPath();
      ctx.arc(496, 108, 44, 0, Math.PI * 2);
      ctx.fill();
      ctx.fillStyle = '#0b132b';
      ctx.beginPath();
      ctx.moveTo(0, 420);
      ctx.lineTo(190, 220);
      ctx.lineTo(350, 340);
      ctx.lineTo(500, 195);
      ctx.lineTo(640, 310);
      ctx.lineTo(640, 420);
      ctx.closePath();
      ctx.fill();

      const blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/png'));
      const input = document.querySelector('.composer input[type="file"]');
      const transfer = new DataTransfer();
      transfer.items.add(new window.File([blob], 'screenshot.png', { type: 'image/png' }));
      input.files = transfer.files;
      input.dispatchEvent(new Event('change', { bubbles: true }));
    });

    await browser.waitUntil(
      () =>
        browser.execute(() => {
          const img = document.querySelector('.composer .tray .image-thumbnail img');
          return !!img && img.complete && img.naturalWidth === 640;
        }),
      { timeoutMsg: 'composer image preview never settled' },
    );

    const messageInput = $('[aria-label="Message"]');
    await messageInput.addValue('Please check the alignment in this screenshot.');
    await browser.saveScreenshot('test-results/verify-attach-before-send.png');

    await $('button[aria-label="Send"]').click();

    await browser.waitUntil(async () => {
      const items = await readTranscript(invoke, id);
      return items.some((item) => item.kind === 'user' && item.attachments?.length === 1);
    });

    await browser.waitUntil(
      () =>
        browser.execute(() => {
          const img = document.querySelector(
            '.message.user > .message-attachments .image-preview-attachment .image-thumbnail img',
          );
          return !!img && img.complete && img.naturalWidth === 640;
        }),
      { timeoutMsg: 'sent image preview below bubble never decoded' },
    );

    const layout = await browser.execute(() => {
      const container = document.querySelector('.message.user > .message-attachments');
      const userMessage = container.closest('.message.user');
      const bubble = userMessage.querySelector('.bubble');
      const thumb = container.querySelector('.image-preview-attachment .image-thumbnail');
      const previewImg = thumb.querySelector('img');
      const bubbleRect = bubble.getBoundingClientRect();
      const containerRect = container.getBoundingClientRect();
      const thumbRect = thumb.getBoundingClientRect();
      const imgRect = previewImg.getBoundingClientRect();
      return {
        outsideBubble: !bubble.contains(container),
        gapBelowBubble: Math.round(containerRect.top - bubbleRect.bottom),
        rightAlignedDiff: Math.abs(Math.round(bubbleRect.right - thumbRect.right)),
        thumbHeight: Math.round(thumbRect.height),
        imgHeight: Math.round(imgRect.height),
        rightGap: Math.round(thumbRect.right - imgRect.right),
        hasFooter: !!thumb.querySelector('.attachment-file-footer'),
        childTagNames: [...thumb.children].map((el) => el.tagName),
      };
    });

    assert.equal(layout.outsideBubble, true);
    assert.equal(layout.gapBelowBubble, 6);
    assert.ok(
      layout.rightAlignedDiff <= 1,
      `thumbnail right edge should align with bubble right edge (diff=${layout.rightAlignedDiff}px)`,
    );
    assert.equal(layout.thumbHeight, 120);
    assert.equal(layout.imgHeight, 118);
    assert.equal(layout.rightGap, 1);
    assert.equal(layout.hasFooter, false);
    assert.deepEqual(layout.childTagNames, ['IMG']);

    await browser.saveScreenshot('test-results/verify-sent-image-below-bubble.png');

    // Clicking the image preview opens the full-resolution lightbox.
    await $('.message.user > .message-attachments .image-thumbnail').click();
    await $('dialog.image-lightbox[open]').waitForDisplayed();
    await browser.keys('Escape');
    await $('dialog.image-lightbox').waitForExist({ reverse: true });
  });

  it('attaches an MP4 video, renders a 120px poster thumbnail with duration below the bubble, and streams in VideoLightbox', async function () {
    const scratch = await mkdtemp(join(tmpdir(), 'rp-video-e2e-'));
    let mp4Base64;
    try {
      const mp4Path = join(scratch, 'walkthrough.mp4');
      try {
        execFileSync('ffmpeg', [
          '-y',
          '-v',
          'error',
          '-f',
          'lavfi',
          '-i',
          'testsrc=size=640x360:rate=15:duration=2',
          '-pix_fmt',
          'yuv420p',
          '-movflags',
          '+faststart',
          mp4Path,
        ]);
      } catch {
        this.skip();
        return;
      }
      mp4Base64 = (await readFile(mp4Path)).toString('base64');
    } finally {
      await rm(scratch, { recursive: true, force: true });
    }

    const id = randomUUID();
    await invoke('workflow', {
      threadId: id,
      operation: 'create',
      input: { title: 'Send attached video', cwd: process.env.RIVER_PILOT_TEST_WORKSPACE },
    });
    await $('.thread-select*=Send attached video').click();
    await $('.transcript-scroll').waitForDisplayed();

    await browser.execute((b64) => {
      const bytes = Uint8Array.from(window.atob(b64), (ch) => ch.charCodeAt(0));
      const file = new window.File([bytes], 'walkthrough.mp4', { type: 'video/mp4' });
      const input = document.querySelector('.composer input[type="file"]');
      const transfer = new DataTransfer();
      transfer.items.add(file);
      input.files = transfer.files;
      input.dispatchEvent(new Event('change', { bubbles: true }));
    }, mp4Base64);

    await browser.waitUntil(
      () =>
        browser.execute(() => {
          const video = document.querySelector('.composer .tray .video-thumbnail video');
          return (
            document.querySelectorAll('.composer .tray > li:not([aria-busy])').length === 1 &&
            !!video &&
            video.readyState >= 2 &&
            video.videoWidth > 0
          );
        }),
      { timeoutMsg: 'composer video poster tile never settled' },
    );
    await $('.composer').saveScreenshot('test-results/verify-composer-video-tile.png');

    const composerTileHeight = await browser.execute(() =>
      Math.round(
        document.querySelector('.composer .tray .video-thumbnail').getBoundingClientRect().height,
      ),
    );
    assert.equal(composerTileHeight, 56);

    const messageInput = $('[aria-label="Message"]');
    await messageInput.addValue('Review this 2-second walkthrough clip.');
    await $('button[aria-label="Send"]').click();

    await browser.waitUntil(async () => {
      const items = await readTranscript(invoke, id);
      return items.some((item) => item.kind === 'user' && item.attachments?.length === 1);
    });

    await browser.waitUntil(
      () =>
        browser.execute(() => {
          const thumb = document.querySelector(
            '.message.user > .message-attachments .video-thumbnail',
          );
          const video = thumb?.querySelector('video');
          const pill = thumb?.querySelector('.video-duration-pill');
          return !!video && video.readyState >= 2 && video.videoWidth > 0 && !!pill?.textContent;
        }),
      { timeoutMsg: 'sent video poster thumbnail and duration pill never settled' },
    );

    const videoLayout = await browser.execute(() => {
      const container = document.querySelector('.message.user > .message-attachments');
      const userMessage = container.closest('.message.user');
      const bubble = userMessage.querySelector('.bubble');
      const thumb = container.querySelector('.video-thumbnail');
      const bubbleRect = bubble.getBoundingClientRect();
      const containerRect = container.getBoundingClientRect();
      const thumbRect = thumb.getBoundingClientRect();
      return {
        outsideBubble: !bubble.contains(container),
        belowBubble: Math.round(containerRect.top) >= Math.round(bubbleRect.bottom),
        thumbHeight: Math.round(thumbRect.height),
        hasPlayBadge: !!thumb.querySelector('.video-play-badge'),
        durationText: thumb.querySelector('.video-duration-pill')?.textContent,
        hasFooter: !!thumb.querySelector('.attachment-file-footer'),
      };
    });

    assert.equal(videoLayout.outsideBubble, true);
    assert.equal(videoLayout.belowBubble, true);
    assert.equal(videoLayout.thumbHeight, 120);
    assert.equal(videoLayout.hasPlayBadge, true);
    assert.equal(videoLayout.durationText, '0:02');
    assert.equal(videoLayout.hasFooter, false);

    await browser.saveScreenshot('test-results/verify-sent-video-below-bubble.png');

    await $('.message.user > .message-attachments .video-thumbnail').click();
    await $('dialog.video-lightbox[open]').waitForDisplayed();

    await browser.waitUntil(
      () =>
        browser.execute(() => {
          const v = document.querySelector('dialog.video-lightbox video');
          return !!v && v.readyState >= 1 && Number.isFinite(v.duration) && v.duration > 1;
        }),
      { timeoutMsg: 'VideoLightbox <video> never loaded metadata from river-pilot-media://' },
    );

    await browser.saveScreenshot('test-results/verify-video-lightbox-playing.png');
    await browser.keys('Escape');
    await $('dialog.video-lightbox').waitForExist({ reverse: true });
  });

  it('refuses files dropped outside the thread without navigating away', async () => {
    const before = await browser.execute(() => window.location.href);
    assert.deepEqual(await drag('.sidebar', ['dragover', 'drop']), [true, true]);
    assert.equal(await browser.execute(() => window.location.href), before);
    assert.equal(await $('.sidebar').isExisting(), true);
  });
});
