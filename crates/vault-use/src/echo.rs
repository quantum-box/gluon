//! Whether an answer gives a secret back to whoever was not to see it.
//!
//! Finds it as it is, in base64, in hex, and with `+` for a space, also with the bytes between that UTF-16 or
//! line breaks add. Undoes percent encoding, JSON and HTML before that, also one inside another, two deep.
//! A server that changes it in another way, such as backwards or in two pieces, gets past this.

use base64ct::{Base64Unpadded, Encoding};
use zeroize::Zeroizing;

type Text = Zeroizing<Vec<u8>>;

const MARKS: &[u8] = b"%\\&";

pub fn holds(text: &[u8], secret: &str) -> bool {
    let looks: Vec<Look> = Look::all(secret.as_bytes());
    holds_within(text, &looks, 2)
}

fn holds_within(text: &[u8], looks: &[Look], deep: u8) -> bool {
    looks.iter().any(|l| l.is_in(text))
        || deep > 0
            && MARKS.iter().any(|mark| {
                text.contains(mark) && {
                    let plain = unescaped(text, *mark);
                    *plain != *text && holds_within(&plain, looks, deep - 1)
                }
            })
}

/// One form of the secret, and what to compare for each byte of a text. None is passed over.
struct Look {
    form: Text,
    /// How many bytes of the form are also its end, for each length of its beginning. With this no byte of
    /// a text is read twice: the server chooses the text, and must not be able to make this slow.
    back: Vec<usize>,
    as_compared: fn(u8) -> Option<u8>,
}

impl Look {
    fn all(secret: &[u8]) -> Vec<Self> {
        let hex = secret.iter().flat_map(|b| [b >> 4, b & 15]).map(|n| b"0123456789abcdef"[usize::from(n)]);
        let mut all = vec![
            // UTF-16 has a zero beside every such character.
            Self::new(secret.to_vec(), |b| Some(b).filter(|b| *b != 0)),
            Self::new(hex.collect(), |b| Some(b.to_ascii_lowercase()).filter(|b| !is_gap(*b))),
        ];
        if secret.contains(&b' ') {
            all.push(Self::new(secret.to_vec(), |b| Some(if b == b'+' { b' ' } else { b })));
        }
        // Three bytes become four characters, so it looks different after one or two other bytes. Of the
        // first and last characters only those are kept that depend on nothing around it.
        for before in 0..3 {
            let padded = Zeroizing::new([&vec![0; before][..], secret].concat());
            let coded = Zeroizing::new(Base64Unpadded::encode_string(&padded));
            let kept = (before * 8).div_ceil(6)..padded.len() * 8 / 6;
            // Both alphabets.
            all.push(Self::new(coded.as_bytes()[kept].into(), |b| match b {
                b'-' => Some(b'+'),
                b'_' => Some(b'/'),
                b if is_gap(b) => None,
                b => Some(b),
            }));
        }
        all
    }

    fn new(form: Vec<u8>, as_compared: fn(u8) -> Option<u8>) -> Self {
        let mut form = Zeroizing::new(form);
        // The form goes the same way as a text: a secret may hold a `+` itself.
        form.iter_mut().for_each(|b| *b = as_compared(*b).unwrap_or(*b));
        let (mut back, mut n) = (vec![0; form.len()], 0);
        for i in 1..form.len() {
            while n > 0 && form[i] != form[n] {
                n = back[n - 1];
            }
            n += usize::from(form[i] == form[n]);
            back[i] = n;
        }
        Self { form, back, as_compared }
    }

    /// Knuth, Morris and Pratt.
    fn is_in(&self, text: &[u8]) -> bool {
        let mut n = 0;
        for b in text.iter().filter_map(|b| (self.as_compared)(*b)) {
            while n > 0 && b != self.form[n] {
                n = self.back[n - 1];
            }
            n += usize::from(b == self.form[n]);
            if n == self.form.len() {
                return true;
            }
        }
        false
    }
}

/// Line breaks in long base64, and what is put between the bytes of hex.
fn is_gap(b: u8) -> bool {
    b"\r\n\t \0:".contains(&b)
}

