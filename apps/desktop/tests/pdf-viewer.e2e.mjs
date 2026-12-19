import assert from 'node:assert/strict';
import { Buffer } from 'node:buffer';
import { randomUUID } from 'node:crypto';
import { writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { inflateSync } from 'node:zlib';
import { browser, $ } from '@wdio/globals';
import { describe, it } from 'mocha';
import { seedThreadOnReload } from './navigation-fixture.mjs';

/**
 * Decodes an 8-bit RGB/RGBA PNG screenshot and checks whether the given
 * normalized sub-rectangle contains bright blue pixels matching our PDF banner
 * (`0.1 0.3 0.8 rg`), proving the native WebView PDF plugin actually rendered.
 */
function screenshotHasBlueInRect(base64Png, rect, viewport) {
  const buf = Buffer.from(base64Png, 'base64');
  assert.equal(buf.subarray(0, 8).toString('hex'), '89504e470d0a1a0a', 'valid PNG signature');
  let width = 0;
  let height = 0;
  let colorType = 0;
  const idatChunks = [];
  for (let off = 8; off + 8 <= buf.length;) {
    const len = buf.readUInt32BE(off);
    const type = buf.subarray(off + 4, off + 8).toString('ascii');
    const data = buf.subarray(off + 8, off + 8 + len);
    if (type === 'IHDR') {
      width = data.readUInt32BE(0);
      height = data.readUInt32BE(4);
      colorType = data[9];
    } else if (type === 'IDAT') {
      idatChunks.push(data);
    } else if (type === 'IEND') {
      break;
    }
    off += 12 + len;
  }
  const bpp = colorType === 6 ? 4 : colorType === 2 ? 3 : 0;
  assert.ok(bpp > 0 && width > 0 && height > 0, `unsupported PNG format colorType=${colorType}`);
  const raw = inflateSync(Buffer.concat(idatChunks));
  const stride = width * bpp;
  const pixels = Buffer.alloc(height * stride);
  const paeth = (a, b, c) => {
    const p = a + b - c;
    const pa = Math.abs(p - a);
    const pb = Math.abs(p - b);
    const pc = Math.abs(p - c);
    return pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
  };
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    const srcOff = y * (stride + 1) + 1;
    const dstOff = y * stride;
    for (let x = 0; x < stride; x++) {
      const val = raw[srcOff + x];
      const a = x >= bpp ? pixels[dstOff + x - bpp] : 0;
      const b = y > 0 ? pixels[dstOff - stride + x] : 0;
      const c = x >= bpp && y > 0 ? pixels[dstOff - stride + x - bpp] : 0;
      let recon = val;
      if (filter === 1) recon = (val + a) & 0xff;
      else if (filter === 2) recon = (val + b) & 0xff;
      else if (filter === 3) recon = (val + ((a + b) >> 1)) & 0xff;
      else if (filter === 4) recon = (val + paeth(a, b, c)) & 0xff;
      pixels[dstOff + x] = recon;
    }
  }
  const scaleX = width / viewport.width;
  const scaleY = height / viewport.height;
  const x0 = Math.max(0, Math.floor(rect.left * scaleX));
  const x1 = Math.min(width, Math.ceil(rect.right * scaleX));
  const y0 = Math.max(0, Math.floor(rect.top * scaleY));
  const y1 = Math.min(height, Math.ceil(rect.bottom * scaleY));
  let blueCount = 0;
  for (let y = y0; y < y1; y += 2) {
    for (let x = x0; x < x1; x += 2) {
      const i = y * stride + x * bpp;
      const r = pixels[i];
      const g = pixels[i + 1];
      const b = pixels[i + 2];
      if (b > 150 && b > r + 80 && b > g + 60) {
        blueCount++;
        if (blueCount >= 50) return true;
      }
    }
  }
  return false;
}

