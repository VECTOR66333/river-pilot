// @vitest-environment jsdom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PrivacySettings } from '../src/PrivacySettings';

let container: HTMLDivElement;
let root: Root;

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
});

const labels = () => [...container.querySelectorAll('label.check span')].map((s) => s.textContent);

it('has no first-launch card about updates: they are on unless Settings turns them off', async () => {
  expect(Object.keys(await import('../src/PrivacySettings'))).not.toContain('PrivacyPrompt');
});

it('shows PrivacySettings with Updates and data disclosures but no telemetry controls', async () => {
  const go = vi.fn();
  await act(async () =>
    root.render(
      <PrivacySettings
        updates={{ automatic: true }}
        selfUpdating={true}
        configPath="/home/ada/.config/river-pilot/config.toml"
        archiveDirectory=""
        check={(_path, current, label) => (
          <label className="check">
            <input type="checkbox" checked={current} readOnly />
            <span>{label}</span>
          </label>
        )}
        go={go}
      />,
    ),
  );
  expect(labels()).toEqual(['Check for updates automatically']);
  expect(container.textContent).not.toMatch(/Mixpanel|telemetry|usage analytics|Usage data/i);
  // What a check sends stays in the app, folded under "Learn more".
  const more = container.querySelector('details.settings-more')!;
  expect(more.querySelector('summary')!.textContent).toBe('Learn more');
  expect(more.textContent).toContain('GitHub sees your IP address and your app version');
  expect(more.hasAttribute('open')).toBe(false);
});
