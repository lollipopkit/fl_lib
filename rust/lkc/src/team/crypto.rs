//! A team's key material, pure: what a device derives, MACs, signs and
//! verifies. Homebase stores all of it opaque (signatures it checks too).
//!
//! Encoding of every message: a domain tag ending in `\0`, a team id as its
//! 16 bytes, an epoch as `i64` big-endian, a key id as its 32 bytes, every
//! string and variable-length byte slice (including ML-DSA-65 signing keys)
//! with a `u32` big-endian length before it.
//!
//! - An epoch's key `K` is 32 random bytes. What the team syncs is age,
//!   sealed to the hybrid PQ (`mlkem768x25519`) identity [`TeamKey::identity`]
//!   derives from it.
//! - A wrap is `K` sealed (age) to a member's recipient (`age1pq1...`).
//! - An attestation is a keyed blake3 under `K` of a member's recipient and
//!   signing key: only one holding `K` can make one.
//! - A commit MAC is a keyed blake3 under the previous epoch's `K` of the new
//!   one's [`TeamKey::id`].
//! - A commit is signed (ML-DSA-65) by the admin making it, over the key id,
//!   the key id before it ([`NO_KEY`] for the first) and every member's
//!   role, recipient and signing key: the records form a chain, each
//!   committed by one of the epoch before, so one removed (who holds the
//!   last `K` and their signing key) cannot make the next even with
//!   homebase's help. A grant and an invite are signed too.
//! - An invite's link carries its secret and a 32-byte blake3 identifier of
//!   the inviter's signing key: the link is the channel apart from homebase.
//! - A member's [`fingerprint`] is what two people compare.
//!
//! Known limits: who is a member is homebase's word; a device trusts the
//! signing key it first meets for a user (then pinned, `Trust`), and the
//! chain from the first record it is shown; a member removed reads what was
//! sealed before the rotation that followed.

use std::io::{Read, Write};
use std::str::FromStr;

use age::secrecy::{ExposeSecret, SecretString};
use aws_lc_rs::signature::{KeyPair, ML_DSA_65, ML_DSA_65_SIGNING, PqdsaKeyPair, VerificationAlgorithm};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use bech32::{Bech32, Hrp};
use zeroize::Zeroizing;

/// What every symmetric key, seed, digest and MAC is.
pub const KEY_LEN: usize = 32;
/// Raw FIPS 204 ML-DSA-65 public key length in bytes.
pub const SIGNING_KEY_LEN: usize = 1952;
/// Raw FIPS 204 ML-DSA-65 signature length in bytes.
pub const SIGNATURE_LEN: usize = 3309;

const CTX_IDENTITY: &str = "lkc team v1 identity";
const CTX_ID: &str = "lkc team v1 id";
const CTX_ATTEST: &str = "lkc team v2 attest";
const CTX_COMMIT_MAC: &str = "lkc team v1 commit";
const CTX_INVITE: &str = "lkc team v1 invite";
const CTX_FINGERPRINT: &str = "lkc team v2 fingerprint";
const CTX_SIGNER: &str = "lkc team v2 signer";

const TAG_COMMIT: &[u8] = b"lkc team v2 commit\0";
const TAG_GRANT: &[u8] = b"lkc team v2 grant\0";
const TAG_INVITE: &[u8] = b"lkc team v2 invite\0";
const TAG_ROLE: &[u8] = b"lkc team v2 role\0";

/// An ML-DSA-65 signing key pair, backed by a 32-byte FIPS 204 seed.
#[derive(Clone)]
pub struct SigningKey(PqdsaKeyPair);

impl SigningKey {
    pub fn from_seed(seed: &[u8; KEY_LEN]) -> Self {
        Self(PqdsaKeyPair::from_seed(&ML_DSA_65_SIGNING, seed).expect("32-byte ML-DSA-65 seed"))
    }

    pub fn generate() -> Self {
        Self::from_seed(&random32())
    }

    pub fn seed(&self) -> Zeroizing<[u8; KEY_LEN]> {
        let raw = self.0.seed().expect("seed-backed ML-DSA-65 key");
        let mut out = Zeroizing::new([0u8; KEY_LEN]);
        out.copy_from_slice(raw.as_ref());
        out
    }

    pub fn public_key(&self) -> &[u8] {
        self.0.public_key().as_ref()
    }

    pub fn sign(&self, message: &[u8]) -> Vec<u8> {
        let mut sig = vec![0u8; SIGNATURE_LEN];
        let n = self.0.sign(message, &mut sig).expect("ML-DSA-65 sign");
        debug_assert_eq!(n, SIGNATURE_LEN);
        sig.truncate(n);
        sig
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CryptoError {
    /// Not an age file any key given opens, or not what it should hold.
    Open(String),
    /// A recipient, identity or key that does not parse.
    Malformed(String),
    /// A MAC or signature that does not verify.
    Forged(&'static str),
    /// An age file none of the keys or passphrases given opens.
    WrongKey,
}

impl std::fmt::Display for CryptoError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Open(e) => write!(f, "cannot open: {e}"),
            Self::Malformed(e) => write!(f, "malformed: {e}"),
            Self::Forged(what) => write!(f, "{what} does not verify"),
            Self::WrongKey => f.write_str("sealed to no key given"),
        }
    }
}

