import { emit } from '@tauri-apps/api/event';
import { applyPalette, currentPalette } from '../colorTheme';
import { NAVIGATION_KEY, type NavigationState } from '../navigation';
import { runAction } from '../keys';
import { startFlight } from './flightSim';
import { installHost } from './host';
import { scenes, type Scene, type SceneName } from './scenes';

/**
 * The UI lab: the real window on a fake host, with no daemon and no model.
 * `lab.html` lists the scenes; `lab.html?scene=threads&theme=light&palette=mac`
 * opens one in a mode and a theme. `&width=900` lays it out as a window that
 * wide would, whatever the browser's width: 900 has the workspace pane as a
 * sheet, 480 the thread list too.
 */
const params = new URLSearchParams(location.search);
const name = params.get('scene');

async function open(scene: SceneName) {
  document.title = `River Pilot UI lab: ${scene}`;
  const theme = params.get('theme') === 'light' ? 'light' : 'dark';
  const { selected, settingsPage, runs, destination, simulates }: Scene = scenes[scene];
  // A scene starts from nothing the last one left behind, then from the two
  // things the window reads before its first render: theme and open thread.
  localStorage.clear();
  sessionStorage.clear();
  localStorage.setItem('river-pilot-theme', theme);
  // Leave the sidebar unobstructed unless the hint itself is under review.
  if (scene !== 'chief-hint') localStorage.setItem('river-pilot-chief-hint', 'seen');
  const palette = params.get('palette');
  if (palette) localStorage.setItem('river-pilot-palette', palette);
  // `&version=calm` opens a version of the Sortie theme, and the address follows the version
  // chosen from then on, so a reload keeps it.
  const version = params.get('version');
  if (version) localStorage.setItem('river-pilot-sortie-version', version);
  new MutationObserver(() => {
    const worn = document.documentElement.dataset.sortieVersion;
    if (!worn || worn === params.get('version')) return;
    params.set('version', worn);
    history.replaceState(null, '', `?${params}`);
  }).observe(document.documentElement, { attributeFilter: ['data-sortie-version'] });
  if (selected) localStorage.setItem('river-pilot-selected', selected);
  if (destination)
    sessionStorage.setItem(
      NAVIGATION_KEY,
      JSON.stringify({
        back: [],
        current: { location: { thread: selected ?? undefined, destination } },
        forward: [],
      } satisfies NavigationState),
    );
  const width = Number(params.get('width'));
  if (width > 0) {
    // The window reads its layout from its own width, so the lab answers for it.
    Object.defineProperty(window, 'innerWidth', { configurable: true, get: () => width });
    document.body.style.overflowX = 'auto';
    root.style.cssText = `width: ${width}px; margin: 0 auto`;
  }
  document.documentElement.dataset.theme = theme;
  applyPalette(currentPalette());
  const report = installHost(scenes[scene]);
  // For the console and for scripts: what went unanswered, and a way to send
  // the window an event a host or the menu bar would (`river-pilot-open-settings`).
  const lab = { ...report, emit };
  Object.assign(window, { __riverPilotLab: lab });
  const [{ mount }, { loadCompose }] = await Promise.all([
    import('../mount'),
    import('../compose'),
  ]);
  await loadCompose();
  mount();
  // A scene that simulates changes by itself from here on; `__riverPilotLab.flight`
  // stops it, starts it again, and makes several things happen at once.
  if (simulates) startFlight(scenes[scene], lab);
  if (settingsPage) {
    const { SETTINGS_PAGES } = await import('../Settings');
    // The window starts listening some frames after it mounts, and an event
    // sent before then is lost: send it until a dialog shows.
    const send = () => {
      const pages = document.querySelectorAll<HTMLButtonElement>('.settings-nav button');
      if (pages.length) {
        pages[SETTINGS_PAGES.indexOf(settingsPage)]?.click();
        return;
      }
      void emit('river-pilot-open-settings');
      requestAnimationFrame(send);
    };
    send();
  }
  // The window takes the action once its shortcut listener is up.
  const press = (action: NonNullable<Scene['runs']>) => {
    if (!runAction(action)) requestAnimationFrame(() => press(action));
  };
  if (runs) press(runs);
}

const root = document.getElementById('root')!;
// A scene clears this origin's storage, which inside the River Pilot window is the
// app's own: its panes, drafts and theme. The lab is for a browser.
if ('__TAURI_INTERNALS__' in window)
  root.textContent =
    'The UI lab runs in a browser, not in the River Pilot window. Open this address in one.';
// `lab.html?sounds=1` is not a scene: a board to hear each of Sortie's sounds by itself.
else if (params.has('sounds'))
  void import('./soundBoard').then(({ mountSoundBoard }) => mountSoundBoard(root));
else if (name && Object.hasOwn(scenes, name)) void open(name as SceneName);
else {
  const report = installHost(scenes.threads);
  Object.assign(window, { __riverPilotLab: report });
  void import('./Catalog').then(({ mountCatalog }) => mountCatalog(root));
}
