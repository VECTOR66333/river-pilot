// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { listen } from '@tauri-apps/api/event';
import { act as action, backend } from '../src/api';
import { phonesConnections, phonesStatus } from '../src/lab/fixtures/phones';
import { openWebUrl } from '../src/openLink';
import { PhonesButton } from '../src/PhonesButton';
import type { ConnectionsConfig, PhoneStatus, ProviderPreset } from '../src/types';

vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn() }));
vi.mock('../src/api', () => ({ act: vi.fn(), backend: vi.fn() }));
vi.mock('../src/openLink', () => ({ openWebUrl: vi.fn(async () => {}) }));
vi.mock('../src/clipboard', () => ({ copyText: vi.fn(async () => {}) }));

const off: ConnectionsConfig = { ...phonesConnections, phones: false };
const offStatus: PhoneStatus = {
  ...phonesStatus,
  connections: null,
  endpoint: { state: 'off' },
  phones: [],
};
let container: HTMLDivElement;
let root: Root;
let status: PhoneStatus;
let emitPhones: ((status: PhoneStatus) => void) | undefined;
const fail = vi.fn();
const openSettings = vi.fn();
let iosApp: ProviderPreset | undefined;

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  status = phonesStatus;
  iosApp = { id: 'acme', iosAppUrl: 'https://example.com/ios' } as ProviderPreset;
  vi.mocked(listen).mockImplementation(async (name, handler) => {
    if (name === 'river-pilot-phones')
      emitPhones = (payload) => handler({ event: name, id: 0, payload } as never);
    return () => {};
  });
  vi.mocked(backend).mockImplementation(async (command) => {
    if (command === 'phones') return status as never;
    if (command === 'phone_pair')
      return { offer: 'o1', link: 'river-pilot://pair?v=2', svg: '<svg/>', text: '' } as never;
    if (command === 'phone_pair_state')
      return { state: 'open', expiresAt: 0, remaining: 600 } as never;
    return undefined as never;
  });
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  // Closing the last sheet asks the daemon about phones: let that finish here.
  await act(async () => root.unmount());
  await act(async () => new Promise((done) => setTimeout(done)));
  container.remove();
  vi.unstubAllGlobals();
  vi.clearAllMocks();
});

const show = (connections: ConnectionsConfig | null, moving?: string, movingOn?: boolean) =>
  act(async () =>
    root.render(
      <PhonesButton
        connections={connections}
        moving={moving}
        movingOn={movingOn}
        iosApp={iosApp}
        openSettings={openSettings}
        fail={fail}
      />,
    ),
  );
const button = () => container.querySelector<HTMLButtonElement>('.phones-button')!;
const popover = () => document.querySelector<HTMLElement>('.phones-popover');
const named = (name: string) =>
  [...document.querySelectorAll('button')].find((each) => each.textContent === name)!;
const click = (element: HTMLElement) => act(async () => element.click());

it('says how many phones are connected, and keeps up as they come and go', async () => {
  await show(phonesConnections);
  expect(button().getAttribute('aria-label')).toBe('Phones: 1 connected');
  expect(container.querySelector('.phones-dot')).not.toBeNull();
  const phones = phonesStatus.phones.map((phone) => ({ ...phone, connected: false }));
  await act(async () => emitPhones!({ ...phonesStatus, phones }));
  expect(button().getAttribute('aria-label')).toBe('Phones: none connected');
  expect(container.querySelector('.phones-dot')).toBeNull();
});

