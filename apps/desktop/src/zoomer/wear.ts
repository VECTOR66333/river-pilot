import { wearZoomerVersion } from './version';

/**
 * Zoomer Mode's lazy runtime loader: zero Zoomer JS or CSS (`zoomer.css`,
 * `./backdrop`, `./dopamine`, `./dock`, `./sound`) is fetched until a window
 * wears `zoomer mode 🚀`.
 *
 * Switching away increments the activation token and runs the cached disposer
 * synchronously before clearing version attributes so no timers, listeners,
 * browser tabs, or WebAudio contexts can outlive the theme.
 */
let worn = false;
let activationToken = 0;
let cachedDispose: (() => void) | undefined;

export function wearZoomer(on: boolean) {
  if (on === worn) return;
  worn = on;
  const token = ++activationToken;

  if (!on) {
    cachedDispose?.();
    wearZoomerVersion(false);
    return;
  }

  wearZoomerVersion(true);
  void Promise.all([
    import('../zoomer.css'),
    import('./backdrop'),
    import('./dopamine'),
    import('./dock'),
    import('./sound'),
  ])
    .then(
      ([
        ,
        { startZoomerBackdrop, stopZoomerBackdrop },
        { startDopamine, stopDopamine },
        { startZoomerDock, stopZoomerDock },
        { zoomerSound },
      ]) => {
        cachedDispose = () => {
          zoomerSound.setActive(false);
          stopZoomerDock();
          stopDopamine();
          stopZoomerBackdrop();
          zoomerSound.stop();
        };
        if (
          token !== activationToken ||
          !worn ||
          document.documentElement.dataset.palette !== 'zoomer'
        ) {
          cachedDispose();
          return;
        }
        zoomerSound.setActive(true);
        startZoomerBackdrop();
        startDopamine();
        startZoomerDock();
      },
    )
    .catch(() => undefined);
}
