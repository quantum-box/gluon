use super::*;
use std::time::Instant;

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
    for (wanted, named) in [(0, 1), (3, 1), (1, 0), (1, 3)] {
        assert_eq!(fill(wanted, named, "https://example.com", [1; 16], base[&1]).err(), Some(Code::BadRequest));
    }
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    assert_eq!(fill(1, 1, "https://example.com", [1; 16], base[&1]).err(), Some(Code::SessionExpired));
    assert_eq!(found(&bed, s, 1, 1, "https://example.com").err(), Some(Code::SessionExpired));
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
    assert!(bed.call(Op::State, |w| _ = w.array(1).u64(s)).unwrap()[..].ends_with(&[1, 0x81, 0]), "one item, of unknown age");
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
    assert!(bed.call(Op::State, |w| _ = w.array(1).u64(s)).unwrap()[..].ends_with(&[1, 0x81, 0]), "one item, of unknown age");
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
            Op::Open => _ = w.array(2).text(file).text(""),
            Op::CheckPassword | Op::UnlockEnrolling | Op::SiteOrigin => _ = w.array(1).text(file),
            Op::Unlock => _ = w.array(2).u64(1).text(PASSWORD),
            Op::PageOrigin => _ = w.array(2).u64(1).text("https://a.test"),
            Op::Match => { head(w, 4); w.u64(1).u64(1).text("https://a.test"); }
            Op::Fill => { head(w, 7); w.u64(1).u64(1).text("https://a.test").bytes(&item).bytes(&base).u64(0); }
            Op::State | Op::List | Op::CancelRotation => head(w, 1),
            Op::Reveal => { head(w, 4); w.bytes(&item).u64(1).u64(0); }
            Op::OneTimeCode => { head(w, 3); w.bytes(&item).u64(0); }
            Op::Add => { head(w, 4); w.bytes(&[2; 16]).u64(1); simple(w, [Some("x"); 5]); }
            Op::Edit => { head(w, 5); w.bytes(&[3; 16]).bytes(&item).bytes(&base); simple(w, [Some("x"); 5]); }
            Op::Delete => { head(w, 4); w.bytes(&[4; 16]).bytes(&item).bytes(&base); }
            Op::PrepareRecovery | Op::PrepareRotation => { head(w, 3); w.u64(1).text(PASSWORD); }
            Op::ConfirmRecovery => { head(w, 2); w.text("VLT0"); }
            Op::Rotate => { head(w, 3); w.text("VLT0").text(OTHER); }
            Op::Backup => { head(w, 4); w.text(file).u64(1).text(PASSWORD); }
            Op::VerifyBackup => _ = w.array(3).text(file).u64(1).text(PASSWORD),
            Op::Restore => _ = w.array(5).text(file).u64(1).text(PASSWORD).text(OTHER).u64(1),
            Op::Create => _ = w.array(2).text(PASSWORD).u64(1),
            Op::PreviewImport => { head(w, 2); w.text(file); }
            Op::CommitImport => { head(w, 2); w.bytes(&[5; 16]); }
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
    for (s, r, n) in [("enum Op:", "pub enum Op {", 34), ("enum Failure:", "pub enum Code {", 28)] {
        let (s, r) = (numbers(swift, s, "case "), numbers(rust, r, ""));
        assert_eq!(s, r);
        assert_eq!(r.len(), n);
    }
}

#[test]
fn any_damaged_file_still_leaves_the_ways_out() {
    type Damage = fn(&Path, &Path);
    let cases: [(&str, bool, Damage); 6] = [
        ("database header", false, |place, _| flip(&place.join("vault.db"), 3)),
        ("newer format", false, |place, _| sql(place, "PRAGMA user_version = 99")),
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

mod keychain;