impl std::error::Error for CryptoError {}

pub(crate) fn random32() -> Zeroizing<[u8; KEY_LEN]> {
    let mut b = Zeroizing::new([0u8; KEY_LEN]);
    getrandom::fill(b.as_mut()).expect("the OS random source");
    b
}

/// An age hybrid PQ (`mlkem768x25519`) identity of 32 secret bytes.
fn pq_identity(secret: &[u8; KEY_LEN]) -> age::pq::Identity {
    const HRP: Hrp = Hrp::parse_unchecked("age-secret-key-pq-");
    let upper = Zeroizing::new(bech32::encode_upper::<Bech32>(HRP, secret).expect("a valid HRP"));
    age::pq::Identity::from_str(&upper).expect("32 bytes are a PQ identity")
}

/// [plain] sealed (binary age) to [recipients].
pub(crate) fn seal_to(plain: &[u8], recipients: &[&dyn age::Recipient]) -> Result<Vec<u8>, CryptoError> {
    let encryptor = age::Encryptor::with_recipients(recipients.iter().copied()).map_err(|e| CryptoError::Malformed(e.to_string()))?;
    let mut out = Vec::with_capacity(plain.len() + 2048);
    let mut w = encryptor.wrap_output(&mut out).map_err(|e| CryptoError::Malformed(e.to_string()))?;
    w.write_all(plain).and_then(|_| w.finish()).map_err(|e| CryptoError::Malformed(e.to_string()))?;
    Ok(out)
}

/// [sealed] (binary or armored age) opened with any of [identities].
pub(crate) fn open_with(sealed: &[u8], identities: &[&dyn age::Identity]) -> Result<Zeroizing<Vec<u8>>, CryptoError> {
    let reader = age::armor::ArmoredReader::new(sealed);
    // Debug, not Display: age's message for `ExcessiveWork` overflows.
    let decryptor = age::Decryptor::new(reader).map_err(|e| CryptoError::Open(format!("{e:?}")))?;
    let mut r = decryptor.decrypt(identities.iter().copied()).map_err(|e| match e {
        age::DecryptError::DecryptionFailed | age::DecryptError::NoMatchingKeys => CryptoError::WrongKey,
        e => CryptoError::Open(format!("{e:?}")),
    })?;
    let mut out = Zeroizing::new(Vec::new());
    r.read_to_end(&mut out).map_err(|e| CryptoError::Open(e.to_string()))?;
    Ok(out)
}

pub fn parse_recipient(r: &str) -> Result<age::pq::Recipient, CryptoError> {
    age::pq::Recipient::from_str(r).map_err(|e| CryptoError::Malformed(format!("recipient: {e}")))
}

/// An epoch's key.
#[derive(Clone)]
pub struct TeamKey(Zeroizing<[u8; KEY_LEN]>);

impl std::fmt::Debug for TeamKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "TeamKey({})", hex(&self.id()))
    }
}

impl TeamKey {
    pub fn generate() -> Self {
        Self(random32())
    }

    pub fn from_bytes(b: &[u8]) -> Result<Self, CryptoError> {
        let b: [u8; KEY_LEN] = b.try_into().map_err(|_| CryptoError::Open(format!("a key of {} bytes", b.len())))?;
        Ok(Self(Zeroizing::new(b)))
    }

    pub fn bytes(&self) -> &[u8; KEY_LEN] {
        &self.0
    }

    /// What names it without telling it: in every signature, and checked
    /// against every key a wrap gives.
    pub fn id(&self) -> [u8; KEY_LEN] {
        blake3::derive_key(CTX_ID, self.0.as_ref())
    }

    pub fn identity(&self) -> age::pq::Identity {
        pq_identity(&Zeroizing::new(blake3::derive_key(CTX_IDENTITY, self.0.as_ref())))
    }

    /// What the team's files and batches are sealed to.
    pub fn recipient(&self) -> String {
        self.identity().to_public().to_string()
    }

    pub fn seal(&self, plain: &[u8]) -> Result<Vec<u8>, CryptoError> {
        let r = self.identity().to_public();
        seal_to(plain, &[&r])
    }

    /// This key sealed to [recipient]: a wrap.
    pub fn wrap(&self, recipient: &str) -> Result<Vec<u8>, CryptoError> {
        let r = parse_recipient(recipient)?;
        seal_to(self.0.as_ref(), &[&r])
    }

    pub fn unwrap(wrap: &[u8], identities: &[&dyn age::Identity]) -> Result<Self, CryptoError> {
        Self::from_bytes(&open_with(wrap, identities)?)
    }

