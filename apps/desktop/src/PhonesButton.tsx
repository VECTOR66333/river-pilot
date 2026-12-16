import { memo, useCallback, useEffect, useMemo, useRef, useState, type RefObject } from 'react';
import { createPortal } from 'react-dom';
import { useDismiss } from './hooks';
import { PhoneAppCard } from './PhoneAppCard';
import { PairPhone } from './PhonePairing';
import { AllowPhones, keepsSwitch, leftOff, MOVING, movingOff, TurnBackOn } from './PhoneSettings';
import { applied, describe, deviceType, lastActive } from './phoneText';
import type { SettingTarget } from './settingsIndex';
import {
  DEFAULT_CONNECTIONS,
  type ConnectionsConfig,
  type PhoneStatus,
  type ProviderPreset,
} from './types';
import { usePhoneStatus } from './usePhoneStatus';
import './phones-button.css';

/** The popover's width, and the least room left between it and the window's edge. */
const WIDTH = 300;
const EDGE = 8;

/**
 * The title bar's phone button: a dot while a phone is connected, and a
 * popover to pair one and see the paired ones. Everything
 * else about phones stays in Settings → Phones.
 *
 * It keeps the phones' status itself, so the popover opens with what is
 * already known and a phone coming or going draws nothing else again.
 */
export const PhonesButton = memo(function PhonesButton({
  connections,
  moving,
  movingOn = false,
  iosApp,
  openSettings,
  fail,
}: {
  /** `connections.toml` as saved; `null` before it is first written. */
  connections: ConnectionsConfig | null;
  /** While the daemon has still to move older phones over, the address that waits on. */
  moving?: string;
  /** Whether phones are allowed meanwhile, as `phones.toml` says. */
  movingOn?: boolean;
  /** The preset that says where to get the iPhone app, when one does. */
  iosApp?: ProviderPreset;
  openSettings(target: SettingTarget): void;
  fail(error: unknown): void;
}) {
  // The title bar is part of every window: an answer with nothing about phones in it
  // counts as none yet, and never takes the window down.
  const answer = usePhoneStatus<Partial<PhoneStatus> | null>(fail);
  const status = answer?.phones && answer.endpoint ? (answer as PhoneStatus) : undefined;
  const button = useRef<HTMLButtonElement>(null);
  // Where the popover hangs while it is open, measured as it opens.
  const [place, setPlace] = useState<{ top: number; right: number }>();
  const close = useCallback(() => {
    setPlace(undefined);
    button.current?.focus({ preventScroll: true });
  }, []);
  const toggle = () => {
    if (place) {
      close();
      return;
    }
    const box = button.current!.getBoundingClientRect();
    setPlace({
      top: box.bottom + 6,
      right: Math.max(
        EDGE,
        Math.min(window.innerWidth - box.right, window.innerWidth - WIDTH - EDGE),
      ),
    });
  };
  const connected = status?.phones.filter((phone) => phone.connected).length ?? 0;
  const label = connected
    ? `Phones: ${connected} connected`
    : status?.phones.length
      ? 'Phones: none connected'
      : 'Connect your phone';
  return (
    <>
      <button
        ref={button}
        type="button"
        className="pane-toggle phones-button"
        aria-label={label}
        title={label}
        aria-haspopup="dialog"
        aria-expanded={!!place}
        onClick={toggle}
      >
        <svg viewBox="0 0 16 16" width="15" height="15" aria-hidden="true">
          <rect
            x="4.25"
            y="1.75"
            width="7.5"
            height="12.5"
            rx="1.75"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.2"
          />
          <path d="M7 12h2" stroke="currentColor" strokeWidth="1.2" strokeLinecap="round" />
        </svg>
        {connected > 0 && <span className="phones-dot" aria-hidden="true" />}
      </button>
      {place &&
        createPortal(
          <PhonesPopover
            anchor={button}
            place={place}
            shown={{ ...DEFAULT_CONNECTIONS, ...connections }}
            moving={moving === undefined ? undefined : movingOn ? MOVING : movingOff(moving)}
            status={status}
            iosApp={iosApp}
            openSettings={() => {
              setPlace(undefined);
              openSettings({ page: 'phones' });
            }}
            close={close}
            fail={fail}
          />,
          document.body,
        )}
    </>
  );
});

