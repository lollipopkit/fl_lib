//! A signed-in session: its tokens, the one place they are refreshed.
//!
//! A refresh is sent only once due ([`Tokens::due`]), one at a time, and only
//! after the [`Store`] has saved it as marked: a refresh whose answer is lost
//! (the process killed, the connection dropped) leaves the mark behind, and
//! a session restored marked is over. The token it sent may be spent, and
//! the IdP answers a spent one sent again by ending every session of the
//! person. The monitor agent keeps the same rule in its own row
//! (`monitor/src/lkc.rs`).

use std::future::Future;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};
use tokio::sync::watch;

use crate::{Client, Error, Failure, Tokens, now_ms};

/// Where a session is kept between runs: the app's keychain, through Dart.
pub trait Store: Send + Sync + 'static {
    /// Saves [state]; `None` is signed out. A refresh is sent only after the
    /// save of its mark answered `Ok`.
    fn save(&self, state: Option<Stored>) -> impl Future<Output = Result<(), String>> + Send;

    /// The session is over here, and [why]: for the app's log, as nothing
    /// else says why a person finds themselves signed out.
    fn signed_out(&self, _why: String) -> impl Future<Output = ()> + Send {
        async {}
    }
}

/// A session as saved. The keys are those fl_lib's Dart `LkcTokens` wrote,
/// so a session saved by a build before this one is read as it is.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Stored {
    pub access: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refresh: Option<String>,
    /// Unix milliseconds.
    pub expires_at: i64,
    /// A refresh was sent and its answer not yet saved.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub refreshing: bool,
}

impl Stored {
    fn of(tokens: &Tokens, refreshing: bool) -> Self {
        Self { access: tokens.access.clone(), refresh: tokens.refresh.clone(), expires_at: tokens.expires_at_ms, refreshing }
    }
}

impl std::fmt::Debug for Stored {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Stored").field("expires_at", &self.expires_at).field("refreshing", &self.refreshing).finish_non_exhaustive()
    }
}

pub struct Session<S: Store> {
    client: Arc<Client>,
    store: S,
    tokens: Mutex<(u64, Option<Tokens>)>,
    /// Told each time a session begins or ends ([Self::ended]).
    replaced: watch::Sender<()>,
    /// Held across a refresh, and by everything that replaces the tokens.
    refreshing: tokio::sync::Mutex<()>,
}

