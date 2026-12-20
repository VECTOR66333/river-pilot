// @vitest-environment jsdom
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { backend } from '../src/api';
import { modelEfforts } from '../src/models';
import { Palette, retainedWindow, windowChoices } from '../src/Palette';
import {
  ensureModelCatalog,
  loadedModels,
  useLoadedModels,
  useModelCatalog,
} from '../src/model-catalog';
import { defaultConfig, type Config, type ModelList } from '../src/types';

vi.mock('../src/api', () => ({ backend: vi.fn() }));
const list: ModelList = {
  models: [
    { id: 'gpt-5.5', owner: 'openai', api: 'responses' },
    { id: 'claude-opus-5', owner: 'anthropic', api: 'messages' },
  ],
  errors: [],
};
let container: HTMLDivElement;
let root: ReturnType<typeof createRoot>;
let config: Config;
let sequence = 0;

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Element.prototype.scrollIntoView = vi.fn();
  config = {
    ...defaultConfig,
    providers: [{ ...defaultConfig.providers[0], baseUrl: `https://provider-${sequence++}.test` }],
  };
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
  vi.mocked(backend).mockResolvedValue(list);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  vi.resetAllMocks();
  vi.unstubAllGlobals();
  vi.useRealTimers();
});

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: Error) => void;
  const promise = new Promise<T>((accept, fail) => {
    resolve = accept;
    reject = fail;
  });
  return { promise, resolve, reject };
}

function CatalogConsumer() {
  const catalog = useModelCatalog(config);
  return <output>{catalog.list?.models.length ?? 0}</output>;
}

async function open(choose = vi.fn()) {
  await act(async () => {
    root.render(
      <Palette
        config={config}
        current="gpt-5.5"
        currentEffort="high"
        currentWindow={0}
        recent={[]}
        choose={choose}
        close={vi.fn()}
      />,
    );
  });
}

async function close() {
  await act(async () => root.render(null));
}

it('reopens with cached choices without waiting for or requesting the backend', async () => {
  await open();
  vi.mocked(backend).mockImplementation(() => new Promise(() => {}));
  const samples = [];
  for (let index = 0; index < 3; index++) {
    await close();
    await open();
    samples.push({
      requests: vi.mocked(backend).mock.calls.length,
      choices: container.querySelectorAll('[role="option"]').length,
    });
  }
  expect(samples).toEqual(Array.from({ length: 3 }, () => ({ requests: 1, choices: 2 })));
});

it('switches a mounted picker to the new stored key before the old listing returns', async () => {
  const provider = { ...config.providers[0], credential: 'session:key-01234567-work' };
  config = { ...config, providers: [{ ...provider, tokenId: 'first' }] };
  const pending = deferred<ModelList>();
  const shared = { id: 'work/shared', api: 'chat' as const, provider: 'work' };
  const updated: ModelList = {
    models: [{ ...shared, efforts: ['high'] }, list.models[0]],
    errors: [],
  };
  vi.mocked(backend).mockReturnValueOnce(pending.promise).mockResolvedValueOnce(updated);
  await open();
  config = { ...config, providers: [{ ...provider, tokenId: 'second' }] };
  await open();
  expect(backend).toHaveBeenCalledTimes(2);
  expect(backend).toHaveBeenLastCalledWith('models', {});
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(2);
  // The later catalog supersedes only the overlapping entry.
  await act(async () =>
    pending.resolve({
      models: [
        { ...shared, efforts: ['low'] },
        { id: 'other/unique', api: 'chat', efforts: ['medium'] },
      ],
      errors: [],
    }),
  );
  expect(modelEfforts('other/unique')).toEqual(['medium']);
  expect(loadedModels(config)).toEqual(updated);
  expect(modelEfforts(shared.id)).toEqual(['high']);
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(2);
});

it('uses newly configured tiers immediately instead of the cached provider default', async () => {
  const id = 'work/vendor/model';
  vi.mocked(backend).mockResolvedValueOnce({
    models: [{ id, provider: 'work', api: 'chat', defaultContextWindow: 32_768 }],
    errors: [],
  });
  await ensureModelCatalog(config);
  expect(windowChoices(config, id, ['work'], loadedModels(config))).toEqual([32_768]);
  config = { ...config, models: { [id]: { contextWindows: [16_000, 30_000], windows: {} } } };
  const updated = loadedModels(config);
  expect(windowChoices(config, id, ['work'], updated)).toEqual([16_000, 30_000]);
  expect(retainedWindow(config, id, ['work'], updated, 30_000)).toBe(30_000);
  await ensureModelCatalog(config);
  expect(backend).toHaveBeenCalledTimes(2);
});

it('shows cold loading and shares the pending request across reopenings and consumers', async () => {
  const pending = deferred<ModelList>();
  vi.mocked(backend).mockReturnValue(pending.promise);
  await open();
  expect(container.querySelector('[role="status"]')?.textContent).toContain('Loading models');
  await close();
  await open();
  expect(backend).toHaveBeenCalledTimes(1);
  await act(async () => pending.resolve(list));
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(2);
  await act(async () => root.render(<CatalogConsumer />));
  expect(container.querySelector('output')?.textContent).toBe('2');
  expect(backend).toHaveBeenCalledTimes(1);
});

