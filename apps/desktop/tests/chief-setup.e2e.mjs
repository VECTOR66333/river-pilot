import assert from 'node:assert/strict';
import { browser, $ } from '@wdio/globals';
import { describe, it } from 'mocha';
import { readTranscript } from './transcript.mjs';

async function invoke(command, args = {}) {
  const response = await browser.executeAsync(
    (command, args, done) => {
      window.__TAURI_INTERNALS__.invoke(command, args).then(
        (value) => done({ value }),
        (error) => done({ error: String(error) }),
      );
    },
    command,
    args,
  );
  if (response.error) throw new Error(response.error);
  return response.value;
}

describe('Chief of Staff setup', () => {
  it('starts a thread that acts for the user from the first icon, listed as a standard row', async () => {
    await $('.status-bar').waitForExist();
    // The welcome wizard covers the sidebar until workspace setup ends.
    await invoke('backend', { method: 'dismiss_welcome', params: {} });
    await browser.refresh();
    await $('.status-bar').waitForExist();
    const before = new Set((await invoke('snapshot')).threads.map((thread) => thread.id));
    // With no thread acting for the user, the first icon offers to start one.
    const mark = $('.sidebar-actions .chief-icon > button');
    await mark.waitForDisplayed();
    assert.equal(await mark.getAttribute('aria-label'), 'Set up a Chief of Staff');
    await mark.click();

    let id;
    await browser.waitUntil(
      async () => {
        const snapshot = await invoke('snapshot');
        id = snapshot.threads.find((thread) => !before.has(thread.id) && thread.delegate)?.id;
        return !!id;
      },
      { timeoutMsg: 'No new thread acts for the user' },
    );
    // A standard row in the list, and the icon opens it, after a reload too.
    const row = $(`.thread-list .thread-row[data-thread="${id}"]`);
    await row.waitForExist({ timeoutMsg: 'The new Chief of Staff has no row in the list' });
    // The grant alone doesn't mean the provider took the setup message.
    await browser.waitUntil(
      async () =>
        (await readTranscript(invoke, id)).some(
          (item) => item.kind === 'assistant' && item.state === 'complete' && item.text.trim(),
        ),
      { timeout: 30_000, timeoutMsg: 'The Chief of Staff never completed a setup reply' },
    );
    await browser.refresh();
    await row.waitForExist({ timeoutMsg: 'The row left after a reload' });
    await $('.sidebar-actions .chief-icon > button').click();
    await browser.waitUntil(async () => (await row.getAttribute('class')).includes('selected'), {
      timeoutMsg: 'The first icon did not open the Chief of Staff',
    });

    const chiefs = (await invoke('snapshot')).threads.filter(
      (thread) => !before.has(thread.id) && thread.delegate,
    );
    assert.deepEqual(
      chiefs.map((thread) => thread.id),
      [id],
    );
    const items = await readTranscript(invoke, id);
    const users = items.filter((item) => item.kind === 'user');
    assert.equal(users.length, 1);
    assert.ok(users[0].text.includes('/chief-of-staff'));
    assert.ok(!items.some((item) => item.kind === 'error'));
  });
});