/// A session identity no other has had in this process.
fn next_identity() -> u64 {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

impl<S: Store> Session<S> {
    /// The session [stored] last saved. One saved marked lost its refresh's
    /// answer: it is over, and [store] is told so.
    pub async fn restore(client: Arc<Client>, store: S, stored: Option<Stored>) -> Self {
        let tokens = match stored {
            Some(s) if s.refreshing => {
                let why = "a refresh was under way when the app last stopped; its token may be spent";
                match store.save(None).await {
                    Ok(()) => store.signed_out(why.into()).await,
                    Err(e) => store.signed_out(format!("{why} (not removed from storage: {e})")).await,
                }
                None
            }
            Some(s) => Some(Tokens::stored(s.access, s.refresh, s.expires_at)),
            None => None,
        };
        let generation = next_identity();
        Self {
            client,
            store,
            tokens: Mutex::new((generation, tokens)),
            replaced: watch::Sender::new(()),
            refreshing: tokio::sync::Mutex::new(()),
        }
    }

    pub fn client(&self) -> &Arc<Client> {
        &self.client
    }

    pub fn signed_in(&self) -> bool {
        self.current().is_some()
    }

    /// The session's identity while signed in, `None` when signed out: unique
    /// in the process, every [Session]'s included, and new whenever a session
    /// is signed in or ended; a refresh keeps it.
    pub fn identity(&self) -> Option<u64> {
        let state = self.tokens.lock().unwrap_or_else(|e| e.into_inner());
        state.1.as_ref().map(|_| state.0)
    }

    /// Runs [f] while holding the session state lock if the active session
    /// identity is still [expected], preventing concurrent session replacement
    /// between identity validation and [f]'s synchronous state update.
    pub(crate) fn with_identity<T>(&self, expected: u64, f: impl FnOnce() -> T) -> Option<T> {
        let state = self.tokens.lock().unwrap_or_else(|e| e.into_inner());
        (state.1.is_some() && state.0 == expected).then(f)
    }

    /// Runs [f] with the current session identity while holding the session
    /// state lock, preventing concurrent session replacement between checking
    /// the identity and [f]'s synchronous state update.
    pub(crate) fn with_current_identity<T>(&self, f: impl FnOnce(Option<u64>) -> T) -> T {
        let state = self.tokens.lock().unwrap_or_else(|e| e.into_inner());
        f(state.1.as_ref().map(|_| state.0))
    }

    fn current(&self) -> Option<Tokens> {
        self.tokens.lock().unwrap_or_else(|e| e.into_inner()).1.clone()
    }

    fn replace_session(&self, tokens: Option<Tokens>) {
        {
            let mut state = self.tokens.lock().unwrap_or_else(|e| e.into_inner());
            state.0 = next_identity();
            state.1 = tokens;
        }
        self.replaced.send_replace(());
    }

    /// Once session [identity] is over: signed out, or another signed in.
    pub async fn ended(&self, identity: u64) {
        let mut replaced = self.replaced.subscribe();
        while self.identity() == Some(identity) {
            if replaced.changed().await.is_err() {
                return;
            }
        }
    }

    fn set_refreshed(&self, tokens: Tokens) {
        let mut state = self.tokens.lock().unwrap_or_else(|e| e.into_inner());
        state.1 = Some(tokens);
    }

    /// Tokens a sign-in was granted, saved. A session they replace is let go
    /// of at the IdP; tokens that cannot be saved are revoked, as nothing
    /// would hold them.
    pub async fn sign_in(&self, tokens: Tokens) -> Result<(), Error> {
        let _guard = self.refreshing.lock().await;
        // No expiry, or one already near: the first request would refresh at
        // once, and a refresh that early ends every session of the person.
        if tokens.due(now_ms()) {
            self.revoke(tokens.refresh).await;
            return Err(Error::new(Failure::InvalidResponse, "the access token is due on receipt"));
        }
        if let Err(e) = self.store.save(Some(Stored::of(&tokens, false))).await {
            self.revoke(tokens.refresh).await;
            return Err(Error::new(Failure::Unknown, format!("saving the session: {e}")));
        }
        let previous = self.current().and_then(|t| t.refresh);
        if previous != tokens.refresh {
            self.revoke(previous).await;
        }
        self.replace_session(Some(tokens));
        Ok(())
    }

    /// The access token, when it can be sent without a refresh: not yet due.
    /// `None` asks [`Session::access_token`], which refreshes it.
    pub fn fresh_access_token(&self) -> Option<String> {
        self.current().filter(|t| !t.due(now_ms())).map(|t| t.access)
    }

    /// The access token to send, refreshed first when due. Signed out, or
    /// signed out now because the session is over: [`Failure::Rejected`].
    pub async fn access_token(&self) -> Result<String, Error> {
        let (token, ended) = {
            let _guard = self.refreshing.lock().await;
            self.access_token_held().await
        };
        self.tell(ended).await;
        token
    }

    /// Like [`Session::access_token`], rejecting with [`Failure::Rejected`] if
    /// the current session identity is no longer `expected_id`.
    pub async fn access_token_for(&self, expected_id: u64) -> Result<String, Error> {
        let (token, ended) = {
            let _guard = self.refreshing.lock().await;
            if self.identity() != Some(expected_id) {
                return Err(Error::new(Failure::Rejected, "session changed"));
            }
            self.access_token_held().await
        };
        self.tell(ended).await;
        token
    }

    /// [`Session::access_token`] under the lock; and why the session ended,
    /// if it did, told once the lock is let go.
    async fn access_token_held(&self) -> (Result<String, Error>, Option<String>) {
        let Some(tokens) = self.current() else {
            return (Err(Error::new(Failure::Rejected, "signed out")), None);
        };
        if !tokens.due(now_ms()) {
            return (Ok(tokens.access), None);
        }
        if tokens.refresh.is_none() {
            // Due, with nothing to renew it by: it is over.
            let why = "the access token ran out and there is no refresh token";
            return (Err(Error::new(Failure::Rejected, why)), self.drop_session(why.into()).await);
        }
        // Not sent when the mark cannot be saved.
        if let Err(e) = self.store.save(Some(Stored::of(&tokens, true))).await {
            return (Err(Error::new(Failure::Unreachable, format!("not refreshing, the session cannot be saved: {e}"))), None);
        }
        match self.client.refresh(&tokens).await {
            Ok(fresh) => {
                if let Err(e) = self.store.save(Some(Stored::of(&fresh, false))).await {
                    // Nothing would hold the renewed token: revoked, and the
                    // one sent is spent.
                    let ended = self.drop_session(format!("a renewed token could not be saved: {e}")).await;
                    self.revoke(fresh.refresh).await;
                    return (Err(Error::new(Failure::Rejected, format!("saving a refresh: {e}"))), ended);
                }
                let access = fresh.access.clone();
                self.set_refreshed(fresh);
                (Ok(access), None)
            }
            // Never reached the IdP, or refused without saying the token is
            // gone (a clock off, a user disabled for now): the session stays,
            // its access token good until it runs out.
            Err(e) if matches!(e.failure, Failure::Unreachable | Failure::Refused | Failure::Denied | Failure::TooEarly) => {
                // Left marked, the next start signs out instead: safe either way.
                let _ = self.store.save(Some(Stored::of(&tokens, false))).await;
                (Ok(tokens.access), None)
            }
            // Taken back or run out, or sent with no answer this can use:
            // possibly spent.
            Err(e) => {
                let ended = self.drop_session(format!("the refresh failed ({:?}): {}", e.failure, e.detail)).await;
                (Err(Error::new(Failure::Rejected, e.detail)), ended)
            }
        }
    }

    /// Signed out here only: homebase refused the token, which says nothing
    /// a revocation could still reach.
    pub async fn forget(&self, why: String) {
        self.forget_for(None, why).await;
    }

    /// Ends the session only if `expected_id` still matches (or is `None`), so
    /// a late refusal from a superseded session cannot sign out its replacement.
    pub async fn forget_for(&self, expected_id: Option<u64>, why: String) {
        let ended = {
            let _guard = self.refreshing.lock().await;
            if expected_id.is_some_and(|id| self.identity() != Some(id)) {
                None
            } else {
                self.drop_session(why).await
            }
        };
        self.tell(ended).await;
    }

    /// Signed out, and the refresh token revoked at the IdP, best effort.
    pub async fn sign_out(&self, why: String) {
        let ended = {
            let _guard = self.refreshing.lock().await;
            let refresh = self.current().and_then(|t| t.refresh);
            let ended = self.drop_session(why).await;
            self.revoke(refresh).await;
            ended
        };
        self.tell(ended).await;
    }

    /// Signed out; [why], when a session was there to end, for [`Session::tell`]
    /// once the lock is let go: the store's answer is not waited on while
    /// every request waits on the lock.
    async fn drop_session(&self, why: String) -> Option<String> {
        let was = self.current().is_some();
        self.replace_session(None);
        let saved = self.store.save(None).await;
        was.then(|| match saved {
            Ok(()) => why,
            Err(e) => format!("{why} (not removed from storage: {e})"),
        })
    }

    async fn tell(&self, ended: Option<String>) {
        if let Some(why) = ended {
            self.store.signed_out(why).await;
        }
    }

    async fn revoke(&self, refresh: Option<String>) {
        if let Some(refresh) = refresh {
            let _ = self.client.revoke(&refresh).await;
        }
    }
}

#[cfg(test)]
mod tests;
