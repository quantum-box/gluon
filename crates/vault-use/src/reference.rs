//! `op://Gluon/item/field`, the way 1Password names a secret.

use vault_format::{ItemKind, ItemPayload};

/// There is only one vault. Named all the same, so that a reference keeps its meaning if there are ever more.
const VAULT: &str = "Gluon";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Part {
    Secret,
    Notes,
    Field(usize),
    Code,
    Username,
}

/// The names of the item and the field, letter by letter. A name with `/` in it cannot be written.
pub fn read(reference: &str) -> Option<(&str, &str)> {
    let mut parts = reference.strip_prefix("op://")?.split('/');
    let (vault, item, field) = (parts.next()?, parts.next()?, parts.next()?);
    (vault == VAULT && !item.is_empty() && !field.is_empty() && parts.next().is_none()).then_some((item, field))
}

/// None also if two have that name: whichever we took could be the wrong one.
pub fn part(p: &ItemPayload, name: &str) -> Option<Part> {
    let secret = match p.kind {
        ItemKind::Login => "password",
        ItemKind::ApiToken => "credential",
        ItemKind::SshKey => "private key",
        ItemKind::Card => "number",
        ItemKind::Note | ItemKind::Address | ItemKind::File | ItemKind::Made | ItemKind::Vault => "",
    };
    let fixed = [
        (secret, !p.secret.is_empty(), Part::Secret),
        ("username", !p.username.is_empty(), Part::Username),
        ("notesPlain", !p.notes.is_empty(), Part::Notes),
        ("one-time password", p.totp.is_some(), Part::Code),
    ];
    let fields = p.fields.iter().enumerate().map(|(i, f)| (&*f.name, true, Part::Field(i)));
    let mut all = fixed.into_iter().chain(fields).filter(|(n, there, _)| *there && *n == name && !n.is_empty()).map(|(_, _, part)| part);
    all.next().filter(|_| all.next().is_none())
}

#[cfg(test)]
mod tests {
    use super::*;
    use vault_format::{Field, Totp};

    #[test]
    fn a_reference_has_exactly_three_names() {
        assert_eq!(read("op://Gluon/My item/API key"), Some(("My item", "API key")));
        for bad in [
            "", "op://", "op://Gluon", "op://Gluon/a", "op://Gluon/a/", "op://Gluon//b", "op://Gluon/a/b/", "op://Gluon/a/b/c", "op://Private/a/b", "op://gluon/a/b",
            "op:///a/b", "OP://Gluon/a/b", "op:/Gluon/a/b", " op://Gluon/a/b", "https://Gluon/a/b", "Gluon/a/b",
        ] {
            assert_eq!(read(bad), None, "{bad}");
        }
    }

    #[test]
    fn a_field_is_found_only_if_there_is_one_of_that_name() {
        let mut p = ItemPayload::new(ItemKind::Login, "t");
        for name in ["", "password", "username", "notesPlain", "one-time password", "a"] {
            assert_eq!(part(&p, name), None, "{name}: empty");
        }
        (p.secret, p.username, p.notes, p.totp) = ("s".into(), "u".into(), "n".into(), Some(Totp::new(vec![1; 10])));
        for name in ["a", "b", "b", "username"] {
            p.fields.push(Field { name: name.into(), value: "v".into(), hidden: true });
        }
        for (name, want) in [
            ("password", Some(Part::Secret)), ("notesPlain", Some(Part::Notes)), ("one-time password", Some(Part::Code)), ("a", Some(Part::Field(0))),
            ("b", None), ("username", None), ("Password", None), ("A", None), ("credential", None), ("private key", None), ("", None),
        ] {
            assert_eq!(part(&p, name), want, "{name}");
        }
        for (kind, name) in [(ItemKind::ApiToken, "credential"), (ItemKind::SshKey, "private key"), (ItemKind::Card, "number")] {
            p.kind = kind;
            assert_eq!((part(&p, name), part(&p, "password")), (Some(Part::Secret), None));
        }
        p.kind = ItemKind::Note;
        assert_eq!(part(&p, ""), None);
    }
}
