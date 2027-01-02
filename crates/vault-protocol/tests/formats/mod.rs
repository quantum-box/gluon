//! The stored files in `vectors/`, and what is in them. Every secret is a dummy.

use std::cell::Cell;
use std::path::{Path, PathBuf};
use vault_crypto::Entropy;
use vault_format::*;
use vault_platform::FileCheckpoint;
use vault_types::*;

pub const PASSWORD: &[u8] = b"dummy vector password";

pub fn stored(kind: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../vectors").join(kind)
}

/// A copy to work on, so that nothing can change the stored files.
pub struct Copied(pub tempfile::TempDir);

impl Copied {
    pub fn of(kind: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        for f in std::fs::read_dir(stored(kind)).unwrap() {
            let f = f.unwrap();
            std::fs::copy(f.path(), dir.path().join(f.file_name())).unwrap();
        }
        Self(dir)
    }
    pub fn at(&self, name: &str) -> PathBuf {
        self.0.path().join(name)
    }
    pub fn note(&self) -> FileCheckpoint {
        FileCheckpoint::new(self.at("checkpoint"))
    }
    /// Whether every stored file is still in the copy, byte for byte.
    pub fn is_untouched(&self, kind: &str) -> bool {
        std::fs::read_dir(stored(kind)).unwrap().all(|f| {
            let f = f.unwrap();
            std::fs::read(f.path()).unwrap() == std::fs::read(self.at(f.file_name().to_str().unwrap())).unwrap()
        })
    }
}

/// The same "random" bytes every time. Only for making the stored files.
pub struct Fixed(pub Cell<u64>);