async function invoke(command, args = {}) {
  const result = await browser.executeAsync(
    (command, args, done) => {
      window.__TAURI__.core.invoke(command, args).then(
        (value) => done({ value }),
        (error) => done({ error: String(error) }),
      );
    },
    command,
    args,
  );
  assert.equal(result.error, undefined);
  return result.value;
}

/** Builds a valid PDF, optionally padded past the 2 MiB text-editor cap. */
function buildPdf({ heading, large }) {
  const chunks = [];
  let length = 0;
  const push = (str) => {
    const buf = Buffer.from(str, 'latin1');
    chunks.push(buf);
    length += buf.length;
  };
  const offsets = [];
  const pushObj = (body) => {
    offsets.push(length);
    const id = offsets.length;
    push(`${id} 0 obj\n${body}\nendobj\n`);
  };

  push('%PDF-1.4\n');
  pushObj('<< /Type /Catalog /Pages 2 0 R >>');
  pushObj('<< /Type /Pages /Kids [3 0 R] /Count 1 >>');
  pushObj(
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
  );
  pushObj('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>');

  const pad = large ? `% ${'a'.repeat(100)}\n`.repeat(25000) : '';
  const stream = `${pad}0.1 0.3 0.8 rg\n40 640 532 100 re\nf\n0 0 0 rg\nBT /F1 24 Tf 72 560 Td (${heading}) Tj ET\n`;
  pushObj(`<< /Length ${stream.length} >>\nstream\n${stream}endstream`);

  const xrefOffset = length;
  push(`xref\n0 ${offsets.length + 1}\n0000000000 65535 f \n`);
  for (const offset of offsets) {
    push(`${String(offset).padStart(10, '0')} 00000 n \n`);
  }
  push(`trailer\n<< /Size ${offsets.length + 1} /Root 1 0 R >>\nstartxref\n${xrefOffset}\n%%EOF\n`);
  return Buffer.concat(chunks);
}

