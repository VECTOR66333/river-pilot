import { listen } from '@tauri-apps/api/event';
import { useEffect, useSyncExternalStore } from 'react';
import { backend } from './api';
import { isSafeHttpsUrl } from './providerWallets';
import type {
  BillingPlanView,
  BillingRedirectView,
  BillingSubscriptionView,
  ProviderBillingList,
  ProviderBillingSnapshot,
} from './types';

const POLL_MS = 5 * 60_000;
const VISIBILITY_STALE_MS = 60_000;
const str = (v: unknown) => (typeof v === 'string' && v.trim() ? v.trim() : null);
const int = (v: unknown) => (typeof v === 'number' && Number.isFinite(v) ? Math.floor(v) : null);

/** Formats a plan's recurring or free price for badges and upgrade rows. */
export function formatPlanPrice(plan: BillingPlanView): string {
  if (plan.priceKind === 'free') return 'Free';
  const cents = plan.unitAmountCents;
  if (typeof cents !== 'number' || !Number.isFinite(cents) || cents <= 0) {
    return plan.priceKind === 'usage_only' ? 'Pay as you go' : 'Paid';
  }
  const dollars =
    cents % 100 === 0
      ? `$${(cents / 100).toLocaleString('en-US')}`
      : `$${(cents / 100).toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
  return plan.billingInterval?.trim() ? `${dollars}/${plan.billingInterval.trim()}` : dollars;
}

/** Payment status belongs to the subscription, even when the effective plan is free. */
export function paymentWarning(billing: ProviderBillingSnapshot) {
  const sub = billing.subscription;
  if (!sub) return null;
  // A dispute pauses both the subscription and the wallet. Replacing the
  // card cannot restore access in that case.
  if (sub.status === 'paused' && billing.credits.overagePaused) {
    return {
      text: 'Billing is paused on this account. Contact support to restore access.',
      update: false,
    };
  }
  const deadline = sub.graceUntilMs;
  const grace =
    deadline && deadline > 0 && Number.isSafeInteger(deadline) && deadline <= 8.64e15
      ? new Date(deadline)
      : null;
  if (sub.status !== 'past_due' && sub.status !== 'paused' && !grace) return null;
  let text =
    sub.status === 'paused'
      ? 'Your subscription is paused. Your payment method may need attention.'
      : 'Your subscription payment needs attention.';
  if (grace) {
    const when = grace.toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' });
    text += ` Your grace period ${grace.getTime() > Date.now() ? 'ends' : 'ended'} ${when}.`;
  }
  if (!billing.canOpenPortal) text += ' Contact support for help with billing.';
  return { text, update: billing.canOpenPortal };
}

/** Formats a matching subscription's renewal, cancellation, or grant-end line. */
export function formatSubscriptionSubtitle(sub: BillingSubscriptionView): string {
  const endMs = int(sub.currentPeriodEndMs);
  const dateText =
    endMs && endMs > 0
      ? new Date(endMs).toLocaleDateString('en-US', {
          month: 'short',
          day: 'numeric',
          year: 'numeric',
        })
      : null;
  if (sub.rail === 'admin_grant' && dateText) return `Ends ${dateText}`;
  if (sub.cancelAtPeriodEnd && dateText) return `Cancels ${dateText}`;
  if (dateText) return `Renews ${dateText}`;
  return sub.status ? sub.status[0].toUpperCase() + sub.status.slice(1) : '';
}

/** Paid plans eligible for self-serve subscription checkout for `billing`. */
export function eligibleUpgradePlans(billing: ProviderBillingSnapshot): BillingPlanView[] {
  if (!billing.checkoutEnabled || !billing.canCheckoutSubscription) return [];
  if (billing.subscription && billing.subscription.rail !== 'admin_grant') return [];
  return (billing.availablePlans ?? []).filter(
    (p) => p.checkoutEnabled && p.priceKind !== 'free' && p.planId !== billing.plan?.planId,
  );
}

/**
 * Paid recurring plans eligible for an in-place Stripe subscription switch.
 * Returns empty unless an active/trialing, non-canceling Stripe subscription
 * exists, switching is enabled and not frozen, and at least one other eligible
 * recurring plan with a known price and interval covers every product on the
 * current subscription.
 */
export function eligibleSwitchPlans(billing: ProviderBillingSnapshot): BillingPlanView[] {
  if (!billing.checkoutEnabled || !billing.canChangeSubscription || billing.credits.overagePaused) {
    return [];
  }
  const sub = billing.subscription;
  if (!sub || sub.rail !== 'stripe' || sub.cancelAtPeriodEnd) return [];
  if (sub.status !== 'active' && sub.status !== 'trialing') return [];
  const currentProducts = sub.products ?? [];
  if (currentProducts.length === 0) return [];
  return (billing.availablePlans ?? []).filter(
    (p) =>
      p.checkoutEnabled &&
      p.priceKind === 'recurring' &&
      typeof p.unitAmountCents === 'number' &&
      p.unitAmountCents > 0 &&
      Boolean(p.billingInterval?.trim()) &&
      p.planId !== sub.planId &&
      currentProducts.every((prod) => (p.products ?? []).includes(prod)),
  );
}

/** Whether the billing portal button should be offered for `billing`. */
export function canManageBillingPortal(billing: ProviderBillingSnapshot): boolean {
  if (!billing.canOpenPortal) return false;
  const sub = billing.subscription;
  if (!billing.checkoutEnabled) return false;
  return (
    !sub || sub.rail === 'stripe' || billing.paygEligible || billing.credits.balanceMicroUsd > 0
  );
}

let current: ProviderBillingSnapshot[] | undefined;
const listeners = new Set<() => void>();
const byAccount = new Map<string, ProviderBillingSnapshot>();
const configuredAccounts = new Set<string>();
let configuredKnown = false;
const seenSignIn = new Map<string, number>();
let loading: Promise<void> | undefined;
let pendingAgain = false;
let generation = 0;
let lastRefreshedAt = 0;

const publish = () => {
  current = [...byAccount.values()];
  for (const listener of listeners) listener();
};
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => listeners.delete(listener);
};
const snapshot = () => current;

function sanitizePlan(raw: unknown): BillingPlanView | null {
  if (!raw || typeof raw !== 'object') return null;
  const c = raw as Partial<BillingPlanView>;
  const [planId, displayName] = [str(c.planId), str(c.displayName)];
  if (!planId || !displayName) return null;
  const cents = int(c.unitAmountCents);
  return {
    planId,
    displayName,
    priceKind: str(c.priceKind) ?? 'free',
    unitAmountCents: cents !== null && cents >= 0 ? cents : null,
    billingInterval: str(c.billingInterval),
    products: Array.isArray(c.products) ? c.products.map(str).filter((p): p is string => !!p) : [],
    includedCreditsMicroUsd: Math.max(0, int(c.includedCreditsMicroUsd) ?? 0),
    allowPaygOverage: Boolean(c.allowPaygOverage),
    checkoutEnabled: Boolean(c.checkoutEnabled),
  };
}

function sanitizeSnapshot(raw: unknown): ProviderBillingSnapshot | null {
  if (!raw || typeof raw !== 'object') return null;
  const c = raw as Partial<ProviderBillingSnapshot>;
  if (typeof c.account !== 'string' || !c.account || typeof c.name !== 'string' || !c.name)
    return null;
  const minTopup = int(c.minTopupUsd);
  const s = c.subscription && typeof c.subscription === 'object' ? c.subscription : null;
  const subEnd = int(s?.currentPeriodEndMs);
  const subscription: BillingSubscriptionView | null =
    s && str(s.id) && str(s.planId) && str(s.status)
      ? {
          id: str(s.id)!,
          planId: str(s.planId)!,
          rail: str(s.rail) ?? '',
          status: str(s.status)!,
          currentPeriodEndMs: subEnd && subEnd > 0 ? subEnd : null,
          graceUntilMs: s.graceUntilMs,
          cancelAtPeriodEnd: Boolean(s.cancelAtPeriodEnd),
          products: Array.isArray(s.products)
            ? s.products.map(str).filter((p): p is string => !!p)
            : [],
          planDisplayName: str(s.planDisplayName),
        }
      : null;
  return {
    account: c.account,
    name: c.name,
    signIn: int(c.signIn) ?? 0,
    checkoutEnabled: Boolean(c.checkoutEnabled),
    paygEligible: Boolean(c.paygEligible),
    minTopupUsd: minTopup && minTopup >= 1 ? minTopup : 10,
    plan: sanitizePlan(c.plan),
    subscription,
    credits: {
      balanceMicroUsd: Math.max(0, int(c.credits?.balanceMicroUsd) ?? 0),
      overagePaused: Boolean(c.credits?.overagePaused),
    },
    availablePlans: Array.isArray(c.availablePlans)
      ? c.availablePlans.map(sanitizePlan).filter((p): p is BillingPlanView => !!p)
      : [],
    canCheckoutSubscription: Boolean(c.canCheckoutSubscription),
    canChangeSubscription: Boolean(c.canChangeSubscription),
    canCheckoutTopup: Boolean(c.canCheckoutTopup),
    canOpenPortal: Boolean(c.canOpenPortal),
  };
}

function acceptRead(raw: unknown) {
  const read = raw as Partial<ProviderBillingList> | undefined;
  const configured = new Set(
    Array.isArray(read?.accounts)
      ? read.accounts.filter((a): a is string => typeof a === 'string')
      : [],
  );
  configuredAccounts.clear();
  for (const acc of configured) configuredAccounts.add(acc);
  configuredKnown = true;
  const transient: Record<string, number> = {};
  if (read?.transient && typeof read.transient === 'object' && !Array.isArray(read.transient)) {
    for (const [acc, signIn] of Object.entries(read.transient)) {
      if (typeof signIn === 'number' && Number.isFinite(signIn)) transient[acc] = signIn;
    }
  }
  const seen = new Set<string>();
  for (const incoming of (Array.isArray(read?.billing) ? read.billing : [])
    .map(sanitizeSnapshot)
    .filter((s): s is ProviderBillingSnapshot => !!s)) {
    if (!configured.has(incoming.account)) continue;
    if (incoming.signIn > 0) seenSignIn.set(incoming.account, incoming.signIn);
    byAccount.set(incoming.account, incoming);
    seen.add(incoming.account);
  }
  for (const [acc, signIn] of Object.entries(transient)) {
    if (configured.has(acc) && signIn > 0) seenSignIn.set(acc, signIn);
  }
  for (const [acc, held] of [...byAccount.entries()]) {
    if (!configured.has(acc) || (!seen.has(acc) && transient[acc] !== held.signIn))
      byAccount.delete(acc);
  }
  lastRefreshedAt = Date.now();
  publish();
}

type SignInEvent = { account?: unknown; signIn?: unknown; ready?: unknown } | null;

function handleSignInEvent(payload: SignInEvent) {
  const account = typeof payload?.account === 'string' ? payload.account : undefined;
  const signIn = typeof payload?.signIn === 'number' ? payload.signIn : undefined;
  if (configuredKnown && account && !configuredAccounts.has(account)) return;
  if (account && payload?.ready === true && signIn !== undefined) {
    const held = byAccount.get(account);
    if (seenSignIn.get(account) === signIn || (held && held.signIn === signIn)) {
      seenSignIn.set(account, signIn);
      return;
    }
    seenSignIn.set(account, signIn);
  } else if (account) seenSignIn.delete(account);
  else seenSignIn.clear();
  generation++;
  if (account ? byAccount.delete(account) : byAccount.size > 0) {
    if (!account) byAccount.clear();
    publish();
  }
  void refreshProviderBilling();
}

export function refreshProviderBilling(): Promise<void> {
  if (!watching) return Promise.resolve();
  if (loading) {
    pendingAgain = true;
    return loading;
  }
  loading = (async () => {
    try {
      do {
        if (!watching) break;
        pendingAgain = false;
        const readGen = generation;
        try {
          const answer = await backend<unknown>('provider_billing', {});
          if (!watching) break;
          if (readGen === generation) acceptRead(answer);
          else pendingAgain = true;
        } catch (error) {
          if (!watching) break;
          if (readGen !== generation) {
            pendingAgain = true;
            continue;
          }
          if (/Unknown backend operation/.test(String(error))) {
            configuredAccounts.clear();
            configuredKnown = false;
            byAccount.clear();
            publish();
          } else {
            console.debug('provider_billing skipped:', error);
            if (!current) publish();
          }
        }
      } while (pendingAgain && watching);
    } finally {
      loading = undefined;
      if (!watching) pendingAgain = false;
    }
  })();
  return loading;
}

async function checkedRedirect(
  method: string,
  params: Record<string, unknown>,
): Promise<BillingRedirectView> {
  const view = await backend<BillingRedirectView>(method, params);
  if (!isSafeHttpsUrl(view?.url))
    throw new Error('Provider returned an unsafe or invalid billing URL.');
  return view;
}

export const checkoutProviderSubscription = (account: string, signIn: number, planId: string) =>
  checkedRedirect('provider_billing_checkout_subscription', { account, signIn, planId });
export const changeProviderSubscription = (
  account: string,
  signIn: number,
  planId: string,
  expectedUnitAmountCents: number,
  expectedBillingInterval: string,
  expectedQuantity: number,
) =>
  backend<BillingSubscriptionView>('provider_billing_change_subscription', {
    account,
    signIn,
    planId,
    expectedUnitAmountCents,
    expectedBillingInterval,
    expectedQuantity,
  });
export const checkoutProviderBillingTopup = (
  account: string,
  signIn: number,
  amountCents: number,
) => checkedRedirect('provider_billing_checkout_topup', { account, signIn, amountCents });
export const openProviderBillingPortal = (account: string, signIn: number) =>
  checkedRedirect('provider_billing_portal', { account, signIn });

let watching:
  | {
      users: number;
      stops: Promise<() => void>[];
      poll: ReturnType<typeof setInterval>;
      onVis?: () => void;
    }
  | undefined;

function stopWatching() {
  if (!watching) return;
  const active = watching;
  watching = undefined;
  clearInterval(active.poll);
  if (active.onVis) document.removeEventListener('visibilitychange', active.onVis);
  for (const stop of active.stops) {
    void stop
      .then((unlisten) => unlisten())
      .catch((error: unknown) => console.debug('provider_billing unlisten failed:', error));
  }
  byAccount.clear();
  configuredAccounts.clear();
  configuredKnown = false;
  seenSignIn.clear();
  current = undefined;
  pendingAgain = false;
  generation++;
}

function handleResync() {
  configuredAccounts.clear();
  configuredKnown = false;
  seenSignIn.clear();
  generation++;
  if (byAccount.size > 0) {
    byAccount.clear();
    publish();
  }
  void refreshProviderBilling();
}

function watchBilling() {
  if (!watching) {
    const stops = [
      listen<SignInEvent>('river-pilot-sign-in', ({ payload }) => handleSignInEvent(payload)),
      listen('river-pilot-config', () => void refreshProviderBilling()),
      listen('river-pilot-resync', handleResync),
    ];
    for (const s of stops) {
      s.catch((error: unknown) => console.debug('provider_billing listen failed:', error));
    }
    const poll = setInterval(() => {
      if (typeof document === 'undefined' || document.visibilityState !== 'hidden')
        void refreshProviderBilling();
    }, POLL_MS);
    const onVis =
      typeof document !== 'undefined'
        ? () => {
            if (
              document.visibilityState === 'visible' &&
              Date.now() - lastRefreshedAt >= VISIBILITY_STALE_MS
            ) {
              void refreshProviderBilling();
            }
          }
        : undefined;
    if (onVis) document.addEventListener('visibilitychange', onVis);
    watching = { users: 0, stops, poll, onVis };
    void refreshProviderBilling();
  }
  const active = watching;
  active.users += 1;
  return () => {
    if (watching !== active) return;
    active.users -= 1;
    if (active.users <= 0) stopWatching();
  };
}

export function useAccountBilling(
  account: string | undefined,
): ProviderBillingSnapshot | undefined {
  const all = useSyncExternalStore(subscribe, snapshot, snapshot);
  useEffect(watchBilling, []);
  return account && all ? all.find((entry) => entry.account === account) : undefined;
}

export function resetProviderBillingForTests() {
  stopWatching();
  byAccount.clear();
  configuredAccounts.clear();
  configuredKnown = false;
  seenSignIn.clear();
  current = undefined;
  loading = undefined;
  pendingAgain = false;
  generation = 0;
  lastRefreshedAt = 0;
  listeners.clear();
}