/// With `%2B`, or `\/` and `\u002b`, or `&amp;` and `&#43;`, as what they stand for. Anything else stays.
fn unescaped(text: &[u8], mark: u8) -> Text {
    let mut out = Zeroizing::new(Vec::with_capacity(text.len()));
    let mut rest = text;
    while let [b, after @ ..] = rest {
        rest = after;
        let found = match (*b == mark, mark) {
            (false, _) => None,
            (_, b'%') => number(after.get(..2), 16).map(|c| (c, 2)),
            (_, b'\\') => json(after),
            _ => html(after),
        };
        match found {
            None => out.push(*b),
            Some((c, used)) => {
                match char::from_u32(c) {
                    Some(c) if mark != b'%' => out.extend(c.encode_utf8(&mut [0; 4]).as_bytes()),
                    // Of a percent encoding the number is a byte.
                    _ => out.push(c as u8),
                }
                rest = &after[used..];
            }
        }
    }
    out
}

fn number(digits: Option<&[u8]>, base: u32) -> Option<u32> {
    let digits = std::str::from_utf8(digits?).ok()?;
    digits.bytes().all(|b| b.is_ascii_alphanumeric()).then(|| u32::from_str_radix(digits, base).ok())?
}

/// What follows a backslash, and how many bytes that is.
fn json(after: &[u8]) -> Option<(u32, usize)> {
    let half = |at: usize| number(after.get(at..at + 4), 16);
    match after.first()? {
        b'u' => {
            let first = half(1)?;
            // Characters such as an emoji are written as two halves.
            if (0xd800..0xdc00).contains(&first)
                && after.get(5..7) == Some(b"\\u")
                && let Some(second @ 0xdc00..0xe000) = half(7)
            {
                return Some((0x1_0000 + ((first - 0xd800) << 10) + second - 0xdc00, 11));
            }
            Some((first, 5))
        }
        b'n' => Some((10, 1)),
        b'r' => Some((13, 1)),
        b't' => Some((9, 1)),
        // Any other byte of a text stands for itself, also as the first of several.
        b if b.is_ascii() => Some(((*b).into(), 1)),
        _ => None,
    }
}

