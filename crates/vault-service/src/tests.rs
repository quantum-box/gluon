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
        bed.call(Op::Create, |w| _ = w.array(1).text(PASSWORD)).unwrap();
        bed
    }
    fn folder(&self) -> String {
        self.dir.path().join("v").to_str().unwrap().into()
    }
    fn open(&mut self) -> u64 {
        let folder = self.folder();
        let b = self.call(Op::Open, |w| _ = w.array(1).text(&folder)).unwrap();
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

#[test]
fn weak_passwords_never_reach_the_vault() {
    let mut bed = Bed { dir: tempfile::tempdir().unwrap(), service: Arc::default(), handle: 0 };
    bed.open();
    assert_eq!(bed.call(Op::Create, |w| _ = w.array(1).text("password1234")).err(), Some(Code::WeakPassword));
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
    let restore = |bed: &Bed| bed.call(Op::Restore, |w| _ = w.array(4).text(file).u64(2).text(&code).text(OTHER));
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
    let folder = PathBuf::from(bed.folder());
    let note = std::fs::read(folder.join("checkpoint")).unwrap();
    std::fs::remove_file(folder.join("checkpoint")).unwrap();
    assert_eq!(bed.open(), 2);
    let create = |bed: &Bed| bed.call(Op::Create, |w| _ = w.array(1).text(PASSWORD)).err();
    assert_eq!(create(&bed), Some(Code::AlreadyExists));
    std::fs::write(folder.join("checkpoint"), note).unwrap();
    std::fs::remove_file(folder.join("vault.db")).unwrap();
    assert_eq!(bed.open(), 2);
    assert_eq!(create(&bed), Some(Code::AlreadyExists));
}

#[test]
fn locking_never_waits_for_the_password_step() {
    let bed = Bed::new();
    let start = Instant::now();
    bed.unlock();
    let slow = start.elapsed();
    let (service, handle) = (bed.service.clone(), bed.handle);
    let unlocking = std::thread::spawn(move || service.call(handle, Op::Unlock as u32, &write(|w| _ = w.array(2).u64(1).text(PASSWORD))).err());
    std::thread::sleep(slow / 4);
    let start = Instant::now();
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    assert!(start.elapsed() < slow / 4);
    assert_eq!(unlocking.join().unwrap(), Some(Code::SessionExpired));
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
            Op::Close | Op::Lock | Op::SuggestPassword => _ = w.array(0),
            Op::Open | Op::Create | Op::CheckPassword => _ = w.array(1).text(file),
            Op::Unlock => _ = w.array(2).u64(1).text(PASSWORD),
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
            Op::Restore => _ = w.array(4).text(file).u64(1).text(PASSWORD).text(OTHER),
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
    for (s, r, n) in [("enum Op:", "pub enum Op {", 24), ("enum Failure:", "pub enum Code {", 25)] {
        let (s, r) = (numbers(swift, s, "case "), numbers(rust, r, ""));
        assert_eq!(s, r);
        assert_eq!(r.len(), n);
    }
}
