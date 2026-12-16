import { act, backend } from './api';
import { reportUnscoped } from './report';

/**
 * Phones have no switch of their own, except on a daemon that cannot rest
 * them (`PhoneStatus.rests`): pairing one lets phones connect, and
 * once none is paired nothing runs for them. Turning them off is the
 * daemon's, which alone knows every window's codes and every way a phone
 * goes. Each step here waits for the one before, so this window never asks
 * for phones ahead of the code it closed.
 */
let last: Promise<unknown> = Promise.resolve();

function next<T>(step: () => Promise<T>): Promise<T> {
  const done = last.then(step, step);
  last = done.catch(() => {});
  return done;
}

/** Lets phones connect, or not: the switch, on a daemon that keeps one. */
export function switchPhones(phones: boolean): Promise<unknown> {
  return next(() => act({ action: 'set_config', patch: { connections: { phones } } }));
}

/** Lets phones connect. */
export function allowPhones(): Promise<unknown> {
  return switchPhones(true);
}

/**
 * Says this window needs phones no more: the daemon turns them off unless
 * one is paired or a code is open. `after` is what it waits for first, such
 * as the code it closes.
 */
export function restPhones(after?: Promise<unknown>): void {
  void next(async () => {
    await after;
    await backend('phone_rest', {});
  }).catch(reportUnscoped);
}
