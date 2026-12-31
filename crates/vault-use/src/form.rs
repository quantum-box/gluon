//! What a card or an address puts into a form on a page.

use vault_format::{ItemKind, ItemPayload, part};
use zeroize::Zeroizing;

type Parts = Vec<(&'static str, Zeroizing<String>)>;

/// Named as in HTML's `autocomplete`. What the item does not have, or what cannot be read, is left out.
pub fn parts(p: &ItemPayload) -> Parts {
    let mut all = Parts::new();
    let mut add = |name, value: &str| {
        let value = value.trim();
        if !value.is_empty() {
            all.push((name, Zeroizing::new(value.into())));
        }
    };
    match p.kind {
        ItemKind::Card => {
            add("cc-number", &Zeroizing::new(p.secret.chars().filter_map(digit).collect::<String>()));
            add("cc-name", &p.username);
            if let Some((year, month)) = p.field(part::EXPIRY).and_then(expiry) {
                add("cc-exp-month", &format!("{month:02}"));
                add("cc-exp-year", &year.to_string());
            }
            add("cc-csc", p.field(part::SECURITY_CODE).unwrap_or_default());
        }
        ItemKind::Address => {
            let (given, family) = names(&p.username);
            let (given, family) = (p.field(part::GIVEN_NAME).unwrap_or(given), p.field(part::FAMILY_NAME).unwrap_or(family));
            add("name", &p.username);
            add(part::GIVEN_NAME, given);
            add(part::FAMILY_NAME, family);
            if let Some(kana) = p.field(part::KANA) {
                // Kana are only asked for where the family name comes first.
                let (family, given) = split(kana, false);
                add(part::KANA, kana);
                add("given-name-kana", given);
                add("family-name-kana", family);
            }
            for name in [
                part::ORGANIZATION, part::POSTAL_CODE, part::REGION, part::CITY, part::LINE_1, part::LINE_2, part::COUNTRY, part::TELEPHONE,
                part::EMAIL,
            ] {
                add(name, p.field(name).unwrap_or_default());
            }
        }
        _ => {}
    }
    all
}

/// Also one from a Japanese keyboard.
fn digit(c: char) -> Option<char> {
    match c {
        '0'..='9' => Some(c),
        '０'..='９' => char::from_u32(c as u32 - '０' as u32 + '0' as u32),
        _ => None,
    }
}

/// Year and month, from `12/30`, `12/2030`, `1230`, `2030-12` and the like.
pub fn expiry(text: &str) -> Option<(u32, u32)> {
    let mut groups: Vec<String> = vec![String::new()];
    for c in text.trim().chars() {
        match digit(c) {
            Some(d) => groups.last_mut()?.push(d),
            None if groups.last()?.is_empty() => {}
            None => groups.push(String::new()),
        }
    }
    groups.retain(|g| !g.is_empty());
    let (a, b) = match &groups[..] {
        [one] if matches!(one.len(), 4 | 6) => {
            // 203012 begins with a year, 122030 with a month.
            let year_first = one.len() == 6 && one.starts_with("20") && one[4..].parse::<u32>().is_ok_and(|m| (1..=12).contains(&m));
            one.split_at(if year_first { 4 } else { 2 })
        }
        [a, b] => (&a[..], &b[..]),
        _ => return None,
    };
    let month = |s: &str| s.parse::<u32>().ok().filter(|m| s.len() <= 2 && (1..=12).contains(m));
    let year = |s: &str| match s.len() {
        2 => s.parse::<u32>().ok().map(|y| 2000 + y),
        4 => s.parse::<u32>().ok().filter(|y| (2000..2100).contains(y)),
        _ => None,
    };
    // On the card the month comes first.
    let read = |m: &str, y: &str| Some((year(y)?, month(m)?));
    read(a, b).or_else(|| read(b, a))
}

/// Given name and family name. A guess, only for pages that ask for them apart: a Japanese, Chinese or Korean name
/// begins with that of the family.
fn names(full: &str) -> (&str, &str) {
    if full.chars().any(|c| c as u32 >= 0x2e80) {
        let (family, given) = split(full, false);
        (given, family)
    } else {
        split(full, true)
    }
}

/// At the first or the last space. Nothing if there is none.
fn split(text: &str, last: bool) -> (&str, &str) {
    let text = text.trim();
    let at = if last { text.rfind(char::is_whitespace) } else { text.find(char::is_whitespace) };
    at.map_or(("", ""), |at| (text[..at].trim(), text[at..].trim()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use vault_format::Field;

    fn item(kind: ItemKind, username: &str, fields: &[(&str, &str)]) -> ItemPayload {
        let mut p = ItemPayload::new(kind, "t");
        p.username = username.into();
        p.fields = fields.iter().map(|(n, v)| Field { name: (*n).into(), value: (*v).into(), hidden: true }).collect();
        p
    }
    fn read(p: &ItemPayload) -> Vec<(&'static str, String)> {
        parts(p).into_iter().map(|(n, v)| (n, v.to_string())).collect()
    }
    fn want(all: &[(&'static str, &str)]) -> Vec<(&'static str, String)> {
        all.iter().map(|(n, v)| (*n, (*v).to_string())).collect()
    }

    #[test]
    fn a_card_is_given_in_the_form_that_pages_ask_for() {
        let mut p = item(ItemKind::Card, "TARO YAMADA", &[("PIN", "0000"), ("cc-exp", "12/30"), ("cc-csc", "123")]);
        p.secret = "4242 4242-4242 ４２４２".into();
        let all = [("cc-number", "4242424242424242"), ("cc-name", "TARO YAMADA"), ("cc-exp-month", "12"), ("cc-exp-year", "2030"), ("cc-csc", "123")];
        assert_eq!(read(&p), want(&all), "and never the PIN");
        p.fields.clear();
        p.username.clear();
        assert_eq!(read(&p), want(&all[..1]));
    }

    #[test]
    fn an_expiry_is_read_as_people_write_it() {
        for text in ["12/30", "12 / 30", "12/2030", "2030-12", "2030/12", "1230", "122030", "203012", "30/12", "１２／３０", "12-30", "2030年12月"] {
            assert_eq!(expiry(text), Some((2030, 12)), "{text}");
        }
        assert_eq!(expiry("1/31"), Some((2031, 1)));
        assert_eq!(expiry("11/12"), Some((2012, 11)), "as on the card");
        for text in ["", "12", "13/30x1", "13/31", "0/30", "12/1930", "12/30/1", "123", "abc", "é/é"] {
            assert_eq!(expiry(text), None, "{text}");
        }
    }

    #[test]
    fn a_name_is_split_the_way_it_is_written() {
        for (full, given, family) in [("山田 太郎", "太郎", "山田"), ("山田　太郎", "太郎", "山田"), ("Mary Ann Smith", "Mary Ann", "Smith")] {
            assert_eq!(read(&item(ItemKind::Address, full, &[])), want(&[("name", full), ("given-name", given), ("family-name", family)]));
        }
        assert_eq!(read(&item(ItemKind::Address, "山田太郎", &[])), want(&[("name", "山田太郎")]));
        let p = item(ItemKind::Address, "Maria Garcia Lopez", &[("given-name", "Maria"), ("family-name", "Garcia Lopez")]);
        assert_eq!(read(&p)[1..], want(&[("given-name", "Maria"), ("family-name", "Garcia Lopez")]));
        let p = item(ItemKind::Address, "", &[("name-kana", "ヤマダ タロウ"), ("tel", "090-1234-5678"), ("note", "x"), ("country", "")]);
        assert_eq!(read(&p), want(&[("name-kana", "ヤマダ タロウ"), ("given-name-kana", "タロウ"), ("family-name-kana", "ヤマダ"), ("tel", "090-1234-5678")]));
    }

    #[test]
    fn nothing_else_is_given_to_a_form() {
        for kind in [ItemKind::Login, ItemKind::Note, ItemKind::ApiToken, ItemKind::SshKey] {
            let mut p = item(kind, "me", &[("cc-csc", "123"), ("tel", "1")]);
            p.secret = "4242".into();
            assert!(read(&p).is_empty());
        }
    }
}