    /// [user_id]'s [recipient] and [signing_key] attested under this key.
    pub fn attest(&self, team: &[u8; 16], epoch: i64, user_id: &str, recipient: &str, signing_key: &[u8]) -> [u8; KEY_LEN] {
        let key = Zeroizing::new(blake3::derive_key(CTX_ATTEST, self.0.as_ref()));
        let mut m = Message::new(team, epoch);
        m.str(user_id).str(recipient).bytes(signing_key);
        *blake3::keyed_hash(&key, &m.0).as_bytes()
    }

    pub fn verify_attestation(&self, team: &[u8; 16], epoch: i64, user_id: &str, recipient: &str, signing_key: &[u8], mac: &[u8]) -> Result<(), CryptoError> {
        mac_eq(&self.attest(team, epoch, user_id, recipient, signing_key), mac, "an attestation")
    }

    /// The commit MAC of an epoch's [commit] message ([commit_message]),
    /// this the key of the epoch before.
    pub fn commit_mac(&self, commit: &[u8]) -> [u8; KEY_LEN] {
        let key = Zeroizing::new(blake3::derive_key(CTX_COMMIT_MAC, self.0.as_ref()));
        *blake3::keyed_hash(&key, commit).as_bytes()
    }

    pub fn verify_commit_mac(&self, commit: &[u8], mac: &[u8]) -> Result<(), CryptoError> {
        mac_eq(&self.commit_mac(commit), mac, "a commit MAC")
    }
}

/// A MAC compared in constant time.
fn mac_eq(expected: &[u8; KEY_LEN], got: &[u8], what: &'static str) -> Result<(), CryptoError> {
    let got: [u8; KEY_LEN] = got.try_into().map_err(|_| CryptoError::Forged(what))?;
    (blake3::Hash::from(*expected) == blake3::Hash::from(got)).then_some(()).ok_or(CryptoError::Forged(what))
}

pub(crate) fn hex(b: &[u8]) -> String {
    b.iter().map(|b| format!("{b:02x}")).collect()
}

/// The fields after a message's tag.
struct Message(Vec<u8>);

impl Message {
    fn new(team: &[u8; 16], epoch: i64) -> Self {
        let mut v = Vec::with_capacity(128);
        v.extend_from_slice(team);
        v.extend_from_slice(&epoch.to_be_bytes());
        Self(v)
    }

    fn tagged(tag: &[u8], team: &[u8; 16], epoch: i64) -> Self {
        let mut m = Self(tag.to_vec());
        m.raw(team).raw(&epoch.to_be_bytes());
        m
    }

    fn raw(&mut self, b: &[u8]) -> &mut Self {
        self.0.extend_from_slice(b);
        self
    }

    fn bytes(&mut self, b: &[u8]) -> &mut Self {
        self.0.extend_from_slice(&(b.len() as u32).to_be_bytes());
        self.0.extend_from_slice(b);
        self
    }

    fn str(&mut self, s: &str) -> &mut Self {
        self.bytes(s.as_bytes())
    }
}

/// A member as a commit names them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Committed {
    pub user_id: String,
    /// `owner`, `admin` or `member`.
    pub role: String,
    pub recipient: String,
    pub signing_key: Vec<u8>,
}

/// The key id before the first epoch's.
pub const NO_KEY: [u8; KEY_LEN] = [0; KEY_LEN];

/// What a commit signs: epoch [epoch]'s key [key_id], following the key
/// [prev] ([NO_KEY] for the first), by [signer], for exactly [members]
/// (sorted here by user id's bytes).
pub fn commit_message(team: &[u8; 16], epoch: i64, key_id: &[u8; KEY_LEN], prev: &[u8; KEY_LEN], signer: &str, members: &[Committed]) -> Vec<u8> {
    let mut sorted: Vec<&Committed> = members.iter().collect();
    sorted.sort_by(|a, b| a.user_id.as_bytes().cmp(b.user_id.as_bytes()));
    let mut m = Message::tagged(TAG_COMMIT, team, epoch);
    m.raw(key_id).raw(prev).str(signer).raw(&(sorted.len() as u32).to_be_bytes());
    for c in sorted {
        m.str(&c.user_id).str(&c.role).str(&c.recipient).bytes(&c.signing_key);
    }
    m.0
}

/// What two people compare to know they see the same member: [user_id]'s
/// [recipient] and [signing_key], as five groups of four hex digits.
pub fn fingerprint(user_id: &str, recipient: &str, signing_key: &[u8]) -> String {
    let mut m = Message(Vec::new());
    m.str(user_id).str(recipient).bytes(signing_key);
    let digest = blake3::derive_key(CTX_FINGERPRINT, &m.0);
    digest[..10].chunks(2).map(hex).collect::<Vec<_>>().join(" ")
}

/// Compact 32-byte identifier of a signing public key, carried in keyed invite
/// link fragments instead of the full 1952-byte ML-DSA-65 public key.
pub fn signer_id(signing_key: &[u8]) -> [u8; KEY_LEN] {
    blake3::derive_key(CTX_SIGNER, signing_key)
}