it('opens on the paired phones already known, and closes on Escape and a press outside', async () => {
  await show(phonesConnections);
  const asked = vi.mocked(backend).mock.calls.length;
  await click(button());
  expect(popover()!.textContent).toContain('Sam’s iPhoneConnected now');
  expect(popover()!.textContent).toContain('Pixel 10');
  expect(vi.mocked(backend).mock.calls.length).toBe(asked);
  act(() => void window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' })));
  expect(popover()).toBeNull();
  expect(document.activeElement).toBe(button());
  await click(button());
  act(() => void document.body.dispatchEvent(new MouseEvent('mousedown', { bubbles: true })));
  expect(popover()).toBeNull();
});

it('says what phones are for while none is paired, with Pair a phone the one thing to do', async () => {
  status = offStatus;
  await show(off);
  expect(button().getAttribute('aria-label')).toBe('Connect your phone');
  await click(button());
  expect(popover()!.textContent).toContain('n0.computer’s public relays');
  expect(popover()!.querySelector('input')).toBeNull();
  expect(named('Pair a phone').disabled).toBe(false);
  await click(named('Pair a phone'));
  expect(action).toHaveBeenCalledWith({
    action: 'set_config',
    patch: { connections: { phones: true } },
  });
  expect(document.querySelector('.phone-pairing')!.textContent).toContain('Making a code…');
});

it('pairs from the popover: a click in the dialog keeps both, and Escape closes the dialog first', async () => {
  await show(phonesConnections);
  await click(button());
  await click(named('Pair a phone'));
  const dialog = document.querySelector<HTMLElement>('.phone-pairing')!;
  expect(dialog.querySelector('img[alt^="Pairing code"]')).not.toBeNull();
  act(
    () =>
      void dialog
        .querySelector('h2')!
        .dispatchEvent(new MouseEvent('mousedown', { bubbles: true })),
  );
  expect(document.querySelector('.phone-pairing')).not.toBeNull();
  const escape = () =>
    act(
      () =>
        void document.body.dispatchEvent(
          new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }),
        ),
    );
  escape();
  expect(document.querySelector('.phone-pairing')).toBeNull();
  expect(popover()).not.toBeNull();
  expect(backend).toHaveBeenCalledWith('phone_pair_cancel', { offer: 'o1' });
  escape();
  expect(popover()).toBeNull();
});

it('keeps the switch for a daemon that cannot turn phones off by itself', async () => {
  status = { ...offStatus, rests: undefined };
  await show(off);
  await click(button());
  const allow = popover()!.querySelector<HTMLInputElement>('label.check input')!;
  expect(allow.checked).toBe(false);
  expect(named('Pair a phone').disabled).toBe(true);
  await click(allow);
  expect(vi.mocked(action).mock.calls).toEqual([
    [{ action: 'set_config', patch: { connections: { phones: true } } }],
  ]);
});

it('leads to Settings → Phones, the only way on while older phones still move', async () => {
  await show(null, 'mac.example', true);
  await click(button());
  expect(popover()!.textContent).toContain('Moving phones to the new connection');
  expect(popover()!.querySelector('input')).toBeNull();
  expect(named('Pair a phone')).toBeUndefined();
  await click(document.querySelector<HTMLButtonElement>('[aria-label="Phone settings"]')!);
  expect(openSettings).toHaveBeenCalledWith({ page: 'phones' });
  expect(popover()).toBeNull();
});

it('stands in the title bar whatever the daemon answers', async () => {
  for (const answer of [null, {}, [], { phones: [] }]) {
    status = answer as never;
    await show(phonesConnections);
    expect(button().getAttribute('aria-label')).toBe('Connect your phone');
    await act(async () => emitPhones!(answer as never));
    await click(button());
    expect(popover()!.textContent).toContain('Checking…');
    await click(button());
  }
});

it('offers the iPhone app until an iPhone is paired, and only where a preset says where it is', async () => {
  status = offStatus;
  await show(off);
  await click(button());
  await click(named('Get the app'));
  expect(openWebUrl).toHaveBeenCalledWith('https://example.com/ios');
  const [iphone, pixel] = phonesStatus.phones;
  await act(async () => emitPhones!({ ...phonesStatus, phones: [pixel] }));
  expect(named('Get the app')).toBeDefined();
  await act(async () => emitPhones!({ ...phonesStatus, phones: [iphone, pixel] }));
  expect(named('Get the app')).toBeUndefined();

  await act(async () => emitPhones!(offStatus));
  iosApp = undefined;
  await show(off);
  expect(named('Get the app')).toBeUndefined();
});
