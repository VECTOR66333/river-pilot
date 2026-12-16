import type { FrontendExtension } from './extensions';

/** Open-source builds register no frontend extensions. */
export const registeredExtensions: readonly FrontendExtension[] = [];

// Keep the desktop UI separate from the metadata used by workers.
export const registeredPalettes = [] as const;
