//! Saved ChatGPT resets are single-use account benefits, not automatic window resets.
use super::Session;
use anyhow::{Context, Result, ensure};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::{collections::HashSet, sync::Arc, time::Duration};
use uuid::Uuid;

#[derive(Deserialize)]
struct Inventory {
    credits: Vec<Credit>,
}

#[derive(Deserialize)]
struct Credit {
    id: String,
    reset_type: String,
    status: String,
    title: Option<String>,
    expires_at: Option<String>,
}

/// The window only sees the options from the most recent read. It cannot send
/// a provider credit ID or choose a different account when confirming one.
#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Reset {
    pub(super) choice: String,
    title: Option<String>,
    expires_at_ms: Option<i64>,
    #[serde(skip)]
    credit_id: String,
    #[serde(skip)]
    account: String,
    #[serde(skip)]
    generation: u64,
}

#[derive(Deserialize, Serialize, PartialEq, Debug)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ResetCode {
    Reset,
    NothingToReset,
    NoCredit,
    AlreadyRedeemed,
}

#[derive(Deserialize, Serialize)]
pub(crate) struct ResetResult {
    pub(super) code: ResetCode,
    #[serde(default)]
    windows_reset: u32,
}

impl Session {
    async fn reset_request(
        self: &Arc<Self>,
        generation: u64,
        account: &str,
        method: reqwest::Method,
    ) -> Result<reqwest::RequestBuilder> {
        #[cfg(not(test))]
        let base = "https://chatgpt.com/backend-api/wham/usage";
        #[cfg(test)]
        let base = self.usage_fixture.as_deref().context("No test endpoint")?;
        let path = if method == reqwest::Method::GET {
            "rate-limit-reset-credits"
        } else {
            "rate-limit-reset-credits/consume"
        };
        let url = reqwest::Url::parse(base)?.join(path)?;
        let auth = Arc::clone(self).pinned_auth(generation, account.to_owned());
        let credentials = auth
            .credentials(None)
            .await
            .ok()
            .context("ChatGPT sign-in unavailable")?;
        self.check_reset_account(generation, account)?;
        Ok(self
            .client
            .request(method, url)
            .timeout(Duration::from_secs(12))
            .bearer_auth(credentials.access_token)
            .header("ChatGPT-Account-Id", account))
    }

    fn check_reset_account(&self, generation: u64, account: &str) -> Result<()> {
        let inner = self.inner.lock();
        ensure!(
            inner.generation == generation
                && !inner.revoked
                && inner.pending.is_none()
                && inner
                    .credentials
                    .as_ref()
                    .is_some_and(|c| c.account_id == account && !c.requires_reauth),
            "ChatGPT account changed"
        );
        Ok(())
    }

    pub(crate) async fn saved_resets(self: &Arc<Self>) -> Result<Vec<Reset>> {
        let mut choices = self.reset_choices.lock().await;
        choices.clear();
        let (generation, account) = self.preview_session().context("Sign in to ChatGPT first")?;
        let response = self
            .reset_request(generation, &account, reqwest::Method::GET)
            .await?
            .send()
            .await
            .ok()
            .filter(|r| r.status().is_success())
            .context("Could not read saved resets")?;
        let inventory: Inventory = response
            .json()
            .await
            .ok()
            .context("Invalid saved resets response")?;
        self.check_reset_account(generation, &account)?;
        let now = Utc::now().timestamp_millis();
        let mut ids = HashSet::new();
        for credit in inventory.credits {
            let expires_at_ms = match credit.expires_at {
                Some(value) => match DateTime::parse_from_rfc3339(&value) {
                    Ok(at) if at.timestamp_millis() > now => Some(at.timestamp_millis()),
                    _ => continue,
                },
                None => None,
            };
            if credit.reset_type != "codex_rate_limits"
                || credit.status != "available"
                || credit.id.trim().is_empty()
                || !ids.insert(credit.id.clone())
            {
                continue;
            }
            choices.push(Reset {
                choice: Uuid::new_v4().to_string(),
                title: credit.title,
                expires_at_ms,
                credit_id: credit.id,
                account: account.clone(),
                generation,
            });
        }
        choices.sort_by_key(|r| r.expires_at_ms.unwrap_or(i64::MAX));
        Ok(choices.clone())
    }

    pub(crate) async fn use_reset(self: &Arc<Self>, choice: &str) -> Result<ResetResult> {
        let mut choices = self
            .reset_choices
            .try_lock()
            .ok()
            .context("Reset list changed")?;
        let index = choices
            .iter()
            .position(|r| r.choice == choice)
            .context("Refresh saved resets first")?;
        // Invalidate the entire review before any await, including on an ambiguous failure.
        let reset = choices.swap_remove(index);
        choices.clear();
        let (generation, account) = (reset.generation, reset.account);
        self.check_reset_account(generation, &account)?;
        let request = self
            .reset_request(generation, &account, reqwest::Method::POST)
            .await?;
        ensure!(
            reset
                .expires_at_ms
                .is_none_or(|at| at > Utc::now().timestamp_millis()),
            "This reset expired"
        );
        let result = async {
            let response = request
                .json(&serde_json::json!({
                    "credit_id": reset.credit_id,
                    "redeem_request_id": reset.choice,
                }))
                .send()
                .await
                .ok()?;
            if !response.status().is_success() {
                return None;
            }
            response.json::<ResetResult>().await.ok()
        }
        .await;
        self.invalidate_after_reset(generation, &account).await?;
        result.context("Could not confirm reset. Check usage before trying again.")
    }

    pub(crate) async fn invalidate_after_reset(
        &self,
        generation: u64,
        account: &str,
    ) -> Result<()> {
        // An earlier usage GET must not restore pre-reset readings. The next
        // desktop refresh will fetch a new baseline, even if the reply was lost.
        let mut last = self.usage_fetch.lock().await;
        self.check_reset_account(generation, account)?;
        let mut inner = self.inner.lock();
        ensure!(inner.generation == generation, "ChatGPT account changed");
        inner.reset_epoch += 1;
        inner.usage = None;
        *last = None;
        drop(inner);
        drop(last);
        self.changed();
        Ok(())
    }
}