/// What a grant signs: epoch [epoch]'s key [key_id] wrapped by [signer] to
/// [user_id]'s [recipient].
pub fn grant_message(team: &[u8; 16], epoch: i64, key_id: &[u8; KEY_LEN], signer: &str, user_id: &str, recipient: &str) -> Vec<u8> {
    let mut m = Message::tagged(TAG_GRANT, team, epoch);
    m.raw(key_id).str(signer).str(user_id).str(recipient);
    m.0
}

/// Part of every keyed invite's signed bytes: never change it.
const INVITE_ROLE: &str = "member";

/// What a keyed invite signs: epoch [epoch]'s key [key_id] wrapped by
/// [signer] to the link's [recipient], for joining as a member (an admin is
/// made by a signed promotion, never by a link).
/// [INVITE_ROLE] keeps the bytes invites were signed with when they named one.
pub fn invite_message(team: &[u8; 16], epoch: i64, key_id: &[u8; KEY_LEN], signer: &str, recipient: &str) -> Vec<u8> {
    let mut m = Message::tagged(TAG_INVITE, team, epoch);
    m.raw(key_id).str(signer).str(INVITE_ROLE).str(recipient);
    m.0
}

/// What a promotion signs: at epoch [epoch] (key [key_id]), [signer] makes
/// [user_id], under their [signing_key], [role] (`admin` or `owner`). It is
/// what lets one who joined after the epoch's commit make the next.
pub fn role_message(team: &[u8; 16], epoch: i64, key_id: &[u8; KEY_LEN], signer: &str, user_id: &str, role: &str, signing_key: &[u8]) -> Vec<u8> {
    let mut m = Message::tagged(TAG_ROLE, team, epoch);
    m.raw(key_id).str(signer).str(user_id).str(role).bytes(signing_key);
    m.0
}

/// What a user's key record signs: their [seq]th keys, following
/// [prev_signing_key] (the record before's, or `None` for the first). The
/// record's own key signs it, and the key before too, unless a reset.
pub fn user_key_message(user_id: &str, seq: i64, recipient: &str, signing_key: &[u8], prev_signing_key: Option<&[u8]>) -> Vec<u8> {
    let mut m = Message(b"lkc user v2 key\0".to_vec());
    m.str(user_id).raw(&seq.to_be_bytes()).str(recipient).bytes(signing_key).bytes(prev_signing_key.unwrap_or(&[]));
    m.0
}

/// A synced write's owner: a user's id, or `team:{id}`.
fn sync_head(tag: &[u8], owner: &str, app: &str) -> Message {
    let mut m = Message(tag.to_vec());
    m.str(owner).str(app);
    m
}

/// What a file's version signs: its [name], [epoch] (0 for one's own),
/// [version] (rising per name) and the body's blake3.
pub fn sync_file_message(owner: &str, app: &str, name: &str, epoch: i64, version: i64, digest: &[u8; KEY_LEN]) -> Vec<u8> {
    let mut m = sync_head(b"lkc sync v2 file\0", owner, app);
    m.str(name).raw(&epoch.to_be_bytes()).raw(&version.to_be_bytes()).raw(digest);
    m.0
}

/// What a log batch signs: [epoch], the body's blake3, its idempotency [key].
pub fn sync_batch_message(owner: &str, app: &str, epoch: i64, digest: &[u8; KEY_LEN], key: &str) -> Vec<u8> {
    let mut m = sync_head(b"lkc sync v2 batch\0", owner, app);
    m.raw(&epoch.to_be_bytes()).raw(digest).str(key);
    m.0
}

/// What a log snapshot signs: [epoch], the [log] id (empty when none), the
/// [seq] it covers, and the body's blake3.
pub fn sync_snapshot_message(owner: &str, app: &str, epoch: i64, log: &str, seq: i64, digest: &[u8; KEY_LEN]) -> Vec<u8> {
    let mut m = sync_head(b"lkc sync v2 snapshot\0", owner, app);
    m.raw(&epoch.to_be_bytes()).str(log).raw(&seq.to_be_bytes()).raw(digest);
    m.0
}

pub fn sign(key: &SigningKey, message: &[u8]) -> Vec<u8> {
    key.sign(message)
}

/// [signature] of [message] by [signing_key] (1952-byte raw ML-DSA-65 public key).
pub fn verify(signing_key: &[u8], message: &[u8], signature: &[u8], what: &'static str) -> Result<(), CryptoError> {
    // Reject non-canonical (e.g. RFC 5280 DER) public key encodings upfront.
    if signing_key.len() != SIGNING_KEY_LEN {
        return Err(CryptoError::Malformed("a signing key".into()));
    }
    if signature.len() != SIGNATURE_LEN {
        return Err(CryptoError::Forged(what));
    }
    ML_DSA_65.verify_sig(signing_key, message, signature).map_err(|_| CryptoError::Forged(what))
}

