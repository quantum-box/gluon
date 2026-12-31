use super::*;
use serde_json::json;
use std::io::{Cursor, Write};

fn export(items: Value) -> Import {
    let data = json!({"accounts": [{"attrs": {}, "vaults": [{"attrs": {}, "items": items}]}]});
    read_1pux(Cursor::new(pack("export.data", data.to_string().as_bytes()))).ok().unwrap()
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
    let refused = |b: Vec<u8>| read_1pux(Cursor::new(b)).err();
    assert_eq!(refused(b"not a zip".to_vec()), Some(ImportError::NotAnExport));
    assert_eq!(refused(pack("other", b"{}")), Some(ImportError::NotAnExport));
    assert_eq!(refused(pack("export.data", b"{}")), Some(ImportError::NotAnExport));
    assert_eq!(refused(pack("export.data", "[".repeat(100_000).as_bytes())), Some(ImportError::NotAnExport));
}

#[test]
fn dates_before_and_after_1970() {
    assert_eq!([date(0), date(-1), date(1_735_689_599), date(4_107_542_400)], ["1970-01-01", "1969-12-31", "2024-12-31", "2100-03-01"]);
}
