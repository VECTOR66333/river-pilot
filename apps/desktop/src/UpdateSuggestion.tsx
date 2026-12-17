import { getVersion } from '@tauri-apps/api/app';
import { listen } from '@tauri-apps/api/event';
import { useEffect, useState } from 'react';
import parse from 'semver/functions/parse';

// Signed builds encode their date and revision in build metadata. Compare
// only their dates, never revisions, and never mix that scale with SemVer.
function buildDay(version: string) {
  const day = /^0\.0\.0\+(\d{6})-[\da-f]{8}(?:\.main)?$/.exec(version)?.[1];
  if (!day) return;
  const iso = `20${day.slice(0, 2)}-${day.slice(2, 4)}-${day.slice(4)}`;
  const date = new Date(iso);
  return Number.isFinite(date.getTime()) && date.toISOString().startsWith(iso) ? day : undefined;
}

export function olderClient(current: string, minimum: string): boolean {
  if (typeof current !== 'string' || typeof minimum !== 'string') return false;
  const installed = parse(current);
  const required = parse(minimum);
  if (!installed || !required || !/^\d/.test(minimum)) return false;
  if (installed.major === 0 && installed.minor === 0 && installed.patch === 0) {
    const here = buildDay(current);
    const there = buildDay(minimum);
    return !!here && !!there && here < there;
  }
  return installed.compare(required) < 0;
}

/** Optional, per-window advice. Never run the updater without a click. */
export function UpdateSuggestion({ checkUpdate }: { checkUpdate?(): void }) {
  const [state, setState] = useState<'waiting' | 'shown' | 'dismissed'>('waiting');
  useEffect(() => {
    if (state !== 'waiting') return;
    let active = true;
    let version: Promise<string> | undefined;
    const stop = listen<string>('river-pilot-min-client-version', async ({ payload }) => {
      try {
        version ??= getVersion();
        if (olderClient(await version, payload) && active) setState('shown');
      } catch {
        // A desktop that can't report its version can keep working as usual.
        version = undefined;
      }
    });
    void stop.catch(() => {});
    return () => {
      active = false;
      void stop.then((unlisten) => unlisten()).catch(() => {});
    };
  }, [state]);
  if (state !== 'shown') return null;
  return (
    <aside className="notice-cards" aria-label="Update recommended">
      <div className="notice-card notice-actions">
        <span role="status">Your provider recommends updating River Pilot.</span>
        {checkUpdate && (
          <button type="button" onClick={checkUpdate}>
            Check for updates
          </button>
        )}
        <button type="button" onClick={() => setState('dismissed')}>
          Dismiss
        </button>
      </div>
    </aside>
  );
}
