import { useState } from 'react';
import { fileHost, useHosts } from './hosts';
import { useLoadedModels } from './model-catalog';
import { modelWindow, windowChoices, windowLabel, windowProviders } from './Palette';
import { threadContextWindow } from './models';
import type { Config, Thread } from './types';

export function ContextWindowMenu({
  config,
  thread,
  choose,
}: {
  config: Config;
  thread: Thread;
  choose(contextWindow: number | null): void;
}) {
  const [open, setOpen] = useState(false);
  const model = thread.model || config.defaultModel;
  // Read on the host that runs the thread, by its providers.
  const host = fileHost(thread, useHosts());
  const providers = windowProviders(config, host, useLoadedModels(config, host));
  const selected = threadContextWindow(thread);
  const defaultWindow = modelWindow(config, model, providers);
  return (
    <div
      className="context-window-menu"
      onKeyDown={(event) => {
        if (event.key !== 'Escape') event.stopPropagation();
      }}
    >
      <button
        role="menuitem"
        aria-haspopup="menu"
        aria-expanded={open}
        onClick={(event) => {
          event.stopPropagation();
          setOpen(!open);
        }}
      >
        Context window{' '}
        <span>
          {windowLabel(selected ?? defaultWindow)} {open ? '▾' : '▸'}
        </span>
      </button>
      {open && (
        <div role="menu" aria-label="Context window" className="context-window-options">
          <button
            role="menuitemradio"
            aria-checked={selected === null || selected === defaultWindow}
            onClick={() => {
              choose(null);
            }}
          >
            Model default ({windowLabel(defaultWindow)})
          </button>
          {windowChoices(config, model, providers)
            .slice(1)
            .map((tokens) => (
              <button
                key={tokens}
                role="menuitemradio"
                aria-checked={selected === tokens}
                onClick={() => {
                  choose(tokens);
                }}
              >
                {windowLabel(tokens)}
              </button>
            ))}
        </div>
      )}
    </div>
  );
}