function PhonesPopover({
  anchor,
  place,
  shown,
  moving,
  status,
  iosApp,
  openSettings,
  close,
  fail,
}: {
  anchor: RefObject<HTMLButtonElement | null>;
  place: { top: number; right: number };
  shown: ConnectionsConfig;
  /** What to say in the controls' place while older phones still move. */
  moving?: string;
  status: PhoneStatus | undefined;
  iosApp?: ProviderPreset;
  openSettings(): void;
  close(): void;
  fail(error: unknown): void;
}) {
  const panel = useRef<HTMLDivElement>(null);
  // The pairing dialog is drawn inside the panel, so a click in it is a click inside.
  const inside = useMemo(() => [anchor, panel], [anchor]);
  useDismiss(true, inside, close);
  useEffect(() => panel.current?.focus({ preventScroll: true }), []);

  const saved = applied(shown, status?.connections);
  const ready = shown.phones && saved && status?.endpoint.state === 'ready';
  const phones = status?.phones;
  const manual = keepsSwitch(status);
  return (
    <div
      ref={panel}
      className="phones-popover"
      role="dialog"
      aria-labelledby="phones-popover-title"
      tabIndex={-1}
      style={{ top: place.top, right: place.right, width: WIDTH }}
    >
      <header>
        <h3 id="phones-popover-title">Phones</h3>
        <button
          type="button"
          aria-label="Phone settings"
          title="Phone settings"
          onClick={openSettings}
        >
          <svg viewBox="0 0 16 16" width="15" height="15" aria-hidden="true">
            <path
              d="M6.67 3.18L6.90 1.59L9.10 1.59L9.33 3.18L10.46 3.65L11.75 2.69L13.31 4.25L12.35 5.54L12.82 6.67L14.41 6.90L14.41 9.10L12.82 9.33L12.35 10.46L13.31 11.75L11.75 13.31L10.46 12.35L9.33 12.82L9.10 14.41L6.90 14.41L6.67 12.82L5.54 12.35L4.25 13.31L2.69 11.75L3.65 10.46L3.18 9.33L1.59 9.10L1.59 6.90L3.18 6.67L3.65 5.54L2.69 4.25L4.25 2.69L5.54 3.65Z"
              fill="none"
              stroke="currentColor"
              strokeWidth="1.2"
              strokeLinejoin="round"
            />
            <circle cx="8" cy="8" r="2" fill="none" stroke="currentColor" strokeWidth="1.2" />
          </svg>
        </button>
      </header>
      {moving !== undefined && <p className="muted">{moving}</p>}
      {moving === undefined && !shown.phones && phones?.length === 0 && (
        <p className="muted">
          See your threads and answer your agents from your phone. Traffic is encrypted end to end
          {shown.relays === 'public' && ', through n0.computer’s public relays when needed'}.
        </p>
      )}
      {moving === undefined && shown.phones && !ready && (
        <p className="muted" role="status">
          {describe(shown, status, saved)}
        </p>
      )}
      {moving === undefined && !manual && leftOff(shown, status) && <TurnBackOn />}
      {moving === undefined && manual && <AllowPhones on={shown.phones} />}
      {!!phones?.length && (
        <ul aria-label="Paired phones">
          {phones.map((phone) => (
            <li key={phone.id} data-connected={phone.connected}>
              <span className="phones-popover-dot" aria-hidden="true" />
              <span className="phones-popover-phone">
                <strong title={phone.name}>
                  <bdi>{phone.name}</bdi>
                </strong>
                <span className="muted" title={deviceType(phone)}>
                  {!phone.connected && (phone.lastActiveAt ?? phone.lastSeenAt) && 'Last active '}
                  {lastActive(phone)}
                </span>
              </span>
            </li>
          ))}
        </ul>
      )}
      {moving === undefined && (
        <PairPhone
          ready={ready}
          off={!manual && !shown.phones}
          rests={!manual}
          fallback={panel}
          fail={fail}
        />
      )}
      {iosApp?.iosAppUrl && !phones?.some((phone) => phone.platform === 'ios') && (
        <PhoneAppCard preset={iosApp} url={iosApp.iosAppUrl} fail={fail} />
      )}
    </div>
  );
}
