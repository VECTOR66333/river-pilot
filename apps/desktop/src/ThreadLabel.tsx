import type { ReactNode } from 'react';
import {
  activeThreadBadges,
  activeThreadFlags,
  pendingThreadFlagTooltip,
  type ExtensionThreadBadge,
  type ExtensionThreadFlag,
  type ThreadBadgeInput,
} from './extensions';
import type { Thread, Warp } from './types';
import { warpAccent } from './warpStyle';

export const DELEGATE_TOOLTIP = 'Acts for you · carries your authorization';

/**
 * The mark of the thread that acts for the user, the Chief of Staff, as the iOS app
 * draws it: one outline of a person with a star where the right shoulder would be,
 * on a 24-unit grid. Sortie draws its own (`sortie.css`).
 */
export function DelegateMark({
  size = 12,
  label,
  tooltip,
  focusable,
  className,
}: {
  size?: number;
  label?: string;
  tooltip?: string;
  focusable?: boolean;
  className?: string;
}) {
  return (
    <svg
      className={className}
      viewBox="0 0 24 24"
      width={size}
      height={size}
      fill="none"
      stroke="currentColor"
      strokeWidth={2}
      strokeLinecap="round"
      strokeLinejoin="round"
      {...(label ? { role: 'img', 'aria-label': label } : { 'aria-hidden': true })}
      data-tooltip={tooltip}
      data-tauri-drag-region={tooltip ? 'false' : undefined}
      tabIndex={focusable ? 0 : undefined}
    >
      <circle cx="12" cy="7" r="4" />
      <path d="M6 21v-2q0-4 4-4h.5" />
      <path d="M17.8 14.3 18.92 16.76 21.6 17.06 19.61 18.89 20.15 21.54 17.8 20.2 15.45 21.54 15.99 18.89 14 17.06 16.68 16.76Z" />
    </svg>
  );
}

export function ThreadFlagMark({
  flag,
  size = 12,
  focusable,
  className,
  pending,
}: {
  flag: ExtensionThreadFlag;
  size?: number;
  focusable?: boolean;
  className?: string;
  pending?: boolean;
}) {
  const classes = [className, pending ? 'flag-pending' : undefined].filter(Boolean).join(' ');
  return (
    <svg
      className={classes || undefined}
      viewBox={flag.icon.viewBox}
      width={size}
      height={size}
      fill="currentColor"
      fillRule="evenodd"
      role="img"
      aria-label={pending ? `${flag.label} (applying)` : flag.label}
      data-pending={pending ? 'true' : undefined}
      data-tooltip={pending ? pendingThreadFlagTooltip(flag) : flag.tooltip}
      data-tauri-drag-region="false"
      tabIndex={focusable ? 0 : undefined}
    >
      {flag.icon.paths.map((d, index) => (
        <path key={index} d={d} />
      ))}
    </svg>
  );
}

export function ThreadFlagMarks({
  flags,
  pendingFlags,
  size = 12,
  focusable,
  className,
}: {
  flags?: readonly string[];
  pendingFlags?: ReadonlySet<string>;
  size?: number;
  focusable?: boolean;
  className?: string;
}) {
  const active = activeThreadFlags(flags);
  if (!active.length) return null;
  return (
    <>
      {active.map((flag) => (
        <ThreadFlagMark
          key={flag.id}
          flag={flag}
          size={size}
          focusable={focusable}
          className={className}
          pending={pendingFlags?.has(flag.id)}
        />
      ))}
    </>
  );
}

export function ThreadBadgeMark({
  badge,
  size = 12,
  focusable,
  className,
}: {
  badge: ExtensionThreadBadge;
  size?: number;
  focusable?: boolean;
  className?: string;
}) {
  return (
    <svg
      className={className}
      viewBox={badge.icon.viewBox}
      width={size}
      height={size}
      fill="currentColor"
      fillRule="evenodd"
      role="img"
      aria-label={badge.label}
      data-tooltip={badge.tooltip}
      data-tauri-drag-region="false"
      tabIndex={focusable ? 0 : undefined}
    >
      {badge.icon.paths.map((d, index) => (
        <path key={index} d={d} />
      ))}
    </svg>
  );
}

export function ThreadBadgeMarks({
  thread,
  size = 12,
  focusable,
  className,
}: {
  thread: ThreadBadgeInput | null | undefined;
  size?: number;
  focusable?: boolean;
  className?: string;
}) {
  const badges = activeThreadBadges(thread);
  if (!badges.length) return null;
  return (
    <>
      {badges.map((badge) => (
        <ThreadBadgeMark
          key={badge.id}
          badge={badge}
          size={size}
          focusable={focusable}
          className={className}
        />
      ))}
    </>
  );
}

export function ThreadLabel({
  thread,
  warp,
  pendingFlags,
  children,
}: {
  thread: Thread;
  warp?: Warp;
  pendingFlags?: ReadonlySet<string>;
  children?: ReactNode;
}) {
  return (
    <span className="thread-label">
      {children ?? <strong className={thread.untitled ? 'untitled' : ''}>{thread.title}</strong>}
      {thread.delegate && (
        <DelegateMark className="thread-delegate" label="Acts for you" tooltip={DELEGATE_TOOLTIP} />
      )}
      <ThreadFlagMarks
        flags={thread.flags}
        pendingFlags={pendingFlags}
        size={12}
        className="thread-flag-mark"
      />
      <ThreadBadgeMarks thread={thread} size={12} className="thread-flag-mark" />
      {warp && (
        <span className="thread-warp-name" style={{ color: warpAccent(warp) }}>
          {warp.name}
        </span>
      )}
    </span>
  );
}

/** The warp's name ahead of a thread's title where the title stands alone, so
    threads that share a name in different warps can be told apart. */
export function TitleWarp({ warp }: { warp?: Warp }) {
  if (!warp) return null;
  return (
    <>
      <span className="title-warp" style={{ color: warpAccent(warp) }}>
        {warp.name}
      </span>
      <span className="title-warp-separator" aria-hidden="true">
        :
      </span>
    </>
  );
}
