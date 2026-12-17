import { hostOf, hostOffline, useHostDirectory } from './hosts';
import type { Thread } from './types';

/** A stable hue per host name, so a host keeps its colour across launches. */
export function hostHue(name: string): number {
  let hash = 0;
  for (const char of name) hash = (hash * 31 + char.charCodeAt(0)) % 360;
  return (hash + 25) % 360;
}

/** The laptop (this machine) or server (another host) glyph paths in a 16×16 viewBox. */
export function HostIconPaths({ local, offline }: { local: boolean; offline: boolean }) {
  return (
    <>
      {local ? (
        <>
          <rect
            x="2.5"
            y="3.5"
            width="11"
            height="7"
            rx="1"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.3"
          />
          <path d="M1 12.5h14" stroke="currentColor" strokeWidth="1.3" strokeLinecap="round" />
        </>
      ) : (
        <>
          <rect
            x="2.5"
            y="2.5"
            width="11"
            height="4.5"
            rx="1"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.3"
          />
          <rect
            x="2.5"
            y="9"
            width="11"
            height="4.5"
            rx="1"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.3"
          />
          <circle cx="5" cy="4.75" r="0.9" fill="currentColor" />
          <circle cx="5" cy="11.25" r="0.9" fill="currentColor" />
        </>
      )}
      {offline && (
        <path d="M2 14 14 2" stroke="currentColor" strokeWidth="1.3" strokeLinecap="round" />
      )}
    </>
  );
}

/**
 * Where a thread runs, at a glance: a laptop for this machine, a server
 * for another host, in that host's colour. The default host's glyph fades
 * into the row while in sync, pulses while syncing, and turns red with a
 * strike-through when offline.
 */
export function HostGlyph({ thread, size = 12 }: { thread: Pick<Thread, 'host'>; size?: number }) {
  const config = useHostDirectory((hosts) => hosts.config);
  const self = useHostDirectory((hosts) => hosts.self);
  const link = useHostDirectory((hosts) => hostOf(thread, hosts));
  if (config.hosts.length === 0) return null;
  const local = link === null && (!thread.host || thread.host === self.id);
  const name = link?.name ?? (local ? self.name : (thread.host ?? '').slice(0, 8));
  const offline =
    link === null ? !local && !!self.id : hostOffline(link) && link.state !== 'connecting';
  const syncing =
    !local && !offline && link !== null && (link.state === 'connecting' || !link.synced);
  const isDefault = (config.defaultHost || '') === (local ? '' : name);
  const title = offline ? `${name} offline` : syncing ? `${name} syncing` : `runs on ${name}`;
  return (
    <svg
      className={`host-glyph${isDefault ? ' default' : ''}${syncing ? ' syncing' : ''}${offline ? ' offline' : ''}`}
      style={local ? undefined : { color: `hsl(${hostHue(name)} 55% 45%)` }}
      viewBox="0 0 16 16"
      width={size}
      height={size}
      role="img"
      aria-label={title}
      data-host={name}
    >
      <HostIconPaths local={local} offline={offline} />
    </svg>
  );
}
