import { beforeEach, expect, it } from 'vitest';
import { currentComposeHosts } from '../src/composerDrafts';
import {
  hostEpoch,
  hostsSnapshot,
  runsOn,
  setHostsForTest,
  subscribeHostDirectory,
  subscribeHosts,
  type HostLink,
} from '../src/hosts';

beforeEach(() => {
  setHostsForTest({
    self: { id: 'mac', name: 'devbox' },
    hosts: [{ id: 'vm', name: 'devbox', state: 'connected' }],
    config: { defaultHost: 'devbox', hosts: [{ name: 'devbox', workspace: '', command: [] }] },
  });
});

it('keeps outbox membership stable until the set of visible hosts changes', () => {
  const before = currentComposeHosts();
  const state = hostsSnapshot();
  setHostsForTest({ ...state, hosts: [{ ...state.hosts[0], rttMs: 17 }] });
  expect(currentComposeHosts()).toBe(before);
  setHostsForTest({ ...state, hosts: [] });
  expect(currentComposeHosts()).toEqual(new Set(['mac']));
  setHostsForTest(state);
  expect(currentComposeHosts()).toEqual(new Set(['mac', 'vm']));
});

it('delivers every sample to diagnostics but only structural changes to the host directory', () => {
  const samples: (number | undefined)[] = [];
  const epochs: number[] = [];
  const start = hostEpoch('vm');
  const stopSamples = subscribeHosts(() => samples.push(hostsSnapshot().hosts[0].rttMs));
  const stopDirectory = subscribeHostDirectory(() => epochs.push(hostEpoch('vm')));
  const update = (change: Partial<HostLink>) => {
    const current = hostsSnapshot();
    setHostsForTest({ ...current, hosts: [{ ...current.hosts[0], ...change }] });
  };
  try {
    update({ rttMs: 20, samples: [20] });
    update({ samples: [20, 20] });
    expect(samples).toEqual([20, 20]);
    expect(epochs).toEqual([]);
    update({ daemon: { capabilities: ['peer_artifact_shares'] } });
    update({ rttMs: 30, daemon: { capabilities: ['peer_artifact_shares'] } });
    update({ data: 'down' });
    update({ data: 'up' });
    expect(epochs).toEqual([start, start, start + 1]);
  } finally {
    stopSamples();
    stopDirectory();
  }
});

it('tells a local thread from a peer thread when the machine and the peer share a name', () => {
  const local = { host: 'mac' };
  const legacyLocal = { host: undefined };
  const remote = { host: 'vm' };
  expect([local, legacyLocal, remote].map((thread) => runsOn(thread, 'devbox'))).toEqual([
    false,
    false,
    true,
  ]);
  expect([local, legacyLocal, remote].map((thread) => runsOn(thread, ''))).toEqual([
    true,
    true,
    false,
  ]);
});