/// An invite's secret: 32 random bytes, in the link's fragment with the
/// inviter's 32-byte [`signer_id`] (base64url, unpadded, 64 bytes), never sent
/// to homebase. The link is the channel apart from homebase, so the joiner
/// binds the inviter's signing key to it, not to homebase's word.
#[derive(Clone)]
pub struct InviteSecret {
    secret: Zeroizing<[u8; KEY_LEN]>,
    /// [`signer_id`] of the inviter's ML-DSA-65 signing key.
    pub signer: [u8; KEY_LEN],
}

impl InviteSecret {
    pub fn generate(signing_key: &[u8]) -> Self {
        Self { secret: random32(), signer: signer_id(signing_key) }
    }

    pub fn parse(fragment: &str) -> Result<Self, CryptoError> {
        let bad = || CryptoError::Malformed("an invite secret".into());
        let b = Zeroizing::new(URL_SAFE_NO_PAD.decode(fragment.trim_start_matches('#')).map_err(|_| bad())?);
        if b.len() != 2 * KEY_LEN {
            return Err(bad());
        }
        let mut secret = Zeroizing::new([0u8; KEY_LEN]);
        secret.copy_from_slice(&b[..KEY_LEN]);
        Ok(Self { secret, signer: b[KEY_LEN..].try_into().map_err(|_| bad())? })
    }

    pub fn fragment(&self) -> String {
        let mut b = Zeroizing::new(Vec::with_capacity(2 * KEY_LEN));
        b.extend_from_slice(self.secret.as_ref());
        b.extend_from_slice(&self.signer);
        URL_SAFE_NO_PAD.encode(b.as_slice())
    }

    pub fn identity(&self) -> age::pq::Identity {
        pq_identity(&Zeroizing::new(blake3::derive_key(CTX_INVITE, self.secret.as_ref())))
    }

    pub fn recipient(&self) -> String {
        self.identity().to_public().to_string()
    }
}

/// A new ML-DSA-65 signing key pair from 32 secret bytes.
pub fn signing_key(seed: &[u8; KEY_LEN]) -> SigningKey {
    SigningKey::from_seed(seed)
}

/// [identity]'s text (`AGE-SECRET-KEY-PQ-1…`).
pub fn identity_text(identity: &age::pq::Identity) -> Zeroizing<String> {
    Zeroizing::new(identity.to_string().expose_secret().to_string())
}

pub fn parse_identity(text: &str) -> Result<age::pq::Identity, CryptoError> {
    age::pq::Identity::from_str(text.trim()).map_err(|e| CryptoError::Malformed(format!("identity: {e}")))
}

/// [plain] sealed with [passphrase] (age scrypt, `log2(N)` [work]).
pub fn seal_passphrase(plain: &[u8], passphrase: &str, work: u8) -> Result<Vec<u8>, CryptoError> {
    let mut r = age::scrypt::Recipient::new(SecretString::from(passphrase.to_string()));
    r.set_work_factor(work);
    seal_to(plain, &[&r])
}

