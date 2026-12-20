import { useContext, useEffect, useRef, useState } from 'react';
import { backend } from './api';
import { ChatgptUsageLink } from './ChatgptControls';
import { DaemonCapabilities, SharedClient } from './hooks';
import { ProviderGlyph, ProviderSheet } from './ProviderSheet';
import { refreshProviderLimits } from './providerLimits';

interface SavedReset {
  choice: string;
  title?: string | null;
  expiresAtMs?: number | null;
}

const resultText = {
  reset: 'Reset applied. Checking your updated limits.',
  nothing_to_reset: 'No limits needed resetting. No reset was used.',
  no_credit: 'That reset is no longer available.',
  already_redeemed: 'That reset was already used.',
};

function description(reset: SavedReset) {
  return reset.expiresAtMs == null
    ? 'No expiry reported'
    : `Expires ${new Date(reset.expiresAtMs).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' })}`;
}

/** A saved reset is spent only after a second, explicit action. Never retry a redemption. */
function ResetList({ close }: { close(): void }) {
  const [resets, setResets] = useState<SavedReset[]>();
  const [review, setReview] = useState<SavedReset>();
  const [message, setMessage] = useState('');
  const [failed, setFailed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [revision, setRevision] = useState(0);
  const sending = useRef(false);
  const cancel = useRef<HTMLButtonElement>(null);
  const returnChoice = useRef<string | null>(null);
  const resultMessage = useRef<HTMLParagraphElement>(null);
  useEffect(() => {
    let current = true;
    void backend<SavedReset[]>('chatgpt_resets', {}).then(
      (list) => {
        if (current) setResets(list);
      },
      () => {
        if (current) setFailed(true);
      },
    );
    return () => {
      current = false;
    };
  }, [revision]);
  useEffect(() => {
    if (review) cancel.current?.focus();
    else if (returnChoice.current) {
      resultMessage.current?.focus();
      returnChoice.current = null;
    }
  }, [review]);
  const refresh = () => {
    setResets(undefined);
    setFailed(false);
    setRevision((r) => r + 1);
  };
  const redeem = async () => {
    if (!review || sending.current) return;
    sending.current = true;
    setBusy(true);
    try {
      const result = await backend<{ code: keyof typeof resultText }>('chatgpt_use_reset', {
        choice: review.choice,
      });
      setMessage(resultText[result.code]);
      refresh();
    } catch {
      setMessage(
        'Could not confirm the reset. Check your limits and refresh the list before trying again.',
      );
      setResets(undefined);
      setFailed(true);
    } finally {
      setReview(undefined);
      setBusy(false);
      sending.current = false;
      void refreshProviderLimits();
    }
  };
  return (
    <ProviderSheet title="ChatGPT limit reset" close={close}>
      {review ? (
        <div className="reset-review">
          <h3>Use one limit reset?</h3>
          <p>
            {review.title || 'Limit reset'} · {description(review)}
          </p>
          <p>
            This uses one limit reset for your signed-in ChatGPT account. You can’t undo it. Waiting
            for the scheduled reset won’t use one.
          </p>
          <div className="reset-actions">
            <button ref={cancel} type="button" disabled={busy} onClick={() => setReview(undefined)}>
              Cancel
            </button>
            <button type="button" className="primary" disabled={busy} onClick={() => void redeem()}>
              {busy ? 'Applying…' : 'Use 1 reset'}
            </button>
          </div>
        </div>
      ) : (
        <>
          {message && (
            <p role="status" tabIndex={-1} ref={resultMessage}>
              {message}
            </p>
          )}
          {failed ? (
            <p role="status">Couldn’t load limit resets. Check ChatGPT or refresh the list.</p>
          ) : !resets ? (
            <p role="status">Checking limit resets…</p>
          ) : resets.length === 0 ? (
            <p>No limit resets available.</p>
          ) : (
            <>
              <p>{resets.length} available · Separate from your scheduled resets.</p>
              {resets.map((reset) => (
                <div key={reset.choice} className="reset-option">
                  <div>
                    <strong>{reset.title || 'Limit reset'}</strong>
                    <p>{description(reset)}</p>
                  </div>
                  <button
                    type="button"
                    ref={(button) => {
                      if (button && returnChoice.current === reset.choice) button.focus();
                    }}
                    onClick={() => {
                      returnChoice.current = reset.choice;
                      setMessage('');
                      setReview(reset);
                    }}
                  >
                    Use reset…
                  </button>
                </div>
              ))}
            </>
          )}
          <div className="reset-actions">
            <ChatgptUsageLink />
            <button
              type="button"
              disabled={!failed && !resets}
              onClick={() => {
                setMessage('');
                refresh();
              }}
            >
              Refresh
            </button>
          </div>
        </>
      )}
    </ProviderSheet>
  );
}

export function SavedResets({ menu = false }: { menu?: boolean }) {
  const capabilities = useContext(DaemonCapabilities);
  const shared = useContext(SharedClient);
  const [open, setOpen] = useState(false);
  if (shared || !capabilities.includes('chatgpt_resets')) return null;
  return (
    <div className="saved-resets">
      <button
        type="button"
        role={menu ? 'menuitem' : undefined}
        aria-haspopup="dialog"
        className="reset-link"
        onClick={() => setOpen(true)}
      >
        {menu ? 'Limit reset…' : 'Limit reset'}
        {!menu && <ProviderGlyph name="next" />}
      </button>
      {open && <ResetList close={() => setOpen(false)} />}
    </div>
  );
}
