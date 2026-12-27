//! What a device remembers of what it checked, so homebase cannot later show
//! it less: the signing keys met for each user (trust on first use), and per
//! team the last epoch verified, its key id and who was in it.

use std::collections::BTreeMap;
use std::future::Future;

use serde::{Deserialize, Serialize};

use super::chain::Chain;
use super::crypto;
use super::verify::raw_signing_key;
use super::{TeamError, b64};

/// Where [Trust] is kept between runs (the app's keychain); every change is
/// written before what it allows is used.
pub trait Keeper: Send + Sync + 'static {
    fn save(&self, json: String) -> impl Future<Output = Result<(), String>> + Send;
}

/// A team's last epoch verified.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Seen {
    pub epoch: i64,
    /// Base64.
    pub key_id: String,
}

/// A user's signing key as last trusted here, with the record it is of.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pinned {
    pub seq: i64,
    /// Base64.
    pub signing_key: String,
    /// Keys of theirs trusted before a break in their chain (the person
    /// accepted the next): what they signed then still holds.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub earlier: Vec<String>,
}

/// An earlier signing key of [user_id] learned only from epochs before
/// [before_epoch] in one specific team: scoped to that team and epoch range,
/// never authorizing keys in other teams or new rotations.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TeamEarlier {
    pub user_id: String,
    /// Base64.
    pub signing_key: String,
    /// Valid only for epochs strictly before this break epoch.
    pub before_epoch: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Trust {
    v: u32,
    /// Each user's signing key trusted last; followed along their key
    /// records by signed rotations, a break asked of the person.
    users: BTreeMap<String, Pinned>,
    teams: BTreeMap<String, Seen>,
    /// Each user's fingerprint as the person last compared it with them.
    #[serde(default)]
    compared: BTreeMap<String, String>,
    /// Recovery epochs the person accepted, by team.
    #[serde(default)]
    recoveries: BTreeMap<String, Vec<(i64, String)>>,
    /// Earlier signing keys learned before an accepted break in one team.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    team_earlier: BTreeMap<String, Vec<TeamEarlier>>,
    /// Users first met via [Trust::accept_recovery] for a team, until that
    /// team finishes verifying.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    recovery_fresh: BTreeMap<String, Vec<String>>,
    /// Users first met via [Trust::accept_prompted] (responding to a
    /// [TeamError::SigningKeyChanged] prompt), until a keyring verifies them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    prompted_fresh: Vec<String>,
    /// The highest version read or written of each synced name
    /// (`owner/app/name`): one lower is homebase going back.
    #[serde(default)]
    versions: BTreeMap<String, i64>,
}

const VERSION: u32 = 3;

impl Trust {
    pub fn from_json(json: &str) -> Result<Self, TeamError> {
        let fresh = Self { v: VERSION, ..Self::default() };
        if json.trim().is_empty() {
            return Ok(fresh);
        }
        let v = serde_json::from_str::<serde_json::Value>(json).map_err(|e| TeamError::Invalid(format!("trust: {e}")))?;
        match v["v"].as_u64() {
            // TODO(migration): drop once no dev/e2e device holds v1/v2 trust
            // (pre-ML-DSA-65): it pinned Ed25519 keys, so start anew.
            Some(1 | 2) => Ok(fresh),
            Some(n) if n == VERSION as u64 => serde_json::from_value(v).map_err(|e| TeamError::Invalid(format!("trust: {e}"))),
            other => Err(TeamError::Invalid(format!("trust: version {other:?}"))),
        }
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string(self).expect("plain JSON")
    }

    /// [signing_key] (base64) as [user_id]'s from now on: the person compared
    /// it after a break in their chain.
    pub fn accept(&mut self, user_id: &str, signing_key: &str) {
        let mut earlier = Vec::new();
        if let Some(p) = self.users.remove(user_id) {
            earlier = p.earlier;
            if p.signing_key != signing_key && !earlier.contains(&p.signing_key) {
                earlier.push(p.signing_key);
            }
        }
        earlier.retain(|k| k != signing_key);
        self.users.insert(user_id.to_string(), Pinned { seq: 0, signing_key: signing_key.to_string(), earlier });
    }

    /// [Trust::accept] in response to a [TeamError::SigningKeyChanged] prompt.
    /// If [user_id] was never met here before, allows a verified team chain to
    /// record their superseded pre-break key in [team_earlier] for that team.
    pub(crate) fn accept_prompted(&mut self, user_id: &str, signing_key: &str) {
        if !self.users.contains_key(user_id) && !self.prompted_fresh.iter().any(|u| u == user_id) {
            self.prompted_fresh.push(user_id.to_string());
        }
        self.accept(user_id, signing_key);
    }

