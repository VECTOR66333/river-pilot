import { registeredExtensions } from '@river-pilot-extensions';
import type { ComponentType, ReactNode } from 'react';
import type { Thread } from './types';

/** One diagnostic key/value row an extension may display in Settings -> About. */
export interface ExtensionAboutRow {
  label: string;
  value: string;
}

/** One SVG icon defined by a frontend extension. */
export interface ExtensionIcon {
  readonly viewBox: string;
  readonly paths: readonly string[];
}

/** A theme available in this build. Preview and selection share the same lifecycle. */
export interface ThemePalette {
  readonly id: string;
  readonly name: string;
  readonly about: string;
  readonly glass: boolean;
  readonly wear?: (active: boolean) => void;
  /** Extra SVG content for the theme's miniature. */
  readonly swatch?: ReactNode;
  readonly StatusControl?: ComponentType;
}

/** One extension-owned boolean thread flag rendered as a badge and toggle. */
export interface ExtensionThreadFlag {
  readonly id: string;
  readonly label: string;
  readonly toggleOnLabel: string;
  readonly toggleOffLabel: string;
  readonly tooltip: string;
  readonly newThreadLabel: string;
  readonly requiredCapability?: string;
  readonly icon: ExtensionIcon;
}

/** One extension-provided read-only badge rendered on a thread. */
export interface ExtensionThreadBadge {
  readonly id: string;
  readonly label: string;
  readonly tooltip: string;
  readonly icon: ExtensionIcon;
}

export type ThreadBadgeInput = Pick<Thread, 'id' | 'title'> & Partial<Thread>;

/** Non-sensitive module metadata reported by the daemon. */
export interface ExtensionModuleInfo {
  id: string;
  label: string;
  version: string;
  badge?: string;
  capabilities?: string[];
}

/** Combined flavor + module metadata reported by the daemon. */
export interface ExtensionMetadata {
  flavor: {
    id: string;
    productName: string;
    badge?: string;
  };
  modules: ExtensionModuleInfo[];
}

/**
 * Frontend extension contract for pluggable downstream modules.
 *
 * Open-source River Pilot binds `@river-pilot-extensions` to `extensionsDefault.ts`
 * (an empty list). Downstream builds point `RIVER_PILOT_FRONTEND_EXTENSION` at
 * their extension entrypoint when building Vite bundles. An optional sibling
 * `palettes.tsx` exports `registeredPalettes` for the desktop window only.
 */
export interface FrontendExtension {
  readonly id: string;
  readonly label: string;
  readonly badge?: string;
  readonly urlScheme?: string;
  readonly aboutRows?: () => ExtensionAboutRow[];
  /** Preference keys to keep when clearing history, but not on full reset. */
  readonly keptStorage?: readonly string[];
  readonly threadFlags?: readonly ExtensionThreadFlag[];
  readonly threadBadges?: (thread: ThreadBadgeInput) => readonly ExtensionThreadBadge[];
}

export function getFrontendExtensions(): readonly FrontendExtension[] {
  return registeredExtensions;
}

export function getExtensionBadge(): string | undefined {
  for (const ext of registeredExtensions) {
    if (ext.badge) return ext.badge;
  }
  return undefined;
}

export function getUrlScheme(): string {
  for (const ext of registeredExtensions) {
    if (ext.urlScheme) return ext.urlScheme;
  }
  return 'river-pilot';
}

export function getExtensionThreadFlags(): readonly ExtensionThreadFlag[] {
  const flags: ExtensionThreadFlag[] = [];
  for (const ext of registeredExtensions) {
    if (ext.threadFlags) flags.push(...ext.threadFlags);
  }
  return flags;
}

export function activeThreadFlags(flags?: readonly string[]): readonly ExtensionThreadFlag[] {
  if (!flags?.length) return [];
  const active = new Set(flags);
  return getExtensionThreadFlags().filter((flag) => active.has(flag.id));
}

export function pendingThreadFlagTooltip(flag: ExtensionThreadFlag): string {
  return `Applying ${flag.label.toLowerCase()} · waiting for confirmation`;
}

export function activeThreadBadges(
  thread: ThreadBadgeInput | null | undefined,
): readonly ExtensionThreadBadge[] {
  if (!thread) return [];
  const badges: ExtensionThreadBadge[] = [];
  for (const ext of registeredExtensions) {
    if (ext.threadBadges) badges.push(...ext.threadBadges(thread));
  }
  return badges;
}

export function hasExtensionCapability(
  metadata: ExtensionMetadata | null | undefined,
  capability: string | undefined,
): boolean {
  if (!capability) return true;
  return Boolean(metadata?.modules.some((module) => module.capabilities?.includes(capability)));
}
