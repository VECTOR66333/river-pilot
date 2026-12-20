import { useEffect, useId, useRef, useState, type ReactNode } from 'react';
import { claimEscape } from './hooks';
import { imeKey } from './keys';
import { showInfoDialog } from './inputModality';

const paths = {
  add: 'M5 12h14M12 5v14',
  name: 'M3 3h9l9 9-9 9-9-9zM8 8h.01',
  up: 'M12 19V5M5 12l7-7 7 7',
  down: 'M12 5v14M5 12l7 7 7-7',
  remove: 'M4 6h16M9 6V3h6v3M6 6l1 15h10l1-15M10 10v7m4-7v7',
  help: 'M21.5 12A9.5 9.5 0 1 1 2.5 12a9.5 9.5 0 1 1 19 0M9 9a3 3 0 0 1 6 .5c0 2.1-3 2.4-3 4.2M12 17h.01',
  next: 'm9 5 7 7-7 7',
  models: 'm12 3 10 5-10 5L2 8zM2 12l10 5 10-5M2 16l10 5 10-5',
  order: 'M7 4v16m-4-4 4 4 4-4M17 20V4m-4 4 4-4 4 4',
  key: 'M15 14a6 6 0 1 0-5-5l-7 7v5h5v-3h3v-3zM16.5 7.5h.01',
};

export function ProviderGlyph({ name }: { name: keyof typeof paths }) {
  return (
    <svg
      aria-hidden="true"
      className="provider-glyph"
      width="16"
      height="16"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
    >
      <path d={paths[name]} />
    </svg>
  );
}

/** A modal above the provider editor or the active provider's usage menu. */
export function ProviderSheet({
  title,
  children,
  close,
}: {
  title: string;
  children: ReactNode;
  close(): void;
}) {
  const id = useId();
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const element = dialog.current!;
    showInfoDialog(element);
    return () => element.close?.();
  }, []);
  return (
    <dialog
      ref={dialog}
      aria-labelledby={id}
      className="modal provider-sheet"
      onKeyDown={(event) => {
        event.stopPropagation();
        if (!imeKey(event.nativeEvent) && claimEscape(event.nativeEvent)) close();
      }}
      onCancel={(event) => {
        event.preventDefault();
        close();
      }}
      onClick={(event) => {
        if (event.target === event.currentTarget) close();
      }}
    >
      <header>
        <h2 id={id}>{title}</h2>
        <button aria-label="Close" type="button" onClick={close}>
          ×
        </button>
      </header>
      <div className="provider-sheet-body">{children}</div>
    </dialog>
  );
}

export function ProviderGuide() {
  const trigger = useRef<HTMLButtonElement>(null);
  const [open, setOpen] = useState(false);
  return (
    <div
      className="provider-help"
      data-search="provider/model provider order names API key environment variable env:VAR file:PATH"
    >
      <button
        type="button"
        aria-haspopup="dialog"
        className="provider-help-link"
        ref={trigger}
        onClick={() => setOpen(true)}
      >
        <ProviderGlyph name="help" />
        How providers work
        <ProviderGlyph name="next" />
      </button>
      {open && (
        <ProviderSheet
          title="How providers work"
          close={() => {
            setOpen(false);
            trigger.current?.focus();
          }}
        >
          <div className="provider-topic">
            <ProviderGlyph name="models" />
            <div>
              <h3>Choose a model</h3>
              <p>
                Use <code>provider/model</code> to choose a specific provider and model. Pick a
                model in the thread, or set the default in Settings → Agent.
              </p>
            </div>
          </div>
          <div className="provider-topic">
            <ProviderGlyph name="order" />
            <div>
              <h3>Set provider order</h3>
              <p>
                Without a provider prefix, Pilot uses the first provider in this list that offers
                the model. Use the arrows next to Name to change the order.
              </p>
            </div>
          </div>
          <div className="provider-topic">
            <ProviderGlyph name="name" />
            <div>
              <h3>Name each connection</h3>
              <p>
                You can add the same kind of provider more than once. Give each connection a
                different name so you can tell them apart.
              </p>
            </div>
          </div>
          <div className="provider-topic">
            <ProviderGlyph name="key" />
            <div>
              <h3>Use an API key</h3>
              <p>
                Store a key in Pilot, use <code>env:VAR</code> for an environment variable, or{' '}
                <code>file:PATH</code> for a file. Pilot never displays a stored key again.
              </p>
            </div>
          </div>
        </ProviderSheet>
      )}
    </div>
  );
}