    pub fn pinned(&self, user_id: &str) -> Option<&Pinned> {
        self.users.get(user_id)
    }

    pub(crate) fn is_fresh_for(&self, team: &str, user_id: &str) -> bool {
        self.recovery_fresh.get(team).is_some_and(|u| u.iter().any(|x| x == user_id)) || self.prompted_fresh.iter().any(|x| x == user_id)
    }

    /// Records [key] as an earlier signing key of [user_id] scoped strictly to
    /// [team] and epochs before [before_epoch].
    pub(crate) fn note_team_earlier(&mut self, team: &str, user_id: &str, key: &[u8], before_epoch: i64) {
        let encoded = b64(key);
        let list = self.team_earlier.entry(team.to_string()).or_default();
        if let Some(existing) = list.iter_mut().find(|e| e.user_id == user_id && e.signing_key == encoded) {
            existing.before_epoch = existing.before_epoch.max(before_epoch);
        } else {
            list.push(TeamEarlier { user_id: user_id.to_string(), signing_key: encoded, before_epoch });
        }
    }

    pub(crate) fn has_team_earlier(&self, team: &str, epoch: i64, user_id: &str, key: &[u8]) -> bool {
        let encoded = b64(key);
        self.team_earlier
            .get(team)
            .is_some_and(|l| l.iter().any(|e| e.user_id == user_id && epoch < e.before_epoch && e.signing_key == encoded))
    }

    pub(crate) fn clear_fresh(&mut self, team: &str, user_id: &str) {
        if let Some(list) = self.recovery_fresh.get_mut(team) {
            list.retain(|u| u != user_id);
            if list.is_empty() {
                self.recovery_fresh.remove(team);
            }
        }
        self.prompted_fresh.retain(|u| u != user_id);
    }

    /// [Trust::check], also accepting an earlier key scoped strictly to [team]
    /// and epochs before its recorded break. For an epoch before an accepted
    /// recovery ([before_recovery_epoch]), an unseen signer is recorded only in
    /// [team_earlier] rather than global [users].
    pub(crate) fn check_in_team(&mut self, team: &str, epoch: i64, before_recovery_epoch: i64, user_id: &str, chain: &Chain, key: &[u8]) -> Result<(), TeamError> {
        if self.has_team_earlier(team, epoch, user_id, key) {
            return Ok(());
        }
        if epoch < before_recovery_epoch && !self.users.contains_key(user_id) {
            self.note_team_earlier(team, user_id, key, before_recovery_epoch);
            return Ok(());
        }
        self.check(user_id, chain, key)
    }

    /// [key] is [user_id]'s by their [chain]: the one trusted, one it rotated
    /// to (then trusted on), or one it rotated from (signing what came
    /// before). First met, it is trusted (and pinned). Another is
    /// [TeamError::SigningKeyChanged] until the person accepts it.
    pub(crate) fn check(&mut self, user_id: &str, chain: &Chain, key: &[u8]) -> Result<(), TeamError> {
        let encoded = b64(key);
        let seq = chain.link_of(key).map_or(0, |l| l.seq);
        let Some(pinned) = self.users.get_mut(user_id) else {
            self.users.insert(user_id.to_string(), Pinned { seq, signing_key: encoded, earlier: vec![] });
            return Ok(());
        };
        if pinned.signing_key == encoded || pinned.earlier.contains(&encoded) {
            return Ok(());
        }
        let pinned_key = raw_signing_key(&pinned.signing_key, "pinned")?;
        if chain.follows(&pinned_key, key) {
            if seq > pinned.seq {
                pinned.seq = seq;
                pinned.signing_key = encoded;
            }
            return Ok(());
        }
        if chain.follows(key, &pinned_key) {
            return Ok(());
        }
        for e in &pinned.earlier {
            let e = raw_signing_key(e, "earlier")?;
            if chain.follows(&e, key) || chain.follows(key, &e) {
                return Ok(());
            }
        }
        let fingerprint = chain.link_of(key).map(|l| crypto::fingerprint(user_id, &l.recipient, key));
        Err(TeamError::SigningKeyChanged { user_id: user_id.to_string(), signing_key: encoded, fingerprint })
    }

    /// [key] as [user_id]'s by a record a trusted committer signed: pinned
    /// when nothing is yet, so homebase's word later cannot be the first.
    pub(crate) fn note(&mut self, user_id: &str, chain: &Chain, key: &[u8]) {
        if !self.users.contains_key(user_id) {
            let seq = chain.link_of(key).map_or(0, |l| l.seq);
            self.users.insert(user_id.to_string(), Pinned { seq, signing_key: b64(key), earlier: vec![] });
        }
    }