describe('In-app PDF viewer', () => {
  it('opens a >2 MiB PDF in a native WebView iframe, preserves session on unchanged reopen, and reloads on revision change', async () => {
    const cwd = process.env.RIVER_PILOT_TEST_WORKSPACE;
    const id = randomUUID();
    const pdfPath = join(cwd, 'Sample-Design-System.pdf');
    const notePath = join(cwd, 'Review.md');
    const pdfBuffer = buildPdf({ heading: 'Sample Design System Page One', large: true });
    assert.ok(pdfBuffer.length > 2 * 1024 * 1024, 'fixture PDF must exceed the 2 MiB editor cap');
    await writeFile(pdfPath, pdfBuffer);
    await writeFile(notePath, '[Open design PDF](Sample-Design-System.pdf)\n');

    await invoke('workflow', {
      threadId: id,
      operation: 'create',
      input: { title: 'PDF viewer check', cwd },
    });
    await seedThreadOnReload(id);
    await browser.refresh();
    await $(`[data-thread="${id}"]`).waitForDisplayed();

    // Observe preview_document completions and intercept open_external_file.
    await browser.execute(() => {
      const original = window.fetch;
      const openUrl = window.__TAURI_INTERNALS__.convertFileSrc('open_external_file', 'ipc');
      const previewUrl = window.__TAURI_INTERNALS__.convertFileSrc('preview_document', 'ipc');
      window.__pdfExternalOpenRequests = [];
      window.__pdfPreviewDone = 0;
      window.fetch = (input, options) => {
        if (input === openUrl) {
          window.__pdfExternalOpenRequests.push(JSON.parse(options.body));
          return Promise.resolve(
            new window.Response('null', {
              headers: { 'Content-Type': 'application/json', 'Tauri-Response': 'ok' },
            }),
          );
        }
        const promise = original(input, options);
        if (input === previewUrl) {
          return promise.finally(() => {
            window.__pdfPreviewDone += 1;
          });
        }
        return promise;
      };
    });

    await invoke('act', { action: { action: 'open_document', id, document: notePath } });
    await $('.file-preview').waitForDisplayed();
    await $('a=Open design PDF').waitForDisplayed();
    await $('a=Open design PDF').click();

    await $('.pdf-viewer iframe.pdf-frame').waitForDisplayed({ timeout: 10000 });
    assert.equal(await $('.file-unavailable').isExisting(), false);

    const frameInfo = await browser.execute(() => {
      const frame = document.querySelector('iframe.pdf-frame');
      const rect = frame?.getBoundingClientRect();
      return {
        src: frame?.getAttribute('src') ?? '',
        rect: rect
          ? {
              left: rect.left,
              right: rect.right,
              top: rect.top,
              bottom: rect.bottom,
              width: rect.width,
              height: rect.height,
            }
          : null,
        viewport: { width: window.innerWidth, height: window.innerHeight },
      };
    });
    assert.match(
      frameInfo.src,
      /^(?:river-pilot-page:\/\/[0-9a-f]{32}|http:\/\/river-pilot-page\.[0-9a-f]{32}\.localhost)\/document\.pdf$/,
    );
    assert.ok(
      frameInfo.rect && frameInfo.rect.width > 200 && frameInfo.rect.height > 200,
      `unexpected frame rect: ${JSON.stringify(frameInfo)}`,
    );

    // Confirm the native WebView PDF plugin actually painted our PDF's blue banner inside the iframe.
    await browser.waitUntil(
      async () =>
        screenshotHasBlueInRect(await browser.takeScreenshot(), frameInfo.rect, frameInfo.viewport),
      {
        timeout: 10000,
        timeoutMsg: 'Native WebView PDF iframe never painted the PDF content banner',
      },
    );

    // Reopening the unchanged PDF must preserve the mounted iframe session.
    const previewsBeforeUnchanged = await browser.execute(() => window.__pdfPreviewDone);
    await invoke('act', { action: { action: 'open_document', id, document: pdfPath } });
    await browser.waitUntil(
      async () => (await browser.execute(() => window.__pdfPreviewDone)) > previewsBeforeUnchanged,
      { timeout: 5000, timeoutMsg: 'preview_document never settled on unchanged reopen' },
    );
    const srcAfterUnchanged = await browser.execute(
      () => document.querySelector('iframe.pdf-frame')?.getAttribute('src') ?? '',
    );
    assert.equal(srcAfterUnchanged, frameInfo.src);

    // Overwriting the PDF on disk and reopening must detect the new revision and open a new session.
    await writeFile(pdfPath, buildPdf({ heading: 'Sample Design System Updated', large: false }));
    const previewsBeforeReload = await browser.execute(() => window.__pdfPreviewDone);
    await invoke('act', { action: { action: 'open_document', id, document: pdfPath } });
    await browser.waitUntil(
      async () => (await browser.execute(() => window.__pdfPreviewDone)) > previewsBeforeReload,
      { timeout: 5000, timeoutMsg: 'preview_document never settled on regenerated PDF reopen' },
    );
    await browser.waitUntil(
      async () => {
        const nextSrc = await browser.execute(
          () => document.querySelector('iframe.pdf-frame')?.getAttribute('src') ?? '',
        );
        return Boolean(nextSrc) && nextSrc !== frameInfo.src;
      },
      {
        timeout: 5000,
        timeoutMsg: 'PDF iframe session did not reload after file revision changed',
      },
    );

    // Toolbar "Open in default app" invokes open_external_file.
    const toolbar = await $('.workspace-document-actions .pdf-toolbar');
    await toolbar.waitForDisplayed();
    const more = await toolbar.$('button[aria-haspopup="menu"]');
    let actions = toolbar;
    if (await more.isExisting()) {
      await more.click();
      actions = await $('[role="menu"][aria-label="PDF actions"]');
    }
    await actions.$('button=Open in default app').click();
    await browser.waitUntil(
      async () => (await browser.execute(() => window.__pdfExternalOpenRequests.length)) === 1,
    );
    const reqs = await browser.execute(() => window.__pdfExternalOpenRequests);
    assert.ok(reqs[0].path.endsWith('Sample-Design-System.pdf'));
  });
});
