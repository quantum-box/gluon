use super::*;
use serde_json::json;
use std::io::{Cursor, Write};

fn export(items: Value) -> Import {
    let data = json!({"accounts": [{"attrs": {}, "vaults": [{"attrs": {}, "items": items}]}]});
    read(Cursor::new(pack("export.data", data.to_string().as_bytes()))).ok().unwrap()
}

fn pack(name: &str, data: &[u8]) -> Vec<u8> {
    let mut z = zip::ZipWriter::new(Cursor::new(Vec::new()));
    let deflated = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
    z.start_file(name, deflated).unwrap();
    z.write_all(data).unwrap();
    z.finish().unwrap().into_inner()
}

/// Shaped like the example in 1Password's own description of the format.
#[test]
fn a_login_keeps_everything_that_has_a_place() {
    let i = export(json!([{
        "favIndex": 1, "state": "archived", "categoryUuid": "001",
        "details": {
            "loginFields": [
                {"value": "me", "name": "user", "fieldType": "E", "designation": "username"},
                {"value": "dummy-password", "name": "password", "fieldType": "P", "designation": "password"},
                {"value": "blue", "name": "colour", "type": "T"},
                {"value": "", "name": "empty", "fieldType": "T"}
            ],
            "notesPlain": "a *note*",
            "sections": [{"title": "Security", "fields": [
                {"title": "PIN", "id": "x", "value": {"concealed": "12345"}},
                {"title": "code", "id": "y", "value": {"totp": "otpauth://totp/a?secret=JBSWY3DPEHPK3PXP"}},
                {"title": "second", "id": "z", "value": {"totp": "JBSWY3DP"}},
                {"title": "odd", "id": "w", "value": {"totp": "?"}},
                {"title": "born", "id": "b", "value": {"date": 951_782_400}},
                {"title": "expires", "id": "e", "value": {"monthYear": 203_012}},
                {"title": "home", "id": "h", "value": {"address": {"street": "1 Dummy St", "city": "Town", "country": "jp"}}},
                {"title": "mail", "id": "m", "value": {"email": {"email_address": "me@example.test"}}},
                {"title": "new", "id": "n", "value": {"somethingNew": 1}},
                {"title": "att", "id": "a", "value": {"file": {"fileName": "x"}}},
                {"title": "blank", "id": "c", "value": {"string": ""}}
            ]}],
            "passwordHistory": [{"value": "older", "time": 1}, {"value": "old", "time": 2}, {"value": ""}]
        },
        "overview": {"title": "Dummy", "url": "https://example.test/", "tags": ["t", " t ", "a/b", "x\ny"],
            "urls": [{"label": "", "url": "https://example.test/"}, {"url": "https://other.test/"}]}
    }]));
    assert_eq!((i.items.len(), i.archived), (1, 1));
    let p = &i.items[0];
    assert!(p.kind == ItemKind::Login && p.title == "Dummy" && p.username == "me" && p.secret == "dummy-password");
    assert!(p.notes == "a *note*" && p.urls == ["https://example.test/", "https://other.test/"].map(Site::exact) && p.totp.is_some());
    assert!(p.shelf.favorite && p.shelf.archived && p.shelf.tags == ["t", "a/b"]);
    assert!(p.shelf.earlier.iter().map(|e| (e.secret.as_str(), e.until)).eq([("old", 2), ("older", 1)]));
    let fields: Vec<_> = p.fields.iter().map(|f| (f.name.as_str(), f.value.as_str(), f.hidden)).collect();
    assert!(fields == [
        ("colour", "blue", false),
        ("Security / PIN", "12345", true),
        ("Security / second", "JBSWY3DP", true),
        ("Security / odd", "?", true),
        ("Security / born", "2000-02-29", false),
        ("Security / expires", "2030-12", false),
        ("Security / home", "1 Dummy St, Town, jp", false),
        ("Security / mail", "me@example.test", false),
    ]);
    let left: Vec<_> = i.left.into_iter().collect();
    assert_eq!(left, [(Left::File, 1), (Left::CodeAsField, 1), (Left::ExtraCode, 1), (Left::UnknownField, 1), (Left::Tag, 1)]);
}