    /// [fingerprint] compared with [user_id] by the person.
    pub fn compare(&mut self, user_id: &str, fingerprint: &str) {
        self.compared.insert(user_id.to_string(), fingerprint.to_string());
    }

    /// [user_id]'s fingerprint as the person last compared it.
    pub fn compared(&self, user_id: &str) -> Option<&str> {
        self.compared.get(user_id).map(String::as_str)
    }

    pub fn seen(&self, team: &str) -> Option<&Seen> {
        self.teams.get(team)
    }

    pub(crate) fn see(&mut self, team: &str, seen: Seen) {
        self.teams.insert(team.to_string(), seen);
    }

    /// Forgets team [team]: left, or deleted.
    pub fn forget_team(&mut self, team: &str) {
        self.teams.remove(team);
        self.recoveries.remove(team);
        self.team_earlier.remove(team);
        self.recovery_fresh.remove(team);
        let prefix = format!("team:{team}/");
        self.versions.retain(|k, _| !k.starts_with(&prefix));
    }

    /// Recovery epoch [epoch] of [team], made by [user_id] under
    /// [signing_key], taken: the person accepted it, and so that key.
    pub fn accept_recovery(&mut self, team: &str, epoch: i64, user_id: &str, signing_key: &str) {
        if !self.users.contains_key(user_id) {
            let fresh = self.recovery_fresh.entry(team.to_string()).or_default();
            if !fresh.iter().any(|u| u == user_id) {
                fresh.push(user_id.to_string());
            }
        }
        let list = self.recoveries.entry(team.to_string()).or_default();
        let accepted = (epoch, signing_key.to_string());
        if !list.contains(&accepted) {
            list.push(accepted);
        }
        self.accept(user_id, signing_key);
    }

    pub fn recovery_accepted(&self, team: &str, epoch: i64, signing_key: &str) -> bool {
        self.recoveries.get(team).is_some_and(|l| l.iter().any(|(e, k)| *e == epoch && k == signing_key))
    }

    /// The highest version known of [name] (`owner/app/name`).
    pub fn version(&self, name: &str) -> i64 {
        self.versions.get(name).copied().unwrap_or(0)
    }

    /// [version] of [name] seen: kept when higher.
    pub(crate) fn saw_version(&mut self, name: &str, version: i64) {
        let v = self.versions.entry(name.to_string()).or_insert(0);
        *v = (*v).max(version);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::team::KeyRecord;
    use crate::team::crypto;

    #[test]
    fn keys_follow_their_chain() {
        let k: Vec<_> = (1..=3u8).map(|s| crypto::signing_key(&[s; 32])).collect();
        let pk = |i: usize| k[i].public_key();
        let rec = |seq: i64, i: usize, prev: Option<usize>, reset: bool| {
            let p = prev.map(pk);
            let m = crypto::user_key_message("a", seq, "r", pk(i), p);
            KeyRecord {
                seq,
                recipient: "r".into(),
                signing_key: b64(pk(i)),
                prev_signing_key: p.map(b64),
                self_signature: Some(b64(&crypto::sign(&k[i], &m))),
                prev_signature: if reset { None } else { prev.map(|j| b64(&crypto::sign(&k[j], &m))) },
                reset,
                legacy: false,
            }
        };
        let chain = Chain::check("a", &[rec(1, 0, None, true), rec(2, 1, Some(0), false), rec(3, 2, Some(1), true)]).unwrap();
        let mut t = Trust::from_json("").unwrap();
        t.check("a", &chain, pk(0)).unwrap();
        t.check("a", &chain, pk(1)).unwrap();
        assert_eq!(t.pinned("a").unwrap().seq, 2);
        t.check("a", &chain, pk(0)).unwrap();
        assert!(matches!(t.check("a", &chain, pk(2)), Err(TeamError::SigningKeyChanged { .. })));
        t.accept("a", &b64(pk(2)));
        t.check("a", &chain, pk(2)).unwrap();
        // What the keys before the break signed still holds.
        t.check("a", &chain, pk(0)).unwrap();
        t.check("a", &chain, pk(1)).unwrap();
        let back = Trust::from_json(&t.to_json()).unwrap();
        assert_eq!(back, t);
        assert_eq!(Trust::from_json(r#"{"v":1,"users":{"a":["x"]},"teams":{}}"#).unwrap().pinned("a"), None);
        assert_eq!(Trust::from_json(r#"{"v":2,"users":{},"teams":{}}"#).unwrap().pinned("a"), None);
        assert!(Trust::from_json(r#"{"v":4}"#).is_err());
    }
}
