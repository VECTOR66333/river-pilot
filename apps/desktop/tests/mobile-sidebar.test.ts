import { expect, it } from 'vitest';
import replicas from '../../ios/Fixtures/sidebar_order.json';
import fixture from '../../ios/Fixtures/sidebar_parity.json';
import { emptyRows, snapshotOf } from '../src/rows';
import { arrange, joinLoose } from '../src/sidebarFocus';
import { threadSegments, threadTree, type ThreadBranch } from '../src/threadTree';
import type { Thread, Warp } from '../src/types';

function ids(branch: ThreadBranch): string[] {
  return [branch.thread.id, ...branch.children.flatMap(ids)];
}

it('draws replicated roots before arrange renumbers the display host', () => {
  const threads = new Map(replicas.sidebarThreads.map((t) => [t.id, t as Thread]));
  const roots = threadTree(snapshotOf({ ...emptyRows, threads }).threads);
  const warps = [{ id: replicas.sidebarThreads[0].warp, name: 'Together', color: 0 } as Warp];
  const active = threadSegments(roots, warps, 'active');
  expect(active.flatMap((s) => s.branches.flatMap(ids))).toEqual(replicas.expectedOrder);
});

it('draws the shared Android and iOS fixture in desktop sidebar order', () => {
  const threads = new Map((fixture.threads as Thread[]).map((t) => [t.id, t]));
  const roots = threadTree(snapshotOf({ ...emptyRows, threads }).threads);
  const segments = (placement: Thread['placement']) =>
    threadSegments(roots, fixture.warps as Warp[], placement);
  const active = joinLoose(segments('active'));
  expect(active.map((s) => s.branches.flatMap(ids))).toEqual(fixture.active);
  expect(segments('backlog').map((s) => s.branches.flatMap(ids))).toEqual(fixture.backlog);
  expect(segments('retired').map((s) => s.branches.flatMap(ids))).toEqual(fixture.retiredOrder);
  const context = { alerts: {}, unread: (thread: Thread) => thread.unread };
  const group = active[2].branches;
  expect(arrange(group, context, 'all', false, null).shown.flatMap(ids)).toEqual(fixture.folded);
  expect(arrange(group, context, 'needs', false, null).shown.flatMap(ids)).toEqual(fixture.needs);
});