#[test]
fn the_main_secret_of_each_kind_is_found() {
    let field = |id: &str, value: Value| json!([{"title": "", "fields": [{"title": id, "id": id, "value": value}]}]);
    let item = |category: &str, details: Value| json!({"categoryUuid": category, "details": details, "overview": {"title": category}});
    let i = export(json!([
        item("005", json!({"password": "p"})),
        item("112", json!({"sections": field("credential", json!({"concealed": "token"}))})),
        item("114", json!({"sections": field("private_key", json!({"sshKey": {"privateKey": "KEY", "metadata": {}}}))})),
        item("003", json!({"notesPlain": "n"})),
    ]));
    let got: Vec<_> = i.items.iter().map(|p| (p.kind, p.secret.as_str(), p.notes.as_str())).collect();
    assert_eq!(got, [(ItemKind::Login, "p", ""), (ItemKind::ApiToken, "token", ""), (ItemKind::SshKey, "KEY", ""), (ItemKind::Note, "", "n")]);
    assert!(i.left.is_empty());
}

#[test]
fn one_bad_item_does_not_stop_the_rest() {
    let i = export(json!([
        7, {"overview": {}}, {"overview": {"title": "x".repeat(5000)}, "details": {}}, {"overview": {"title": 3}, "details": {}}
    ]));
    assert!(i.items.len() == 1 && i.items[0].title == "（名前なし）");
    assert_eq!(i.left.into_iter().collect::<Vec<_>>(), [(Left::ItemTooLarge, 1), (Left::UnreadableItem, 2)]);
}

#[test]
fn other_files_are_refused() {
    let refused = |b: Vec<u8>| read(Cursor::new(b)).err();
    assert_eq!(refused(b"not a zip".to_vec()), Some(ImportError::NotAnExport));
    assert_eq!(refused(pack("other", b"{}")), Some(ImportError::NotAnExport));
    assert_eq!(refused(pack("export.data", b"{}")), Some(ImportError::NotAnExport));
    assert_eq!(refused(pack("export.data", "[".repeat(100_000).as_bytes())), Some(ImportError::NotAnExport));
}

#[test]
fn dates_before_and_after_1970() {
    assert_eq!([date(0), date(-1), date(1_735_689_599), date(4_107_542_400)], ["1970-01-01", "1969-12-31", "2024-12-31", "2100-03-01"]);
}

fn csv(text: &str) -> Import {
    read(Cursor::new(text.as_bytes())).ok().unwrap()
}

/// Title, user name, password, notes and sites of each item.
fn told(i: &Import) -> Vec<(&str, &str, &str, &str, Vec<&str>)> {
    i.items.iter().map(|p| (&p.title[..], &p.username[..], &p.secret[..], &p.notes[..], p.urls.iter().map(|u| &u.url[..]).collect())).collect()
}

/// The columns are those that Chromium writes (password_csv_writer.cc).
#[test]
fn a_file_from_chrome() {
    let i = csv("name,url,username,password,note\n\
        example.test,https://example.test/login,me,dummy-1,\n\
        ,https://me@other.test:8443/a?b=c,me,\"dummy,\"\"2\"\"\",\"two\nlines\"\n\
        App,android://aGFzaA==@test.example.app/,you,dummy-3,\n");
    assert_eq!(told(&i), [
        ("example.test", "me", "dummy-1", "", vec!["https://example.test/login"]),
        ("other.test:8443", "me", "dummy,\"2\"", "two\nlines", vec!["https://me@other.test:8443/a?b=c"]),
        ("App", "you", "dummy-3", "", vec!["android://aGFzaA==@test.example.app/"]),
    ]);
    assert!(i.left.is_empty() && i.rows.is_empty() && i.items.iter().all(|p| p.kind == ItemKind::Login));
}

/// The columns are those of Apple's Passwords app, which Safari uses.
#[test]
fn a_file_from_apple_passwords() {
    let i = csv("Title,URL,Username,Password,Notes,OTPAuth\r\n\
        example.test (me),https://example.test/,me,dummy-1,a note,otpauth://totp/example.test:me?secret=JBSWY3DPEHPK3PXP&issuer=x&digits=6&period=30\r\n\
        odd,https://odd.test/,me,dummy-2,,otpauth://hotp/a?secret=JBSWY3DPEHPK3PXP");
    assert_eq!(told(&i)[0], ("example.test (me)", "me", "dummy-1", "a note", vec!["https://example.test/"]));
    assert!(i.items[0].totp.is_some() && i.items[1].totp.is_none());
    let f = &i.items[1].fields[0];
    assert!(f.name == "OTPAuth" && f.hidden && f.value.starts_with("otpauth://hotp/"));
    assert_eq!(i.left.into_iter().collect::<Vec<_>>(), [(Left::CodeAsField, 1)]);
}

