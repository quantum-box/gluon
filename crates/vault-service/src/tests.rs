use super::*;
use std::time::Instant;

mod kept;

const PASSWORD: &str = "dummy-master-password-for-tests";
const OTHER: &str = "another-dummy-password-entirely";
const NO_PATCH: [Option<&str>; 5] = [None; 5];

struct Bed {
    dir: tempfile::TempDir,
    service: Arc<Service>,
    handle: u64,
}

fn write(f: impl FnOnce(&mut Writer)) -> Reply {
    let mut w = Writer::with_capacity(4096);
    f(&mut w);
    w.finish()
}

impl Bed {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let mut bed = Self { dir, service: Arc::default(), handle: 0 };
        assert_eq!(bed.open(), 0);
        bed.call(Op::Create, |w| _ = w.array(2).text(PASSWORD).u64(0)).unwrap();
        bed
    }
    fn folder(&self) -> String {
        self.dir.path().join("v").to_str().unwrap().into()
    }
    /// Where the vault in use is stored.
    fn place(&self) -> PathBuf {
        let root = PathBuf::from(self.folder());
        let current = std::fs::read_to_string(root.join("current")).unwrap();
        root.join("vaults").join(current)
    }
    fn close(&self) {
        self.call(Op::Close, |w| _ = w.array(0)).unwrap();
    }
    fn rescuable(&self) -> Vec<(Vec<u8>, bool)> {
        let b = self.call(Op::ListRescuable, |w| _ = w.array(0)).unwrap();
        let mut r = Reader::new(&b, MESSAGE_MAX).unwrap();
        (0..r.array(100).unwrap())
            .map(|_| {
                assert_eq!(r.array(3).unwrap(), 3);
                let place = r.bytes(16).unwrap().to_vec();
                assert!(r.u64().unwrap() > 1_700_000_000);
                (place, r.u64().unwrap() == 1)
            })
            .collect()
    }
    fn examine(&self, place: &[u8], password: &str) -> Outcome<(u64, u64)> {
        let b = self.call(Op::Examine, |w| _ = w.array(3).bytes(place).u64(1).text(password))?;
        let mut r = Request::new(&b)?;
        r.tuple(3)?;
        let (items, lost) = (r.u64()?, r.u64()?);
        assert_eq!(lost, 0);
        Ok((items, r.u64()?))
    }
    fn restore(&self, file: &str, set_aside: u64) -> Outcome<()> {
        self.call(Op::Restore, |w| _ = w.array(5).text(file).u64(1).text(PASSWORD).text(OTHER).u64(set_aside)).map(|_| ())
    }
    fn backup(&self, session: u64) -> String {
        let file = self.dir.path().join("backup").to_str().unwrap().to_owned();
        self.call(Op::Backup, |w| _ = w.array(4).u64(session).text(&file).u64(1).text(PASSWORD)).unwrap();
        file
    }
    fn rescue(&self, place: &[u8], password: &str) -> Outcome<()> {
        self.call(Op::Rescue, |w| _ = w.array(4).bytes(place).u64(1).text(password).text(OTHER)).map(|_| ())
    }
    fn open(&mut self) -> u64 {
        let folder = self.folder();
        let b = self.call(Op::Open, |w| _ = w.array(2).text(&folder).text("")).unwrap();
        let mut r = Request::new(&b).ok().unwrap();
        r.tuple(2).unwrap();
        self.handle = r.u64().unwrap();
        r.u64().unwrap()
    }
    fn call(&self, op: Op, f: impl FnOnce(&mut Writer)) -> Outcome<Reply> {
        self.service.call(self.handle, op as u32, &write(f))
    }
    fn unlock_with(&self, route: u64, secret: &str) -> Outcome<u64> {
        let b = self.call(Op::Unlock, |w| _ = w.array(2).u64(route).text(secret))?;
        let mut r = Request::new(&b)?;
        r.tuple(2)?;
        r.u64()
    }
    fn unlock(&self) -> u64 {
        self.unlock_with(1, PASSWORD).unwrap()
    }
    /// Title, username, secret, one-time code, notes; everything else unchanged.
    fn add(&self, s: u64, request: [u8; 16], patch: [Option<&str>; 5]) -> Outcome<([u8; 16], [u8; 16])> {
        let b = self.call(Op::Add, |w| {
            w.array(4).u64(s).bytes(&request).u64(1);
            simple(w, patch);
        })?;
        let mut r = Request::new(&b)?;
        r.tuple(3)?;
        Ok((r.id()?, r.id()?))
    }
    fn text(&self, op: Op, f: impl FnOnce(&mut Writer)) -> Outcome<String> {
        let b = self.call(op, f)?;
        let mut r = Request::new(&b)?;
        r.array(2)?;
        Ok(r.text(MESSAGE_MAX)?.into())
    }
    fn reveal(&self, s: u64, item: [u8; 16], part: u64, index: u64) -> Outcome<String> {
        self.text(Op::Reveal, |w| _ = w.array(4).u64(s).bytes(&item).u64(part).u64(index))
    }
}

fn optional(w: &mut Writer, t: Option<&str>) {
    w.array(t.iter().len());
    if let Some(t) = t {
        w.text(t);
    }
}

fn simple(w: &mut Writer, [title, user, secret, code, notes]: [Option<&str>; 5]) {
    w.array(8);
    for t in [title, user, secret, code] {
        optional(w, t);
    }
    w.array(0);
    optional(w, notes);
    w.array(0).array(0);
}

#[test]
fn a_vault_is_made_used_and_reopened() {
    let mut bed = Bed::new();
    let s = bed.unlock();
    let (item, base) = bed.add(s, [1; 16], [Some("CANARY-title"), Some("me"), Some("CANARY-secret"), Some("JBSWY3DPEHPK3PXP"), Some("CANARY-note")]).unwrap();
    assert_eq!(bed.add(s, [1; 16], [Some("CANARY-title"), Some("me"), Some("CANARY-secret"), Some("JBSWY3DPEHPK3PXP"), Some("CANARY-note")]).unwrap(), (item, base));
    assert_eq!(bed.reveal(s, item, 1, 0).unwrap(), "CANARY-secret");
    assert_eq!(bed.reveal(s, item, 2, 0).unwrap(), "CANARY-note");
    assert_eq!(bed.reveal(s, item, 3, 0), Err(Code::NotFound));
    assert_eq!(bed.text(Op::OneTimeCode, |w| _ = w.array(3).u64(s).bytes(&item).u64(59)).unwrap().len(), 6);

    let listed = bed.call(Op::List, |w| _ = w.array(1).u64(s)).unwrap();
    let has = |needle: &[u8]| listed.windows(needle.len()).any(|w| w == needle);
    assert!(has(b"CANARY-title") && !has(b"CANARY-secret") && !has(b"CANARY-note") && !has(b"Hello!"));

    // Changing one thing leaves the rest alone.
    let edit = |request: u8, base: [u8; 16]| {
        bed.call(Op::Edit, |w| {
            w.array(5).u64(s).bytes(&[request; 16]).bytes(&item).bytes(&base);
            simple(w, [Some("new title"), None, None, None, None]);
        })
    };
    let b = edit(2, base).unwrap();
    assert_eq!(edit(3, base).err(), Some(Code::RevisionConflict));
    assert_eq!(bed.reveal(s, item, 1, 0).unwrap(), "CANARY-secret");
    let mut r = Request::new(&b).ok().unwrap();
    r.tuple(3).unwrap();
    let now = (r.id().unwrap(), r.id().unwrap()).1;

    bed.call(Op::Close, |w| _ = w.array(0)).unwrap();
    assert_eq!(bed.reveal(s, item, 1, 0), Err(Code::SessionExpired));
    assert_eq!(bed.open(), 1);
    assert_eq!(bed.reveal(s, item, 1, 0), Err(Code::SessionExpired));
    let s = bed.unlock();
    assert_eq!(bed.reveal(s, item, 1, 0).unwrap(), "CANARY-secret");
    bed.call(Op::Delete, |w| _ = w.array(4).u64(s).bytes(&[4; 16]).bytes(&item).bytes(&now)).unwrap();
    assert_eq!(bed.reveal(s, item, 1, 0), Err(Code::NotFound));
}

type NewField<'a> = (&'a str, Option<u64>, Option<&'a str>);