/// [sealed] opened with [passphrase], refusing a work factor above [max].
pub fn open_passphrase(sealed: &[u8], passphrase: &str, max: u8) -> Result<Zeroizing<Vec<u8>>, CryptoError> {
    let mut i = age::scrypt::Identity::new(SecretString::from(passphrase.to_string()));
    i.set_max_work_factor(max);
    open_with(sealed, &[&i])
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEAM: [u8; 16] = [7; 16];

    #[test]
    fn derivations_are_fixed() {
        let k = TeamKey::from_bytes(&[1; 32]).unwrap();
        // Pinned: a change here is a format change (a `v2`).
        assert_eq!(hex(&k.id()), hex(&blake3::derive_key("lkc team v1 id", &[1; 32])));
        assert!(k.recipient().starts_with("age1pq1"));
        assert_eq!(k.recipient().len(), 1959);
        assert_eq!(k.recipient(), TeamKey::from_bytes(&[1; 32]).unwrap().recipient());
        assert_ne!(k.recipient(), TeamKey::from_bytes(&[2; 32]).unwrap().recipient());
    }

    #[test]
    fn identity_and_recipient_parsing_requires_pq() {
        let pq = age::pq::Identity::generate();
        let pq_text = identity_text(&pq);
        let pq_pub = pq.to_public().to_string();
        assert_eq!(parse_identity(&pq_text).unwrap().to_public().to_string(), pq_pub);
        assert_eq!(parse_recipient(&pq_pub).unwrap().to_string(), pq_pub);

        // Classical X25519 and malformed / wrong-case PQ inputs must be rejected.
        let classic_pub = bech32::encode::<Bech32>(Hrp::parse_unchecked("age"), &[0x11; 32]).unwrap();
        let classic_sec = bech32::encode_upper::<Bech32>(Hrp::parse_unchecked("age-secret-key-"), &[0x11; 32]).unwrap();
        assert!(parse_recipient(&classic_pub).is_err());
        assert!(parse_identity(&classic_sec).is_err());
        assert!(parse_identity("AGE-SECRET-KEY-PQ-bad").is_err());
        assert!(parse_identity(&pq_text.to_lowercase()).is_err());
        assert!(parse_recipient("age1pq1bad").is_err());
        assert!(parse_recipient(&pq_pub.to_uppercase()).is_err());
    }

    #[test]
    fn seal_and_wrap_round_trip() {
        let k = TeamKey::generate();
        let sealed = k.seal(b"hello").unwrap();
        assert!(sealed.starts_with(b"age-encryption.org/v1\n-> mlkem768x25519 "));
        assert_eq!(&open_with(&sealed, &[&k.identity()]).unwrap()[..], b"hello");

        let member = age::pq::Identity::generate();
        let wrap = k.wrap(&member.to_public().to_string()).unwrap();
        assert!(wrap.len() <= 4096, "pq wrap len {}", wrap.len());
        assert_eq!(TeamKey::unwrap(&wrap, &[&member]).unwrap().id(), k.id());
        let other = age::pq::Identity::generate();
        assert!(TeamKey::unwrap(&wrap, &[&other]).is_err());
    }

    #[test]
    fn macs_bind_every_field() {
        let k = TeamKey::generate();
        let sk = [5; SIGNING_KEY_LEN];
        let mac = k.attest(&TEAM, 3, "u1", "age1x", &sk);
        k.verify_attestation(&TEAM, 3, "u1", "age1x", &sk, &mac).unwrap();
        assert!(k.verify_attestation(&TEAM, 4, "u1", "age1x", &sk, &mac).is_err());
        assert!(k.verify_attestation(&TEAM, 3, "u2", "age1x", &sk, &mac).is_err());
        assert!(k.verify_attestation(&TEAM, 3, "u1", "age1x", &[6; SIGNING_KEY_LEN], &mac).is_err());
        // Length prefixes: moving a byte between fields changes the MAC.
        assert_ne!(k.attest(&TEAM, 3, "u1a", "ge1x", &sk), mac);
        assert!(TeamKey::generate().verify_attestation(&TEAM, 3, "u1", "age1x", &sk, &mac).is_err());

        let cm = k.commit_mac(b"commit 4");
        k.verify_commit_mac(b"commit 4", &cm).unwrap();
        assert!(k.verify_commit_mac(b"commit 5", &cm).is_err());
        assert!(k.verify_commit_mac(b"commit 4", &cm[..31]).is_err());
    }

    #[test]
    fn commit_message_is_canonical() {
        let a = Committed { user_id: "b".into(), role: "member".into(), recipient: "age1b".into(), signing_key: vec![2; SIGNING_KEY_LEN] };
        let b = Committed { user_id: "a".into(), role: "owner".into(), recipient: "age1a".into(), signing_key: vec![1; SIGNING_KEY_LEN] };
        let id = [9; 32];
        let m1 = commit_message(&TEAM, 1, &id, &NO_KEY, "a", &[a.clone(), b.clone()]);
        assert_eq!(m1, commit_message(&TEAM, 1, &id, &NO_KEY, "a", &[b.clone(), a.clone()]));
        assert_ne!(m1, commit_message(&TEAM, 1, &id, &[8; 32], "a", &[b.clone(), a.clone()]));
        let mut expected = b"lkc team v2 commit\0".to_vec();
        expected.extend_from_slice(&TEAM);
        expected.extend_from_slice(&1i64.to_be_bytes());
        expected.extend_from_slice(&id);
        expected.extend_from_slice(&NO_KEY);
        expected.extend_from_slice(&[0, 0, 0, 1, b'a', 0, 0, 0, 2]);
        for (u, r, k, sk_byte) in [("a", "owner", "age1a", 1u8), ("b", "member", "age1b", 2u8)] {
            for s in [u, r, k] {
                expected.extend_from_slice(&(s.len() as u32).to_be_bytes());
                expected.extend_from_slice(s.as_bytes());
            }
            expected.extend_from_slice(&(SIGNING_KEY_LEN as u32).to_be_bytes());
            expected.extend_from_slice(&vec![sk_byte; SIGNING_KEY_LEN]);
        }
        assert_eq!(m1, expected);
    }

    /// Homebase's own expectations (`homebase-db` `team::tests::signed_messages`).
    #[test]
    fn messages_match_homebase() {
        let mut team = [0u8; 16];
        team[15] = 1;
        let m = grant_message(&team, 2, &[3; 32], "a", "bc", "r");
        let mut want = b"lkc team v2 grant\0".to_vec();
        want.extend_from_slice(&team);
        want.extend_from_slice(&2i64.to_be_bytes());
        want.extend_from_slice(&[3; 32]);
        for s in ["a", "bc", "r"] {
            want.extend_from_slice(&(s.len() as u32).to_be_bytes());
            want.extend_from_slice(s.as_bytes());
        }
        assert_eq!(m, want);
        let sk5 = vec![5u8; SIGNING_KEY_LEN];
        let c = commit_message(&team, 2, &[3; 32], &[4; 32], "a", &[Committed { user_id: "a".into(), role: "owner".into(), recipient: "r".into(), signing_key: sk5.clone() }]);
        let mut want = b"lkc team v2 commit\0".to_vec();
        want.extend_from_slice(&team);
        want.extend_from_slice(&2i64.to_be_bytes());
        want.extend_from_slice(&[3; 32]);
        want.extend_from_slice(&[4; 32]);
        want.extend_from_slice(b"\0\0\0\x01a\0\0\0\x01\0\0\0\x01a\0\0\0\x05owner\0\0\0\x01r");
        want.extend_from_slice(&(SIGNING_KEY_LEN as u32).to_be_bytes());
        want.extend_from_slice(&sk5);
        assert_eq!(c, want);
        let r = role_message(&team, 2, &[3; 32], "a", "b", "admin", &sk5);
        let mut want = b"lkc team v2 role\0".to_vec();
        want.extend_from_slice(&team);
        want.extend_from_slice(&2i64.to_be_bytes());
        want.extend_from_slice(&[3; 32]);
        want.extend_from_slice(b"\0\0\0\x01a\0\0\0\x01b\0\0\0\x05admin");
        want.extend_from_slice(&(SIGNING_KEY_LEN as u32).to_be_bytes());
        want.extend_from_slice(&sk5);
        assert_eq!(r, want);

        let inv = invite_message(&team, 2, &[3; 32], "a", "r");
        let mut want = b"lkc team v2 invite\0".to_vec();
        want.extend_from_slice(&team);
        want.extend_from_slice(&2i64.to_be_bytes());
        want.extend_from_slice(&[3; 32]);
        want.extend_from_slice(b"\0\0\0\x01a\0\0\0\x06member\0\0\0\x01r");
        assert_eq!(inv, want);

        let uk_none = user_key_message("u", 1, "r", &sk5, None);
        let mut want = b"lkc user v2 key\0".to_vec();
        want.extend_from_slice(b"\0\0\0\x01u");
        want.extend_from_slice(&1i64.to_be_bytes());
        want.extend_from_slice(b"\0\0\0\x01r");
        want.extend_from_slice(&(SIGNING_KEY_LEN as u32).to_be_bytes());
        want.extend_from_slice(&sk5);
        want.extend_from_slice(&0u32.to_be_bytes());
        assert_eq!(uk_none, want);

        let sk6 = vec![6u8; SIGNING_KEY_LEN];
        let uk_some = user_key_message("u", 2, "r", &sk5, Some(&sk6));
        let mut want = b"lkc user v2 key\0".to_vec();
        want.extend_from_slice(b"\0\0\0\x01u");
        want.extend_from_slice(&2i64.to_be_bytes());
        want.extend_from_slice(b"\0\0\0\x01r");
        want.extend_from_slice(&(SIGNING_KEY_LEN as u32).to_be_bytes());
        want.extend_from_slice(&sk5);
        want.extend_from_slice(&(SIGNING_KEY_LEN as u32).to_be_bytes());
        want.extend_from_slice(&sk6);
        assert_eq!(uk_some, want);

        let d = [9u8; 32];
        let sf = sync_file_message("o", "a", "n", 3, 7, &d);
        let mut want = b"lkc sync v2 file\0".to_vec();
        want.extend_from_slice(b"\0\0\0\x01o\0\0\0\x01a\0\0\0\x01n");
        want.extend_from_slice(&3i64.to_be_bytes());
        want.extend_from_slice(&7i64.to_be_bytes());
        want.extend_from_slice(&d);
        assert_eq!(sf, want);

        let sb = sync_batch_message("o", "a", 3, &d, "k");
        let mut want = b"lkc sync v2 batch\0".to_vec();
        want.extend_from_slice(b"\0\0\0\x01o\0\0\0\x01a");
        want.extend_from_slice(&3i64.to_be_bytes());
        want.extend_from_slice(&d);
        want.extend_from_slice(b"\0\0\0\x01k");
        assert_eq!(sb, want);

        let ss = sync_snapshot_message("o", "a", 3, "l", 42, &d);
        let mut want = b"lkc sync v2 snapshot\0".to_vec();
        want.extend_from_slice(b"\0\0\0\x01o\0\0\0\x01a");
        want.extend_from_slice(&3i64.to_be_bytes());
        want.extend_from_slice(b"\0\0\0\x01l");
        want.extend_from_slice(&42i64.to_be_bytes());
        want.extend_from_slice(&d);
        assert_eq!(ss, want);
    }

    /// Cross-repo ML-DSA-65 key derivation & canonical message verification
    /// (`homebase-db` `team::tests::vectors`), seed `[1; 32]`.
    #[test]
    fn signatures_match_homebase() {
        let k1 = signing_key(&[1; 32]);
        let k2 = signing_key(&[2; 32]);
        assert_eq!(k1.public_key().len(), SIGNING_KEY_LEN);
        assert_eq!(k1.public_key(), signing_key(&[1; 32]).public_key());
        assert_ne!(k1.public_key(), k2.public_key());

        assert_eq!(blake3::hash(k1.public_key()).to_hex().as_str(), "177c577d91cf59f1008512a5960e280ffc1889d74e10966fa6d6b9d12fbecc3c");
        assert_eq!(blake3::hash(k2.public_key()).to_hex().as_str(), "24f6e6fd930a9d10680705972cf647232e1a63d8ce9ad28298b800205185a6b6");

        let digest = *blake3::hash(b"hello").as_bytes();
        let owner = "team:00000000-0000-0000-0000-000000000001";
        let recipient = TeamKey::from_bytes(&[1; 32]).unwrap().recipient();
        let messages = [
            user_key_message("user-1", 1, &recipient, k1.public_key(), None),
            user_key_message("user-1", 2, &recipient, k1.public_key(), Some(k2.public_key())),
            sync_file_message(owner, "serverbox", "backup.age", 3, 7, &digest),
            sync_batch_message(owner, "serverbox", 3, &digest, "idem-key-0000001"),
            sync_snapshot_message(owner, "serverbox", 3, "0198a4b2-6f1c-7d2e-9a3b-4c5d6e7f8091", 42, &digest),
            sync_snapshot_message(owner, "serverbox", 3, "", 42, &digest),
        ];
        let want_b3 = [
            "31c2d4f709818723767a90ba017c77c1585d7991c484fb98eb1746381a6d5980",
            "331900e3f1aa8c0592c2fb2056564f7f69c922d18e4b5d4a999b18f8be525408",
            "e2a3e3ea4423bbd40b0f9d38af7937dd00d9062bcc08087060547fa415a64df5",
            "0a8e630efd4a5968e11d13d4e11fc70034474851d05e6c07aa08b57e2a63baac",
            "75031be4a41ff1ef7afba010931f459e45b11f0023bd90d173f111ce10466b7c",
            "755f7c5ebe60b3045898e43af8c66dcc1f2fe15f8b5226948eb91c1f8c504486",
        ];
        for (m, want) in messages.iter().zip(want_b3) {
            assert_eq!(blake3::hash(m).to_hex().as_str(), want);
            let sig = sign(&k1, m);
            assert_eq!(sig.len(), SIGNATURE_LEN);
            verify(k1.public_key(), m, &sig, "vector").unwrap();
            assert!(verify(k2.public_key(), m, &sig, "vector").is_err());
        }
    }

    #[test]
    fn fingerprints_bind_every_field() {
        let f = fingerprint("u", "age1u", &[1; SIGNING_KEY_LEN]);
        assert_eq!(f.len(), 24);
        assert_ne!(f, fingerprint("u", "age1u", &[2; SIGNING_KEY_LEN]));
        assert_ne!(f, fingerprint("u", "age1v", &[1; SIGNING_KEY_LEN]));
    }

    #[test]
    fn signatures_verify_strictly() {
        let sk = SigningKey::generate();
        let pk = sk.public_key();
        let m = grant_message(&TEAM, 2, &[3; 32], "admin", "u", "age1u");
        let sig = sign(&sk, &m);
        assert_eq!(sig.len(), SIGNATURE_LEN);
        verify(pk, &m, &sig, "a grant").unwrap();
        let other = grant_message(&TEAM, 2, &[3; 32], "admin", "u", "age1v");
        assert!(verify(pk, &other, &sig, "a grant").is_err());
        // Non-canonical key (short or RFC 5280 DER) / signature lengths are refused.
        assert!(matches!(verify(&[1; 32], &m, &sig, "a grant"), Err(CryptoError::Malformed(_))));
        let der = aws_lc_rs::encoding::AsDer::as_der(sk.0.public_key()).unwrap();
        assert_ne!(der.as_ref().len(), SIGNING_KEY_LEN);
        assert!(matches!(verify(der.as_ref(), &m, &sig, "a grant"), Err(CryptoError::Malformed(_))));
        assert!(matches!(verify(pk, &m, &sig[..SIGNATURE_LEN - 1], "a grant"), Err(CryptoError::Forged(_))));
        assert_ne!(m, invite_message(&TEAM, 2, &[3; 32], "admin", "age1u"));
    }

    #[test]
    fn invite_secret_round_trips() {
        let sk = SigningKey::generate();
        let s = InviteSecret::generate(sk.public_key());
        let f = s.fragment();
        assert_eq!(f.len(), 86);
        let back = InviteSecret::parse(&format!("#{f}")).unwrap();
        assert_eq!((back.recipient(), back.signer), (s.recipient(), signer_id(sk.public_key())));
        assert!(InviteSecret::parse("short").is_err());
    }

    #[test]
    fn passphrase_round_trips() {
        let sealed = seal_passphrase(b"x", "pw", 10).unwrap();
        assert_eq!(&open_passphrase(&sealed, "pw", 20).unwrap()[..], b"x");
        assert!(open_passphrase(&sealed, "no", 20).is_err());
        assert!(open_passphrase(&sealed, "pw", 9).is_err());
    }
}