/// The columns are those that Bitwarden writes (base-vault-export.service.ts).
#[test]
fn a_file_from_bitwarden() {
    let i = csv("folder,favorite,type,name,notes,fields,reprompt,archivedDate,login_uri,login_username,login_password,login_totp\n\
        Work/A,1,login,One,,\"PIN: 1: 2\nmore\nid: 7\",0,,\"https://a.test/x,y,https://b.test,c.test\",me,dummy-1,JBSWY3DPEHPK3PXP\n\
        ,,note,Two,dummy text,,0,2026-01-02T03:04:05.000Z,,,,\n");
    assert_eq!(told(&i), [
        ("One", "me", "dummy-1", "", vec!["https://a.test/x,y", "https://b.test", "https://c.test"]),
        ("Two", "", "", "dummy text", vec![]),
    ]);
    let (one, two) = (&i.items[0], &i.items[1]);
    assert!(one.kind == ItemKind::Login && one.totp.is_some() && one.shelf.favorite && !one.shelf.archived && one.shelf.tags == ["Work/A"]);
    assert!(one.fields.iter().map(|f| (&f.name[..], &f.value[..], f.hidden)).eq([("PIN", "1: 2\nmore", true), ("id", "7", true)]));
    assert!(two.kind == ItemKind::Note && two.shelf.archived && i.archived == 1);
}

/// As 1Password's page on exporting describes it. It knows no other kinds of item.
#[test]
fn a_csv_file_from_1password() {
    let i = csv("Title,Url,Username,Password,OTPAuth,Favorite,Archived,Tags,Notes\n\
        One,https://a.test,me,dummy-1,,true,false,a;b/c,\nTwo,,,dummy-2,,false,true,,n\n");
    assert_eq!(told(&i), [("One", "me", "dummy-1", "", vec!["https://a.test"]), ("Two", "", "dummy-2", "n", vec![])]);
    let shelves: Vec<_> = i.items.iter().map(|p| (p.shelf.favorite, p.shelf.archived, p.shelf.tags.join("|"))).collect();
    assert_eq!(shelves, [(true, false, "a|b/c".into()), (false, true, String::new())]);
}

#[test]
fn a_file_from_firefox_and_columns_nobody_knows() {
    let i = csv("\"url\",\"username\",\"password\",\"httpRealm\",\"formActionOrigin\",\"guid\",\"timeCreated\",\"timeLastUsed\",\"timePasswordChanged\"\r\n\
        \"https://a.test\",\"me\",\"dummy\",,\"https://a.test\",\"{x}\",\"1\",\"2\",\"3\"");
    assert_eq!(told(&i), [("a.test", "me", "dummy", "", vec!["https://a.test"])]);
    assert!(i.items[0].fields.is_empty());
    let i = csv("\u{feff}URL,Username,Password,Colour\na.test,me,dummy,blue\nhttps://b.test,me,dummy,\n");
    assert_eq!(i.items[0].urls[0].url, "https://a.test");
    assert!(i.items[0].fields[0].name == "Colour" && i.items[0].fields[0].value == "blue" && i.items[1].fields.is_empty());
}

/// Each is told by its row, and the ones after it still come along.
#[test]
fn rows_that_cannot_be_read_are_named() {
    let long = "x".repeat(limits::SHORT_FIELD + 1);
    let mut file = format!("name,url,username,password,note\n\
        a,https://a.test,me,dummy,\n\
        b,https://b.test,me\n\
        c,https://c.test,me,\"dummy\"x,\n\
        \n\
        ,,,,\n\
        d,https://d.test,{long},dummy,\n\
        e,https://e.test,me,dummy,").into_bytes();
    file.extend(b"\xff\nf,https://f.test,me,dummy,\ng,https://g.test,me,\"dummy,\nh,https://h.test,me,dummy,\n");
    let i = read(Cursor::new(file)).ok().unwrap();
    assert_eq!(i.items.iter().map(|p| &p.title[..]).collect::<Vec<_>>(), ["a", "f", "h"]);
    assert_eq!(i.rows, [3, 4, 7, 8, 10]);
    assert_eq!(i.left.into_iter().collect::<Vec<_>>(), [(Left::ItemTooLarge, 1), (Left::UnreadableItem, 4)]);
}

#[test]
fn a_csv_file_needs_its_columns() {
    let refused = |s: &str| read(Cursor::new(s.as_bytes())).err();
    for wrong in ["", "\n", "\"", "name,url,username\n", "url;username;password\n", "url,username,password,Password\na,b,c,d\n"] {
        assert_eq!(refused(wrong), Some(ImportError::NotAnExport), "{wrong:?}");
    }
    assert!(csv("url,username,password").items.is_empty());
    let many = format!("url,username,password\n{}", "https://a.test,me,dummy\n".repeat(limits::ITEMS + 1));
    assert_eq!(refused(&many), Some(ImportError::TooLarge));
}