/// What follows an `&`, for the characters that HTML has to write so, and by number for all.
fn html(after: &[u8]) -> Option<(u32, usize)> {
    let end = after.iter().take(10).position(|b| *b == b';')?;
    let c = match &after[..end] {
        b"amp" => b'&'.into(),
        b"lt" => b'<'.into(),
        b"gt" => b'>'.into(),
        b"quot" => b'"'.into(),
        b"apos" => b'\''.into(),
        [b'#', b'x' | b'X', hex @ ..] => number(Some(hex), 16)?,
        [b'#', digits @ ..] => number(Some(digits), 10)?,
        _ => return None,
    };
    Some((c, end + 1))
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64ct::{Base64, Base64UrlUnpadded};

    /// With characters that every encoding has to change.
    const SECRET: &str = "ab/+?=>~\"k3y\\Zé";

    fn hex(s: &str, upper: bool) -> String {
        s.bytes().map(|b| if upper { format!("{b:02X}") } else { format!("{b:02x}") }).collect()
    }
    fn percent(s: &str, all: bool) -> String {
        s.bytes().map(|b| if all || !b.is_ascii_alphanumeric() { format!("%{b:02x}") } else { char::from(b).into() }).collect()
    }

    #[test]
    fn it_is_found_in_every_form_and_place() {
        for secret in [SECRET, "secret-1", "0123456789abcdef0123456789abcdef"] {
            let mut forms = vec![secret.to_owned(), hex(secret, true), hex(secret, false), percent(secret, true), percent(secret, false), percent(secret, true).to_uppercase()];
            for before in ["", "x", "xy", "xyz"] {
                for after in ["", "1", "12"] {
                    let around = format!("{before}{secret}{after}");
                    forms.extend([Base64::encode_string(around.as_bytes()), Base64UrlUnpadded::encode_string(around.as_bytes())]);
                    forms.push(percent(&Base64::encode_string(around.as_bytes()), false));
                    forms.push(Base64::encode_string(around.as_bytes()).replace('/', "\\/"));
                }
            }
            forms.push(secret.replace('\\', "\\\\").replace('/', "\\/").replace('"', "\\\""));
            forms.push(secret.chars().map(|c| format!("\\u{:04x}", c as u32)).collect());
            for form in forms {
                for text in [form.clone(), format!("{{\"a\":\"{form}\"}}"), format!("100% {form} \\"), format!("{}{form}", "é%4\\u12 ".repeat(9))] {
                    assert!(holds(text.as_bytes(), secret), "{secret} in {text}");
                }
            }
        }
    }

    /// The server knows the secret, and could make every place look like the start of it.
    #[test]
    fn a_near_match_everywhere_takes_no_longer() {
        let (secret, size) = (format!("{}b", "a".repeat(4000)), 1 << 18);
        let time = |text: Vec<u8>| {
            // The best of three, because the machine may be busy with something else.
            (0..3).map(|_| {
                let start = std::time::Instant::now();
                assert!(!holds(&text, &secret));
                start.elapsed()
            }).min().unwrap()
        };
        let (plain, near) = (time(vec![b'-'; size]), time(vec![b'a'; size]));
        assert!(near < plain * 50, "{near:?} instead of {plain:?}");
    }

    #[test]
    fn it_is_found_as_common_servers_write_it() {
        let halves = |s: &str| s.encode_utf16().map(|u| format!("\\u{u:04X}")).collect::<String>();
        let wide = |s: &str| s.encode_utf16().flat_map(u16::to_le_bytes).collect::<Vec<u8>>();
        let (words, emoji, page) = ("correct horse+battery", "pass-\u{1f600}-word1", "a&b<c>\"d'e");
        for (secret, text) in [
            (words, b"password=correct+horse%2Bbattery".to_vec()),
            (words, b"password=correct+horse+battery".to_vec()),
            (words, percent(&percent(words, false), false).into()),
            (words, wide(words)),
            (emoji, halves(emoji).into()),
            (emoji, percent(&halves(emoji), true).into()),
            (emoji, halves(&percent(emoji, false)).into()),
            (emoji, emoji.replace('\u{1f600}', "&#128512;").into()),
            (emoji, emoji.replace('\u{1f600}', "&#x1F600;").into()),
            (page, b"a&amp;b&lt;c&gt;&quot;d&#39;e".to_vec()),
            (page, b"a&amp;b&lt;c&gt;\\&quot;d&apos;e".to_vec()),
            (page, b"a\\u0026b\\u003cc\\u003e\\u0022d'e".to_vec()),
        ] {
            assert!(holds(&text, secret), "{secret} in {}", String::from_utf8_lossy(&text));
            assert!(holds(&[b"\\ud83d &amp; %", &text[..]].concat(), secret));
        }
        let long = "0123456789abcdef".repeat(8);
        for gap in ["\r\n", "\n ", "\\r\\n"] {
            for coded in [Base64::encode_string(long.as_bytes()), hex(&long, true)] {
                let lines: Vec<_> = coded.as_bytes().chunks(76).map(|l| std::str::from_utf8(l).unwrap()).collect();
                assert!(holds(lines.join(gap).as_bytes(), &long), "{gap:?}");
            }
        }
        assert!(holds(hex("secret-1", false).as_bytes().chunks(2).collect::<Vec<_>>().join(&b':').as_slice(), "secret-1"));
    }

    #[test]
    fn it_is_found_after_any_false_start() {
        for (secret, text) in [("aaaaaaab", "aaaaaaaaaaab"), ("abababac", "ababababac"), ("aabaaabaaac", "aabaaabaaabaaac"), ("abcabcabd", "abcabcabcabd")] {
            assert!(holds(text.as_bytes(), secret), "{text}");
            assert!(!holds(&text.as_bytes()[..text.len() - 1], secret), "{text}");
        }
    }

    /// The server knows the secret and chooses the answer. Compared at every place anew, this takes minutes.
    #[test]
    fn an_answer_that_nearly_holds_it_takes_no_longer() {
        let secret = format!("{}b", "a".repeat(4095));
        let start = std::time::Instant::now();
        assert!(!holds(&vec![b'a'; 4 << 20], &secret));
        assert!(!holds("61".repeat(2 << 20).as_bytes(), &secret));
        assert!(start.elapsed() < std::time::Duration::from_secs(60), "{:?}", start.elapsed());
    }

    #[test]
    fn other_answers_pass() {
        for text in ["", "%", "\\", "\\u", "%4", "&", "&;", "&#;", "&#x;", "&#99999999;", "\\ud83d\\u", "\\ud83d\\u0041", "\\é", "%é", "{\"id\":1}", "secret", "secret-2", "SECRET-1", "ecret-1", &hex("secret-2", false)] {
            assert!(!holds(text.as_bytes(), "secret-1"), "{text}");
        }
        assert!(!holds(&[0xff; 4096], "secret-1"));
        let every: Vec<u8> = (0..=255).cycle().take(1 << 20).collect();
        assert!(!holds(&every, "secret-1"));
    }
}