/// A patch that only replaces the extra fields.
fn fields(w: &mut Writer, fields: &[NewField<'_>]) {
    w.array(8).array(0).array(0).array(0).array(0).array(0).array(0).array(1).array(fields.len());
    for (name, from, value) in fields {
        w.array(4).text(name).u64(1).array(from.iter().len());
        if let Some(i) = from {
            w.u64(*i);
        }
        optional(w, *value);
    }
    w.array(0);
}

#[test]
fn fields_keep_their_hidden_values_when_moved_or_renamed() {
    let bed = Bed::new();
    let s = bed.unlock();
    let id = |b: &Reply, second: bool| {
        let mut r = Request::new(b).ok().unwrap();
        r.tuple(3).unwrap();
        let both = (r.id().unwrap(), r.id().unwrap());
        if second { both.1 } else { both.0 }
    };
    let b = bed.call(Op::Add, |w| {
        w.array(4).u64(s).bytes(&[1; 16]).u64(1);
        fields(w, &[("a", None, Some("A")), ("b", None, Some("B"))]);
    });
    let b = b.unwrap();
    let (item, base) = (id(&b, false), id(&b, true));
    let edit = |request: u8, base: [u8; 16], f: &[NewField<'_>]| {
        bed.call(Op::Edit, |w| {
            w.array(5).u64(s).bytes(&[request; 16]).bytes(&item).bytes(&base);
            fields(w, f);
        })
    };
    for bad in [&[("x", Some(2), None)][..], &[("x", Some(0), None), ("y", Some(0), None)], &[("x", None, None)], &[("x", Some(0), Some("v"))]] {
        assert_eq!(edit(9, base, bad).err(), Some(Code::BadRequest));
    }
    edit(2, base, &[("second", Some(1), None), ("new", None, Some("N")), ("first", Some(0), None)]).unwrap();
    assert_eq!([0, 1, 2].map(|i| bed.reveal(s, item, 3, i).unwrap()), ["B", "N", "A"]);
}

#[test]
fn removing_a_passkey_takes_the_right_one() {
    let key = |n: u8| Passkey { rp_id: "a.test".into(), credential_id: vec![n; 16], user_handle: vec![n], user_name: "u".into(), private_key: [n; 32] };
    let apply = |gone: &[u64]| {
        let mut p = ItemPayload::new(ItemKind::Login, "t");
        p.passkeys = (0..4).map(key).collect();
        let b = write(|w| {
            simple(w, NO_PATCH);
        });
        let b = [&b[..b.len() - 1], &write(|w| {
            w.array(gone.len());
            gone.iter().for_each(|i| _ = w.u64(*i));
        })].concat();
        change(&mut Request::new(&b).ok().unwrap(), &mut p).map(|()| p.passkeys.iter().map(|k| k.private_key[0]).collect::<Vec<_>>())
    };
    assert_eq!(apply(&[]), Ok(vec![0, 1, 2, 3]));
    assert_eq!(apply(&[2, 0]), Ok(vec![1, 3]));
    assert_eq!(apply(&[1, 1]), Ok(vec![0, 2, 3]));
    assert_eq!(apply(&[4]), Err(Code::BadRequest));
}

/// What the owner is shown and what is compared with a page must come from the same reading.
#[test]
fn an_address_is_read_in_one_way_and_a_useless_one_is_not_saved() {
    let bed = Bed::new();
    let origin = |url: &str| {
        let b = bed.call(Op::SiteOrigin, |w| _ = w.array(1).text(url)).unwrap();
        let mut r = Request::new(&b).unwrap();
        r.tuple(1).unwrap();
        r.some(|r| r.text(300).map(String::from)).unwrap()
    };
    assert_eq!(origin("https://evil.test\\@bank.test/").as_deref(), Some("https://evil.test"));
    assert_eq!(origin("https:evil.test").as_deref(), Some("https://evil.test"));
    assert_eq!(origin("https://me@bank.test"), None);
    let s = bed.unlock();
    let add = |id: u8, url: &str, whole: u64| {
        bed.call(Op::Add, |w| {
            w.array(4).u64(s).bytes(&[id; 16]).u64(1).array(8).array(1).text("t").array(0).array(0).array(0);
            w.array(1).array(1).array(2).text(url).u64(whole);
            w.array(0).array(0).array(0);
        })
        .err()
    };
    for (url, whole) in [("example.com", 0), ("http://example.com", 0), ("https://me@bank.test", 0), ("https://co.uk", 1)] {
        assert_eq!(add(1, url, whole), Some(Code::BadSite), "{url}");
    }
    assert_eq!((add(2, "https://co.uk", 0), add(3, "http://localhost:3000", 0)), (None, None));

    // One that an import brought may stay when something else is changed.
    let mut p = ItemPayload::new(ItemKind::Login, "imported");
    p.urls = vec![Site::exact("router.local")];
    let edit = |p: &mut ItemPayload, urls: &[&str]| {
        let b = write(|w| {
            w.array(8).array(0).array(0).array(0).array(0).array(1).array(urls.len());
            for u in urls {
                w.array(2).text(u).u64(0);
            }
            w.array(0).array(0).array(0);
        });
        change(&mut Request::new(&b).unwrap(), p)
    };
    assert_eq!(edit(&mut p, &["https://a.test", "router.local"]), Ok(()));
    assert_eq!(edit(&mut p, &["other.local"]), Err(Code::BadSite));
}

/// Title and saved origin of what may be used at a page.
fn found(bed: &Bed, s: u64, wanted: u64, named: u64, page: &str) -> Outcome<Vec<(String, String)>> {
    let b = bed.call(Op::Match, |w| _ = w.array(4).u64(s).u64(wanted).u64(named).text(page))?;
    let mut r = Request::new(&b)?;
    let n = r.array(100)?;
    (0..n)
        .map(|_| {
            r.tuple(5)?;
            let (_, _, title) = (r.id()?, r.id()?, r.text(100)?.to_owned());
            assert_eq!(r.text(100)?, "me");
            Ok((title, r.text(300)?.to_owned()))
        })
        .collect()
}

#[test]
fn a_card_and_an_address_fit_every_page_and_say_so() {
    let bed = Bed::new();
    let s = bed.unlock();
    let mut base = HashMap::new();
    for (id, kind, title, secret, fields) in [
        (1u8, 5u64, "card", "4111 1111 1111 1111", &[("cc-exp", "12/30"), ("cc-csc", "123")][..]),
        (2, 5, "empty card", "", &[("cc-exp", "12/30")]),
        (3, 6, "home", "", &[("postal-code", "100-0001"), ("tel", "03-1234-5678")]),
        (4, 1, "login", "CANARY-login", &[]),
    ] {
        let b = bed.call(Op::Add, |w| {
            w.array(4).u64(s).bytes(&[id; 16]).u64(kind).array(8);
            for t in [title, "me", secret, ""] {
                w.array(1).text(t);
            }
            w.array(0).array(0).array(1).array(fields.len());
            for (name, value) in fields {
                w.array(4).text(name).u64(1).array(0).array(1).text(value);
            }
            w.array(0);
        });
        let b = b.unwrap();
        let mut r = Request::new(&b).unwrap();
        r.tuple(3).unwrap();
        r.id().unwrap();
        base.insert(id, r.id().unwrap());
    }
    let own = |t: &str| vec![(t.to_owned(), String::new())];
    for page in ["https://example.com", "https://shop.test/pay", "http://localhost:3000"] {
        assert_eq!(found(&bed, s, 3, 1, page).unwrap(), own("card"), "a card without a number is of no use");
        assert_eq!(found(&bed, s, 4, 1, page).unwrap(), own("home"));
    }
    for page in ["http://example.com", "null", "https://me@example.com"] {
        assert_eq!(found(&bed, s, 3, 1, page).err(), Some(Code::BadSite), "{page}");
    }
    let fill = |wanted: u64, item: u8| -> Outcome<HashMap<String, String>> {
        let b = bed.call(Op::Fill, |w| _ = w.array(7).u64(s).u64(wanted).u64(1).text("https://example.com").bytes(&[item; 16]).bytes(&base[&item]).u64(59))?;
        let mut r = Request::new(&b)?;
        (0..r.array(100)?)
            .map(|_| {
                r.tuple(2)?;
                Ok((r.text(100)?.to_owned(), r.text(300)?.to_owned()))
            })
            .collect()
    };
    let card = fill(3, 1).unwrap();
    for (name, value) in [("cc-number", "4111111111111111"), ("cc-name", "me"), ("cc-exp-month", "12"), ("cc-exp-year", "2030"), ("cc-csc", "123")] {
        assert_eq!(card.get(name).map(String::as_str), Some(value), "{name}");
    }
    let home = fill(4, 3).unwrap();
    assert_eq!((home["name"].as_str(), home["postal-code"].as_str()), ("me", "100-0001"));
    for (wanted, item) in [(3, 2), (3, 3), (3, 4), (4, 1), (4, 4), (1, 1), (1, 3)] {
        assert_eq!(fill(wanted, item).err(), Some(Code::NotFound), "{wanted} {item}");
    }
}

#[test]
fn an_item_is_filled_only_into_its_own_pages() {
    let bed = Bed::new();
    let s = bed.unlock();
    let mut base = HashMap::new();
    let mut add = |id: u8, kind: u64, title: &str, secret: &str, code: &str, url: &str, whole: u64| {
        let b = bed.call(Op::Add, |w| {
            w.array(4).u64(s).bytes(&[id; 16]).u64(kind).array(8);
            for t in [title, "me", secret, code] {
                w.array(1).text(t);
            }
            w.array(1).array(1).array(2).text(url).u64(whole);
            w.array(0).array(0).array(0);
        });
        let b = b.unwrap();
        let mut r = Request::new(&b).unwrap();
        r.tuple(3).unwrap();
        assert_eq!(r.id().unwrap(), [id; 16]);
        base.insert(id, r.id().unwrap());
    };
    add(1, 1, "exact", "CANARY-one", "JBSWY3DPEHPK3PXP", "https://example.com/login", 0);
    add(2, 1, "whole", "CANARY-two", "", "https://login.example.com", 1);
    add(3, 1, "local", "CANARY-local", "", "http://localhost:3000", 0);
    add(4, 3, "token", "CANARY-token", "JBSWY3DPEHPK3PXP", "https://example.com", 0);
    add(5, 1, "empty", "", "", "https://example.com", 0);

    let titles = |wanted, named, page: &str| -> Vec<(String, String)> {
        let mut all = found(&bed, s, wanted, named, page).unwrap();
        all.sort();
        all
    };
    let pair = |a: &str, b: &str| (a.to_owned(), b.to_owned());
    let both = vec![pair("exact", "https://example.com"), pair("whole", "https://login.example.com")];
    assert_eq!(titles(1, 1, "https://EXAMPLE.com/other?x"), both);
    assert_eq!(titles(1, 2, "example.com"), both, "a host alone is taken for https");
    assert_eq!(titles(2, 1, "https://example.com"), both[..1]);
    assert_eq!(titles(1, 1, "https://a.example.com"), both[1..]);
    assert_eq!(titles(1, 1, "http://localhost:3000"), [pair("local", "http://localhost:3000")]);

    let fill = |wanted: u64, named: u64, page: &str, item: [u8; 16], base: [u8; 16]| -> Outcome<(String, Option<String>)> {
        let b = bed.call(Op::Fill, |w| _ = w.array(7).u64(s).u64(wanted).u64(named).text(page).bytes(&item).bytes(&base).u64(59))?;
        let mut r = Request::new(&b)?;
        r.tuple(2)?;
        Ok((r.text(100)?.into(), if wanted == 1 { Some(r.text(100)?.into()) } else { None }))
    };
    assert_eq!(fill(1, 1, "https://example.com", [1; 16], base[&1]).unwrap(), ("me".into(), Some("CANARY-one".into())));
    assert_eq!(fill(1, 2, "example.com", [2; 16], base[&2]).unwrap().1.as_deref(), Some("CANARY-two"));
    assert_eq!(fill(2, 1, "https://example.com", [1; 16], base[&1]).unwrap().0.len(), 6);

    // The caller knows the item and its revision, and still gets it nowhere else.
    for page in [
        "https://example.com.evil.test", "https://evil.test/https://example.com", "https://evil.test\\@example.com", "https://example.com:444",
        "https://ex\u{430}mple.com", "https://login.example.com", "https://examp1e.com", "http://localhost", "https://com",
    ] {
        assert!(!titles(1, 1, page).iter().any(|f| f.0 == "exact"), "{page}");
        assert_eq!(fill(1, 1, page, [1; 16], base[&1]).err(), Some(Code::NotFound), "{page}");
        assert_eq!(fill(2, 1, page, [1; 16], base[&1]).err(), Some(Code::NotFound), "{page}");
    }
    for (named, page) in [(1, "http://example.com"), (1, "example.com"), (1, "null"), (1, "https://me@example.com"), (2, "https://example.com"), (2, "example.com:443"), (2, "")] {
        assert_eq!(found(&bed, s, 1, named, page).err(), Some(Code::BadSite), "{page}");
        assert_eq!(fill(1, named, page, [1; 16], base[&1]).err(), Some(Code::BadSite), "{page}");
    }
    for (item, wanted) in [(4, 1), (4, 2), (5, 1), (2, 2)] {
        assert_eq!(fill(wanted, 1, "https://example.com", [item; 16], base[&item]).err(), Some(Code::NotFound), "{item}");
    }
    assert_eq!(fill(1, 1, "https://example.com", [9; 16], base[&1]).err(), Some(Code::NotFound));
    assert_eq!(fill(1, 1, "https://example.com", [1; 16], base[&2]).err(), Some(Code::RevisionConflict));
    for (wanted, named) in [(0, 1), (5, 1), (1, 0), (1, 3)] {
        assert_eq!(fill(wanted, named, "https://example.com", [1; 16], base[&1]).err(), Some(Code::BadRequest));
    }
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    assert_eq!(fill(1, 1, "https://example.com", [1; 16], base[&1]).err(), Some(Code::SessionExpired));
    assert_eq!(found(&bed, s, 1, 1, "https://example.com").err(), Some(Code::SessionExpired));
}

fn wish(w: &mut Writer, user: &str, handle: &[u8], excluded: &[&[u8]]) {
    w.text(user).bytes(handle).array(excluded.len());
    for e in excluded {
        w.bytes(e);
    }
    w.array(2).u64(257).u64(7);
}

type Told = Option<([u8; 16], [u8; 16])>;

impl Bed {
    fn plan(&self, s: u64, site: &str, user: &str, handle: &[u8], excluded: &[&[u8]]) -> Outcome<(u64, Told)> {
        self.plan_at(0, s, site, user, handle, excluded)
    }
    fn plan_at(&self, now: u64, s: u64, site: &str, user: &str, handle: &[u8], excluded: &[&[u8]]) -> Outcome<(u64, Told)> {
        let b = self.call(Op::PasskeyPlan, |w| wish(w.array(7).u64(s).u64(now).text(site), user, handle, excluded))?;
        let mut r = Request::new(&b)?;
        r.tuple(2)?;
        let n = r.u64()?;
        let about = r.some(|r| {
            r.tuple(4)?;
            Ok((r.id()?, r.id()?))
        })?;
        Ok((n, about))
    }
    /// Credential id and attestation.
    fn create(&self, s: u64, site: &str, user: &str, handle: &[u8], excluded: &[&[u8]], told: Told) -> Outcome<(Vec<u8>, Vec<u8>)> {
        self.create_at(0, s, site, user, handle, excluded, told)
    }
    #[allow(clippy::too_many_arguments)]
    fn create_at(&self, now: u64, s: u64, site: &str, user: &str, handle: &[u8], excluded: &[&[u8]], told: Told) -> Outcome<(Vec<u8>, Vec<u8>)> {
        let b = self.call(Op::PasskeyCreate, |w| {
            wish(w.array(8).u64(s).u64(now).text(site), user, handle, excluded);
            w.array(told.iter().len());
            if let Some((item, base)) = told {
                w.array(2).bytes(&item).bytes(&base);
            }
        })?;
        let mut r = Reader::new(&b, MESSAGE_MAX).unwrap();
        r.array(2).unwrap();
        Ok((r.bytes(1023).unwrap().into(), r.bytes(4096).unwrap().into()))
    }
    /// Item, revision, title, user name and credential id of each.
    #[allow(clippy::type_complexity)]
    fn passkeys(&self, s: u64, site: &str, allowed: &[&[u8]]) -> Outcome<Vec<([u8; 16], [u8; 16], String, String, Vec<u8>)>> {
        let b = self.call(Op::PasskeyMatch, |w| {
            w.array(3).u64(s).text(site).array(allowed.len());
            allowed.iter().for_each(|a| _ = w.bytes(a));
        })?;
        let mut r = Request::new(&b)?;
        (0..r.array(100)?)
            .map(|_| {
                r.tuple(6)?;
                let one = (r.id()?, r.id()?, r.text(100)?.into(), r.text(100)?.into(), r.credential()?.into());
                assert!(!r.credential()?.is_empty(), "the user handle");
                Ok(one)
            })
            .collect()
    }
    fn sign(&self, s: u64, site: &str, allowed: &[&[u8]], item: [u8; 16], base: [u8; 16], credential: &[u8]) -> Outcome<Reply> {
        self.call(Op::PasskeySign, |w| {
            w.array(7).u64(s).text(site).bytes(&[7; 32]).array(allowed.len());
            allowed.iter().for_each(|a| _ = w.bytes(a));
            w.bytes(&item).bytes(&base).bytes(credential);
        })
    }
}

/// The library that signs is not asked here whether the signature is good: the app's tests do that.
#[test]
fn a_passkey_signs_only_for_its_own_site_and_as_it_was_shown() {
    let bed = Bed::new();
    let s = bed.unlock();
    let (id, _) = bed.create(s, "example.com", "me", b"one", &[], None).unwrap();
    let (other, _) = bed.create(s, "example.com", "you", b"two", &[], None).unwrap();
    bed.create(s, "example.net", "me", b"one", &[], None).unwrap();

    let all = bed.passkeys(s, "example.com", &[]).unwrap();
    assert_eq!(all.len(), 2);
    let (item, base, title, user, _) = all.iter().find(|k| k.4 == id).unwrap().clone();
    assert_eq!((&title[..], &user[..]), ("example.com", "me"));
    let only = bed.passkeys(s, "example.com", &[&[9; 16], &id]).unwrap();
    assert!(only.len() == 1 && only[0].4 == id);
    assert_eq!(bed.passkeys(s, "example.com", &[&[9; 16]]).unwrap().len(), 0);

    let b = bed.sign(s, "example.com", &[&id], item, base, &id).unwrap();
    let mut r = Reader::new(&b, MESSAGE_MAX).unwrap();
    r.array(3).unwrap();
    assert_eq!(r.bytes(64).unwrap(), b"one");

    // The caller knows everything about it, and still gets no signature for anywhere else.
    for site in ["example.net", "www.example.com", "com", "localhost"] {
        assert_eq!(bed.sign(s, site, &[], item, base, &id).err(), Some(Code::NotFound), "{site}");
        assert!(bed.passkeys(s, site, &[]).unwrap().iter().all(|k| k.4 != id), "{site}");
    }
    for site in ["", "Example.com", "example.com.", "https://example.com", "127.0.0.1", "ex\u{430}mple.com"] {
        assert_eq!(bed.sign(s, site, &[], item, base, &id).err(), Some(Code::BadSite), "{site}");
        assert_eq!(bed.passkeys(s, site, &[]).err(), Some(Code::BadSite), "{site}");
        assert_eq!(bed.create(s, site, "me", b"one", &[], None).err(), Some(Code::BadSite), "{site}");
        let check = bed.call(Op::PasskeyCheck, |w| _ = w.array(2).text(site).array(0));
        assert_eq!(check.err(), Some(Code::BadSite), "{site}");
    }
    assert_eq!(bed.sign(s, "example.com", &[&other], item, base, &id).err(), Some(Code::NotFound), "not one that the site takes");
    assert_eq!(bed.sign(s, "example.com", &[], item, base, &other).err(), Some(Code::NotFound), "it is in another item");
    assert_eq!(bed.sign(s, "example.com", &[], item, [0; 16], &id).err(), Some(Code::RevisionConflict));
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    assert_eq!(bed.sign(s, "example.com", &[], item, base, &id).err(), Some(Code::SessionExpired));
}

#[test]
fn a_new_passkey_is_an_item_of_its_own_and_on_disk_before_the_answer() {
    let mut bed = Bed::new();
    let s = bed.unlock();
    let old = bed.add(s, [1; 16], [Some("example.com"), Some("me"), Some("CANARY-secret"), None, None]).unwrap();
    assert_eq!(bed.plan(s, "example.com", "me", b"one", &[]).unwrap(), (0, None));
    let (id, attestation) = bed.create(s, "example.com", "me", b"one", &[], None).unwrap();
    assert!(attestation.windows(id.len()).any(|w| w == id));
    // As if the Mac had stopped right after the answer.
    bed.service = Arc::default();
    bed.open();
    let s = bed.unlock();
    let all = bed.passkeys(s, "example.com", &[&id]).unwrap();
    assert_eq!(all.len(), 1);
    assert_ne!(all[0].0, old.0);
    assert!(bed.sign(s, "example.com", &[], all[0].0, all[0].1, &id).is_ok());
    assert_eq!(bed.reveal(s, old.0, 1, 0).unwrap(), "CANARY-secret", "the login that was there is untouched");
}

#[test]
fn a_second_passkey_of_the_same_account_is_told_apart_by_its_name() {
    let bed = Bed::new();
    let s = bed.unlock();
    let mut now = 0;
    let mut make = |site: &str, user: &str| {
        now += 1000; // too late to be given the last one again
        let (id, _) = bed.create_at(now, s, site, user, b"one", &[], None).unwrap();
        let all = bed.passkeys(s, site, &[&id]).unwrap();
        (all[0].2.clone(), all[0].0, all[0].1)
    };
    assert_eq!(make("example.com", "me").0, "example.com");
    let second = make("example.com", "me");
    assert_eq!(second.0, "example.com 2");
    assert_eq!(make("example.com", "you").0, "example.com", "another account");
    assert_eq!(make("example.net", "me").0, "example.net", "another site");
    assert_eq!(make("example.com", "me").0, "example.com 3");
    // A number is not used again for a later one while a larger one is there, nor does a new name confuse it.
    bed.call(Op::Delete, |w| _ = w.array(4).u64(s).bytes(&[7; 16]).bytes(&second.1).bytes(&second.2)).unwrap();
    assert_eq!(make("example.com", "me").0, "example.com 4");
}

#[test]
fn a_passkey_that_could_not_be_saved_is_never_given_out() {
    let bed = Bed::new();
    let s = bed.unlock();
    // No file can be made beside the database, so nothing can be saved.
    let place = bed.place();
    let allow = |mode| std::fs::set_permissions(&place, std::os::unix::fs::PermissionsExt::from_mode(mode)).unwrap();
    allow(0o500);
    let refused = bed.create(s, "example.com", "me", b"one", &[], None).err();
    allow(0o700);
    assert_eq!(refused, Some(Code::NotCommitted));
    assert_eq!(bed.passkeys(s, "example.com", &[]).unwrap().len(), 0);
}

/// The answer to the first try got lost: the owner tries again, and the site has never seen the first one.
#[test]
fn a_repeated_wish_gets_the_same_passkey_and_no_second_item() {
    let bed = Bed::new();
    let s = bed.unlock();
    let first = bed.create(s, "example.com", "me", b"one", &[], None).unwrap();
    let (n, told) = bed.plan(s, "example.com", "me", b"one", &[&[9; 16]]).unwrap();
    assert_eq!(n, 1);
    assert_eq!(bed.create(s, "example.com", "me", b"one", &[], None).err(), Some(Code::RevisionConflict), "the owner was told of a new one");
    assert_eq!(bed.create(s, "example.com", "me", b"one", &[], Some((told.unwrap().0, [0; 16]))).err(), Some(Code::RevisionConflict));
    assert_eq!(bed.create(s, "example.com", "me", b"one", &[], told).unwrap(), first);
    assert_eq!(bed.passkeys(s, "example.com", &[]).unwrap().len(), 1);
    // Another account, or another site, is no repetition.
    for (site, user, handle) in [("example.com", "me", b"two"), ("example.com", "you", b"one"), ("example.net", "me", b"one")] {
        assert_eq!(bed.plan(s, site, user, handle, &[]).unwrap(), (0, None));
        assert_eq!(bed.create(s, site, user, handle, &[], told).err(), Some(Code::RevisionConflict));
        assert_ne!(bed.create(s, site, user, handle, &[], None).unwrap().0, first.0);
    }
}

/// It would be a passkey that cannot sign in. The site's own list still counts it.
#[test]
fn a_passkey_in_the_archive_is_never_given_out_again() {
    let bed = Bed::new();
    let s = bed.unlock();
    let first = bed.create(s, "example.com", "me", b"one", &[], None).unwrap();
    let (_, told) = bed.plan(s, "example.com", "me", b"one", &[]).unwrap();
    bed.arrange(s, told.unwrap(), false, true, &[], true).unwrap();
    assert_eq!(bed.plan(s, "example.com", "me", b"one", &[]).unwrap(), (0, None));
    assert_eq!(bed.plan(s, "example.com", "me", b"one", &[&first.0]).unwrap().0, 2);
    assert_ne!(bed.create(s, "example.com", "me", b"one", &[], None).unwrap().0, first.0);
    assert_eq!(bed.passkeys(s, "example.com", &[]).unwrap().len(), 1);
}

/// The site may have revoked it because the key leaked, or may still have it and take no passkey twice.
#[test]
fn a_passkey_that_was_used_or_is_older_is_never_given_out_again() {
    let mut bed = Bed::new();
    let mut s = bed.unlock();
    let wish = |bed: &Bed, now, s| bed.plan_at(now, s, "example.com", "me", b"one", &[]).unwrap();
    let make = |bed: &Bed, now, s, told| bed.create_at(now, s, "example.com", "me", b"one", &[], told).unwrap();
    let public = |attestation: &[u8]| attestation[attestation.len() - 77..].to_vec();

    let first = make(&bed, 1000, s, None);
    let (_, told) = wish(&bed, 1299, s);
    assert_eq!(make(&bed, 1299, s, told), first, "a moment ago");
    let (item, base) = told.unwrap();
    bed.sign(s, "example.com", &[], item, base, &first.0).unwrap();
    assert_eq!(wish(&bed, 1001, s), (0, None), "it was used");
    assert_eq!(bed.create_at(1001, s, "example.com", "me", b"one", &[], told).err(), Some(Code::RevisionConflict));
    let second = make(&bed, 1001, s, None);
    assert!(second.0 != first.0 && public(&second.1) != public(&first.1));

    assert_eq!(wish(&bed, 1300, s).0, 1, "neither the second try nor a look starts the time anew");
    let (_, told) = wish(&bed, 1300, s);
    make(&bed, 1300, s, told);
    assert_eq!(wish(&bed, 1301, s), (0, None), "it is too old");
    let third = make(&bed, 1301, s, None);
    assert_eq!(wish(&bed, 0, s).0, 1);

    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    s = bed.unlock();
    assert_eq!(wish(&bed, 1302, s).0, 1, "a lock forgets nothing");
    bed.service = Arc::default();
    bed.open();
    s = bed.unlock();
    assert_eq!(wish(&bed, 1302, s), (0, None), "after a restart nobody knows how old it is");
    let all = bed.passkeys(s, "example.com", &[]).unwrap();
    assert!(all.len() == 3 && [first.0, second.0, third.0].iter().all(|id| all.iter().any(|k| k.4 == *id)), "none was lost");
}

/// The order of items is by chance, so this looks at many.
#[test]
fn an_excluded_passkey_counts_more_than_one_to_give_out_again() {
    let bed = Bed::new();
    let s = bed.unlock();
    for i in 0..24u8 {
        let handle = [i; 8];
        let (id, _) = bed.create(s, "example.com", "me", &handle, &[], None).unwrap();
        bed.create(s, "example.com", "you", &handle, &[], None).unwrap();
        assert_eq!(bed.plan(s, "example.com", "you", &handle, &[]).unwrap().0, 1);
        let (n, about) = bed.plan(s, "example.com", "you", &handle, &[&id]).unwrap();
        assert_eq!(n, 2, "{i}");
        let all = bed.passkeys(s, "example.com", &[&id]).unwrap();
        assert_eq!(about, Some((all[0].0, all[0].1)), "the owner is told of the one the site knows");
    }
}

#[test]
fn a_passkey_that_the_site_excludes_stops_another_one() {
    let bed = Bed::new();
    let s = bed.unlock();
    let (id, _) = bed.create(s, "example.com", "me", b"one", &[], None).unwrap();
    let excluded: &[&[u8]] = &[&[9; 16], &id];
    for (user, handle) in [("me", b"one"), ("you", b"two")] {
        let (n, about) = bed.plan(s, "example.com", user, handle, excluded).unwrap();
        assert_eq!(n, 2);
        for told in [None, about] {
            assert_eq!(bed.create(s, "example.com", user, handle, excluded, told).err(), Some(Code::RevisionConflict));
        }
    }
    assert_eq!(bed.passkeys(s, "example.com", &[]).unwrap().len(), 1);
    // A site that asks about the passkeys of another learns nothing.
    assert_eq!(bed.plan(s, "example.net", "me", b"one", excluded).unwrap(), (0, None));
}

#[test]
fn what_we_cannot_make_is_refused_before_anybody_is_asked() {
    let bed = Bed::new();
    let check = |user: &str, handle: &[u8], algorithms: &[u64]| {
        bed.call(Op::PasskeyCheck, |w| {
            w.array(2).text("example.com").array(1).array(4).text(user).bytes(handle).array(0).array(algorithms.len());
            algorithms.iter().for_each(|a| _ = w.u64(*a));
        })
        .err()
    };
    assert_eq!(check("", b"h", &[257, 7]), None);
    assert_eq!(check("", b"h", &[257, 8]), Some(Code::UnsupportedFormat));
    assert_eq!(check("", b"h", &[]), Some(Code::UnsupportedFormat));
    assert_eq!(check("", b"h", &[7, u64::MAX]), Some(Code::BadRequest));
    assert_eq!(check("", b"", &[7]), Some(Code::ResourceLimit));
    assert_eq!(check("", &[1; 65], &[7]), Some(Code::BadRequest));
    assert_eq!(check(&"a".repeat(4097), b"h", &[7]), Some(Code::ResourceLimit));
}

#[test]
fn a_page_is_shown_as_it_is_compared() {
    let bed = Bed::new();
    let page = |named: u64, page: &str| {
        let b = bed.call(Op::PageOrigin, |w| _ = w.array(2).u64(named).text(page)).unwrap();
        let mut r = Request::new(&b).unwrap();
        r.tuple(2).unwrap();
        (r.some(|r| r.text(300).map(String::from)).unwrap(), r.flag().unwrap())
    };
    assert_eq!(page(1, "https://evil.test\\@bank.test/"), (Some("https://evil.test".into()), true));
    assert_eq!(page(2, "Example.COM."), (Some("https://example.com".into()), false));
    assert_eq!(page(1, "http://127.0.0.1:8000/x"), (Some("http://127.0.0.1:8000".into()), true));
    assert_eq!(page(1, "http://example.com"), (None, true));
    assert_eq!(page(2, "https://example.com"), (None, false));
}

/// A named pipe that nobody writes to stands for a drive that stopped answering.
#[test]
fn locking_never_waits_for_an_import_file() {
    let bed = Bed::new();
    let s = bed.unlock();
    let pipe = bed.dir.path().join("pipe");
    assert!(std::process::Command::new("mkfifo").arg(&pipe).status().unwrap().success());
    std::thread::scope(|t| {
        let reading = t.spawn(|| bed.call(Op::PreviewImport, |w| _ = w.array(2).u64(s).text(pipe.to_str().unwrap())).err());
        std::thread::sleep(std::time::Duration::from_millis(200));
        let (tell, told) = std::sync::mpsc::channel();
        let (service, handle) = (bed.service.clone(), bed.handle);
        std::thread::spawn(move || tell.send(service.call(handle, Op::Lock as u32, &write(|w| _ = w.array(0))).err()));
        let locked = told.recv_timeout(std::time::Duration::from_secs(5));
        drop(std::fs::OpenOptions::new().write(true).open(&pipe).unwrap()); // lets the reader go on
        assert_eq!(locked, Ok(None));
        assert!(reading.join().unwrap().is_some());
    });
}

#[test]
fn an_import_read_during_a_lock_is_forgotten() {
    let bed = Bed::new();
    let s = bed.unlock();
    let slot = guard(&bed.service.slots).get(&bed.handle).cloned().unwrap();
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    assert_eq!(keep_import(&slot, s, Import::default()).err(), Some(Code::SessionExpired));
    assert!(guard(&slot).import.is_none());
    let s = bed.unlock();
    keep_import(&slot, s, Import::default()).unwrap();
    assert!(guard(&slot).import.is_some());
}

#[test]
fn only_what_was_chosen_is_imported() {
    let bed = Bed::new();
    let s = bed.unlock();
    let slot = guard(&bed.service.slots).get(&bed.handle).cloned().unwrap();
    let items = ["a", "b", "c"].map(|t| {
        let mut p = ItemPayload::new(ItemKind::Login, t);
        p.username = format!("me@{t}");
        p.secret.push_str("CANARY-secret");
        p
    });
    let shown = keep_import(&slot, s, Import { items: items.into(), ..Import::default() }).unwrap();
    assert!(!shown.windows(6).any(|w| w == b"CANARY"), "no secret leaves for the list");
    let mut r = Request::new(&shown).unwrap();
    r.tuple(4).unwrap();
    let names = (0..r.array(10).unwrap()).map(|_| { r.tuple(4).unwrap(); let n = [(); 3].map(|_| r.text(99).unwrap().to_owned()); r.u64().unwrap(); n }).collect::<Vec<_>>();
    assert_eq!(names.iter().map(|n| &n[0][..]).collect::<Vec<_>>(), ["a", "b", "c"]);
    assert_eq!(names[1][1..], ["me@b".to_owned(), String::new()]);

    let commit = |request: u8, chosen: &[u64]| {
        bed.call(Op::CommitImport, |w| { w.array(3).u64(s).bytes(&[request; 16]).array(chosen.len()); chosen.iter().for_each(|n| _ = w.u64(*n)); }).map(|_| ())
    };
    for wrong in [&[][..], &[3], &[1, 1], &[2, 0], &[u64::MAX]] {
        assert_eq!(commit(1, wrong), Err(Code::BadRequest), "{wrong:?}");
    }
    commit(1, &[0, 2]).unwrap();
    let listed = bed.call(Op::List, |w| _ = w.array(1).u64(s)).unwrap();
    let has = |name: &[u8]| listed.windows(name.len()).any(|w| w == name);
    assert!(has(b"me@a") && has(b"me@c") && !has(b"me@b"));
    assert_eq!(commit(2, &[1]), Err(Code::NotFound), "nothing that was read is kept after it");
}

/// What is there already is only marked. Bringing it in never changes the item that was there.
#[test]
fn a_csv_file_is_compared_with_the_vault_and_with_itself() {
    let bed = Bed::new();
    let s = bed.unlock();
    let file = bed.dir.path().join("dummy.csv");
    let look = |rows: &str| {
        std::fs::write(&file, format!("name,url,username,password,note\n{rows}")).unwrap();
        let shown = bed.call(Op::PreviewImport, |w| _ = w.array(2).u64(s).text(file.to_str().unwrap())).unwrap();
        assert!(!shown.windows(6).any(|w| w == b"CANARY"), "no secret leaves for the list");
        let mut r = Request::new(&shown).unwrap();
        r.tuple(4).unwrap();
        let twins = (0..r.array(99).unwrap()).map(|_| { r.tuple(4).unwrap(); (0..3).for_each(|_| _ = r.text(99).unwrap()); r.u64().unwrap() }).collect::<Vec<_>>();
        assert_eq!(r.u64().unwrap(), 0);
        let left = (0..r.array(9).unwrap()).map(|_| { r.tuple(2).unwrap(); (r.u64().unwrap(), r.u64().unwrap()) }).collect::<Vec<_>>();
        let rows = (0..r.array(ROWS_TOLD).unwrap()).map(|_| r.u64().unwrap()).collect::<Vec<_>>();
        r.end().unwrap();
        (twins, left, rows)
    };
    let one = "a,https://example.com/,me,CANARY-1,\n";
    assert_eq!(look(one), (vec![0], vec![], vec![]));
    let commit = |request: u8| bed.call(Op::CommitImport, |w| _ = w.array(3).u64(s).bytes(&[request; 16]).array(1).u64(0)).map(|_| ());
    commit(1).unwrap();
    let again = "a,http://www.example.com/login,me,CANARY-2,\nb,https://example.com/,you,CANARY-3,\nbroken\n\
        c,https://other.example.com/,me,CANARY-4,\nd,https://other.example.com/x,me,CANARY-5,\n,,,CANARY-6,\n,,,CANARY-7,\n";
    assert_eq!(look(again), (vec![1, 0, 0, 2, 0, 0], vec![(8, 1)], vec![4]));
    commit(2).unwrap();
    let listed = bed.call(Op::List, |w| _ = w.array(1).u64(s)).unwrap();
    assert_eq!(Request::new(&listed).unwrap().array(9).unwrap(), 2, "both are there");
    assert_eq!(look(&"broken\n".repeat(30)), (vec![], vec![(8, 30)], (2..22).collect()));
}

/// The largest import there can be. Its list must still fit into one message, and what is imported stays whole.
#[test]
fn long_names_are_cut_only_in_a_list_that_would_be_too_large() {
    let bed = Bed::new();
    let s = bed.unlock();
    let slot = guard(&bed.service.slots).get(&bed.handle).cloned().unwrap();
    let long = "鍵".repeat(limits::SHORT_FIELD / 3);
    let show = |n: usize| {
        let item = || {
            let mut p = ItemPayload::new(ItemKind::Login, &long);
            p.username = long.clone();
            p.urls.push(Site { url: long.clone(), whole_site: false });
            p
        };
        let items = std::iter::repeat_with(item).take(n).collect();
        let shown = keep_import(&slot, s, Import { items, ..Import::default() }).unwrap();
        assert!(shown.len() <= MESSAGE_MAX, "{}", shown.len());
        let mut r = Request::new(&shown).unwrap();
        r.tuple(4).unwrap();
        assert_eq!(r.array(limits::ITEMS).unwrap(), n);
        r.tuple(4).unwrap();
        [(); 3].map(|_| r.text(limits::SHORT_FIELD).unwrap().to_owned())
    };
    assert_eq!(show(1), [(); 3].map(|_| long.clone()));
    assert_eq!(show(limits::ITEMS), [(); 3].map(|_| "鍵".repeat(53)));
    let whole = |p: &ItemPayload| p.title == *long && p.username == *long && p.urls[0].url == *long;
    assert!(guard(&slot).import.as_ref().unwrap().iter().all(|(p, _)| whole(p)));
}

/// The owner is told that a code is missing, until there is one.
#[test]
fn the_state_tells_whether_a_recovery_code_is_missing() {
    let bed = Bed::new();
    let s = bed.unlock();
    let missing = || *bed.call(Op::State, |w| _ = w.array(1).u64(s)).unwrap().last().unwrap();
    assert_eq!(missing(), 1);
    let code = bed.text(Op::PrepareRecovery, |w| _ = w.array(3).u64(s).u64(1).text(PASSWORD)).unwrap();
    assert_eq!(missing(), 1, "not before it is confirmed");
    bed.call(Op::ConfirmRecovery, |w| _ = w.array(2).u64(s).text(&code)).unwrap();
    assert_eq!(missing(), 0);
}

#[test]
fn weak_passwords_never_reach_the_vault() {
    let mut bed = Bed { dir: tempfile::tempdir().unwrap(), service: Arc::default(), handle: 0 };
    bed.open();
    assert_eq!(bed.call(Op::Create, |w| _ = w.array(2).text("password1234").u64(0)).err(), Some(Code::WeakPassword));
    assert!(!std::path::Path::new(&bed.folder()).exists());
    let bed = Bed::new();
    let s = bed.unlock();
    let code = bed.text(Op::PrepareRotation, |w| _ = w.array(3).u64(s).u64(1).text(PASSWORD)).unwrap();
    assert_eq!(bed.call(Op::Rotate, |w| _ = w.array(3).u64(s).text(&code).text("password1234")).err(), Some(Code::WeakPassword));
    // The mistake did not use up the prepared code.
    bed.call(Op::Rotate, |w| _ = w.array(3).u64(s).text(&code).text(OTHER)).unwrap();
    assert_eq!(bed.unlock_with(1, PASSWORD), Err(Code::UnlockFailed));
    bed.unlock_with(1, OTHER).unwrap();
    bed.unlock_with(2, &code).unwrap();
}

#[test]
fn recovery_backup_and_restore_work_through_messages() {
    let mut bed = Bed::new();
    let s = bed.unlock();
    let (item, _) = bed.add(s, [1; 16], [Some("t"), None, Some("kept"), None, None]).unwrap();
    let code = bed.text(Op::PrepareRecovery, |w| _ = w.array(3).u64(s).u64(1).text(PASSWORD)).unwrap();
    assert_eq!(bed.unlock_with(2, &code), Err(Code::RecoveryNotConfigured), "not before it is confirmed");
    let s = bed.unlock();
    let code = bed.text(Op::PrepareRecovery, |w| _ = w.array(3).u64(s).u64(1).text(PASSWORD)).unwrap();
    bed.call(Op::ConfirmRecovery, |w| _ = w.array(2).u64(s).text(&code)).unwrap();
    let file = bed.dir.path().join("backup");
    let file = file.to_str().unwrap();
    bed.call(Op::Backup, |w| _ = w.array(4).u64(s).text(file).u64(1).text(PASSWORD)).unwrap();
    let restore = |bed: &Bed| bed.call(Op::Restore, |w| _ = w.array(5).text(file).u64(2).text(&code).text(OTHER).u64(0));
    assert_eq!(restore(&bed).err(), Some(Code::AlreadyExists));
    bed.call(Op::Close, |w| _ = w.array(0)).unwrap();
    std::fs::remove_dir_all(bed.folder()).unwrap();
    assert_eq!(bed.open(), 0);
    restore(&bed).unwrap();
    let s = bed.unlock_with(1, OTHER).unwrap();
    assert_eq!(bed.reveal(s, item, 1, 0), Err(Code::NotFound), "restored items get new numbers");
    assert!(bed.call(Op::State, |w| _ = w.array(1).u64(s)).unwrap()[..].ends_with(&[1, 0x81, 0, 1]), "one item, of unknown age, and no recovery code yet");
}

#[test]
fn a_vault_without_its_note_is_never_offered_as_new() {
    let mut bed = Bed::new();
    bed.call(Op::Close, |w| _ = w.array(0)).unwrap();
    let folder = bed.place();
    let note = std::fs::read(folder.join("checkpoint")).unwrap();
    std::fs::remove_file(folder.join("checkpoint")).unwrap();
    assert_eq!(bed.open(), 2);
    let create = |bed: &Bed| bed.call(Op::Create, |w| _ = w.array(2).text(PASSWORD).u64(0)).err();
    assert_eq!(create(&bed), Some(Code::AlreadyExists));
    assert_eq!(bed.unlock_with(1, PASSWORD), Err(Code::AnchorMissing));
    std::fs::write(folder.join("checkpoint"), &note).unwrap();
    std::fs::remove_file(folder.join("vault.db")).unwrap();
    assert_eq!(bed.open(), 2);
    assert_eq!(create(&bed), Some(Code::AlreadyExists));
    // Nor one whose name was lost.
    let mut bed = Bed::new();
    bed.close();
    std::fs::remove_file(PathBuf::from(bed.folder()).join("current")).unwrap();
    assert_eq!(bed.open(), 2);
    assert_eq!(create(&bed), Some(Code::AlreadyExists));
}

#[test]
fn a_vault_without_its_note_is_rescued_into_a_new_place() {
    let mut bed = Bed::new();
    let s = bed.unlock();
    bed.add(s, [1; 16], [Some("t"), None, Some("kept"), None, None]).unwrap();
    let old = bed.place();
    let place = bed.rescuable()[0].0.clone();
    // Not while it still works: that would be a way around the check for older copies.
    assert_eq!(bed.examine(&place, PASSWORD), Err(Code::AlreadyExists));
    assert_eq!(bed.rescue(&place, PASSWORD), Err(Code::NotFound));
    bed.close();
    std::fs::remove_file(old.join("checkpoint")).unwrap();
    let before = std::fs::read(old.join("vault.db")).unwrap();
    assert_eq!(bed.open(), 2);
    assert_eq!(bed.rescuable(), [(place.clone(), true)]);
    assert_eq!(bed.rescue(&place, PASSWORD), Err(Code::NotFound), "not before it was shown");
    assert_eq!(bed.examine(&place, OTHER), Err(Code::UnlockFailed));
    assert_eq!(bed.examine(&place, PASSWORD), Ok((1, 1)));
    bed.rescue(&place, PASSWORD).unwrap();
    assert!(bed.place() != old && std::fs::read(old.join("vault.db")).unwrap() == before);
    assert_eq!(bed.unlock_with(1, PASSWORD), Err(Code::UnlockFailed));
    let s = bed.unlock_with(1, OTHER).unwrap();
    assert!(bed.call(Op::State, |w| _ = w.array(1).u64(s)).unwrap()[..].ends_with(&[1, 0x81, 0, 1]), "one item, of unknown age, and no recovery code yet");
    assert_eq!(bed.rescuable().iter().map(|r| r.1).collect::<Vec<_>>(), [true, false], "the old one is kept");
    bed.close();
    assert_eq!(bed.open(), 1);
}

#[test]
fn a_vault_refused_at_unlock_can_be_rescued_or_replaced_from_a_backup() {
    for by_rescue in [true, false] {
        let mut bed = Bed::new();
        let file = bed.dir.path().join("backup");
        let file = file.to_str().unwrap();
        let first = std::fs::read(bed.place().join("vault.db")).unwrap();
        let s = bed.unlock();
        bed.call(Op::Backup, |w| _ = w.array(4).u64(s).text(file).u64(1).text(PASSWORD)).unwrap();
        for n in 1..7 {
            bed.add(s, [n; 16], [Some("t"), None, None, None, None]).unwrap();
        }
        bed.close();
        std::fs::write(bed.place().join("vault.db"), &first).unwrap();
        assert_eq!(bed.open(), 1);
        let restore = |bed: &Bed| bed.call(Op::Restore, |w| _ = w.array(5).text(file).u64(1).text(PASSWORD).text(OTHER).u64(0)).map(|_| ());
        assert_eq!(restore(&bed), Err(Code::AlreadyExists), "it has not been refused yet");
        assert_eq!(bed.unlock_with(1, PASSWORD), Err(Code::RollbackRejected));
        let place = bed.rescuable()[0].0.clone();
        if by_rescue {
            assert_eq!(bed.examine(&place, PASSWORD), Ok((0, 0)));
            assert_eq!(bed.unlock_with(1, PASSWORD), Err(Code::RollbackRejected), "looking does not accept it");
            assert_eq!(bed.examine(&place, PASSWORD), Ok((0, 0)));
            bed.rescue(&place, PASSWORD).unwrap();
        } else {
            restore(&bed).unwrap();
        }
        bed.unlock_with(1, OTHER).unwrap();
    }
}

#[test]
fn a_vault_from_before_there_were_places_can_be_rescued() {
    let mut bed = Bed::new();
    bed.close();
    let root = PathBuf::from(bed.folder());
    std::fs::rename(bed.place().join("vault.db"), root.join("vault.db")).unwrap();
    std::fs::remove_dir_all(root.join("vaults")).unwrap();
    std::fs::remove_file(root.join("current")).unwrap();
    assert_eq!(bed.open(), 2);
    assert_eq!(bed.rescuable(), [(vec![], false)]);
    bed.examine(&[], PASSWORD).unwrap();
    bed.rescue(&[], PASSWORD).unwrap();
    bed.unlock_with(1, OTHER).unwrap();
}

#[test]
fn a_failed_restore_leaves_nothing_and_blames_the_file() {
    let bed = Bed::new();
    let file = bed.dir.path().join("photo");
    std::fs::write(&file, [0xff, 0xd8, 0xff, 0xe0, 0, 16, b'J', b'F', b'I', b'F']).unwrap();
    let file = file.to_str().unwrap();
    let verify = bed.call(Op::VerifyBackup, |w| _ = w.array(3).text(file).u64(1).text(PASSWORD));
    assert_eq!(verify.err(), Some(Code::NotABackup));
    let mut empty = Bed { dir: tempfile::tempdir().unwrap(), service: Arc::default(), handle: 0 };
    empty.open();
    let restore = |f: &str| empty.call(Op::Restore, |w| _ = w.array(5).text(f).u64(1).text(PASSWORD).text(OTHER).u64(0)).err();
    assert_eq!(restore(file), Some(Code::NotABackup));
    assert_eq!(restore("/nonexistent/file"), Some(Code::NotFound));
    assert_eq!(std::fs::read_dir(PathBuf::from(empty.folder()).join("vaults")).unwrap().count(), 0);
    empty.call(Op::Create, |w| _ = w.array(2).text(PASSWORD).u64(0)).unwrap();
}

#[test]
fn the_device_secret_opens_again_until_it_is_forgotten() {
    let bed = Bed::new();
    let b = bed.call(Op::UnlockEnrolling, |w| _ = w.array(1).text(PASSWORD)).unwrap();
    let mut r = Reader::new(&b, 128).unwrap();
    r.array(3).unwrap();
    let (first, _) = (r.u64().unwrap(), r.u64().unwrap());
    let secret: [u8; 32] = r.fixed().unwrap();
    let by_device = |secret: &[u8]| {
        let b = bed.call(Op::UnlockDevice, |w| _ = w.array(1).bytes(secret))?;
        let mut r = Request::new(&b)?;
        r.tuple(2)?;
        r.u64()
    };
    let (item, _) = bed.add(first, [1; 16], [Some("t"), None, Some("v"), None, None]).unwrap();
    let s = by_device(&secret).unwrap();
    assert_eq!(bed.reveal(first, item, 1, 0), Err(Code::SessionExpired));
    assert_eq!(bed.reveal(s, item, 1, 0).unwrap(), "v");
    assert_eq!(by_device(&[0; 32]), Err(Code::UnlockFailed));
    assert_eq!(by_device(&[0; 31]), Err(Code::BadRequest));
    bed.call(Op::ForgetDevice, |w| _ = w.array(0)).unwrap();
    assert_eq!(by_device(&secret), Err(Code::NotFound));
}

/// As on a Mac that was restarted: nothing of the last process is left but the box.
#[test]
fn the_owners_passkey_opens_the_vault_in_a_new_process() {
    let mut bed = Bed::new();
    let s = bed.unlock();
    let (item, _) = bed.add(s, [1; 16], [Some("t"), None, Some("v"), None, None]).unwrap();
    let (credential, secret) = ([7; 20], [9; 32]);
    let salt = |password: &str| -> Outcome<[u8; 32]> {
        let b = bed.call(Op::OwnPasskeyNew, |w| _ = w.array(2).u64(s).text(password))?;
        let mut r = Request::new(&b)?;
        r.tuple(1)?;
        r.hash()
    };
    let keep = |secret: &[u8]| -> Outcome<Vec<u8>> {
        let b = bed.call(Op::OwnPasskeyKeep, |w| _ = w.array(3).u64(s).bytes(&credential).bytes(secret))?;
        let mut r = Request::new(&b)?;
        r.tuple(1)?;
        Ok(r.anything()?.into())
    };
    assert_eq!(keep(&secret).err(), Some(Code::NotFound), "nobody has typed the password");
    salt(PASSWORD).unwrap();
    assert_eq!(salt(OTHER), Err(Code::UnlockFailed));
    assert_eq!(keep(&secret).err(), Some(Code::NotFound), "a wrong password also ends what the right one had begun");
    let first = salt(PASSWORD).unwrap();
    let wanted = salt(PASSWORD).unwrap();
    assert_ne!(first, wanted);
    let kept = keep(&secret).unwrap();
    assert_eq!(keep(&secret).err(), Some(Code::NotFound), "once only");

    let open = |bed: &Bed, secret: &[u8], kept: &[u8]| {
        let b = bed.call(Op::UnlockOwnPasskey, |w| _ = w.array(2).bytes(secret).bytes(kept))?;
        let mut r = Request::new(&b)?;
        r.tuple(3)?;
        let (s, _) = (r.u64()?, r.u64()?);
        Ok::<_, Code>((s, r.hash()?))
    };
    let asks = |bed: &Bed, kept: &[u8]| {
        let b = bed.call(Op::OwnPasskeyWanted, |w| _ = w.array(1).bytes(kept))?;
        let mut r = Request::new(&b)?;
        r.tuple(2)?;
        Ok::<_, Code>((r.anything()?.to_vec(), r.hash()?))
    };
    bed.close();
    bed.service = Arc::default();
    assert_eq!(bed.open(), 1);
    assert_eq!(asks(&bed, &kept), Ok((credential.to_vec(), wanted)));
    assert_eq!(open(&bed, &[8; 32], &kept), Err(Code::UnlockFailed));
    assert_eq!(open(&bed, &[0; 32], &kept), Err(Code::BadRequest));
    for at in 0..kept.len() {
        let mut bad = kept.clone();
        bad[at] ^= 1;
        assert_eq!(open(&bed, &secret, &bad), Err(Code::UnlockFailed), "byte {at}");
    }
    let (s, device) = open(&bed, &secret, &kept).unwrap();
    assert_eq!(bed.reveal(s, item, 1, 0).unwrap(), "v");
    // It sets up Touch ID as the password does.
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    bed.call(Op::UnlockDevice, |w| _ = w.array(1).bytes(&device)).unwrap();

    let other = Bed::new();
    assert_eq!(asks(&other, &kept), Err(Code::NotFound), "for another vault");
    assert_eq!(open(&other, &secret, &kept), Err(Code::UnlockFailed));
}

/// What the Mac's picture says of its password, and what a phone finds out with it.
#[test]
fn another_device_can_tell_whether_the_same_password_was_typed() {
    let bed = Bed::new();
    let s = bed.unlock();
    let hint = |s: u64| {
        let r = bed.call(Op::PasswordHint, |w| _ = w.array(1).u64(s)).unwrap();
        let mut r = Request::new(&r).unwrap();
        r.tuple(1).unwrap();
        (r.array(1).unwrap() == 1).then(|| r.anything().unwrap().to_vec())
    };
    let fits = |password: &str, hint: &[u8]| {
        let service = Service::default();
        let r = service.call(0, Op::PasswordFits as u32, &write(|w| _ = w.array(2).text(password).bytes(hint)))?;
        let mut r = Request::new(&r)?;
        r.tuple(1)?;
        r.flag()
    };
    let shown = hint(s).unwrap();
    assert_eq!(shown.len(), 19);
    assert_eq!(fits(PASSWORD, &shown), Ok(true));
    assert_eq!(fits("", &shown), Ok(false));
    // One in 1024 fits by chance, so three of them never do in practice.
    assert!(["a", OTHER, "correct horse"].iter().any(|p| fits(p, &shown) == Ok(false)));
    // Never more than ten bits, and nothing that this version does not know.
    assert!(shown[17] < 4);
    let changed = |at: usize, to: u8| { let mut h = shown.clone(); h[at] = to; h };
    assert_eq!(fits(PASSWORD, &changed(0, 1)), Err(Code::UnsupportedFormat));
    assert_eq!(fits(PASSWORD, &changed(17, 4)), Err(Code::UnsupportedFormat));
    assert_eq!(fits(PASSWORD, &shown[1..]), Err(Code::UnsupportedFormat));
    assert_eq!(fits(PASSWORD, &changed(18, shown[18] ^ 1)), Ok(false));
    // The same for every picture, so many of them tell no more than one.
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    assert!(bed.call(Op::PasswordHint, |w| _ = w.array(1).u64(s)).is_err(), "only while it is open");
    assert_eq!(hint(bed.unlock()).unwrap(), shown);
    // Nothing is told about a password that nobody typed.
    let s = bed.unlock();
    let code = bed.text(Op::PrepareRotation, |w| _ = w.array(3).u64(s).u64(1).text(PASSWORD)).unwrap();
    bed.call(Op::Rotate, |w| _ = w.array(3).u64(s).text(&code).text(OTHER)).unwrap();
    assert_eq!(hint(bed.unlock_with(2, &code).unwrap()), None);
    let new = hint(bed.unlock_with(1, OTHER).unwrap()).unwrap();
    assert_ne!(new[1..17], shown[1..17]);
    assert_eq!(fits(OTHER, &new), Ok(true));
}

/// As on a phone: every time is a new process.
#[test]
fn what_a_phone_kept_opens_the_vault_in_a_new_process() {
    let mut bed = Bed::new();
    let b = bed.call(Op::UnlockKeeping, |w| _ = w.array(1).text(PASSWORD)).unwrap();
    let mut r = Reader::new(&b, 1024).unwrap();
    r.array(4).unwrap();
    let (first, _) = (r.u64().unwrap(), r.u64().unwrap());
    let (secret, kept): ([u8; 32], Vec<u8>) = (r.fixed().unwrap(), r.bytes(512).unwrap().into());
    let (item, _) = bed.add(first, [1; 16], [Some("t"), None, Some("v"), None, None]).unwrap();
    let open = |bed: &Bed, secret: &[u8], kept: &[u8]| {
        let b = bed.call(Op::UnlockKept, |w| _ = w.array(2).bytes(secret).bytes(kept))?;
        let mut r = Request::new(&b)?;
        r.tuple(2)?;
        r.u64()
    };
    for _ in 0..2 {
        bed.close();
        bed.service = Arc::default();
        assert_eq!(bed.open(), 1);
        assert_eq!(open(&bed, &[0; 32], &kept), Err(Code::UnlockFailed));
        for at in 0..kept.len() {
            let mut bad = kept.clone();
            bad[at] ^= 1;
            assert_eq!(open(&bed, &secret, &bad), Err(Code::UnlockFailed), "byte {at}");
        }
        assert_eq!(open(&bed, &secret, &[]), Err(Code::UnlockFailed));
        let s = open(&bed, &secret, &kept).unwrap();
        assert_eq!(bed.reveal(s, item, 1, 0).unwrap(), "v");
    }
    let other = Bed::new();
    assert_eq!(open(&other, &secret, &kept), Err(Code::UnlockFailed), "for another vault");
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    bed.unlock_with(1, PASSWORD).unwrap();
}

#[test]
fn a_damaged_item_does_not_hide_the_others_and_can_be_deleted() {
    let mut bed = Bed::new();
    let s = bed.unlock();
    let long = "x".repeat(5000);
    let (bad, base) = bed.add(s, [1; 16], [Some("broken"), None, Some(&long), None, None]).unwrap();
    let (good, _) = bed.add(s, [2; 16], [Some("fine"), None, Some("v"), None, None]).unwrap();
    bed.close();
    // Flip one bit in the middle of the largest stored envelope.
    let db = bed.place().join("vault.db");
    let c = rusqlite::Connection::open(&db).unwrap();
    let (digest, mut e): (Vec<u8>, Vec<u8>) =
        c.query_row("SELECT digest, envelope FROM objects ORDER BY length(envelope) DESC LIMIT 1", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
    let middle = e.len() / 2;
    e[middle] ^= 1;
    c.execute("UPDATE objects SET envelope = ?1 WHERE digest = ?2", rusqlite::params![e, digest]).unwrap();
    drop(c);
    assert_eq!(bed.open(), 1);
    let s = bed.unlock();
    let listed = bed.call(Op::List, |w| _ = w.array(1).u64(s)).unwrap();
    let mut r = Reader::new(&listed, MESSAGE_MAX).unwrap();
    assert_eq!(r.array(9).unwrap(), 2);
    let has = |needle: &[u8]| listed.windows(needle.len()).any(|w| w == needle);
    assert!(has(b"fine") && !has(b"broken") && has(&bad) && has(&base));
    assert_eq!(bed.reveal(s, bad, 1, 0), Err(Code::IntegrityFailure));
    assert_eq!(bed.reveal(s, good, 1, 0).unwrap(), "v");
    assert_eq!(found(&bed, s, 1, 1, "https://a.test").unwrap(), []);
    bed.call(Op::Delete, |w| _ = w.array(4).u64(s).bytes(&[4; 16]).bytes(&bad).bytes(&base)).unwrap();
    assert_eq!(bed.reveal(s, bad, 1, 0), Err(Code::NotFound));
}

#[test]
fn locking_never_waits_for_the_password_step() {
    let bed = Bed::new();
    // A busy machine can miss the step, so try until a lock lands inside it. A lock that waited for the
    // step would always find the vault open, and one that did not end it would always leave it open.
    let landed = (0..100u32).any(|i| {
        bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
        let start = Instant::now();
        bed.unlock();
        let slow = start.elapsed();
        bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
        let (service, handle) = (bed.service.clone(), bed.handle);
        let unlocking = std::thread::spawn(move || service.call(handle, Op::Unlock as u32, &write(|w| _ = w.array(2).u64(1).text(PASSWORD))).err());
        std::thread::sleep(slow * (i % 4 + 1) / 8);
        bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
        match unlocking.join().unwrap() {
            Some(code) => code == Code::SessionExpired || panic!("{code:?}"),
            None => false,
        }
    });
    assert!(landed, "no lock ended an unlock that was under way");
}

#[test]
fn many_threads_never_read_after_a_lock() {
    let bed = Bed::new();
    let s = bed.unlock();
    let (item, _) = bed.add(s, [1; 16], [Some("t"), None, Some("v"), None, None]).unwrap();
    std::thread::scope(|t| {
        for _ in 0..4 {
            t.spawn(|| {
                let mut locked = false;
                for _ in 0..500 {
                    match bed.reveal(s, item, 1, 0) {
                        Ok(v) => assert!(v == "v" && !locked),
                        Err(e) => {
                            assert_eq!(e, Code::SessionExpired);
                            locked = true;
                        }
                    }
                }
            });
        }
        t.spawn(|| bed.call(Op::Lock, |w| _ = w.array(0)).unwrap());
    });
    assert_eq!(bed.reveal(s, item, 1, 0), Err(Code::SessionExpired));
}

/// Cuts and corrupts a valid request of every kind. Nothing may be accepted or cause a panic.
#[test]
fn damaged_requests_are_refused_and_change_nothing() {
    let bed = Bed::new();
    let s = bed.unlock();
    let (item, base) = bed.add(s, [1; 16], [Some("t"), None, Some("v"), None, None]).unwrap();
    let file = bed.dir.path().join("x");
    let file = file.to_str().unwrap();
    let head = |w: &mut Writer, n| _ = w.array(n).u64(s);
    for op in Op::ALL {
        let request = write(|w| match op {
            Op::Close | Op::Lock | Op::SuggestPassword | Op::ListRescuable | Op::ForgetDevice => _ = w.array(0),
            Op::Examine => _ = w.array(3).bytes(&[]).u64(1).text(PASSWORD),
            Op::Rescue => _ = w.array(4).bytes(&[]).u64(1).text(PASSWORD).text(OTHER),
            Op::UnlockDevice => _ = w.array(1).bytes(&[0; 32]),
            Op::UnlockKept => _ = w.array(2).bytes(&[0; 32]).bytes(&[0xa5, 0, 1]),
            Op::UnlockOwnPasskey => _ = w.array(2).bytes(&[1; 32]).bytes(&[0xa7, 0, 1]),
            Op::OwnPasskeyWanted => _ = w.array(1).bytes(&[0xa7, 0, 1]),
            Op::OwnPasskeyNew => { head(w, 2); w.text(PASSWORD); }
            Op::OwnPasskeyKeep => { head(w, 3); w.bytes(b"credential").bytes(&[1; 32]); }
            Op::Open => _ = w.array(2).text(file).text(""),
            Op::CheckPassword | Op::UnlockEnrolling | Op::UnlockKeeping | Op::SiteOrigin => _ = w.array(1).text(file),
            Op::PasswordFits => _ = w.array(2).text(PASSWORD).bytes(&[0; 19]),
            Op::Unlock => _ = w.array(2).u64(1).text(PASSWORD),
            Op::PageOrigin => _ = w.array(2).u64(1).text("https://a.test"),
            Op::Match => { head(w, 4); w.u64(1).u64(1).text("https://a.test"); }
            Op::Fill => { head(w, 7); w.u64(1).u64(1).text("https://a.test").bytes(&item).bytes(&base).u64(0); }
            Op::PasskeyCheck => { w.array(2).text("a.test").array(1).array(4); wish(w, "me", b"handle", &[]); }
            Op::PasskeyMatch => { head(w, 3); w.text("a.test").array(1).bytes(&[1; 16]); }
            Op::PasskeySign => { head(w, 7); w.text("a.test").bytes(&[0; 32]).array(0).bytes(&item).bytes(&base).bytes(&[1; 16]); }
            Op::PasskeyPlan => { head(w, 7); w.u64(0).text("a.test"); wish(w, "me", b"handle", &[&[1; 16]]); }
            Op::PasskeyCreate => { head(w, 8); w.u64(0).text("a.test"); wish(w, "me", b"handle", &[]); w.array(0); }
            Op::State | Op::List | Op::CancelRotation | Op::Shelves | Op::Review | Op::PasswordHint => head(w, 1),
            Op::Arrange => { head(w, 10); w.bytes(&[10; 16]).bytes(&item).bytes(&base).u64(1).u64(0).array(1).text("tag").u64(1).u64(0).text("Work"); }
            Op::Duplicate => { head(w, 5); w.bytes(&[11; 16]).bytes(&item).bytes(&base).text("t 2"); }
            Op::EmptyTrash => { head(w, 2); w.u64(5); }
            Op::Vaults => head(w, 1),
            Op::NameVault => { head(w, 3); w.array(1).text("Work").text("Office"); }
            Op::DropVault => { head(w, 3); w.text("Work").u64(0); }
            Op::KeepMade => { head(w, 3); w.text("https://a.test").text("dummy"); }
            Op::ListMade | Op::LeakPrefixes => head(w, 1),
            Op::LeakCount => { head(w, 4); w.bytes(&item).bytes(&base).text("0018A45C4D1DEF81644B54AB7F969B88D65:1"); }
            Op::SpareState | Op::SpareNew | Op::SpareShow | Op::SpareRequest => head(w, 1),
            Op::SpareMake => { head(w, 3); w.text("GSK0").text(PASSWORD); }
            Op::SpareEnter => { head(w, 4); w.text("GSK0").text(PASSWORD).u64(3); }
            Op::SpareAnswered => { head(w, 3); w.u64(200).bytes(b"body"); }
            Op::SyncState | Op::SyncFound | Op::SyncRequest | Op::SyncStep | Op::SyncInvite => head(w, 1),
            Op::SyncConfirm | Op::SyncSettle | Op::SyncLeave => head(w, 1),
            Op::ShareState | Op::ShareGreet => head(w, 1),
            Op::ShareGreeted | Op::ShareAnswer | Op::ShareAnswered => { head(w, 2); w.bytes(b"letter"); }
            Op::ShareKeep => { head(w, 2); w.text("Dummy"); }
            Op::ShareItem => { head(w, 4); w.bytes(&item).bytes(&[1; 32]).u64(1); }
            Op::ShareVault => { head(w, 4); w.text("Work").bytes(&[1; 32]).u64(1); }
            Op::ShareVaults => head(w, 1),
            Op::ShareFollow => { head(w, 2); w.bytes(&item); }
            Op::ShareForget => { head(w, 2); w.bytes(&[1; 32]); }
            Op::SyncAnswered => { head(w, 3); w.u64(200).bytes(b"body"); }
            Op::SyncApplicant | Op::SyncJoin | Op::SyncJoined => { head(w, 2); w.bytes(b"letter"); }
            Op::SyncAdmit => { head(w, 2); w.u64(2); }
            Op::SyncRemove => { head(w, 2); w.bytes(&[1; 32]); }
            Op::SyncChoices => { head(w, 2); w.bytes(&item); }
            Op::SyncChoose => { head(w, 4); w.bytes(&item).array(1).array(2).bytes(&[1; 32]).u64(0).array(1).array(2).bytes(&[1; 32]).u64(0); }
            Op::Reveal => { head(w, 4); w.bytes(&item).u64(1).u64(0); }
            Op::OneTimeCode => { head(w, 3); w.bytes(&item).u64(0); }
            Op::Add => { head(w, 4); w.bytes(&[2; 16]).u64(1); simple(w, [Some("x"); 5]); }
            Op::Edit => { head(w, 5); w.bytes(&[3; 16]).bytes(&item).bytes(&base); simple(w, [Some("x"); 5]); }
            Op::Delete => { head(w, 4); w.bytes(&[4; 16]).bytes(&item).bytes(&base); }
            Op::PrepareRecovery | Op::PrepareRotation => { head(w, 3); w.u64(1).text(PASSWORD); }
            Op::ConfirmRecovery => { head(w, 2); w.text("VLT1"); }
            Op::Rotate => { head(w, 3); w.text("VLT1").text(OTHER); }
            Op::Backup => { head(w, 4); w.text(file).u64(1).text(PASSWORD); }
            Op::VerifyBackup => _ = w.array(3).text(file).u64(1).text(PASSWORD),
            Op::Restore => _ = w.array(5).text(file).u64(1).text(PASSWORD).text(OTHER).u64(1),
            Op::Create => _ = w.array(2).text(PASSWORD).u64(1),
            Op::PreviewImport => { head(w, 2); w.text(file); }
            Op::SshAnswer => { head(w, 3); w.u64(0).bytes(&[11]); }
            Op::SetRule => { head(w, 5); w.bytes(&[6; 16]).bytes(&item).bytes(&base).array(4).bytes(&[]).text("r").u64(1).array(1).u64(1); }
            Op::RemoveRule => { head(w, 5); w.bytes(&[7; 16]).bytes(&item).bytes(&base).bytes(&[8; 16]); }
            Op::MakeSshKey => { head(w, 3); w.bytes(&[9; 16]).text("key"); }
            Op::RuleCheck => { w.array(1); web(w, &[], "r", "/*"); }
            Op::HttpPrepare => { head(w, 7); w.u64(0).text("r").text("GET").text("/a").array(1).array(2).text("Accept").text("x").u64(0); }
            Op::HttpCheck => { head(w, 3); w.array(1).text("secret").array(1).bytes(b"text"); }
            Op::Locate => { head(w, 2); w.text("op://Gluon/t/password"); }
            Op::KeepBackup => { head(w, 6); w.text("/nowhere").text("20270101-000000").u64(1).u64(0).array(0); }
            Op::CommitImport => { head(w, 3); w.bytes(&[5; 16]).array(1).u64(0); }
            Op::Files => { head(w, 2); w.bytes(&item); }
            Op::AddFile => { head(w, 6); w.bytes(&[10; 16]).bytes(&item).bytes(&base).text("f").text(file); }
            Op::SaveFile => { head(w, 4); w.bytes(&item).bytes(&[10; 16]).text("/nowhere"); }
            Op::RemoveFile => { head(w, 4); w.bytes(&item).bytes(&base).bytes(&[10; 16]); }
        });
        for n in 0..request.len() {
            assert!(bed.service.call(bed.handle, op as u32, &request[..n]).is_err(), "{op:?} cut to {n}");
        }
        let longer = [&request[..], &[0]].concat();
        assert!(bed.service.call(bed.handle, op as u32, &longer).is_err(), "{op:?} with a byte too many");
        for first in [0x00, 0x9f, 0xa1, 0xff] {
            let mut b = request.to_vec();
            b[0] = first;
            assert_eq!(bed.service.call(bed.handle, op as u32, &b).err(), Some(Code::BadRequest), "{op:?}");
        }
    }
    assert_eq!(bed.reveal(s, item, 1, 0).unwrap(), "v");
    assert!(!std::path::Path::new(file).exists());
}

#[test]
fn the_app_uses_the_same_numbers() {
    let swift = include_str!("../../../apple/Core/Messages.swift");
    let rust = include_str!("lib.rs");
    let numbers = |text: &str, from: &str, prefix: &str| -> Vec<(String, u32)> {
        let body = &text[text.find(from).unwrap()..];
        let lines = body.lines().skip(1).map(str::trim).take_while(|l| *l != "}" && !l.is_empty());
        lines
            .filter_map(|l| {
                let (name, n) = l.strip_prefix(prefix)?.trim_end_matches(',').split_once(" = ")?;
                Some((name.to_lowercase(), n.parse().ok()?))
            })
            .collect()
    };
    for (s, r, n) in [("enum Op:", "pub enum Op {", 106), ("enum Failure:", "pub enum Code {", 35)] {
        let (s, r) = (numbers(swift, s, "case "), numbers(rust, r, ""));
        assert_eq!(s, r);
        assert_eq!(r.len(), n);
    }
}

#[test]
fn any_damaged_file_still_leaves_the_ways_out() {
    type Damage = fn(&Path, &Path);
    let cases: [(&str, bool, Damage); 7] = [
        ("database header", false, |place, _| flip(&place.join("vault.db"), 3)),
        ("newer format", false, |place, _| sql(place, "PRAGMA user_version = 99")),
        ("says it is a trial", false, |place, _| sql(place, "PRAGMA user_version = 2")),
        ("no vault row", false, |place, _| sql(place, "DELETE FROM vault")),
        ("short note", true, |place, _| {
            let note = std::fs::read(place.join("checkpoint")).unwrap();
            std::fs::write(place.join("checkpoint"), &note[..note.len() - 1]).unwrap();
        }),
        ("empty name", true, |_, root| std::fs::write(root.join("current"), "").unwrap()),
        ("name of other bytes", true, |_, root| std::fs::write(root.join("current"), [0xff; 32]).unwrap()),
    ];
    for (what, intact, damage) in cases {
        for by_rescue in [false, true] {
            let mut bed = Bed::new();
            let s = bed.unlock();
            bed.add(s, [1; 16], [Some("t"), None, Some("v"), None, None]).unwrap();
            let file = bed.backup(s);
            let place = bed.rescuable()[0].0.clone();
            bed.close();
            damage(&bed.place(), &PathBuf::from(bed.folder()));
            if bed.open() == 1 {
                assert!(bed.unlock_with(1, PASSWORD).is_err(), "{what}");
            }
            assert_eq!(bed.call(Op::VerifyBackup, |w| _ = w.array(3).text(&file).u64(1).text(PASSWORD)).err(), None, "{what}");
            if by_rescue {
                assert_eq!(bed.examine(&place, PASSWORD).is_ok(), intact, "{what}");
                if !intact {
                    continue;
                }
                bed.rescue(&place, PASSWORD).unwrap();
            } else {
                bed.restore(&file, 0).unwrap();
            }
            bed.unlock_with(1, OTHER).unwrap();
        }
    }
}

type Shelved = ([u8; 16], bool, bool, Vec<String>, usize);

/// The rest of what `Shelves` tells of an item.
#[derive(Debug, PartialEq)]
struct More {
    trashed: bool,
    place: String,
    created: u64,
    changed: u64,
    /// Part, name, hidden.
    was: Vec<(u64, String, bool)>,
}

impl Bed {
    /// Without those that only have their times.
    fn shelves(&self, s: u64) -> Vec<Shelved> {
        let all = self.shelves_with(s).into_iter().map(|(x, _)| x);
        all.filter(|(_, favorite, archived, tags, times)| *favorite || *archived || !tags.is_empty() || *times > 0).collect()
    }
    fn more(&self, s: u64, item: [u8; 16]) -> More {
        self.shelves_with(s).into_iter().find(|(x, _)| x.0 == item).unwrap().1
    }
    fn shelves_with(&self, s: u64) -> Vec<(Shelved, More)> {
        let b = self.call(Op::Shelves, |w| _ = w.array(1).u64(s)).unwrap();
        let mut r = Request::new(&b).ok().unwrap();
        (0..r.array(100).unwrap())
            .map(|_| {
                r.tuple(10).unwrap();
                let (id, favorite, archived) = (r.id().unwrap(), r.flag().unwrap(), r.flag().unwrap());
                let tags = (0..r.array(100).unwrap()).map(|_| r.text(999).unwrap().into()).collect();
                let times = r.array(100).unwrap();
                (0..times).for_each(|_| assert!(r.u64().unwrap() > 1_700_000_000));
                let trashed = r.some(|r| r.u64()).unwrap().is_some();
                let (place, created, changed) = (r.text(999).unwrap().into(), r.u64().unwrap(), r.u64().unwrap());
                let was = (0..r.array(100).unwrap()).map(|_| {
                    r.tuple(4).unwrap();
                    let w = (r.u64().unwrap(), r.text(999).unwrap().into(), r.flag().unwrap());
                    assert!(r.u64().unwrap() > 1_700_000_000);
                    w
                });
                let was = was.collect();
                ((id, favorite, archived, tags, times), More { trashed, place, created, changed, was })
            })
            .collect()
    }
    fn arrange(&self, s: u64, at: ([u8; 16], [u8; 16]), favorite: bool, archived: bool, tags: &[&str], keep: bool) -> Outcome<[u8; 16]> {
        self.arrange_more(s, at, (favorite, archived), tags, keep, false, "")
    }
    #[allow(clippy::too_many_arguments)]
    fn arrange_more(&self, s: u64, (item, base): ([u8; 16], [u8; 16]), (favorite, archived): (bool, bool), tags: &[&str], keep: bool, trashed: bool, place: &str) -> Outcome<[u8; 16]> {
        let b = self.call(Op::Arrange, |w| {
            w.array(10).u64(s).bytes(&random::<16>(&OsEntropy).unwrap()).bytes(&item).bytes(&base).u64(favorite.into()).u64(archived.into()).array(tags.len());
            tags.iter().for_each(|t| _ = w.text(t));
            w.u64(keep.into()).u64(trashed.into()).text(place);
        })?;
        let mut r = Request::new(&b)?;
        r.tuple(3)?;
        assert_eq!(r.id()?, item);
        r.id()
    }
    fn patch(&self, s: u64, (item, base): ([u8; 16], [u8; 16]), patch: [Option<&str>; 5]) -> Outcome<[u8; 16]> {
        let b = self.call(Op::Edit, |w| {
            w.array(5).u64(s).bytes(&random::<16>(&OsEntropy).unwrap()).bytes(&item).bytes(&base);
            simple(w, patch);
        })?;
        let mut r = Request::new(&b)?;
        r.tuple(3)?;
        r.id()?;
        r.id()
    }
}

#[test]
fn a_replaced_password_can_still_be_read_until_the_owner_lets_it_go() {
    let bed = Bed::new();
    let s = bed.unlock();
    let (item, mut base) = bed.add(s, [1; 16], [Some("a"), None, Some("first"), None, None]).unwrap();
    assert!(bed.shelves(s).is_empty());
    base = bed.patch(s, (item, base), [Some("b"), None, None, None, None]).unwrap();
    base = bed.patch(s, (item, base), [None, None, Some("first"), None, None]).unwrap();
    assert!(bed.shelves(s).is_empty(), "nothing was replaced");
    for secret in ["second", "third", "first"] {
        base = bed.patch(s, (item, base), [None, None, Some(secret), None, None]).unwrap();
    }
    assert_eq!(bed.shelves(s), [(item, false, false, vec![], 3)]);
    assert_eq!([0, 1, 2].map(|i| bed.reveal(s, item, 6, i).unwrap()), ["third", "second", "first"]);
    assert_eq!(bed.reveal(s, item, 6, 3), Err(Code::NotFound));
    for n in 0..30 {
        base = bed.patch(s, (item, base), [None, None, Some(&format!("n{n}")), None, None]).unwrap();
    }
    assert_eq!(bed.shelves(s)[0].4, limits::EARLIER);
    // A long one leaves less room for the others, and is saved all the same.
    let long = "x".repeat(limits::ITEM_PLAIN - 500);
    base = bed.patch(s, (item, base), [None, None, Some(&long), None, None]).unwrap();
    assert!((1..limits::EARLIER).contains(&bed.shelves(s)[0].4));
    base = bed.arrange(s, (item, base), true, false, &[], true).unwrap();
    assert!(bed.shelves(s)[0].4 > 0);
    bed.arrange(s, (item, base), false, false, &[], false).unwrap();
    assert!(bed.shelves(s).is_empty());
}

#[test]
fn other_parts_can_still_be_read_after_a_change() {
    let bed = Bed::new();
    let s = bed.unlock();
    let (item, mut base) = bed.add(s, [1; 16], [Some("a"), Some("me"), Some("x"), None, Some("note")]).unwrap();
    let edit = |base: [u8; 16], list: &[NewField<'_>]| {
        let b = bed.call(Op::Edit, |w| {
            w.array(5).u64(s).bytes(&random::<16>(&OsEntropy).unwrap()).bytes(&item).bytes(&base);
            fields(w, list);
        });
        let b = b.unwrap();
        let mut r = Request::new(&b).ok().unwrap();
        r.tuple(3).unwrap();
        r.id().unwrap();
        r.id().unwrap()
    };
    base = edit(base, &[("PIN", None, Some("1111")), ("shop", None, Some("north"))]);
    assert_eq!(bed.more(s, item).was, []);
    base = edit(base, &[("shop", Some(1), None), ("code", Some(0), None)]);
    assert_eq!(bed.more(s, item).was, [], "only names and places");
    base = edit(base, &[("code", None, Some("2222"))]);
    let was = |part, name: &str, hidden| (part, name.to_string(), hidden);
    assert_eq!(bed.more(s, item).was, [was(3, "shop", true), was(3, "code", true)]);
    base = bed.patch(s, (item, base), [None, Some("you"), None, None, Some("")]).unwrap();
    assert_eq!(bed.more(s, item).was, [was(1, "", false), was(2, "", false), was(3, "shop", true), was(3, "code", true)]);
    assert_eq!([0, 1, 2, 3].map(|i| bed.reveal(s, item, 7, i).unwrap()), ["me", "note", "north", "1111"]);
    assert_eq!(bed.reveal(s, item, 7, 4), Err(Code::NotFound));
    bed.arrange(s, (item, base), false, false, &[], false).unwrap();
    assert_eq!(bed.more(s, item).was, []);
}

#[test]
fn what_is_in_the_trash_is_used_by_nobody_and_comes_back_or_ends() {
    let bed = Bed::new();
    let s = bed.unlock();
    let at = bed.add(s, [1; 16], [Some("a"), None, Some("x"), None, None]).unwrap();
    let locate = || bed.call(Op::Locate, |w| _ = w.array(2).u64(s).text("op://Gluon/a/password")).map(|_| ());
    let empty = |before: u64| {
        let b = bed.call(Op::EmptyTrash, |w| _ = w.array(2).u64(s).u64(before)).unwrap();
        let mut r = Request::new(&b).ok().unwrap();
        r.tuple(1).unwrap();
        r.u64().unwrap()
    };
    let base = bed.arrange_more(s, at, (true, false), &["t"], true, true, "Work").unwrap();
    let m = bed.more(s, at.0);
    assert!(m.trashed && m.place == "Work" && m.created == m.changed && m.created > 1_700_000_000);
    assert_eq!((locate(), empty(unix_time() - 60)), (Err(Code::NotFound), 0));
    assert_eq!(bed.reveal(s, at.0, 1, 0).unwrap(), "x");
    let base = bed.arrange_more(s, (at.0, base), (true, false), &["t"], true, false, "Work").unwrap();
    assert_eq!((locate(), empty(u64::MAX)), (Ok(()), 0));
    assert_eq!(bed.arrange_more(s, (at.0, base), (true, false), &[], true, false, " "), Err(Code::BadRequest));
    bed.arrange_more(s, (at.0, base), (true, false), &["t"], true, true, "Work").unwrap();
    assert_eq!(empty(u64::MAX), 1);
    assert_eq!(bed.reveal(s, at.0, 1, 0), Err(Code::NotFound));
}

#[test]
fn a_second_item_has_what_was_typed_and_nothing_that_was_allowed() {
    let bed = Bed::new();
    let s = bed.unlock();
    let (item, base) = bed.add(s, [1; 16], [Some("a"), Some("me"), Some("old"), None, Some("note")]).unwrap();
    let base = bed.patch(s, (item, base), [None, None, Some("new"), None, None]).unwrap();
    let base = bed.arrange_more(s, (item, base), (true, true), &["t"], true, false, "Work").unwrap();
    let again = || {
        let b = bed.call(Op::Duplicate, |w| _ = w.array(5).u64(s).bytes(&[2; 16]).bytes(&item).bytes(&base).text("a 2"))?;
        let mut r = Request::new(&b)?;
        r.tuple(3)?;
        Ok((r.id()?, r.id()?))
    };
    let (second, revision) = again().unwrap();
    assert_eq!(again(), Ok::<_, Code>((second, revision)), "one request, one item");
    assert!(second != item && bed.reveal(s, second, 1, 0).unwrap() == "new" && bed.reveal(s, second, 2, 0).unwrap() == "note");
    assert_eq!(bed.reveal(s, second, 6, 0), Err(Code::NotFound));
    assert!(bed.shelves(s).contains(&(second, false, false, vec!["t".into()], 0)) && bed.more(s, second).place == "Work");
}

#[test]
fn a_password_that_was_made_can_be_found_but_is_no_item() {
    let bed = Bed::new();
    let s = bed.unlock();
    let keep = |site: &str, secret: &str| bed.call(Op::KeepMade, |w| _ = w.array(3).u64(s).text(site).text(secret)).map(|_| ());
    let list = || {
        let b = bed.call(Op::ListMade, |w| _ = w.array(1).u64(s)).unwrap();
        let mut r = Request::new(&b).ok().unwrap();
        (0..r.array(999).unwrap())
            .map(|_| {
                r.tuple(4).unwrap();
                let (id, base, site) = (r.id().unwrap(), r.id().unwrap(), r.text(999).unwrap().to_string());
                assert!(r.u64().unwrap() > 1_700_000_000);
                (id, base, site)
            })
            .collect::<Vec<_>>()
    };
    assert_eq!(keep("https://a.test", ""), Err(Code::BadRequest));
    keep("https://a.test", "one").unwrap();
    keep("https://a.test", "one").unwrap();
    let [(id, base, site)] = &list()[..] else { panic!() };
    assert_eq!((&**site, &*bed.reveal(s, *id, 1, 0).unwrap()), ("https://a.test", "one"));
    let shown = bed.call(Op::List, |w| _ = w.array(1).u64(s)).unwrap();
    assert_eq!(Request::new(&shown).ok().unwrap().array(9).ok(), Some(0));
    assert!(bed.shelves_with(s).is_empty());
    assert_eq!(bed.arrange(s, (*id, *base), true, false, &[], true), Err(Code::NotFound));
    assert_eq!(bed.patch(s, (*id, *base), [Some("x"), None, None, None, None]), Err(Code::NotFound));
    for n in 0..60 {
        keep("", &format!("n{n}")).unwrap();
    }
    assert_eq!(list().len(), MADE);
}

impl Bed {
    /// Each as `[vault, name, items]`.
    fn vaults(&self, s: u64) -> Vec<(String, String, u64)> {
        let b = self.call(Op::Vaults, |w| _ = w.array(1).u64(s)).unwrap();
        let mut r = Request::new(&b).ok().unwrap();
        let one = |r: &mut Request<'_>| {
            r.tuple(3).unwrap();
            (r.text(300).unwrap().into(), r.text(300).unwrap().into(), r.u64().unwrap())
        };
        (0..r.array(200).unwrap()).map(|_| one(&mut r)).collect()
    }
    fn name_vault(&self, s: u64, which: Option<&str>, name: &str) -> Outcome<String> {
        self.text(Op::NameVault, |w| {
            w.array(3).u64(s);
            optional(w, which);
            w.text(name);
        })
    }
    fn drop_vault(&self, s: u64, which: &str, trash: bool) -> Outcome<u64> {
        let b = self.call(Op::DropVault, |w| _ = w.array(3).u64(s).text(which).u64(trash.into()))?;
        let mut r = Request::new(&b)?;
        r.tuple(1)?;
        r.u64()
    }
}

#[test]
fn vaults_are_made_empty_renamed_and_dropped_without_losing_an_item() {
    let bed = Bed::new();
    let s = bed.unlock();
    let all = |want: &[(&str, &str, u64)]| {
        let want: Vec<_> = want.iter().map(|(v, n, c)| (v.to_string(), n.to_string(), *c)).collect();
        assert_eq!(bed.vaults(s), want);
    };
    all(&[("", "", 0)]);
    let work = bed.name_vault(s, None, "仕事").unwrap();
    all(&[("", "", 0), (&work, "仕事", 0)]);
    let a = bed.add(s, [1; 16], [Some("a"), None, Some("x"), None, None]).unwrap();
    let b = bed.add(s, [2; 16], [Some("b"), None, Some("x"), None, None]).unwrap();
    // As one was made before vaults had names of their own.
    let b = (b.0, bed.arrange_more(s, b, (false, false), &[], true, false, "Home").unwrap());
    let a = (a.0, bed.arrange_more(s, a, (true, false), &[], true, false, &work).unwrap());
    all(&[("", "", 0), ("Home", "Home", 1), (&work, "仕事", 1)]);

    assert_eq!(bed.name_vault(s, None, "Home"), Err(Code::AlreadyExists));
    assert_eq!(bed.name_vault(s, Some(&work), "Home"), Err(Code::AlreadyExists));
    assert_eq!(bed.name_vault(s, Some("other"), "Other"), Err(Code::NotFound));
    for bad in ["", " a", "a\nb", &"名".repeat(limits::TAG_NAME + 1), &"0a".repeat(16)] {
        assert_eq!(bed.name_vault(s, None, bad), Err(Code::BadRequest), "{bad}");
    }
    assert_eq!(bed.name_vault(s, Some("Home"), "Zuhause").unwrap(), "Home");
    assert_eq!(bed.name_vault(s, Some("Home"), "Zuhause").unwrap(), "Home");
    bed.name_vault(s, Some(""), "私用").unwrap();
    all(&[("", "私用", 0), ("Home", "Zuhause", 1), (&work, "仕事", 1)]);
    // None of them is an item.
    assert_eq!(bed.shelves_with(s).len(), 2);
    assert_eq!(bed.text(Op::Reveal, |w| _ = w.array(4).u64(s).bytes(&b.0).u64(1).u64(0)).unwrap(), "x");

    let b = (b.0, bed.arrange_more(s, b, (false, false), &[], true, true, "Home").unwrap());
    all(&[("", "私用", 0), ("Home", "Zuhause", 0), (&work, "仕事", 1)]);
    assert_eq!(bed.drop_vault(s, "", true), Err(Code::BadRequest));
    assert_eq!(bed.drop_vault(s, "Home", false), Ok(1));
    assert_eq!(bed.drop_vault(s, "Home", false), Err(Code::NotFound));
    assert_eq!(bed.drop_vault(s, &work, true), Ok(1));
    all(&[("", "私用", 0)]);
    for (item, favorite) in [(a.0, true), (b.0, false)] {
        let more = bed.more(s, item);
        assert!(more.trashed && more.place.is_empty());
        assert_eq!(bed.shelves_with(s).iter().find(|(x, _)| x.0 == item).unwrap().0.1, favorite);
    }
}

#[test]
fn an_import_brings_its_vaults_along() {
    let bed = Bed::new();
    let s = bed.unlock();
    let work = bed.name_vault(s, None, "Work").unwrap();
    let item = |title: &str, place: &str| {
        let mut p = ItemPayload::new(ItemKind::Login, title);
        p.shelf.place = place.into();
        p
    };
    let import = Import { items: vec![item("a", "Work"), item("b", "Club"), item("c", "")], ..Import::default() };
    keep_import(guard(&bed.service.slots).get(&bed.handle).unwrap(), s, import).unwrap();
    bed.call(Op::CommitImport, |w| _ = w.array(3).u64(s).bytes(&[5; 16]).array(3).u64(0).u64(1).u64(2)).unwrap();
    assert_eq!(bed.vaults(s), [("".into(), "".into(), 1), ("Club".into(), "Club".into(), 1), (work, "Work".into(), 1)]);
}

#[test]
fn tags_are_kept_as_they_were_given_or_refused() {
    let bed = Bed::new();
    let s = bed.unlock();
    let at = bed.add(s, [1; 16], [Some("a"), None, Some("x"), None, None]).unwrap();
    let many: Vec<String> = (0..=limits::TAGS).map(|n| n.to_string()).collect();
    let many: Vec<&str> = many.iter().map(|s| &**s).collect();
    let long = "名".repeat(limits::TAG_NAME + 1);
    for tags in [&["a", "a"][..], &[""], &[" a"], &["a\nb"], &[&long], &many] {
        assert_eq!(bed.arrange(s, at, true, false, tags, true), Err(Code::BadRequest), "{tags:?}");
    }
    bed.arrange(s, at, true, false, &["仕事", &long[..3 * limits::TAG_NAME]], true).unwrap();
    assert_eq!(bed.shelves(s), [(at.0, true, false, vec!["仕事".into(), long[..3 * limits::TAG_NAME].into()], 0)]);
    assert_eq!(bed.arrange(s, at, false, false, &[], true), Err(Code::RevisionConflict));
}

#[test]
fn what_is_in_the_archive_is_read_but_not_used() {
    let bed = Bed::new();
    let s = bed.unlock();
    let b = bed.call(Op::Add, |w| {
        w.array(4).u64(s).bytes(&[1; 16]).u64(1).array(8);
        [Some("site"), Some("me"), Some("dummy"), None].into_iter().for_each(|t| optional(w, t));
        w.array(1).array(1).array(2).text("https://a.test").u64(0).array(0).array(0).array(0);
    });
    let b = b.unwrap();
    let mut r = Request::new(&b).ok().unwrap();
    r.tuple(3).unwrap();
    let at = (r.id().unwrap(), r.id().unwrap());
    let found = || {
        let b = bed.call(Op::Match, |w| _ = w.array(4).u64(s).u64(1).u64(1).text("https://a.test")).unwrap();
        Request::new(&b).ok().unwrap().array(9).unwrap()
    };
    let locate = || bed.call(Op::Locate, |w| _ = w.array(2).u64(s).text("op://Gluon/site/password")).map(|_| ());
    let fill = |base: [u8; 16]| bed.call(Op::Fill, |w| _ = w.array(7).u64(s).u64(1).u64(1).text("https://a.test").bytes(&at.0).bytes(&base).u64(0)).map(|_| ());
    assert_eq!((found(), locate(), fill(at.1)), (1, Ok(()), Ok(())));
    let base = bed.arrange(s, at, false, true, &[], true).unwrap();
    assert_eq!((found(), locate(), fill(base)), (0, Err(Code::NotFound), Err(Code::NotFound)));
    assert_eq!(bed.reveal(s, at.0, 1, 0).unwrap(), "dummy");
    let base = bed.arrange(s, (at.0, base), false, false, &[], true).unwrap();
    assert_eq!((found(), locate(), fill(base)), (1, Ok(()), Ok(())));
}

#[test]
fn weak_and_repeated_passwords_are_told_without_showing_any() {
    let bed = Bed::new();
    let s = bed.unlock();
    let good = "kT9#vLq2!xWz7@pR";
    let add = |n: u8, user: &str, secret: &str| bed.add(s, [n; 16], [Some("t"), Some(user), Some(secret), None, None]).unwrap();
    let (weak, a, b) = (add(1, "me", "password1"), add(2, "me", good), add(3, "me", good));
    add(4, "me", "Qz8$mNc4&yHb6*dJ");
    let named = add(5, "hanakoyamada1987", "hanakoyamada1987!");
    let review = || {
        let bytes = bed.call(Op::Review, |w| _ = w.array(1).u64(s)).unwrap();
        assert!(!bytes.windows(good.len()).any(|w| w == good.as_bytes()));
        let mut r = Request::new(&bytes).ok().unwrap();
        let mut all: Vec<_> = (0..r.array(99).unwrap())
            .map(|_| {
                r.tuple(4).unwrap();
                let one = (r.id().unwrap(), r.flag().unwrap(), r.u64().unwrap());
                assert!(!r.flag().unwrap(), "no site is known");
                one
            })
            .collect();
        all.sort();
        all
    };
    assert_eq!(review(), [(weak.0, true, 0), (a.0, false, 1), (b.0, false, 1), (named.0, true, 0)]);
    bed.arrange(s, b, false, true, &[], true).unwrap();
    assert_eq!(review(), [(weak.0, true, 0), (named.0, true, 0)]);
}

#[test]
fn a_leaked_password_is_found_without_telling_which_one_is_meant() {
    let bed = Bed::new();
    let s = bed.unlock();
    let add = |n: u8, secret: &str| bed.add(s, [n; 16], [Some("t"), Some("me"), Some(secret), None, None]).unwrap();
    let (leaked, away) = (add(1, "password"), add(2, "other"));
    bed.arrange(s, away, false, true, &[], true).unwrap();
    let b = bed.call(Op::LeakPrefixes, |w| _ = w.array(1).u64(s)).unwrap();
    let mut r = Request::new(&b).ok().unwrap();
    assert_eq!(r.array(9).unwrap(), 1, "not what is in the archive");
    r.tuple(3).unwrap();
    assert_eq!((r.id().unwrap(), r.id().unwrap(), r.text(9).unwrap()), (leaked.0, leaked.1, "5BAA6"));
    let count = |base: [u8; 16], answer: &str| {
        let b = bed.call(Op::LeakCount, |w| _ = w.array(4).u64(s).bytes(&leaked.0).bytes(&base).text(answer))?;
        let mut r = Request::new(&b).ok().unwrap();
        r.tuple(1).unwrap();
        Ok(r.u64().unwrap())
    };
    assert_eq!(count(leaked.1, "1E4C9B93F3F0682250B6CF8331B7EE68FD8:7\r\n"), Ok(7));
    assert_eq!(count(leaked.1, "0018A45C4D1DEF81644B54AB7F969B88D65:7"), Ok(0));
    assert_eq!(count(leaked.1, "sorry"), Err(Code::BadRequest));
    assert_eq!(count([9; 16], "0018A45C4D1DEF81644B54AB7F969B88D65:7"), Err(Code::RevisionConflict));
}

#[test]
fn a_file_stays_with_its_item_until_that_goes_for_good() {
    let bed = Bed::new();
    let s = bed.unlock();
    let dir = tempfile::tempdir().unwrap();
    let (from, to) = (dir.path().join("from"), dir.path().join("to"));
    // Every byte of a place tells which piece it is in.
    let data: Vec<u8> = (0..limits::FILE_PIECE * 2 + 5).map(|i| (i / limits::FILE_PIECE * 100 + i % 97) as u8).collect();
    std::fs::write(&from, &data).unwrap();
    let parent = bed.add(s, [1; 16], [Some("t"), Some("me"), Some("secret"), None, None]).unwrap();
    let add = |file: u8, at: ([u8; 16], [u8; 16]), name: &str| {
        let b = bed.call(Op::AddFile, |w| _ = w.array(6).u64(s).bytes(&[file; 16]).bytes(&at.0).bytes(&at.1).text(name).text(from.to_str().unwrap()))?;
        let mut r = Request::new(&b).ok().unwrap();
        r.tuple(3).unwrap();
        Ok((r.id().unwrap(), r.id().unwrap()))
    };
    let files = |item: [u8; 16]| {
        let b = bed.call(Op::Files, |w| _ = w.array(2).u64(s).bytes(&item)).unwrap();
        let mut r = Request::new(&b).ok().unwrap();
        (0..r.array(99).unwrap()).map(|_| { r.tuple(4).unwrap(); (r.id().unwrap()[0], r.text(99).unwrap().to_owned(), r.u64().unwrap(), r.flag().unwrap()) }).collect::<Vec<_>>()
    };
    let save = |file: u8| bed.call(Op::SaveFile, |w| _ = w.array(4).u64(s).bytes(&parent.0).bytes(&[file; 16]).text(to.to_str().unwrap())).map(|_| ());

    assert_eq!(add(1, (parent.0, [9; 16]), "b.pdf"), Err(Code::RevisionConflict));
    let now = add(1, parent, "b.pdf").unwrap();
    assert!(now.0 == parent.0 && now.1 != parent.1, "the item says that it has files");
    assert_eq!(add(1, parent, "b.pdf"), Ok(now), "the same again");
    std::fs::write(&from, b"").unwrap();
    assert_eq!(add(2, now, "a.txt"), Ok(now), "a second one leaves the item as it was");
    let size = data.len() as u64;
    assert_eq!(files(parent.0), [(2, "a.txt".into(), 0, true), (1, "b.pdf".into(), size, true)]);
    save(1).unwrap();
    assert!(std::fs::read(&to).unwrap() == data);
    assert_eq!(save(1), Err(Code::Storage), "never over another file");
    assert_eq!(save(7), Err(Code::NotFound));
    let listed = bed.call(Op::List, |w| _ = w.array(1).u64(s)).unwrap();
    assert_eq!(Request::new(&listed).ok().unwrap().array(99).unwrap(), 1, "nothing of it in the list");

    std::fs::File::create(&from).unwrap().set_len(limits::FILE as u64 + 1).unwrap();
    assert_eq!(add(3, now, "c"), Err(Code::ResourceLimit));
    bed.call(Op::RemoveFile, |w| _ = w.array(4).u64(s).bytes(&parent.0).bytes(&now.1).bytes(&[2; 16])).unwrap();
    assert_eq!(files(parent.0).len(), 1);

    // A wrong revision deletes nothing, and the right one everything.
    let delete = |base: [u8; 16]| bed.call(Op::Delete, |w| _ = w.array(4).u64(s).bytes(&[4; 16]).bytes(&parent.0).bytes(&base)).map(|_| ());
    assert_eq!(delete(parent.1), Err(Code::RevisionConflict));
    assert_eq!(files(parent.0).len(), 1);
    delete(now.1).unwrap();
    std::fs::remove_file(&to).unwrap();
    assert_eq!(save(1), Err(Code::NotFound));
}

#[test]
fn the_files_of_an_export_come_along() {
    let bed = Bed::new();
    let s = bed.unlock();
    let slot = guard(&bed.service.slots).get(&bed.handle).cloned().unwrap();
    let items = ["a", "b"].map(|t| ItemPayload::new(ItemKind::Note, t));
    let files = vec![vault_import::Attached { item: 1, name: "x.txt".into(), data: Zeroizing::new(b"dummy".to_vec()) }];
    keep_import(&slot, s, Import { items: items.into(), files, ..Import::default() }).unwrap();
    let commit = || bed.call(Op::CommitImport, |w| _ = w.array(3).u64(s).bytes(&[1; 16]).array(1).u64(1)).map(|_| ());
    commit().unwrap();
    let b = bed.call(Op::List, |w| _ = w.array(1).u64(s)).unwrap();
    let mut r = Request::new(&b).ok().unwrap();
    assert_eq!(r.array(9).unwrap(), 1);
    r.tuple(13).unwrap();
    let item = r.id().unwrap();
    let b = bed.call(Op::Files, |w| _ = w.array(2).u64(s).bytes(&item)).unwrap();
    let mut r = Request::new(&b).ok().unwrap();
    assert_eq!(r.array(9).unwrap(), 1);
    r.tuple(4).unwrap();
    r.id().unwrap();
    assert_eq!((r.text(9).unwrap(), r.u64().unwrap()), ("x.txt", 5));
}

/// `vectors` holds a vault from before the format was fixed, and one that a later version wrote.
#[test]
fn a_vault_of_another_version_is_told_apart_and_stays() {
    let stored = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../vectors");
    for (kind, password, situation, why) in [("trial", "dummy trial password", 3, Code::TrialFormat), ("later", "dummy vector password", 1, Code::UnsupportedFormat)] {
        let mut bed = Bed::new();
        let place = bed.place();
        bed.close();
        for (from, to) in [("vault", "vault.db"), ("checkpoint", "checkpoint")] {
            std::fs::copy(stored.join(kind).join(from), place.join(to)).unwrap();
        }
        let before = std::fs::read(place.join("vault.db")).unwrap();
        assert_eq!(bed.open(), situation, "{kind}");
        assert_eq!(bed.unlock_with(1, password), Err(why));
        let id = bed.rescuable()[0].0.clone();
        assert_eq!(bed.examine(&id, password), Err(why));
        let file = stored.join(kind).join("backup");
        let verify = |w: &mut Writer| _ = w.array(3).text(file.to_str().unwrap()).u64(1).text(password);
        assert_eq!(bed.call(Op::VerifyBackup, verify).err(), Some(why), "not called damaged");
        // A new one is made only on request, and the file stays.
        assert_eq!(bed.call(Op::Create, |w| _ = w.array(2).text(PASSWORD).u64(0)).err(), Some(Code::AlreadyExists));
        bed.call(Op::Create, |w| _ = w.array(2).text(PASSWORD).u64(1)).unwrap();
        bed.unlock();
        assert_ne!(bed.place(), place);
        assert!(std::fs::read(place.join("vault.db")).unwrap() == before);
    }
}

/// Otherwise a program without the owner's keychain could have a vault given up that is in use.
#[test]
fn a_file_alone_cannot_claim_to_be_a_trial() {
    // The number in the database, and the one in what the password opens.
    let inside = "UPDATE vault SET bootstrap = CAST(substr(bootstrap, 1, 2) || x'00' || substr(bootstrap, 4) AS BLOB)";
    for (claim, open, unlock) in [("PRAGMA user_version = 2", 2, Code::AnchorMissing), (inside, 1, Code::IntegrityFailure)] {
        let mut bed = Bed::new();
        let place = bed.place();
        let id = bed.rescuable()[0].0.clone();
        bed.close();
        sql(&place, claim);
        assert_eq!(bed.open(), open, "{claim}");
        for password in [PASSWORD, OTHER] {
            // A vault that needs rescue is not opened at all, and that is all this says.
            assert_eq!(bed.unlock_with(1, password), Err(unlock), "{claim}");
            assert_eq!(bed.examine(&id, password), Err(Code::IntegrityFailure), "{claim}");
        }
        // Without a note nobody knows, so it is not said either.
        bed.close();
        std::fs::remove_file(place.join("checkpoint")).unwrap();
        assert_eq!(bed.open(), 2);
        assert_eq!(bed.examine(&id, PASSWORD), Err(Code::IntegrityFailure), "{claim}");
    }
}

/// A backup that waits for a disk holds on to the vault for as long as that takes.
#[test]
fn a_closed_vault_can_be_opened_again_whoever_still_holds_it() {
    let mut bed = Bed::new();
    bed.unlock();
    let held = guard(&bed.service.slots).get(&bed.handle).cloned().unwrap();
    bed.close();
    assert_eq!(bed.open(), 1);
    bed.unlock();
    assert!(guard(&held).vault.is_none());
}

fn flip(file: &Path, at: usize) {
    let mut bytes = std::fs::read(file).unwrap();
    bytes[at] ^= 1;
    std::fs::write(file, bytes).unwrap();
}

fn sql(place: &Path, change: &str) {
    rusqlite::Connection::open(place.join("vault.db")).unwrap().execute_batch(change).unwrap();
}

#[test]
fn a_wrong_password_after_a_refusal_does_not_close_the_ways_out() {
    let mut bed = Bed::new();
    let first = std::fs::read(bed.place().join("vault.db")).unwrap();
    let s = bed.unlock();
    let file = bed.backup(s);
    for n in 1..7 {
        bed.add(s, [n; 16], [Some("t"), None, None, None, None]).unwrap();
    }
    bed.close();
    std::fs::write(bed.place().join("vault.db"), &first).unwrap();
    bed.open();
    assert_eq!(bed.unlock_with(1, PASSWORD), Err(Code::RollbackRejected));
    assert_eq!(bed.unlock_with(1, OTHER), Err(Code::UnlockFailed));
    let place = bed.rescuable()[0].0.clone();
    bed.examine(&place, PASSWORD).unwrap();
    // Locking forgets what was shown, so nobody else can finish it.
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    assert_eq!(bed.rescue(&place, PASSWORD), Err(Code::NotFound));
    bed.restore(&file, 0).unwrap();
    bed.unlock_with(1, OTHER).unwrap();
    assert_eq!(bed.examine(&place, PASSWORD), Err(Code::AlreadyExists), "accepted again");
}

#[test]
fn a_forgotten_password_does_not_make_backups_useless() {
    let bed = Bed::new();
    let s = bed.unlock();
    let file = bed.backup(s);
    let old = bed.place();
    let start_over = |yes: u64| bed.call(Op::Create, |w| _ = w.array(2).text(PASSWORD).u64(yes)).map(|_| ());
    assert_eq!(bed.restore(&file, 1), Err(Code::AlreadyExists), "not while it is open");
    assert_eq!(start_over(1), Err(Code::AlreadyExists), "not while it is open");
    bed.unlock_with(1, PASSWORD).unwrap();
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    assert_eq!(bed.restore(&file, 0), Err(Code::AlreadyExists), "not without being told");
    assert_eq!(start_over(0), Err(Code::AlreadyExists), "not without being told");
    bed.restore(&file, 1).unwrap();
    bed.unlock_with(1, OTHER).unwrap();
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    start_over(1).unwrap();
    bed.unlock_with(1, PASSWORD).unwrap();
    assert!(old.join("vault.db").exists() && bed.rescuable().len() == 3, "nothing is deleted");
}

#[test]
fn a_vault_that_could_not_be_named_leaves_nothing_behind() {
    let mut bed = Bed { dir: tempfile::tempdir().unwrap(), service: Arc::default(), handle: 0 };
    bed.open();
    let obstacle = PathBuf::from(bed.folder()).join("current.note-kept-in-a-file");
    std::fs::create_dir_all(&obstacle).unwrap();
    let create = |bed: &Bed| bed.call(Op::Create, |w| _ = w.array(2).text(PASSWORD).u64(0)).map(|_| ());
    assert_eq!(create(&bed), Err(Code::CheckpointUnavailable));
    std::fs::remove_dir(&obstacle).unwrap();
    assert_eq!(bed.open(), 0);
    create(&bed).unwrap();
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
mod keychain;

/// An item and its revision.
type At = ([u8; 16], [u8; 16]);

fn at(b: Reply) -> At {
    let mut r = Request::new(&b).ok().unwrap();
    r.tuple(3).unwrap();
    (r.id().unwrap(), r.id().unwrap())
}

impl Bed {
    fn ssh_key(&self, s: u64) -> At {
        at(self.call(Op::MakeSshKey, |w| _ = w.array(3).u64(s).bytes(&random::<16>(&OsEntropy).unwrap()).text("CANARY-key")).unwrap())
    }
    fn set_rule(&self, s: u64, (item, base): At, id: &[u8], name: &str, per_hour: u64) -> Outcome<At> {
        let request = random::<16>(&OsEntropy).unwrap();
        self.call(Op::SetRule, |w| {
            w.array(5).u64(s).bytes(&request).bytes(&item).bytes(&base);
            w.array(4).bytes(id).text(name).u64(per_hour).array(1).u64(1);
        })
        .map(at)
    }
    /// What `ssh-keygen` would hold: the public key, and the whole answer that a signature of `data` must be.
    fn expected(&self, s: u64, (item, _): At, data: &[u8]) -> (Vec<u8>, Vec<u8>) {
        let k = vault_use::ssh::Signer::read(&self.reveal(s, item, 1, 0).unwrap()).unwrap();
        (k.key(), vault_use::ssh::ForGit::read(data).map(|d| k.sign(&d)).unwrap_or_default())
    }
    fn ssh(&self, s: u64, now: u64, message: &[u8]) -> Outcome<(Vec<u8>, u64, Option<String>)> {
        let b = self.call(Op::SshAnswer, |w| _ = w.array(3).u64(s).u64(now).bytes(message))?;
        let mut r = Request::new(&b)?;
        r.tuple(3)?;
        Ok((r.message()?.to_vec(), r.u64()?, used(&mut r)?))
    }
    fn revision(&self, s: u64, item: [u8; 16]) -> [u8; 16] {
        let vault = self.service.slots.lock().unwrap()[&self.handle].clone();
        let slot = vault.lock().unwrap();
        slot.vault.as_ref().unwrap().revision(slot.current(s).unwrap(), ItemId(item)).unwrap().0
    }
    /// Changes when the one rule of an item ends, as no program outside could. Gives what is there then.
    fn ends(&self, s: u64, item: [u8; 16], change: impl Fn(Option<u64>) -> Option<u64>) -> Option<u64> {
        let vault = self.service.slots.lock().unwrap()[&self.handle].clone();
        let mut slot = vault.lock().unwrap();
        let slot = &mut *slot;
        let (_, session) = slot.session.as_ref().filter(|(n, _)| *n == s).unwrap();
        let v = slot.vault.as_mut().unwrap();
        let (base, mut p) = v.read(session, ItemId(item)).unwrap();
        let old = p.rules[0].until;
        p.rules[0].until = change(old);
        if p.rules[0].until != old {
            v.put(session, RequestId(random(&OsEntropy).unwrap()), ItemId(item), Some(base), &p).unwrap();
        }
        p.rules[0].until
    }
    /// The one rule of an item, as the list shows it.
    fn rules(&self, s: u64) -> Vec<(Vec<u8>, String, u64)> {
        let mut all = Vec::new();
        let vault = self.service.slots.lock().unwrap()[&self.handle].clone();
        let slot = vault.lock().unwrap();
        let (v, session) = (slot.vault.as_ref().unwrap(), slot.current(s).unwrap());
        each_item(v, session, |_, _, p| all.extend(p.rules.iter().map(|r| (r.id.0.to_vec(), r.name.clone(), r.per_hour)))).unwrap();
        all
    }
}

/// Which rule of which item.
fn used(r: &mut Request<'_>) -> Outcome<Option<String>> {
    match r.array(2)? {
        0 => Ok(None),
        _ => {
            let rule = r.text(4096)?.to_owned();
            Ok(Some(format!("{rule} of {}", r.text(4096)?)))
        }
    }
}
fn string(s: &[u8]) -> Vec<u8> {
    [&(s.len() as u32).to_be_bytes(), s].concat()
}
fn for_git(hash: u8) -> Vec<u8> {
    [&b"SSHSIG"[..], &string(b"git"), &string(b""), &string(b"sha512"), &string(&[hash; 64])].concat()
}
fn wanted(key: &[u8], data: &[u8]) -> Vec<u8> {
    [&[13][..], &string(key), &string(data), &[0; 4]].concat()
}
const NO_KEYS: [u8; 5] = [12, 0, 0, 0, 0];

#[test]
fn an_ssh_key_signs_only_under_a_rule_and_only_for_git() {
    let bed = Bed::new();
    let s = bed.unlock();
    let made = bed.ssh_key(s);
    let (key, right) = bed.expected(s, made, &for_git(1));
    let ask = wanted(&key, &for_git(1));
    assert_eq!(bed.ssh(s, 0, &[11]).unwrap(), (NO_KEYS.into(), 0, None), "without a rule nobody hears of the key");
    assert_eq!(bed.ssh(s, 0, &ask).unwrap(), (vec![5], 3, None));

    bed.set_rule(s, made, &[], "CANARY-rule", 2).unwrap();
    let keys = bed.ssh(s, 0, &[11]).unwrap();
    assert_eq!(keys.0, [&[12, 0, 0, 0, 1][..], &string(&key), &string(b"Gluon")].concat());
    let named = Some("CANARY-rule of CANARY-key".to_owned());
    assert_eq!(bed.ssh(s, 0, &ask).unwrap(), (right, 1, named.clone()));

    let login = [&string(&[9; 32])[..], &[50], &string(b"git"), &string(b"ssh-connection"), &string(b"publickey"), &[1], &string(b"ssh-ed25519"), &string(&key)].concat();
    let file = [&b"SSHSIG"[..], &string(b"file"), &string(b""), &string(b"sha512"), &string(&[1; 64])].concat();
    for data in [login, file] {
        assert_eq!(bed.ssh(s, 0, &wanted(&key, &data)).unwrap(), (vec![5], 2, named.clone()));
    }
    // Add, remove, remove all, lock, unlock, extension, and a request with something after it.
    for other in [&[17][..], &[18], &[19], &[22], &[23], &[27], &[], &[&ask[..], &[0]].concat()] {
        assert_eq!(bed.ssh(s, 0, other).unwrap(), (vec![5], 5, None));
    }
    assert_eq!(bed.ssh(s, 0, &ask).unwrap().1, 1, "what was refused did not count");
    assert_eq!(bed.ssh(s, 0, &ask).unwrap(), (vec![5], 4, named));
    assert_eq!(bed.ssh(s, 0, &vec![11; limits::SSH_MESSAGE + 1]), Err(Code::BadRequest));
}

#[test]
fn a_rule_ends_with_every_change_that_the_owner_did_not_allow_it_for() {
    let bed = Bed::new();
    let s = bed.unlock();
    let signs = |now: At, s| bed.ssh(s, 0, &wanted(&bed.expected(s, now, &for_git(1)).0, &for_git(1))).unwrap().1;

    let edited = bed.set_rule(s, bed.ssh_key(s), &[], "r", 9).unwrap();
    assert_eq!(signs(edited, s), 1);
    let edited = at(bed.call(Op::Edit, |w| { w.array(5).u64(s).bytes(&[1; 16]).bytes(&edited.0).bytes(&edited.1); simple(w, [Some("new title"), None, None, None, None]); }).unwrap());
    assert_eq!((signs(edited, s), bed.rules(s).len()), (3, 0));

    let removed = bed.set_rule(s, edited, &[], "r", 9).unwrap();
    assert_eq!(signs(removed, s), 1);
    let id = bed.rules(s)[0].0.clone();
    let remove = |base: [u8; 16], id: &[u8]| bed.call(Op::RemoveRule, |w| _ = w.array(5).u64(s).bytes(&[2; 16]).bytes(&removed.0).bytes(&base).bytes(id));
    assert_eq!(remove(edited.1, &id).err(), Some(Code::RevisionConflict));
    assert_eq!(remove(removed.1, &[7; 16]).err(), Some(Code::NotFound));
    let removed = at(remove(removed.1, &id).unwrap());
    assert_eq!((signs(removed, s), bed.rules(s).len()), (3, 0));

    let deleted = bed.set_rule(s, removed, &[], "r", 9).unwrap();
    let key = bed.expected(s, deleted, &[]).0;
    bed.call(Op::Delete, |w| _ = w.array(4).u64(s).bytes(&[3; 16]).bytes(&deleted.0).bytes(&deleted.1)).unwrap();
    assert_eq!(bed.ssh(s, 0, &wanted(&key, &for_git(1))).unwrap().1, 3);

    bed.set_rule(s, bed.ssh_key(s), &[], "r", 9).unwrap();
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    for message in [vec![11], wanted(&key, &for_git(1))] {
        assert_eq!(bed.ssh(s, 0, &message), Err(Code::SessionExpired));
    }
}

#[test]
fn uses_go_on_being_counted_across_locks_and_changes_of_the_rule() {
    let mut bed = Bed::new();
    let mut s = bed.unlock();
    let made = bed.set_rule(s, bed.ssh_key(s), &[], "r", 2).unwrap();
    let ask = wanted(&bed.expected(s, made, &[]).0, &for_git(1));
    assert_eq!([0, 10].map(|t| bed.ssh(s, t, &ask).unwrap().1), [1, 1]);
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    s = bed.unlock();
    assert_eq!(bed.ssh(s, 20, &ask).unwrap().1, 4);
    bed.close();
    bed.open();
    s = bed.unlock();
    assert_eq!(bed.ssh(s, 20, &ask).unwrap().1, 4);
    let id = bed.rules(s)[0].0.clone();
    bed.set_rule(s, made, &id, "another name", 3).unwrap();
    assert_eq!(bed.rules(s), [(id, "another name".into(), 3)]);
    assert_eq!([20, 20, 3600, 3600].map(|t| bed.ssh(s, t, &ask).unwrap().1), [1, 4, 1, 4]);
}

#[test]
fn a_rule_must_fit_the_item_and_be_the_only_one_of_its_kind() {
    let bed = Bed::new();
    let s = bed.unlock();
    let made = bed.ssh_key(s);
    for (name, n) in [("", 1), (" ", 1), ("a\nb", 1), ("r", 0), ("r", limits::RULE_PER_HOUR + 1), (&"r".repeat(limits::RULE_NAME + 1), 1)] {
        assert_eq!(bed.set_rule(s, made, &[], name, n).err(), Some(Code::BadRule));
    }
    assert_eq!(bed.set_rule(s, made, &[1; 16], "r", 1).err(), Some(Code::NotFound));
    assert_eq!(bed.set_rule(s, made, &[1; 15], "r", 1).err(), Some(Code::BadRequest));
    let now = bed.set_rule(s, made, &[], "r", 1).unwrap();
    assert_eq!(bed.set_rule(s, made, &[], "r", 1).err(), Some(Code::RevisionConflict));
    assert_eq!(bed.set_rule(s, now, &[], "r", 1).err(), Some(Code::AlreadyExists));
    let login = bed.add(s, [1; 16], [Some("t"), None, Some(&bed.reveal(s, made.0, 1, 0).unwrap()), None, None]).unwrap();
    assert_eq!(bed.set_rule(s, login, &[], "r", 1).err(), Some(Code::BadKey), "not an SSH key item");
    let other = bed.call(Op::Add, |w| { w.array(4).u64(s).bytes(&[2; 16]).u64(4); simple(w, [Some("t"), None, Some("not a key"), None, None]); }).unwrap();
    assert_eq!(bed.set_rule(s, at(other), &[], "r", 1).err(), Some(Code::BadKey));
    assert_eq!(bed.rules(s).len(), 1);
}

/// The backup may be from before a rule was narrowed or removed.
#[test]
fn a_backup_brings_no_rule_back() {
    let bed = Bed::new();
    let s = bed.unlock();
    let made = bed.set_rule(s, bed.ssh_key(s), &[], "r", 1000).unwrap();
    let ask = wanted(&bed.expected(s, made, &[]).0, &for_git(1));
    assert_eq!(bed.ssh(s, 0, &ask).unwrap().1, 1);
    let file = bed.backup(s);
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    bed.restore(&file, 1).unwrap();
    let s = bed.unlock_with(1, OTHER).unwrap();
    assert_eq!(bed.rules(s), []);
    assert_eq!(bed.ssh(s, 1, &ask).unwrap().1, 3);
}

/// Whoever can write to the disk puts an old vault back, and the owner has no way on but to rescue it.
#[test]
fn an_old_vault_put_back_and_rescued_brings_no_rule_back() {
    let mut bed = Bed::new();
    let s = bed.unlock();
    let key = bed.set_rule(s, bed.ssh_key(s), &[], "r", 1000).unwrap();
    let token = bed.add(s, [1; 16], [Some("a"), None, Some(TOKEN), None, None]).unwrap();
    bed.allow(s, token, &[], "web", "/*").unwrap();
    let ask = wanted(&bed.expected(s, key, &[]).0, &for_git(1));
    assert_eq!((bed.ssh(s, 0, &ask).unwrap().1, bed.http(s, 0, "web", "GET", "/a").unwrap().0), (1, 1));
    let old = std::fs::read(bed.place().join("vault.db")).unwrap();
    let id = bed.rules(s).into_iter().find(|r| r.1 == "r").unwrap().0;
    bed.call(Op::RemoveRule, |w| _ = w.array(5).u64(s).bytes(&[9; 16]).bytes(&key.0).bytes(&key.1).bytes(&id)).unwrap();
    for n in 2..8 {
        bed.add(s, [n; 16], [Some("t"), None, None, None, None]).unwrap();
    }
    bed.close();
    std::fs::write(bed.place().join("vault.db"), &old).unwrap();
    bed.open();
    assert_eq!(bed.unlock_with(1, PASSWORD), Err(Code::RollbackRejected));
    let place = bed.rescuable()[0].0.clone();
    bed.examine(&place, PASSWORD).unwrap();
    bed.rescue(&place, PASSWORD).unwrap();
    let s = bed.unlock_with(1, OTHER).unwrap();
    assert_eq!(bed.rules(s), []);
    assert_eq!((bed.ssh(s, 1, &ask).unwrap().1, bed.http(s, 1, "web", "GET", "/a").unwrap().0), (3, 3), "both are unknown");
}

const TOKEN: &str = "ghp_x7Kq2mVt9RbZ4wLs";
const OTHER_TOKEN: &str = "ghp_Jd83hQp0ZsX5nYcA";

/// A rule for GET and POST to api.test, as a bearer token.
fn web(w: &mut Writer, id: &[u8], name: &str, path: &str) {
    w.array(4).bytes(id).text(name).u64(2);
    w.array(7).u64(2).text("api.test").u64(443).u64(5).text(path).array(1).u64(1).u64(10);
}

#[test]
fn a_rule_ends_after_thirty_days_and_begins_again_with_a_new_yes() {
    let bed = Bed::new();
    let s = bed.unlock();
    let key = bed.set_rule(s, bed.ssh_key(s), &[], "r", 9).unwrap();
    let token = bed.allow(s, bed.add(s, [1; 16], [Some("a"), None, Some(TOKEN), None, None]).unwrap(), &[], "web", "/*").unwrap();
    let ask = wanted(&bed.expected(s, key, &[]).0, &for_git(1));
    let results = || (bed.ssh(s, 0, &ask).unwrap(), bed.http(s, 0, "web", "GET", "/a").unwrap());
    let both = || { let (a, b) = results(); (a.1, b.0) };
    let now = unix_time();
    for item in [key, token] {
        let left = bed.ends(s, item.0, |t| t).unwrap() - now;
        assert!((limits::RULE_LIFE - 60..=limits::RULE_LIFE + 60).contains(&left));
    }
    assert_eq!(both(), (1, 1));
    for end in [now, now + 2 * limits::RULE_LIFE] {
        for item in [key, token] {
            bed.ends(s, item.0, |_| Some(end));
        }
        let (signed, sent) = results();
        assert_eq!((&*signed.0, signed.1, signed.2.as_deref()), (&vault_use::ssh::REFUSED[..], 15, Some("r of CANARY-key")));
        assert_eq!((sent.0, sent.1.as_deref(), sent.2.is_none()), (15, Some("web of a"), true));
    }
    // Those from before end only when the owner says so.
    for item in [key, token] {
        bed.ends(s, item.0, |_| None);
    }
    assert_eq!(both(), (1, 1));
    bed.ends(s, key.0, |_| Some(1));
    let (id, base) = (bed.rules(s).into_iter().find(|r| r.1 == "r").unwrap().0, bed.revision(s, key.0));
    bed.set_rule(s, (key.0, base), &id, "r", 9).unwrap();
    assert_eq!(both().0, 1);
}

/// The same key in two items: the one that still works counts.
#[test]
fn an_ended_rule_does_not_stand_before_another() {
    let bed = Bed::new();
    let s = bed.unlock();
    let one = bed.set_rule(s, bed.ssh_key(s), &[], "r", 9).unwrap();
    let copy = bed.reveal(s, one.0, 1, 0).unwrap();
    let two = bed.call(Op::Add, |w| { w.array(4).u64(s).bytes(&[2; 16]).u64(4); simple(w, [Some("t"), None, Some(&copy), None, None]); }).unwrap();
    let two = bed.set_rule(s, at(two), &[], "r", 9).unwrap();
    let ask = wanted(&bed.expected(s, one, &[]).0, &for_git(1));
    for (gone, kept) in [(one, two), (two, one)] {
        bed.ends(s, gone.0, |_| Some(1));
        bed.ends(s, kept.0, |_| None);
        assert_eq!(bed.ssh(s, 0, &ask).unwrap().1, 1);
    }
}

type Sent = (String, Vec<(String, String)>, Vec<String>);

impl Bed {
    fn allow(&self, s: u64, (item, base): At, id: &[u8], name: &str, path: &str) -> Outcome<At> {
        let request = random::<16>(&OsEntropy).unwrap();
        self.call(Op::SetRule, |w| { w.array(5).u64(s).bytes(&request).bytes(&item).bytes(&base); web(w, id, name, path); }).map(at)
    }
    fn http(&self, s: u64, now: u64, name: &str, method: &str, target: &str) -> Outcome<(u64, Option<String>, Option<Sent>)> {
        let b = self.call(Op::HttpPrepare, |w| _ = w.array(7).u64(s).u64(now).text(name).text(method).text(target).array(1).array(2).text("Accept").text("x/y").u64(0))?;
        let mut r = Request::new(&b)?;
        r.tuple(3)?;
        let text = |r: &mut Request<'_>| r.text(8192).map(str::to_owned);
        let (result, name) = (r.u64()?, used(&mut r)?);
        let sent = r.some(|r| {
            r.tuple(3)?;
            let url = text(r)?;
            let headers = (0..r.array(20)?).map(|_| { r.tuple(2)?; Ok((text(r)?, text(r)?)) }).collect::<Outcome<_>>()?;
            Ok((url, headers, (0..r.array(2)?).map(|_| text(r)).collect::<Outcome<_>>()?))
        })?;
        r.end()?;
        Ok((result, name, sent))
    }
}

#[test]
fn a_request_is_prepared_only_under_its_rule_and_only_so_often() {
    let bed = Bed::new();
    let mut s = bed.unlock();
    let token = at(bed.call(Op::Add, |w| { w.array(4).u64(s).bytes(&[1; 16]).u64(3); simple(w, [Some("CANARY-t"), None, Some(TOKEN), None, None]); }).unwrap());
    assert_eq!(bed.http(s, 0, "api", "GET", "/v1/a").unwrap(), (3, None, None));
    let made = bed.allow(s, token, &[], "api", "/v1/*").unwrap();
    let named = Some("api of CANARY-t".to_owned());
    for (method, target) in [("GET", "/v2"), ("GET", "/v1/../v2"), ("PUT", "/v1/a"), ("GET", "/v1/%2e%2e/a")] {
        assert_eq!(bed.http(s, 0, "api", method, target).unwrap(), (8, named.clone(), None), "{target}");
    }
    assert_eq!(bed.http(s, 0, "API", "GET", "/v1/a").unwrap(), (3, None, None));
    let headers = [("Accept", "x/y"), ("Authorization", &*format!("Bearer {TOKEN}"))].map(|(a, b)| (a.to_owned(), b.to_owned()));
    let yes = (1, named.clone(), Some(("https://api.test/v1/a?b=1".to_owned(), headers.to_vec(), vec![TOKEN.to_owned()])));
    assert_eq!(bed.http(s, 0, "api", "GET", "/v1/a?b=1").unwrap(), yes, "what was refused did not count");
    assert_eq!(bed.http(s, 0, "api", "POST", "/v1/a").unwrap().0, 1);
    assert_eq!(bed.http(s, 0, "api", "GET", "/v1/a").unwrap(), (4, named, None));

    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    assert_eq!(bed.http(s, 0, "api", "GET", "/v1/a").err(), Some(Code::SessionExpired));
    s = bed.unlock();
    assert_eq!(bed.http(s, 0, "api", "GET", "/v1/a").unwrap().0, 4, "a lock does not start a new hour");
    assert_eq!(bed.http(s, 3600, "api", "GET", "/v1/a").unwrap().0, 1);

    bed.call(Op::Edit, |w| { w.array(5).u64(s).bytes(&[2; 16]).bytes(&made.0).bytes(&made.1); simple(w, [Some("n"), None, None, None, None]); }).unwrap();
    assert_eq!(bed.http(s, 9999, "api", "GET", "/v1/a").unwrap().0, 3, "every change of the item ends it");
}

#[test]
fn a_rule_for_requests_has_a_name_and_a_meaning_of_its_own() {
    let bed = Bed::new();
    let s = bed.unlock();
    let a = bed.add(s, [1; 16], [Some("a"), None, Some(TOKEN), None, None]).unwrap();
    let b = bed.add(s, [2; 16], [Some("b"), None, Some(OTHER_TOKEN), None, None]).unwrap();
    let check = |name: &str, path: &str| bed.service.call(0, Op::RuleCheck as u32, &write(|w| { w.array(1); web(w, &[], name, path); })).map(|_| ()).err();
    for (name, path) in [("", "/*"), ("r", "/../*"), ("r", "/a*"), ("r", ""), ("r", &"/a".repeat(100))] {
        assert_eq!(check(name, path), Some(Code::BadRule), "{path}");
        assert_eq!(bed.allow(s, a, &[], name, path).err(), Some(Code::BadRule), "{path}");
    }
    assert_eq!(check("r", "/*"), None);
    let a = bed.allow(s, a, &[], "r", "/*").unwrap();
    assert_eq!(bed.allow(s, b, &[], "r", "/*").err(), Some(Code::AlreadyExists), "in another item");
    assert_eq!(bed.allow(s, a, &[], "r", "/*").err(), Some(Code::AlreadyExists), "in the same item");
    let id = bed.rules(s)[0].0.clone();
    let a = bed.allow(s, a, &id, "r", "/b").unwrap();
    assert_eq!([("r", "/b"), ("r", "/c")].map(|(n, t)| bed.http(s, 0, n, "GET", t).unwrap().0), [1, 8]);
    bed.allow(s, a, &[], "r2", "/c").unwrap();
    assert_eq!(bed.http(s, 0, "r2", "GET", "/c").unwrap().0, 1);

    // One is easy to guess, one not in a form that could be sent, a note is not made for it, and neither is a key for SSH.
    for (n, kind, secret) in [(3, 1, "83920174"), (4, 1, &*format!("{TOKEN}\nline-feed")), (5, 4, TOKEN)] {
        let other = at(bed.call(Op::Add, |w| { w.array(4).u64(s).bytes(&[n; 16]).u64(kind); simple(w, [Some("t"), None, Some(secret), None, None]); }).unwrap());
        assert_eq!(bed.allow(s, other, &[], "x", "/*").err(), Some(Code::BadCredential), "{secret}");
    }
}

/// A rule cannot be saved with one, but an item could come from an older version.
#[test]
fn a_secret_that_can_be_guessed_is_not_sent_either() {
    let mut p = ItemPayload::new(ItemKind::Login, "t");
    let h = vault_format::Http { host: "api.test".into(), port: 443, methods: 1, path: "/*".into(), auth: vault_format::Auth::Basic, max_body: 0 };
    p.username = "someone@example.test".into();
    for (secret, yes) in [("83920174", false), ("correct horse", false), ("someone@example.test", false), ("api.test-api.test", false), (TOKEN, true)] {
        p.secret = secret.into();
        assert_eq!(http::credential(&p, &h).is_some(), yes, "{secret}");
    }
}

#[test]
fn every_rule_has_an_id_of_its_own() {
    let bed = Bed::new();
    let s = bed.unlock();
    let a = bed.add(s, [1; 16], [Some("a"), None, Some(TOKEN), None, None]).unwrap();
    let a = bed.allow(s, a, &[], "one", "/one").unwrap();
    let a = bed.allow(s, a, &[], "two", "/two").unwrap();
    let ids = |s| bed.rules(s).into_iter().map(|r| r.0).collect::<Vec<_>>();
    let before = ids(s);
    assert!(before.len() == 2 && before[0] != before[1]);
    let ask = |name: &str, target: &str| bed.http(s, 0, name, "GET", target).unwrap().0;
    assert_eq!([ask("one", "/one"), ask("one", "/one"), ask("one", "/one")], [1, 1, 4]);
    assert_eq!(ask("two", "/two"), 1, "each has a count of its own");
    bed.allow(s, a, &before[1], "two", "/new").unwrap();
    assert_eq!([ask("two", "/two"), ask("two", "/new"), ask("one", "/one")], [8, 1, 4], "only the second one changed");
    assert_eq!(ids(s), before);
}

#[test]
fn an_answer_is_searched_for_every_secret_in_every_text() {
    let bed = Bed::new();
    let s = bed.unlock();
    let held = |s, secrets: &[&str], texts: &[&[u8]]| {
        let b = bed.call(Op::HttpCheck, |w| {
            w.array(3).u64(s).array(secrets.len());
            secrets.iter().for_each(|x| _ = w.text(x));
            w.array(texts.len());
            texts.iter().for_each(|x| _ = w.bytes(x));
        })?;
        let mut r = Request::new(&b)?;
        r.tuple(1)?;
        r.flag()
    };
    let body = vec![b'x'; 4 << 20];
    assert_eq!(held(s, &["secret-1", "secret-2"], &[b"header", &body]), Ok(false));
    assert_eq!(held(s, &["secret-1"], &[&b"x"[..]; 3000]), Ok(false));
    assert_eq!(held(s, &["secret-1"], &[&[&b"x"[..]; 3000][..], &[b"secret-1"]].concat()), Ok(true));
    for texts in [[&b"secret-1"[..], b""], [b"", b"a secret-2"], [b"", b"7365637265742d31"]] {
        assert_eq!(held(s, &["secret-1", "secret-2"], &texts), Ok(true));
    }
    for none in [&[][..], &[""], &["secret-1", ""]] {
        assert_eq!(held(s, none, &[b""]), Err(Code::BadRequest));
    }
    assert_eq!(held(s + 1, &["secret-1"], &[b""]), Err(Code::SessionExpired));
}

/// The server chooses the answer, and must not be able to keep the vault open.
#[test]
fn locking_never_waits_for_the_search_of_an_answer() {
    let bed = Bed::new();
    let s = bed.unlock();
    let secret = format!("{}b", "a".repeat(4095));
    let body = [&b"&amp;\\\\"[..], &b"%61".repeat(1 << 20)].concat();
    let request = write(|w| { w.array(3).u64(s).array(1).text(&secret); w.array(1).bytes(&body); });
    std::thread::scope(|t| {
        let search = t.spawn(|| bed.service.call(bed.handle, Op::HttpCheck as u32, &request).err());
        std::thread::sleep(std::time::Duration::from_millis(50));
        let slot = guard(&bed.service.slots).get(&bed.handle).cloned().unwrap();
        assert!(slot.try_lock().is_ok() && !search.is_finished(), "nothing holds the vault during a search");
        bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
        assert!(!search.is_finished());
        assert_eq!(search.join().unwrap(), Some(Code::SessionExpired), "and after a lock nobody hears the result");
    });
}

#[test]
fn a_reference_leads_to_one_field_or_nowhere() {
    let bed = Bed::new();
    let s = bed.unlock();
    let a = bed.add(s, [1; 16], [Some("a"), Some("me"), Some("v"), None, Some("n")]).unwrap();
    for n in [2, 3] {
        bed.add(s, [n; 16], [Some("twice"), None, Some("v"), None, None]).unwrap();
    }
    let find = |s, reference: &str| {
        let b = bed.call(Op::Locate, |w| _ = w.array(2).u64(s).text(reference))?;
        let mut r = Request::new(&b)?;
        r.tuple(4)?;
        Ok(((r.id()?, r.id()?), r.u64()?, r.u64()?))
    };
    for (name, part) in [("password", 1), ("notesPlain", 2), ("username", 5)] {
        assert_eq!(find(s, &format!("op://Gluon/a/{name}")), Ok((a, part, 0)));
    }
    for none in ["op://Gluon/a/other", "op://Gluon/A/password", "op://Gluon/none/password", "op://Gluon/twice/password", "op://Other/a/password", "a", ""] {
        assert_eq!(find(s, none), Err(Code::NotFound), "{none}");
    }
    assert_eq!(find(s + 1, "op://Gluon/a/password"), Err(Code::SessionExpired));
}

/// Two vaults and a server, only through messages.
mod syncing {
    use super::*;

    /// Of each group.
    #[derive(Default)]
    struct Server(HashMap<String, Kept>);
    #[derive(Default)]
    struct Kept {
        messages: Vec<Vec<u8>>,
        access: String,
        down: bool,
        full: bool,
    }

    fn parts(b: &[u8], n: usize) -> Request<'_> {
        let mut r = Request::new(b).unwrap();
        r.tuple(n).unwrap();
        r
    }

    impl Bed {
        fn one(&self, op: Op, s: u64) -> Outcome<Reply> {
            self.call(op, |w| _ = w.array(1).u64(s))
        }
        /// The situation, and the devices with their roles.
        fn sync_state(&self, s: u64) -> (u64, Vec<(Digest, u64, bool)>) {
            let b = self.one(Op::SyncState, s).unwrap();
            let mut r = parts(&b, 3);
            let situation = r.u64().unwrap();
            let n = r.array(32).unwrap();
            let one = |r: &mut Request<'_>| {
                r.tuple(4).unwrap();
                let d = (r.digest().unwrap(), r.u64().unwrap(), r.flag().unwrap());
                r.flag().unwrap();
                d
            };
            (situation, (0..n).map(|_| one(&mut r)).collect())
        }
        fn exchange(&self, s: u64, server: &mut Server) -> u64 {
            let b = self.one(Op::SyncRequest, s).unwrap();
            let mut r = parts(&b, 5);
            let group = r.text(64).unwrap();
            assert_eq!(group.len(), 64);
            let server = server.0.entry(group.into()).or_default();
            let (at, more, pass) = (r.u64().unwrap() as usize, r.text(20).unwrap().to_string(), r.text(64).unwrap());
            let bytes: Vec<u8> = (0..32).map(|i| u8::from_str_radix(&pass[2 * i..2 * i + 2], 16).unwrap()).collect();
            let who: String = vault_crypto::intent_digest(&bytes).iter().map(|b| format!("{b:02x}")).collect();
            let known = server.access.is_empty() || server.access.contains(&who);
            let (mut status, mut body) = (200, vec![]);
            if server.down {
                status = 503;
            } else if !known {
                status = 403;
            } else if r.array(1).unwrap() == 0 {
                if server.full {
                    assert_eq!(more, "&v=2");
                    body = [&b"GLS2"[..], &[0, at as u32, 90, 100, 0].map(u32::to_be_bytes).concat()].concat();
                }
                for (i, m) in server.messages.iter().enumerate().skip(at) {
                    body.extend(if server.full { (i as u32).to_be_bytes().to_vec() } else { vec![] });
                    body.extend([&(m.len() as u32).to_be_bytes()[..], m].concat());
                }
            } else if server.full {
                status = 507;
            } else if at != server.messages.len() {
                status = 409;
            } else {
                r.tuple(2).unwrap();
                if let Some(a) = r.some(|r| r.text(4096)).unwrap() {
                    server.access = a.into();
                }
                let mut b = r.anything().unwrap();
                while let Some((n, rest)) = b.split_first_chunk::<4>() {
                    let (m, rest) = rest.split_at(u32::from_be_bytes(*n) as usize);
                    server.messages.push(m.into());
                    b = rest;
                }
            }
            let b = self.call(Op::SyncAnswered, |w| _ = w.array(3).u64(s).u64(status).bytes(&body)).unwrap();
            parts(&b, 1).u64().unwrap()
        }
        /// What came in, and how many conflicts there are.
        fn sync_all(&self, s: u64, server: &mut Server) -> (u64, usize) {
            let mut brought = 0;
            loop {
                match self.exchange(s, server) {
                    0 | 6 => continue,
                    1 => {}
                    n => panic!("{n}"),
                }
                let b = self.one(Op::SyncStep, s).unwrap();
                let mut r = parts(&b, 8);
                brought += r.u64().unwrap();
                let conflicts = r.array(10).unwrap();
                (0..conflicts).for_each(|_| _ = r.id().unwrap());
                assert_eq!([0; 3].map(|_| r.array(10).unwrap()), [0; 3]);
                assert_eq!(r.u64().unwrap(), 0);
                if !r.flag().unwrap() {
                    return (brought, conflicts);
                }
            }
        }
        fn bytes(&self, op: Op, s: u64, b: &[u8]) -> Outcome<Reply> {
            self.call(op, |w| _ = w.array(2).u64(s).bytes(b))
        }
    }

    fn pair() -> (Server, (Bed, u64), (Bed, u64)) {
        let (mac, other, mut server) = (Bed::new(), Bed::new(), Server::default());
        let (s, o) = (mac.unlock(), other.unlock());
        assert_eq!(mac.sync_state(s).0, 0);
        mac.one(Op::SyncFound, s).unwrap();
        assert_eq!(mac.one(Op::SyncFound, s), Err(Code::AlreadyExists));
        mac.sync_all(s, &mut server);

        let b = mac.one(Op::SyncInvite, s).unwrap();
        let mut r = parts(&b, 3);
        let (code, places) = (r.anything().unwrap(), [r.text(64).unwrap(), r.text(64).unwrap()]);
        assert_ne!(places[0], places[1]);
        let b = other.bytes(Op::SyncJoin, o, code).unwrap();
        let mut r = parts(&b, 3);
        let letter = r.anything().unwrap();
        assert!(letter.len() <= 16 * 1024, "as much as the relay takes");
        assert_eq!(places, [r.text(64).unwrap(), r.text(64).unwrap()]);
        assert_eq!(places.map(str::len), [32, 32]);
        assert_eq!(mac.call(Op::SyncAdmit, |w| _ = w.array(2).u64(s).u64(3)), Err(Code::NotFound));
        let b = mac.bytes(Op::SyncApplicant, s, letter).unwrap();
        let mut r = parts(&b, 2);
        let (digits, answer) = (r.text(6).unwrap(), r.anything().unwrap());
        assert!(answer.len() <= 16 * 1024);
        let b = other.bytes(Op::SyncJoined, o, answer).unwrap();
        assert_eq!(parts(&b, 1).text(6).unwrap(), digits);
        assert_eq!(other.sync_state(o).0, 0);
        other.one(Op::SyncConfirm, o).unwrap();
        assert_eq!(other.sync_state(o).0, 2);
        assert_eq!(other.one(Op::SyncStep, o), Err(Code::SyncNotAllowed));
        assert_eq!(other.exchange(o, &mut server), 4, "not in the list yet");
        mac.call(Op::SyncAdmit, |w| _ = w.array(2).u64(s).u64(3)).unwrap();
        mac.sync_all(s, &mut server);
        other.sync_all(o, &mut server);
        (server, (mac, s), (other, o))
    }

    /// Every request for the Secret Key that waits, until there is none or something else has to be sent. The
    /// last outcome, and whether the devices have something to exchange.
    fn spare(bed: &Bed, s: u64, server: &mut Server, boxes: &mut HashMap<String, Vec<u8>>) -> (u64, bool) {
        let mut last = 9;
        for _ in 0..50 {
            let b = bed.one(Op::SpareRequest, s).unwrap();
            let mut r = parts(&b, 2);
            let q = r
                .some(|r| {
                    r.tuple(5)?;
                    let (method, path, pass) = (r.text(9)?, r.text(200)?, r.text(64)?);
                    let header = r.some(|r| {
                        r.tuple(2)?;
                        Ok((r.text(20)?, r.text(4096)?))
                    })?;
                    Ok((method, path, pass, header, r.anything()?))
                })
                .unwrap();
            let sending = r.flag().unwrap();
            let Some((method, path, pass, header, body)) = q else { return (last, sending) };
            assert_eq!(pass.len(), 64);
            let (status, body) = if let Some(place) = path.strip_prefix("/v1/box/") {
                match method {
                    "GET" => boxes.get(place).map_or((404, vec![]), |b| (200, b.clone())),
                    "PUT" => (200, boxes.insert(place.into(), body.into()).map_or(vec![], |_| vec![])),
                    _ => (204, boxes.remove(place).map_or(vec![], |_| vec![])),
                }
            } else {
                let (group, at) = path.strip_prefix("/v1/").unwrap().split_once("?at=").unwrap();
                let at = at.split('&').next().unwrap();
                let server = server.0.get_mut(group).unwrap();
                let at: usize = at.parse().unwrap();
                if method == "GET" {
                    (200, server.messages[at..].iter().flat_map(|m| [&(m.len() as u32).to_be_bytes()[..], m].concat()).collect())
                } else {
                    assert_eq!(at, server.messages.len());
                    server.access = header.unwrap().1.into();
                    let mut b = body;
                    while let Some((n, rest)) = b.split_first_chunk::<4>() {
                        let (m, rest) = rest.split_at(u32::from_be_bytes(*n) as usize);
                        server.messages.push(m.into());
                        b = rest;
                    }
                    (200, vec![])
                }
            };
            let b = bed.call(Op::SpareAnswered, |w| _ = w.array(3).u64(s).u64(status).bytes(&body)).unwrap();
            last = parts(&b, 1).u64().unwrap();
            if last != 0 {
                return (last, false);
            }
        }
        panic!("it never ends");
    }

    #[test]
    fn the_secret_key_lets_a_new_device_in() {
        let (mut server, (mac, s), _) = pair();
        let mut boxes = HashMap::new();
        let (item, _) = mac.add(s, [1; 16], [Some("t"), Some("me"), Some("dummy"), None, None]).unwrap();
        mac.sync_all(s, &mut server);
        let state = |bed: &Bed, s| parts(&bed.one(Op::SpareState, s).unwrap(), 1).u64().unwrap();
        assert_eq!(state(&mac, s), 0);
        assert_eq!(mac.one(Op::SpareShow, s), Err(Code::NotFound));
        let b = mac.one(Op::SpareNew, s).unwrap();
        let code = parts(&b, 1).text(64).unwrap().to_string();
        let make = |password: &str| mac.call(Op::SpareMake, |w| _ = w.array(3).u64(s).text(&code).text(password));
        assert_eq!(make(OTHER), Err(Code::UnlockFailed));
        assert_eq!(state(&mac, s), 0);
        make(PASSWORD).unwrap();
        assert_eq!(state(&mac, s), 1);
        while spare(&mac, s, &mut server, &mut boxes).1 {
            mac.sync_all(s, &mut server);
        }
        assert_eq!((state(&mac, s), boxes.len()), (2, 1));
        assert_eq!(parts(&mac.one(Op::SpareShow, s).unwrap(), 1).text(64).unwrap(), code);
        // It is no device, so nobody is told of one.
        assert_eq!(mac.sync_state(s).1.len(), 2);

        let new = Bed::new();
        let n = new.unlock();
        let enter = |password: &str| new.call(Op::SpareEnter, |w| _ = w.array(4).u64(n).text(&code).text(password).u64(2)).unwrap();
        enter(PASSWORD);
        assert_eq!(spare(&new, n, &mut server, &mut HashMap::new()), (3, false));
        assert_eq!(new.sync_state(n).0, 0);
        enter(PASSWORD);
        assert_eq!(spare(&new, n, &mut server, &mut boxes), (1, false));
        new.sync_all(n, &mut server);
        assert_eq!(new.reveal(n, item, 1, 0).unwrap(), "dummy");
        assert_eq!((state(&new, n), new.sync_state(n).0), (3, 1));
        assert_eq!(new.sync_state(n).1.iter().filter(|d| d.2).map(|d| d.1).collect::<Vec<_>>(), [2]);
        assert_eq!(new.call(Op::SpareEnter, |w| _ = w.array(4).u64(n).text(&code).text(PASSWORD).u64(2)), Err(Code::AlreadyExists));
        mac.sync_all(s, &mut server);
        assert_eq!(mac.sync_state(s).1.len(), 3);
    }

    #[test]
    fn a_full_server_is_told_and_nothing_is_lost() {
        let (mut server, (mac, s), (other, o)) = pair();
        mac.add(s, [1; 16], [Some("t"), Some("me"), Some("dummy"), None, None]).unwrap();
        server.0.values_mut().for_each(|g| g.full = true);
        let step = |left: bool| {
            let b = mac.one(Op::SyncStep, s).unwrap();
            let mut r = parts(&b, 8);
            r.u64().unwrap();
            assert_eq!([0; 4].map(|_| r.array(10).unwrap()), [0; 4]);
            assert_eq!((r.u64().unwrap(), r.flag().unwrap(), r.u64().unwrap()), (0, left, 90));
        };
        assert_eq!(mac.exchange(s, &mut server), 1);
        step(true);
        // Once it is worth looking for something that nobody needs. There is nothing here.
        assert_eq!(mac.exchange(s, &mut server), 0);
        assert_eq!(mac.exchange(s, &mut server), 1);
        step(true);
        assert_eq!(mac.exchange(s, &mut server), 5);
        assert_eq!(mac.exchange(s, &mut server), 1, "it goes on with what the others send");
        server.0.values_mut().for_each(|g| g.full = false);
        mac.sync_all(s, &mut server);
        assert_eq!(other.sync_all(o, &mut server), (1, 0));
    }

    #[test]
    fn two_vaults_share_their_items() {
        let (mut server, (mac, s), (other, o)) = pair();
        assert_eq!(mac.sync_state(s).1.iter().map(|d| (d.1, d.2)).filter(|d| *d == (3, true)).count(), 1);
        assert_eq!(other.sync_state(o).1.len(), 2);
        let (item, _) = mac.add(s, [1; 16], [Some("t"), Some("me"), Some("dummy"), None, None]).unwrap();
        mac.sync_all(s, &mut server);
        assert_eq!(other.sync_all(o, &mut server), (1, 0));
        assert_eq!(other.reveal(o, item, 1, 0).unwrap(), "dummy");
        // A lock lets go of everything, and the files have it all.
        other.call(Op::Lock, |w| _ = w.array(0)).unwrap();
        assert_eq!(other.one(Op::SyncRequest, o), Err(Code::SessionExpired));
        let o = other.unlock();
        assert_eq!(other.sync_state(o).0, 1);
        assert_eq!(other.sync_all(o, &mut server), (0, 0));
        assert_eq!(other.bytes(Op::SyncAnswered, o, b""), Err(Code::BadRequest));
        assert_eq!(other.call(Op::SyncAnswered, |w| _ = w.array(3).u64(o).u64(200).bytes(b"")), Err(Code::NotFound), "nothing was asked");
    }

    #[test]
    fn a_damaged_link_can_still_be_left() {
        let (_, (mac, _), _) = pair();
        mac.call(Op::Lock, |w| _ = w.array(0)).unwrap();
        let s = mac.unlock();
        let record = mac.place().join("sync").join("record");
        let whole = std::fs::read(&record).unwrap();
        std::fs::write(&record, &whole[..whole.len() / 2]).unwrap();
        assert!(mac.one(Op::SyncState, s).is_err());
        mac.one(Op::SyncLeave, s).unwrap();
        assert_eq!(mac.sync_state(s).0, 0);
        mac.one(Op::SyncFound, s).unwrap();
    }

    #[test]
    fn the_owner_chooses_between_two_versions() {
        let (mut server, (mac, s), (other, o)) = pair();
        let (item, base) = mac.add(s, [1; 16], [Some("t"), Some("me"), Some("one"), None, None]).unwrap();
        mac.sync_all(s, &mut server);
        other.sync_all(o, &mut server);
        let edit = |bed: &Bed, s, base: [u8; 16], user, secret| {
            bed.call(Op::Edit, |w| {
                w.array(5).u64(s).bytes(&[2; 16]).bytes(&item).bytes(&base);
                simple(w, [None, user, Some(secret), None, None]);
            })
            .unwrap();
        };
        let theirs = {
            let slot = guard(&other.service.slots)[&other.handle].clone();
            let slot = guard(&slot);
            slot.vault.as_ref().unwrap().revision(slot.current(o).unwrap(), ItemId(item)).unwrap().0
        };
        edit(&mac, s, base, None, "mac");
        edit(&other, o, theirs, Some("you"), "other");
        mac.sync_all(s, &mut server);
        assert_eq!(other.sync_all(o, &mut server), (0, 1));
        assert_eq!(mac.sync_all(s, &mut server), (0, 1));

        let b = mac.bytes(Op::SyncChoices, s, &item).unwrap();
        let mut r = Request::new(&b).unwrap();
        let mut choices = vec![];
        for _ in 0..r.array(9).unwrap() {
            r.tuple(7).unwrap();
            r.tuple(2).unwrap();
            let id = (r.digest().unwrap(), r.u64().unwrap());
            r.digest().unwrap();
            assert_eq!((r.u64().unwrap(), r.text(9).unwrap()), (1, "t"));
            let user = r.text(9).unwrap().to_owned();
            r.text(9).unwrap();
            choices.push((id, user, r.u64().unwrap()));
        }
        choices.sort_by_key(|c| c.2);
        assert_eq!(choices.iter().map(|c| (c.1.as_str(), c.2)).collect::<Vec<_>>(), [("me", 0), ("you", 2 + 4)]);
        assert!(!b.windows(5).any(|w| w == b"other"), "no secret in the list");
        mac.call(Op::SyncChoose, |w| {
            w.array(4).u64(s).bytes(&item).array(2);
            for ((commit, index), ..) in &choices {
                w.array(2).bytes(&commit.0).u64(*index);
            }
            let (commit, index) = &choices[1].0;
            w.array(1).array(2).bytes(&commit.0).u64(*index);
        })
        .unwrap();
        assert_eq!(mac.sync_all(s, &mut server), (1, 0));
        assert_eq!(other.sync_all(o, &mut server), (0, 0));
        assert_eq!((mac.reveal(s, item, 1, 0).unwrap(), other.reveal(o, item, 1, 0).unwrap()), ("other".into(), "other".into()));
    }

    type Items = Vec<([u8; 16], Digest, u64)>;

    impl Bed {
        /// Whom the owner knows, what goes to them and what came.
        fn share_state(&self, s: u64) -> (Vec<(Digest, String, u64)>, Items, Items) {
            let b = self.one(Op::ShareState, s).unwrap();
            let mut r = parts(&b, 4);
            let people = (0..r.array(9).unwrap()).map(|_| {
                r.tuple(3).unwrap();
                (r.digest().unwrap(), r.text(99).unwrap().to_owned(), r.u64().unwrap())
            });
            let people = people.collect();
            let mut items = || {
                let one = |r: &mut Request<'_>| {
                    r.tuple(3).unwrap();
                    (r.id().unwrap(), r.digest().unwrap(), r.u64().unwrap())
                };
                (0..r.array(99).unwrap()).map(|_| one(&mut r)).collect()
            };
            (people, items(), items())
        }
        fn barred(&self, s: u64) -> Vec<[u8; 16]> {
            let b = self.one(Op::ShareState, s).unwrap();
            let mut r = parts(&b, 4);
            for _ in 0..r.array(9).unwrap() {
                r.tuple(3).unwrap();
                _ = (r.digest().unwrap(), r.text(99).unwrap(), r.u64().unwrap());
            }
            for _ in 0..2 {
                for _ in 0..r.array(99).unwrap() {
                    r.tuple(3).unwrap();
                    _ = (r.id().unwrap(), r.digest().unwrap(), r.u64().unwrap());
                }
            }
            (0..r.array(99).unwrap()).map(|_| r.id().unwrap()).collect()
        }
        fn share(&self, s: u64, item: [u8; 16], with: Digest, role: u64) -> Outcome<Reply> {
            self.call(Op::ShareItem, |w| _ = w.array(4).u64(s).bytes(&item).bytes(&with.0).u64(role))
        }
    }

    fn people() -> (Server, (Bed, u64), (Bed, u64), Digest) {
        let (a, b, mut server) = (Bed::new(), Bed::new(), Server::default());
        let (s, o) = (a.unlock(), b.unlock());
        assert_eq!(a.one(Op::ShareGreet, s), Err(Code::SyncNotAllowed), "needs sync");
        a.one(Op::SyncFound, s).unwrap();
        b.one(Op::SyncFound, o).unwrap();
        let c = a.one(Op::ShareGreet, s).unwrap();
        let mut r = parts(&c, 3);
        let (code, places) = (r.anything().unwrap(), [r.text(64).unwrap(), r.text(64).unwrap()]);
        assert!(b.bytes(Op::SyncJoin, o, code).is_err());
        let c = b.bytes(Op::ShareAnswer, o, code).unwrap();
        let mut r = parts(&c, 3);
        let letter = r.anything().unwrap();
        assert!(letter.len() <= 16 * 1024, "as much as the relay takes");
        assert_eq!(places, [r.text(64).unwrap(), r.text(64).unwrap()]);
        let keep = |bed: &Bed, s, name| bed.call(Op::ShareKeep, |w| _ = w.array(2).u64(s).text(name));
        assert_eq!(keep(&a, s, "Dummy B"), Err(Code::NotFound));
        let c = a.bytes(Op::ShareGreeted, s, letter).unwrap();
        let mut r = parts(&c, 2);
        let (digits, answer) = (r.text(6).unwrap(), r.anything().unwrap());
        let c = b.bytes(Op::ShareAnswered, o, answer).unwrap();
        assert_eq!(parts(&c, 1).text(6).unwrap(), digits);
        keep(&a, s, "Dummy B").unwrap();
        keep(&b, o, "Dummy A").unwrap();
        for _ in 0..3 {
            a.sync_all(s, &mut server);
            b.sync_all(o, &mut server);
        }
        let state = a.share_state(s);
        assert_eq!((&state.0[0].1[..], state.0[0].2, b.share_state(o).0[0].2), ("Dummy B", 1, 1));
        (server, (a, s), (b, o), state.0[0].0)
    }

    #[test]
    fn an_item_goes_to_another_person_and_no_program_there_may_use_it() {
        let (mut server, (a, s), (b, o), who) = people();
        let (item, base) = a.add(s, [1; 16], [Some("t"), Some("me"), Some(TOKEN), None, None]).unwrap();
        a.add(s, [2; 16], [Some("private"), None, Some("dummy 2"), None, None]).unwrap();
        a.share(s, item, who, 1).unwrap();
        let mut brought = 0;
        for _ in 0..4 {
            a.sync_all(s, &mut server);
            brought += b.sync_all(o, &mut server).0;
        }
        assert_eq!(brought, 1);
        assert_eq!(a.share_state(s).1, [(item, who, 1)]);
        let theirs = b.share_state(o).2;
        assert_eq!((theirs.len(), theirs[0].1, theirs[0].2), (1, who, 1));
        let there = theirs[0].0;
        assert_eq!(b.reveal(o, there, 1, 0).unwrap(), TOKEN);

        // Also right after an unlock, before anything was exchanged.
        b.call(Op::Lock, |w| _ = w.array(0)).unwrap();
        let o = b.unlock();
        let locate = |bed: &Bed, s| bed.call(Op::Locate, |w| _ = w.array(2).u64(s).text("op://Gluon/t/password"));
        locate(&a, s).unwrap();
        assert_eq!(locate(&b, o), Err(Code::NotFound));
        let revision = || {
            let slot = guard(&b.service.slots)[&b.handle].clone();
            let slot = guard(&slot);
            slot.vault.as_ref().unwrap().revision(slot.current(o).unwrap(), ItemId(there)).unwrap().0
        };
        let rule = |bed: &Bed, s, item: [u8; 16], base: [u8; 16]| {
            bed.call(Op::SetRule, |w| {
                w.array(5).u64(s).bytes(&[7; 16]).bytes(&item).bytes(&base);
                web(w, &[], "r", "/*");
            })
        };
        rule(&a, s, item, base).unwrap();
        assert_eq!(rule(&b, o, there, revision()), Err(Code::SyncNotAllowed));

        // Its owner may allow it, and end that again. A rule made meanwhile stays in the item and does nothing.
        let mut give = |role, times| {
            a.share(s, item, who, role).unwrap();
            for _ in 0..times {
                a.sync_all(s, &mut server);
                b.sync_all(o, &mut server);
            }
        };
        let prepare = |bed: &Bed, s| bed.http(s, 0, "r", "GET", "/a").unwrap().0;
        give(5, 4);
        assert_eq!((a.share_state(s).1, b.share_state(o).2[0].2), (vec![(item, who, 5)], 5));
        locate(&b, o).unwrap();
        rule(&b, o, there, revision()).unwrap();
        assert_eq!(prepare(&b, o), 1);
        give(1, 4);
        assert_eq!(locate(&b, o), Err(Code::NotFound));
        assert_eq!(prepare(&b, o), 3, "as if there were none");

        a.share(s, item, who, 0).unwrap();
        for _ in 0..4 {
            a.sync_all(s, &mut server);
            b.sync_all(o, &mut server);
        }
        assert!(a.share_state(s).1.is_empty() && b.share_state(o).2.is_empty());
        assert_eq!(b.reveal(o, there, 1, 0).unwrap(), TOKEN, "what was seen stays");
        assert_eq!(a.share(s, item, who, 0), Err(Code::NotFound));
        a.bytes(Op::ShareForget, s, &who.0).unwrap();
        a.sync_all(s, &mut server);
        assert!(a.share_state(s).0.is_empty());
    }

    type Places = Vec<(String, Digest, u64)>;

    impl Bed {
        fn share_vaults(&self, s: u64) -> (Places, Places) {
            let b = self.one(Op::ShareVaults, s).unwrap();
            let mut r = parts(&b, 2);
            let mut all = || {
                let one = |r: &mut Request<'_>| {
                    r.tuple(3).unwrap();
                    (r.text(300).unwrap().to_owned(), r.digest().unwrap(), r.u64().unwrap())
                };
                (0..r.array(99).unwrap()).map(|_| one(&mut r)).collect()
            };
            (all(), all())
        }
        fn share_vault(&self, s: u64, which: &str, with: Digest, role: u64) -> Outcome<Reply> {
            self.call(Op::ShareVault, |w| _ = w.array(4).u64(s).text(which).bytes(&with.0).u64(role))
        }
        fn inside(&self, s: u64, place: &str) -> Vec<[u8; 16]> {
            self.shelves_with(s).into_iter().map(|(x, _)| x.0).filter(|i| self.more(s, *i).place == place).collect()
        }
        fn at(&self, s: u64, item: [u8; 16]) -> ([u8; 16], [u8; 16]) {
            (item, self.revision(s, item))
        }
        fn remove(&self, s: u64, (item, base): ([u8; 16], [u8; 16])) -> Outcome<Reply> {
            self.call(Op::Delete, |w| _ = w.array(4).u64(s).bytes(&random::<16>(&OsEntropy).unwrap()).bytes(&item).bytes(&base))
        }
    }

    #[test]
    fn a_vault_goes_to_another_person_who_may_do_what_its_owner_says() {
        let (mut server, (a, s), (b, o), who) = people();
        let mut both = |times: usize| {
            for _ in 0..times {
                a.sync_all(s, &mut server);
                b.sync_all(o, &mut server);
            }
        };
        let put = |bed: &Bed, s, n: u8, place: &str| {
            let at = bed.add(s, [n; 16], [Some("t"), Some("me"), Some(TOKEN), None, None]).unwrap();
            bed.arrange_more(s, at, (false, false), &[], true, false, place).map(|base| (at.0, base))
        };
        // From before vaults had names of their own.
        let item = put(&a, s, 1, "Home").unwrap().0;
        put(&a, s, 2, "").unwrap();
        for (which, role, e) in [("", 1, Code::SyncNotAllowed), ("none", 1, Code::NotFound), ("Home", 3, Code::BadRequest), ("Home", 0, Code::NotFound)] {
            assert_eq!(a.share_vault(s, which, who, role), Err(e), "{which}");
        }
        a.share_vault(s, "Home", who, 1).unwrap();
        both(4);
        assert_eq!(a.share_vaults(s), (vec![("Home".into(), who, 1)], vec![]));
        let (given, got) = b.share_vaults(o);
        assert!(given.is_empty() && got.len() == 1 && got[0].2 == 1);
        let place = &*got[0].0;
        assert_eq!(b.vaults(o), [("".into(), "".into(), 0), (place.into(), "Home".into(), 1)]);
        let [there] = b.inside(o, place)[..] else { panic!() };
        assert_eq!(b.reveal(o, there, 1, 0).unwrap(), TOKEN);

        // A reader keeps it as they like, and that is all.
        let base = b.arrange_more(o, b.at(o, there), (true, false), &["mine"], true, false, place).unwrap();
        let no = Err(Code::SyncNotAllowed);
        assert_eq!(b.patch(o, (there, base), [Some("x"), None, None, None, None]).map(|_| ()), no);
        assert_eq!(b.remove(o, (there, base)).map(|_| ()), no);
        assert_eq!(b.arrange_more(o, (there, base), (true, false), &[], true, true, place).map(|_| ()), no, "the trash");
        assert_eq!(b.arrange_more(o, (there, base), (true, false), &[], true, false, "").map(|_| ()), no, "out of it");
        assert_eq!(put(&b, o, 3, place).map(|_| ()), no);
        assert_eq!(put(&b, o, 4, "@0123456789abcdef0123456789abcdef").map(|_| ()), no, "one that nobody shares");
        assert_eq!(b.name_vault(o, Some(place), "Mine").map(|_| ()), no);
        assert_eq!(b.drop_vault(o, place, true).map(|_| ()), no);
        assert_eq!(b.name_vault(o, None, place).map(|_| ()), Err(Code::BadRequest));
        assert_eq!(b.share_vault(o, place, who, 1).map(|_| ()), no);
        let locate = || b.call(Op::Locate, |w| _ = w.array(2).u64(o).text("op://Gluon/t/password")).map(|_| ());
        b.remove(o, b.at(o, [3; 16])).unwrap();
        b.remove(o, b.at(o, [4; 16])).unwrap();
        assert_eq!(locate(), Err(Code::NotFound));
        assert_eq!(b.barred(o), [there]);
        // The way to have it as an own one.
        b.call(Op::Duplicate, |w| _ = w.array(5).u64(o).bytes(&[11; 16]).bytes(&there).bytes(&base).text("t 2")).unwrap();
        assert!(b.more(o, [11; 16]).place.is_empty());
        b.name_vault(o, None, "Home").unwrap();

        // A writer does, and it gets to the owner. So do the programs that the owner allows.
        a.share_vault(s, "Home", who, 6).unwrap();
        both(4);
        locate().unwrap();
        assert!(b.barred(o).is_empty());
        b.patch(o, b.at(o, there), [Some("by b"), None, None, None, None]).unwrap();
        b.arrange_more(o, b.at(o, [11; 16]), (false, false), &[], true, false, place).unwrap();
        both(3);
        assert_eq!((a.reveal(s, item, 1, 0).unwrap(), a.inside(s, "Home").len()), (TOKEN.into(), 2));
        b.remove(o, b.at(o, there)).unwrap();
        both(3);
        assert!(a.more(s, item).trashed, "nobody else deletes an item of its owner");

        a.share_vault(s, "Home", who, 0).unwrap();
        both(4);
        assert!(a.share_vaults(s).0.is_empty() && b.share_vaults(o).1.is_empty());
        assert_eq!(b.inside(o, place).len(), 1, "what was seen stays");
        assert_eq!(b.drop_vault(o, place, false), Err(Code::BadRequest));
        assert_eq!(b.drop_vault(o, place, true), Ok(1));
        assert!(b.vaults(o).iter().all(|v| v.0 != place));
        assert!(b.more(o, [11; 16]).trashed && b.more(o, [11; 16]).place == place);
        assert_eq!(a.inside(s, "Home").len(), 2);
    }

    #[test]
    fn a_group_that_cannot_be_reached_does_not_hold_up_the_own_devices() {
        let (mut server, (a, s), (b, o), who) = people();
        let own = parts(&a.one(Op::SyncRequest, s).unwrap(), 5).text(64).unwrap().to_owned();
        let (item, _) = a.add(s, [1; 16], [Some("t"), None, Some("dummy"), None, None]).unwrap();
        a.share(s, item, who, 1).unwrap();
        server.0.iter_mut().for_each(|(g, k)| k.down = *g != own);
        let before = server.0[&own].messages.len();
        a.sync_all(s, &mut server);
        assert!(server.0[&own].messages.len() > before, "the item went to the own devices");
        server.0.values_mut().for_each(|k| k.down = false);
        for _ in 0..4 {
            a.sync_all(s, &mut server);
            b.sync_all(o, &mut server);
        }
        assert_eq!(b.reveal(o, b.share_state(o).2[0].0, 1, 0).unwrap(), "dummy");
    }

    #[test]
    fn both_people_change_it_and_one_chooses() {
        let (mut server, (a, s), (b, o), who) = people();
        let (item, base) = a.add(s, [1; 16], [Some("t"), Some("me"), Some("one"), None, None]).unwrap();
        a.share(s, item, who, 2).unwrap();
        for _ in 0..4 {
            a.sync_all(s, &mut server);
            b.sync_all(o, &mut server);
        }
        let there = b.share_state(o).2[0].0;
        let revision = {
            let slot = guard(&b.service.slots)[&b.handle].clone();
            let slot = guard(&slot);
            slot.vault.as_ref().unwrap().revision(slot.current(o).unwrap(), ItemId(there)).unwrap().0
        };
        for (bed, s, item, base, secret) in [(&a, s, item, base, "by a"), (&b, o, there, revision, "by b")] {
            bed.call(Op::Edit, |w| {
                w.array(5).u64(s).bytes(&[3; 16]).bytes(&item).bytes(&base);
                simple(w, [None, None, Some(secret), None, None]);
            })
            .unwrap();
        }
        a.sync_all(s, &mut server);
        assert_eq!(b.sync_all(o, &mut server), (0, 1));
        assert_eq!(a.sync_all(s, &mut server), (0, 1));
        let c = a.bytes(Op::SyncChoices, s, &item).unwrap();
        let mut r = Request::new(&c).unwrap();
        let mut choices = vec![];
        for _ in 0..r.array(9).unwrap() {
            r.tuple(7).unwrap();
            r.tuple(2).unwrap();
            let id = (r.digest().unwrap(), r.u64().unwrap());
            r.digest().unwrap();
            r.u64().unwrap();
            (0..3).for_each(|_| _ = r.text(9).unwrap());
            choices.push((r.u64().unwrap(), id));
        }
        choices.sort_by_key(|c| c.0);
        assert_eq!(choices.iter().map(|c| c.0).collect::<Vec<_>>(), [0, 4]);
        a.call(Op::SyncChoose, |w| {
            w.array(4).u64(s).bytes(&item).array(2);
            for (_, (commit, index)) in &choices {
                w.array(2).bytes(&commit.0).u64(*index);
            }
            let (commit, index) = &choices[1].1;
            w.array(1).array(2).bytes(&commit.0).u64(*index);
        })
        .unwrap();
        assert_eq!(a.sync_all(s, &mut server), (1, 0));
        b.sync_all(o, &mut server);
        assert_eq!((a.reveal(s, item, 1, 0).unwrap(), b.reveal(o, there, 1, 0).unwrap()), ("by b".into(), "by b".into()));
    }

    #[test]
    fn a_removed_device_is_let_in_no_more() {
        let (mut server, (mac, s), (other, o)) = pair();
        let theirs = mac.sync_state(s).1.iter().find(|d| !d.2).unwrap().0;
        assert_eq!(mac.bytes(Op::SyncRemove, s, &[9; 32]), Err(Code::NotFound));
        mac.bytes(Op::SyncRemove, s, &theirs.0).unwrap();
        mac.sync_all(s, &mut server);
        assert_eq!(mac.sync_state(s).1.len(), 1);
        assert_eq!(other.exchange(o, &mut server), 4);
        other.one(Op::SyncLeave, o).unwrap();
        assert_eq!(other.sync_state(o).0, 0);
    }
}