async function selectBeforeListing(
  errors: ModelList['errors'],
  model: string,
  other?: string,
  clickTyped = true,
) {
  config = {
    ...config,
    providers: ['first', 'work', 'last'].map((id) => ({ ...config.providers[0], id })),
  };
  const pending = deferred<ModelList>();
  vi.mocked(backend).mockReturnValue(pending.promise);
  const choose = vi.fn();
  await open(choose);
  const input = container.querySelector('input')!;
  const id = `work/${model}`;
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, model);
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  if (clickTyped)
    await act(async () =>
      container.querySelector<HTMLElement>('[role="option"]:last-child')!.click(),
    );
  await act(async () =>
    pending.resolve({
      models: (other ? [model, other] : [model]).map((name) => ({
        id: `work/${name}`,
        model: name,
        provider: 'work',
        api: 'chat',
        defaultContextWindow: 32_768,
        efforts: [],
      })),
      errors,
    }),
  );
  return { choose, input, id, model };
}

it.each([false, true])(
  'selects the exact served ID ahead of a favorite (cold click: %s)',
  async (clickTyped) => {
    vi.stubGlobal('localStorage', { getItem: () => JSON.stringify(['work/work/model-10']) });
    const { choose, input, id } = await selectBeforeListing(
      [],
      'work/model-1',
      'work/model-10',
      clickTyped,
    );
    expect(container.querySelector('[aria-label="Context window"]')?.textContent).toBe(
      'Default · 33K',
    );
    await act(async () => {
      input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
    });
    expect(choose).toHaveBeenCalledWith(id, 'high', null, expect.anything());
  },
);

it.each(['work/model-10', 'another/MODEL-10'])(
  'upgrades a cold click to the exact ID even when %s also matches the nickname',
  async (other) => {
    const { choose, input, id } = await selectBeforeListing([], 'work/model-1', other);
    expect(container.querySelector('[aria-label="Context window"]')?.textContent).toBe(
      'Default · 33K',
    );
    await act(async () => {
      input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
    });
    expect(choose).toHaveBeenCalledWith(id, 'high', null, expect.anything());
  },
);

it.each(['click', 'keyboard'])(
  'lets the host resolve the nickname when explicitly chosen after listing by %s',
  async (method) => {
    const { choose, input, model } = await selectBeforeListing(
      [],
      'work/model-1',
      'another/MODEL-10',
      false,
    );
    const typed = container.querySelector<HTMLElement>('[role="option"]:last-child')!;
    expect(typed.getAttribute('aria-selected')).toBe('false');
    if (method === 'click') await act(async () => typed.click());
    else {
      for (let i = 0; i < 2; i++)
        await act(async () => {
          input.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowDown', bubbles: true }));
        });
    }
    expect(typed.getAttribute('aria-selected')).toBe('true');
    await act(async () => {
      input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
    });
    expect(choose).toHaveBeenCalledWith(model, 'high', null, expect.anything());
  },
);

it('keeps a nickname chosen against cached alternatives when a provider recovers', async () => {
  vi.useFakeTimers();
  const { choose, input, model } = await selectBeforeListing(
    [],
    'work/model-1',
    'work/model-10',
    false,
  );
  const refresh = async (next: ModelList) => {
    vi.mocked(backend).mockResolvedValueOnce(next);
    vi.advanceTimersByTime(5 * 60_000);
    await act(async () => ensureModelCatalog(config));
  };
  const healthy = loadedModels(config)!;
  await refresh({ models: [], errors: [{ endpoint: 'work', error: 'timeout' }] });
  expect(loadedModels(config)?.errors).toHaveLength(1);
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(3);
  await act(async () =>
    container.querySelector<HTMLElement>('[role="option"]:last-child')!.click(),
  );
  await refresh(healthy);
  expect(loadedModels(config)?.errors).toHaveLength(0);
  await act(async () => {
    input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
  });
  expect(choose).toHaveBeenCalledWith(model, 'high', null, expect.anything());
});

it.each([
  ['first', 'vendor/model:free'],
  ['work', 'work/model:free'],
])('leaves %s’s cached matches to the host when resolving %s', async (endpoint, typed) => {
  const { choose, input, model } = await selectBeforeListing(
    [{ endpoint, error: 'timeout' }],
    typed,
  );
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(2);
  await act(async () => {
    input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
  });
  expect(choose).toHaveBeenCalledWith(model, 'high', null, expect.anything());
});

it.each([
  ['vendor/model:free', ''],
  ['vendor/model:free', 'last'],
  ['work/model:free', 'first'],
])('uses the exact row for %s despite unrelated listing errors (%s)', async (typed, endpoint) => {
  const { choose, input, id } = await selectBeforeListing(
    endpoint ? [{ endpoint, error: 'timeout' }] : [],
    typed,
  );
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(1);
  expect(container.querySelector('[aria-label="Context window"]')?.textContent).toBe(
    'Default · 33K',
  );
  expect(container.querySelector('[aria-label="Reasoning effort"]')).toBeNull();
  await act(async () => {
    input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
  });
  expect(choose).toHaveBeenCalledWith(id, 'high', null, expect.anything());
});

