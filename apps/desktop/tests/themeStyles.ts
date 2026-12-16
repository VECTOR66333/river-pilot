import { resolve } from 'node:path';

// Include downstream palettes in the same light/dark and swatch checks as the built-ins.
const src = resolve(import.meta.dirname, '../src');
export const baseStyle = resolve(src, 'style.css');
export const paletteStyles = [resolve(src, 'themes.css')];
if (process.env.RIVER_PILOT_TEST_PALETTE_CSS)
  paletteStyles.push(process.env.RIVER_PILOT_TEST_PALETTE_CSS);
export const themeStyles = [baseStyle, ...paletteStyles, resolve(src, 'sortie.css')];
if (process.env.RIVER_PILOT_TEST_THEME_CSS)
  themeStyles.push(process.env.RIVER_PILOT_TEST_THEME_CSS);
