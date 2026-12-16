import { useEffect, useMemo, useRef, useState } from 'react';
import { openWebUrl } from './openLink';
import {
  canManageBillingPortal,
  changeProviderSubscription,
  checkoutProviderBillingTopup,
  checkoutProviderSubscription,
  eligibleSwitchPlans,
  eligibleUpgradePlans,
  formatPlanPrice,
  formatSubscriptionSubtitle,
  openProviderBillingPortal,
  refreshProviderBilling,
} from './providerBilling';
import { formatMicroUsd, isSafeHttpsUrl, topupPresetsUsd } from './providerWallets';
import type { BillingPlanView, ProviderBillingSnapshot } from './types';

/** Plan, credit balance, and self-serve billing card shown inside Settings → Providers. */
export function ProviderBillingCard({ billing }: { billing: ProviderBillingSnapshot }) {
  const [refreshing, setRefreshing] = useState(false);
  const [busy, setBusy] = useState<string | null>(null);
  const [confirmSwitch, setConfirmSwitch] = useState<{
    subPlanId: string | null;
    targetPlanId: string;
  } | null>(null);
  const [showTopup, setShowTopup] = useState(false);
  const [customUsd, setCustomUsd] = useState('');
  const [notice, setNotice] = useState('');
  const [noticeUrl, setNoticeUrl] = useState<string | null>(null);
  const [error, setError] = useState('');
  const idRef = useRef({ account: billing.account, signIn: billing.signIn });
  const disposed = useRef(false);

  useEffect(() => {
    disposed.current = false;
    return () => {
      disposed.current = true;
    };
  }, []);

  const upgrades = useMemo(() => eligibleUpgradePlans(billing), [billing]);
  const switches = useMemo(() => eligibleSwitchPlans(billing), [billing]);
  const showPortal = canManageBillingPortal(billing);
  const showTopupAction =
    billing.checkoutEnabled && billing.canCheckoutTopup && billing.paygEligible;
  const presets = useMemo(() => topupPresetsUsd(billing.minTopupUsd), [billing.minTopupUsd]);
  const sameId = (account: string, signIn: number) =>
    !disposed.current && idRef.current.account === account && idRef.current.signIn === signIn;

  const runSwitch = async (plan: BillingPlanView) => {
    const { account, signIn } = billing;
    const expectedCents = plan.unitAmountCents;
    const expectedInterval = plan.billingInterval?.trim();
    if (typeof expectedCents !== 'number' || expectedCents <= 0 || !expectedInterval) return;
    setBusy(`switch-${plan.planId}`);
    setError('');
    setNotice('');
    setNoticeUrl(null);
    try {
      await changeProviderSubscription(
        account,
        signIn,
        plan.planId,
        expectedCents,
        expectedInterval,
        1,
      );
      if (!sameId(account, signIn)) return;
      setConfirmSwitch(null);
      setNotice(`Switched to ${plan.displayName}.`);
      await refreshProviderBilling();
    } catch (err) {
      if (sameId(account, signIn)) {
        setError(err instanceof Error ? err.message : String(err));
        await refreshProviderBilling();
      }
    } finally {
      if (sameId(account, signIn)) setBusy(null);
    }
  };

  const runRedirect = async (key: string, call: () => Promise<{ url: string }>, okText: string) => {
    const { account, signIn } = billing;
    setBusy(key);
    setError('');
    setNotice('');
    setNoticeUrl(null);
    try {
      const view = await call();
      if (!sameId(account, signIn)) return;
      if (!isSafeHttpsUrl(view.url)) throw new Error('Provider returned an invalid billing URL.');
      setNoticeUrl(view.url);
      setNotice(okText);
      await openWebUrl(view.url);
    } catch (err) {
      if (sameId(account, signIn)) setError(err instanceof Error ? err.message : String(err));
    } finally {
      if (sameId(account, signIn)) setBusy(null);
    }
  };

  const handleCustomTopup = () => {
    const parsed = Number(customUsd.trim());
    if (!Number.isInteger(parsed) || parsed < billing.minTopupUsd) {
      setError(`Enter a whole dollar amount of at least $${billing.minTopupUsd}.`);
      return;
    }
    void runRedirect(
      'topup-custom',
      () => checkoutProviderBillingTopup(billing.account, billing.signIn, parsed * 100),
      `Opened $${parsed} credit checkout in your browser. Click Refresh once payment completes.`,
    );
    setCustomUsd('');
  };

  const matchingSub =
    billing.subscription && billing.plan && billing.subscription.planId === billing.plan.planId
      ? billing.subscription
      : null;

  return (
    <section
      className="provider-limits-card provider-billing-card"
      aria-label={`${billing.name} plan and billing`}
    >
      <div className="provider-limits-card-head">
        <span className="provider-limits-card-title">Plan &amp; billing</span>
        <button
          type="button"
          className="provider-limits-refresh"
          disabled={refreshing || busy !== null}
          onClick={() => {
            setRefreshing(true);
            void refreshProviderBilling().finally(() => {
              if (!disposed.current) setRefreshing(false);
            });
          }}
        >
          {refreshing ? 'Refreshing…' : 'Refresh'}
        </button>
      </div>

      {billing.plan && (
        <div className="billing-row">
          <div className="billing-meta">
            <strong className="billing-plan-name">{billing.plan.displayName}</strong>
            {matchingSub && (
              <span className="muted billing-sub">{formatSubscriptionSubtitle(matchingSub)}</span>
            )}
          </div>
          <span className="billing-price-badge">{formatPlanPrice(billing.plan)}</span>
        </div>
      )}

      {(billing.credits.balanceMicroUsd > 0 || billing.credits.overagePaused) && (
        <div className="billing-row">
          <span className="muted">Credits</span>
          <span className="billing-credits-val">
            <strong>{formatMicroUsd(billing.credits.balanceMicroUsd)}</strong>
            {billing.credits.overagePaused && (
              <span className="billing-paused-badge">Overage paused</span>
            )}
          </span>
        </div>
      )}

      {upgrades.length > 0 && (
        <div className="billing-upgrade-list">
          <span className="muted billing-sub">Upgrade plan</span>
          {upgrades.map((plan) => (
            <div key={plan.planId} className="billing-row">
              <div className="billing-meta">
                <span>{plan.displayName}</span>
                <span className="muted billing-sub">{formatPlanPrice(plan)}</span>
              </div>
              <button
                type="button"
                className="primary"
                disabled={busy !== null}
                onClick={() =>
                  void runRedirect(
                    `sub-${plan.planId}`,
                    () =>
                      checkoutProviderSubscription(billing.account, billing.signIn, plan.planId),
                    `Opened ${plan.displayName} checkout in your browser. Click Refresh once payment completes.`,
                  )
                }
              >
                {busy === `sub-${plan.planId}` ? 'Opening…' : 'Upgrade'}
              </button>
            </div>
          ))}
        </div>
      )}

      {switches.length > 0 && (
        <div className="billing-upgrade-list">
          <span className="muted billing-sub">Switch plan</span>
          {switches.map((plan) => {
            const confirming =
              confirmSwitch?.subPlanId === (billing.subscription?.planId ?? null) &&
              confirmSwitch.targetPlanId === plan.planId;
            const switching = busy === `switch-${plan.planId}`;
            const replacedPlanName =
              billing.subscription?.planDisplayName ||
              (billing.plan?.planId === billing.subscription?.planId
                ? billing.plan?.displayName
                : null) ||
              'your current subscription';
            return (
              <div key={plan.planId} className="billing-switch-item">
                <div className="billing-row">
                  <div className="billing-meta">
                    <span>{plan.displayName}</span>
                    <span className="muted billing-sub">{formatPlanPrice(plan)}</span>
                  </div>
                  {confirming ? (
                    <div className="billing-confirm-actions">
                      <button
                        type="button"
                        className="primary"
                        aria-label={`Confirm switch to ${plan.displayName}`}
                        disabled={busy !== null}
                        onClick={() => void runSwitch(plan)}
                      >
                        {switching ? 'Switching…' : 'Confirm switch'}
                      </button>
                      <button
                        type="button"
                        aria-label={`Cancel switch to ${plan.displayName}`}
                        disabled={busy !== null}
                        onClick={() => setConfirmSwitch(null)}
                      >
                        Cancel
                      </button>
                    </div>
                  ) : (
                    <button
                      type="button"
                      aria-label={`Switch to ${plan.displayName}`}
                      disabled={busy !== null}
                      onClick={() => {
                        setError('');
                        setNotice('');
                        setNoticeUrl(null);
                        setConfirmSwitch({
                          subPlanId: billing.subscription?.planId ?? null,
                          targetPlanId: plan.planId,
                        });
                      }}
                    >
                      Switch
                    </button>
                  )}
                </div>
                {confirming && (
                  <p className="muted billing-sub billing-switch-note">
                    Switch from {replacedPlanName} to {plan.displayName} ({formatPlanPrice(plan)})
                    now? Changes take effect immediately: a lower price on the same billing period
                    is credited to your next invoice, while upgrades and billing-period changes are
                    invoiced now on your saved payment method.
                  </p>
                )}
              </div>
            );
          })}
        </div>
      )}

      {(showTopupAction || showPortal) && (
        <div className="wallet-topup-actions">
          {showTopupAction && (
            <button
              type="button"
              disabled={busy !== null}
              onClick={() => {
                setShowTopup((open) => !open);
                setError('');
              }}
            >
              {showTopup ? 'Hide top-up' : 'Add credits…'}
            </button>
          )}
          {showPortal && (
            <button
              type="button"
              disabled={busy !== null}
              onClick={() =>
                void runRedirect(
                  'portal',
                  () => openProviderBillingPortal(billing.account, billing.signIn),
                  'Opened billing portal in your browser.',
                )
              }
            >
              {busy === 'portal' ? 'Opening…' : 'Manage billing…'}
            </button>
          )}
        </div>
      )}

      {showTopup && showTopupAction && (
        <div className="wallet-presets" role="group" aria-label="Add billing credits">
          {presets.map((usd) => (
            <button
              key={usd}
              type="button"
              disabled={busy !== null}
              onClick={() =>
                void runRedirect(
                  `topup-${usd}`,
                  () => checkoutProviderBillingTopup(billing.account, billing.signIn, usd * 100),
                  `Opened $${usd} credit checkout in your browser. Click Refresh once payment completes.`,
                )
              }
            >
              ${usd}
            </button>
          ))}
          <label className="wallet-custom-amount">
            <span className="sr-only">Custom USD amount</span>
            <span aria-hidden="true">$</span>
            <input
              type="number"
              inputMode="numeric"
              min={billing.minTopupUsd}
              step="1"
              placeholder={`${billing.minTopupUsd}+`}
              value={customUsd}
              disabled={busy !== null}
              onChange={(e) => {
                setCustomUsd(e.target.value);
                setError('');
              }}
            />
          </label>
          <button
            type="button"
            className="primary"
            disabled={busy !== null || !customUsd.trim()}
            onClick={handleCustomTopup}
          >
            Buy
          </button>
        </div>
      )}

      {notice && (
        <p className="muted wallet-status-note" role="status">
          {notice}
          {noticeUrl && isSafeHttpsUrl(noticeUrl) && (
            <>
              {' '}
              <a
                href={noticeUrl}
                rel="noopener noreferrer"
                onClick={(e) => {
                  e.preventDefault();
                  void openWebUrl(noticeUrl).catch((err: unknown) =>
                    console.debug('provider_billing open url failed:', err),
                  );
                }}
              >
                Open in browser
              </a>
            </>
          )}
        </p>
      )}
      {error && (
        <p className="wallet-inline-error" role="alert">
          {error}
        </p>
      )}
    </section>
  );
}