impl Entropy for Fixed {
    fn fill(&self, out: &mut [u8]) -> Result<()> {
        for part in out.chunks_mut(8) {
            let n = self.0.get().wrapping_add(0x9e37_79b9_7f4a_7c15);
            self.0.set(n);
            let mut x = n;
            x = (x ^ (x >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
            x = (x ^ (x >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
            part.copy_from_slice(&(x ^ (x >> 31)).to_le_bytes()[..part.len()]);
        }
        Ok(())
    }
}

/// Everything that schema 2 added.
pub fn shelf() -> Shelf {
    let earlier = |secret: &str, until| Earlier { secret: secret.into(), until };
    let mut s = Shelf::default();
    (s.favorite, s.archived, s.tags) = (true, true, vec!["仕事".into(), "example/a".into()]);
    s.earlier = vec![earlier("dummy-before-2", 1_800_000_000), earlier("dummy-before-1", 0)];
    s
}

/// What schema 3 added: a rule with an end, here beside one from before.
pub fn ending() -> Vec<Rule> {
    let rule = |n, name: &str, allows, until| Rule { id: RuleId([n; 16]), name: name.into(), per_hour: 60, allows, until };
    let http = Http { host: "api.example.test".into(), port: 443, methods: 1, path: "/v1/me".into(), auth: Auth::Bearer, max_body: 0 };
    vec![rule(1, "ends", Allows::Http(http.clone()), Some(1_800_000_000)), rule(2, "from before", Allows::Http(http), None)]
}

/// What schema 4 added.
pub fn card() -> ItemPayload {
    let field = |name: &str, value: &str, hidden| Field { name: name.into(), value: value.into(), hidden };
    let mut p = ItemPayload::new(ItemKind::Card, "card");
    (p.username, p.secret) = ("HANAKO EXAMPLE".into(), "4242424242424242".into());
    p.fields = vec![field(part::EXPIRY, "12/30", false), field(part::SECURITY_CODE, "123", true)];
    p
}
pub fn address() -> ItemPayload {
    let names = [
        part::KANA, part::GIVEN_NAME, part::FAMILY_NAME, part::ORGANIZATION, part::POSTAL_CODE, part::REGION, part::CITY, part::LINE_1, part::LINE_2,
        part::COUNTRY, part::TELEPHONE, part::EMAIL,
    ];
    let mut p = ItemPayload::new(ItemKind::Address, "address");
    p.username = "例 花子".into();
    p.fields = names.iter().map(|n| Field { name: (*n).into(), value: format!("dummy {n}"), hidden: false }).collect();
    p
}

/// What schema 5 added: more on the shelf, a piece of a file, and a password that was made.
pub fn placed() -> Vec<ItemPayload> {
    let was = |part, name: &str, value: &str, hidden, until| Replaced { part, name: name.into(), value: value.into(), hidden, until };
    let mut login = ItemPayload::new(ItemKind::Login, "placed");
    (login.username, login.secret) = ("now@example.test".into(), "dummy-placed".into());
    login.shelf = shelf();
    let s = &mut login.shelf;
    (s.trashed, s.place, s.created, s.changed, s.binder) = (Some(1_800_000_300), "仕事用".into(), 1_800_000_000, 1_800_000_200, Some([5; 16]));
    s.replaced = vec![
        was(Part::Field, "PIN", "dummy-0", true, 1_800_000_200),
        was(Part::Notes, "", "before\n", false, 1_800_000_100),
        was(Part::Username, "", "before@example.test", false, 0),
    ];
    let mut file = ItemPayload::new(ItemKind::File, "dummy 証明書.pdf");
    file.shelf.binder = Some([5; 16]);
    file.piece = Some(Piece { file: [6; 16], index: 1, total: 2, data: (0..=255).cycle().take(3000).collect() });
    let mut made = ItemPayload::new(ItemKind::Made, "https://example.test");
    (made.secret, made.shelf.created) = ("dummy-made".into(), 1_800_000_000);
    vec![login, file, made]
}

/// What schema 6 added.
pub fn named() -> ItemPayload {
    let mut p = ItemPayload::new(ItemKind::Vault, "仕事用の保管庫");
    (p.username, p.shelf.created) = ("仕事用".into(), 1_800_000_000);
    p
}

/// Everything that version 1 can store.
pub fn contents() -> Vec<ItemPayload> {
    let mut login = ItemPayload::new(ItemKind::Login, "Example ログイン");
    login.username = "hanako@example.test".into();
    login.secret = "dummy-秘密-1".into();
    login.totp = Some(Totp { seed: (0..20).collect(), hash: TotpHash::Sha256, digits: 8, period: 60 });
    login.urls = vec![Site::exact("https://example.test/login?a=1"), Site { url: "https://b.example.test:8443".into(), whole_site: true }];
    login.notes = "line 1\nline 2\n".into();
    login.fields = vec![
        Field { name: "PIN".into(), value: "0000".into(), hidden: true },
        Field { name: "店".into(), value: "dummy".into(), hidden: false },
    ];
    login.passkeys = vec![Passkey {
        rp_id: "example.test".into(),
        credential_id: vec![7; 32],
        user_handle: vec![8; 16],
        user_name: "hanako".into(),
        private_key: [9; 32],
    }];
    let mut note = ItemPayload::new(ItemKind::Note, "メモ");
    note.notes = "x".repeat(5000); // more than the smallest padded size
    note.totp = Some(Totp { seed: vec![1], hash: TotpHash::Sha1, digits: 6, period: 30 });
    let mut token = ItemPayload::new(ItemKind::ApiToken, "Example API");
    token.secret = "dummy-token-1".into();
    token.totp = Some(Totp { seed: vec![2; 64], hash: TotpHash::Sha512, digits: 7, period: 30 });
    let http = |n: u8, auth, path: &str| Rule {
        id: RuleId([n; 16]),
        name: format!("rule {n}"),
        per_hour: 1000,
        allows: Allows::Http(Http { host: "api.example.test".into(), port: 443, methods: 63, path: path.into(), auth, max_body: 1 << 20 }),
        until: None,
    };
    // One for each method alone, by its name, or nobody would notice if the bits changed their meaning.
    let alone = |(n, method): (usize, &str)| {
        let mut rule = http(10 + n as u8, Auth::Bearer, "/v1/one");
        let Allows::Http(h) = &mut rule.allows else { unreachable!() };
        h.methods = 1 << Http::METHODS.iter().position(|m| *m == method).unwrap();
        rule.name = method.into();
        rule
    };
    token.rules = vec![http(1, Auth::Bearer, "/v1/*"), http(2, Auth::Basic, "/v1/me"), http(3, Auth::Header("X-Api-Key".into()), "/")];
    token.rules.extend(["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"].into_iter().enumerate().map(alone));
    let mut key = ItemPayload::new(ItemKind::SshKey, "Git");
    key.secret = "dummy private key".into();
    key.rules = vec![Rule { id: RuleId([4; 16]), name: "Git".into(), per_hour: 120, allows: Allows::SignGit, until: None }];
    vec![login, note, token, key]
}