it('keeps cached choices interactive during a stale refresh and publishes the new list', async () => {
  vi.useFakeTimers();
  await open();
  await close();
  vi.advanceTimersByTime(5 * 60_000);
  const pending = deferred<ModelList>();
  vi.mocked(backend).mockReturnValue(pending.promise);
  await open();
  expect(backend).toHaveBeenCalledTimes(2);
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(2);
  expect(container.querySelector('[role="status"]')?.textContent).toContain('Refreshing models');
  const option = container.querySelectorAll<HTMLElement>('[role="option"]')[1];
  await act(async () => option.click());
  expect(option.getAttribute('aria-selected')).toBe('true');
  expect(container.querySelector<HTMLInputElement>('input')?.disabled).toBe(false);
  await close();
  await open();
  expect(backend).toHaveBeenCalledTimes(2);
  await act(async () =>
    pending.resolve({
      models: [...list.models, { id: 'new-model', owner: 'openai', api: 'responses' }],
      errors: [],
    }),
  );
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(3);
  expect(container.querySelector('[role="status"]')?.textContent).not.toContain('Refreshing');
});

it('keeps cached choices after a failed refresh and retries on the next opening', async () => {
  vi.useFakeTimers();
  await open();
  await close();
  vi.advanceTimersByTime(5 * 60_000);
  const pending = deferred<ModelList>();
  vi.mocked(backend).mockReturnValue(pending.promise);
  await open();
  await act(async () => pending.reject(new Error('Provider unavailable')));
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(2);
  expect(container.querySelector('[role="alert"]')?.textContent).toContain('Provider unavailable');
  expect(container.querySelector('[role="status"]')?.textContent).not.toContain('Refreshing');
  vi.mocked(backend).mockResolvedValue(list);
  await close();
  await open();
  expect(backend).toHaveBeenCalledTimes(3);
  expect(container.querySelector('[role="alert"]')).toBeNull();
});

it('retains cached choices when every provider fails and backs off for thirty seconds', async () => {
  vi.useFakeTimers();
  await open();
  await close();
  vi.advanceTimersByTime(5 * 60_000);
  vi.mocked(backend).mockResolvedValue({
    models: [],
    errors: [{ endpoint: 'gateway', error: 'Provider unavailable' }],
  });
  await open();
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(2);
  expect(container.querySelector('.palette-errors')?.textContent).toContain('Provider unavailable');
  await close();
  await open();
  expect(backend).toHaveBeenCalledTimes(2);
  await close();
  vi.advanceTimersByTime(30_000);
  vi.mocked(backend).mockResolvedValue(list);
  await open();
  expect(backend).toHaveBeenCalledTimes(3);
  expect(container.querySelector('.palette-errors')).toBeNull();
});

it('shares a partial list without querying failed providers on every opening', async () => {
  vi.mocked(backend).mockResolvedValue({
    ...list,
    errors: [{ endpoint: 'gemini', error: 'Provider unavailable' }],
  });
  await open();
  await close();
  await open();
  expect(backend).toHaveBeenCalledTimes(1);
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(2);
});

it('invalidates provider changes, ignores unrelated settings, and isolates late responses', async () => {
  const pending = deferred<ModelList>();
  vi.mocked(backend).mockReturnValueOnce(pending.promise);
  await open();
  config = {
    ...config,
    providers: [{ ...config.providers[0], credential: 'env:CHANGED_KEY' }],
  };
  vi.mocked(backend).mockResolvedValue({ models: [list.models[0]], errors: [] });
  await open();
  expect(backend).toHaveBeenCalledTimes(2);
  await act(async () => pending.resolve(list));
  expect(container.querySelectorAll('[role="option"]')).toHaveLength(1);
  config = { ...config, defaultEffort: 'low' };
  await open();
  expect(backend).toHaveBeenCalledTimes(2);
});

it('shows a loaded list where it is only read, rendering nothing while a load starts or fails', async () => {
  const renders: (number | undefined)[] = [];
  function Reader() {
    const models = useLoadedModels(config);
    renders.push(models?.models.length);
    return null;
  }
  const failing = deferred<ModelList>();
  vi.mocked(backend).mockReturnValueOnce(failing.promise).mockResolvedValueOnce(list);
  await act(async () => root.render(<Reader />));
  // Reading never asks the host.
  expect(backend).not.toHaveBeenCalled();
  const other = createRoot(document.createElement('div'));
  await act(async () => other.render(<CatalogConsumer />));
  expect(backend).toHaveBeenCalledTimes(1);
  await act(async () => failing.reject(new Error('down')));
  expect(renders).toEqual([undefined]);
  await act(async () => other.render(<CatalogConsumer key="again" />));
  await act(async () => undefined);
  expect(renders).toEqual([undefined, 2]);
  await act(async () => other.unmount());
});
