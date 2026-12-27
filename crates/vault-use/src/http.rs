//! Which requests a rule lets through, and what exactly is sent. The only place that reads a path.
//!
//! Servers and proxies disagree about unusual paths. So nothing is cleaned up or decoded here to make it fit:
//! whatever could be read in two ways is refused, and what passes is sent byte for byte.

use crate::site::is_rp_id;
use base64ct::{Base64, Encoding};
use url::Url;
use vault_format::{Auth, Http};
use vault_types::limits;
use zeroize::Zeroizing;

/// The path and what follows it.
pub const TARGET_MAX: usize = 8 * 1024;
const HEADERS_MAX: usize = 16;
const HEADER_MAX: usize = 1024;
/// A shorter secret would be found by chance in answers that do not hold it.
const SECRET_MIN: usize = 8;

/// What a program asks for, as it wrote it.
pub struct Wanted<'a> {
    pub method: &'a str,
    pub target: &'a str,
    pub headers: Vec<(&'a str, &'a str)>,
    /// Its size in bytes.
    pub body: u64,
}

pub type Header = (String, Zeroizing<String>);

/// Whether the owner may be asked about it, and whether it may be used.
///
/// Any name with a dot will do, also one that leads into a private network: only a server that proves the
/// name with a certificate is sent anything. Addresses and `localhost` are refused, as whoever is there
/// changes with the network or the program that came first.
pub fn is_valid(h: &Http) -> bool {
    let (path, below) = h.path.strip_suffix("/*").map_or((&*h.path, false), |p| (p, true));
    is_rp_id(&h.host)
        && h.host.contains('.')
        && !h.host.ends_with(".localhost")
        && (below && path.is_empty() || is_path(path) && !(below && path.ends_with('/')))
        // A star anywhere else would look like more than it does.
        && !path.contains('*')
        && match &h.auth {
            Auth::Bearer | Auth::Basic => true,
            Auth::Header(name) => is_header_name(name) && !is_for_the_transfer(name) && !may_be_set(name),
        }
}

/// The address to use, if the rule allows all of it. The query is free: rules say nothing about it.
pub fn judge(h: &Http, w: &Wanted<'_>) -> Option<String> {
    let method = Http::METHODS.iter().position(|m| *m == w.method)?;
    let (path, query) = w.target.split_once('?').map_or((w.target, None), |(p, q)| (p, Some(q)));
    let bodiless = matches!(w.method, "GET" | "HEAD");
    let inside = match h.path.strip_suffix('*') {
        Some(start) => path.starts_with(start),
        None => path == h.path,
    };
    let allowed = is_valid(h)
        && h.methods & 1 << method != 0
        && w.target.len() <= TARGET_MAX
        && is_path(path)
        && inside
        && query.is_none_or(is_query)
        && w.body <= if bodiless { 0 } else { h.max_body }
        && are_headers(&w.headers);
    let port = if h.port == 443 { String::new() } else { format!(":{}", h.port) };
    let url = format!("https://{}{port}{}", h.host, w.target);
    // Read back by a parser like that of browsers. If it would change anything, so might others.
    (allowed && Url::parse(&url).is_ok_and(|u| u.as_str() == url)).then_some(url)
}

/// The header that shows the secret, and all texts that must not come back. None if it does not fit there.
pub fn credential(auth: &Auth, username: &str, secret: &str) -> Option<(Header, Vec<Zeroizing<String>>)> {
    if !(SECRET_MIN..=limits::SHORT_FIELD).contains(&secret.len()) {
        return None;
    }
    let plain = |s: &str| s.bytes().all(|b| b.is_ascii_graphic());
    let own = Zeroizing::new(secret.to_owned());
    let name = || "Authorization".to_owned();
    match auth {
        Auth::Bearer if plain(secret) => Some(((name(), Zeroizing::new(format!("Bearer {secret}"))), vec![own])),
        Auth::Header(name) if plain(secret) => Some(((name.clone(), own.clone()), vec![own])),
        Auth::Basic if ![username, secret].iter().any(|s| s.contains(char::is_control)) && !username.contains(':') => {
            let both = Zeroizing::new(format!("{username}:{secret}"));
            let coded = Zeroizing::new(Base64::encode_string(both.as_bytes()));
            Some(((name(), Zeroizing::new(format!("Basic {}", *coded))), vec![own, coded]))
        }
        _ => None,
    }
}

/// `/` and then parts with something in them. Only the last one may be empty.
fn is_path(path: &str) -> bool {
    let Some(rest) = path.strip_prefix('/') else { return false };
    let mut parts = rest.split('/').peekable();
    while let Some(part) = parts.next() {
        let last = parts.peek().is_none();
        // Some servers cut dots and spaces off, and `..;` is `..` to others.
        let real = decoded(part, |b| is_in_path(b) && b != b';', |b| is_in_path(b) || br"/\%?#".contains(&b))
            .is_some_and(|d| !d.contains(is_like_a_sign) && !d.chars().all(|c| c == '.' || is_unseen(c)));
        if !(real || last && part.is_empty()) {
            return false;
        }
    }
    true
}

/// Characters that some servers turn into `.`, `/`, `\` or `%`: all that do so in Unicode's normal form NFKC,
/// apart from words and numbers such as `⒈`, and those that Windows or an old Japanese or Korean encoding does.
fn is_like_a_sign(c: char) -> bool {
    const DOTS: &str = "\u{2024}\u{2025}\u{2026}\u{fe19}\u{fe30}\u{fe52}\u{ff0e}";
    const SLASHES: &str = "\u{2044}\u{2215}\u{29f8}\u{ff0f}\u{2100}\u{2101}\u{2105}\u{2106}";
    const BACKSLASHES: &str = "\u{a5}\u{20a9}\u{2216}\u{29f5}\u{29f9}\u{fe68}\u{ff3c}\u{ffe5}\u{ffe6}";
    const PERCENT: &str = "\u{fe6a}\u{ff05}";
    [DOTS, SLASHES, BACKSLASHES, PERCENT].iter().any(|all| all.contains(c))
}

/// Spaces, and characters that show nothing, which some servers drop.
fn is_unseen(c: char) -> bool {
    c.is_whitespace()
        || matches!(c, '\u{ad}' | '\u{34f}' | '\u{61c}' | '\u{115f}' | '\u{1160}' | '\u{17b4}' | '\u{17b5}' | '\u{180b}'..='\u{180f}'
            | '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{2800}' | '\u{3164}' | '\u{fe00}'..='\u{fe0f}'
            | '\u{feff}' | '\u{ffa0}' | '\u{fff0}'..='\u{fffb}' | '\u{e0000}'..='\u{e0fff}')
}

fn is_query(query: &str) -> bool {
    decoded(query, |b| is_in_path(b) || b"/?".contains(&b), |_| false).is_some()
}

/// The characters that RFC 3986 allows as they are in a part of a path.
fn is_in_path(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b"-._~!$&'()*+,;=:@".contains(&b)
}

/// None if something is neither allowed as it is nor properly encoded, or is `hidden`: encoded without need.
fn decoded(text: &str, plain: impl Fn(u8) -> bool, hidden: impl Fn(u8) -> bool) -> Option<String> {
    let (mut out, mut rest) = (Vec::with_capacity(text.len()), text.as_bytes());
    while let [first, after @ ..] = rest {
        let (b, after) = match (first, after) {
            (b'%', [high, low, after @ ..]) => {
                let digit = |b: &u8| char::from(*b).to_digit(16);
                let b = u8::try_from(digit(high)? << 4 | digit(low)?).ok()?;
                (Some(b).filter(|b| !hidden(*b))?, after)
            }
            (b, after) if plain(*b) => (*b, after),
            _ => return None,
        };
        out.push(b);
        rest = after;
    }
    // Overlong forms of `/` and `.` are not valid text either.
    String::from_utf8(out).ok().filter(|s| !s.contains(char::is_control))
}

fn are_headers(all: &[(&str, &str)]) -> bool {
    let fine = |(name, value): &(&str, &str)| {
        may_be_set(name) && value.len() <= HEADER_MAX && value.trim() == *value && value.bytes().all(|b| matches!(b, b' '..=b'~'))
    };
    let twice = |i: usize| all[..i].iter().any(|(name, _)| name.eq_ignore_ascii_case(all[i].0));
    all.len() <= HEADERS_MAX && all.iter().all(fine) && !(0..all.len()).any(twice)
}

/// Only what is known to change neither where a request goes, what it does, who it is from, nor whether the
/// secret could be seen in the answer (`Range` and `Accept-Encoding` can hide it).
fn may_be_set(name: &str) -> bool {
    const KNOWN: [&str; 8] =
        ["accept", "accept-language", "content-type", "idempotency-key", "if-match", "if-none-match", "if-modified-since", "if-unmodified-since"];
    let name = name.to_ascii_lowercase();
    // Such as `X-GitHub-Api-Version`. Many services want one.
    is_header_name(&name) && (KNOWN.contains(&&*name) || name.ends_with("-version"))
}

fn is_header_name(name: &str) -> bool {
    (1..=limits::HTTP_HEADER_NAME).contains(&name.len()) && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Headers with a meaning of their own, where a secret would only do harm.
fn is_for_the_transfer(name: &str) -> bool {
    const KNOWN: [&str; 12] =
        ["host", "connection", "cookie", "te", "trailer", "transfer-encoding", "upgrade", "expect", "range", "via", "keep-alive", "user-agent"];
    let name = name.to_ascii_lowercase();
    KNOWN.contains(&&*name) || ["content-", "proxy-", "accept", "if-"].iter().any(|p| name.starts_with(p))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rule(path: &str) -> Http {
        Http { host: "api.example.test".into(), port: 443, methods: 0b111, path: path.into(), auth: Auth::Bearer, max_body: 10 }
    }
    fn get<'a>(target: &'a str) -> Wanted<'a> {
        Wanted { method: "GET", target, headers: vec![], body: 0 }
    }
    fn passes(path: &str, target: &str) -> bool {
        judge(&rule(path), &get(target)).inspect(|url| assert_eq!(*url, format!("https://api.example.test{target}"))).is_some()
    }

    #[test]
    fn a_path_is_the_one_allowed_or_below_it() {
        // allowed, asked, passes
        for (path, target, yes) in [
            ("/v1/me", "/v1/me", true),
            ("/v1/me", "/v1/me?a=/../&b=%2F%2e", true),
            ("/v1/me", "/v1/me/", false),
            ("/v1/me", "/v1/ME", false),
            ("/v1/me", "/v1/m%65", false),
            ("/v1/me", "/v1/me2", false),
            ("/v1/me/", "/v1/me", false),
            ("/", "/", true),
            ("/", "/a", false),
            ("/v1/*", "/v1/", true),
            ("/v1/*", "/v1/a/b/", true),
            ("/v1/*", "/v1/a%20b/%E6%97%A5?q=1?2", true),
            ("/v1/*", "/v1/%E2%91%A0%E3%80%82%E3%80%80%C2%A0a", true),
            ("/v1/*", "/v1/*", true),
            ("/v1/*", "/v1/..a/a../.b", true),
            ("/v1/*", "/v1/a:b@c,d=e+f!$&'()~_-", true),
            ("/v1/*", "/v1", false),
            ("/v1/*", "/v1?a", false),
            ("/v1/*", "/v11", false),
            ("/v1/*", "/V1/a", false),
            ("/v1/*", "/%761/a", false),
            ("/v1/*", "/a?/v1/", false),
            ("/v1/*", "", false),
            ("/*", "/", true),
            ("/*", "/a/b", true),
        ] {
            assert_eq!(passes(path, target), yes, "{path} {target}");
        }
    }

    #[test]
    fn what_could_be_read_in_two_ways_is_refused() {
        for target in [
            "", "a", "*", "?a", "//", "//evil.test/a", "/a//b", "/v1//", "https://evil.test/a", "@evil.test/a", ":8443/a", ".evil.test/a", "\\a",
            "/.", "/..", "/a/.", "/a/..", "/a/./b", "/a/../b", "/../a", "/a/.../b", "/a/..;/b", "/a;x=1/b", "/a/..%20/b", "/a/%20/b",
            "/%2e%2e/a", "/%2E./a", "/a%2ejson", "/a%2fb", "/a%2Fb", "/a%5cb", "/a%5C..%5Cb", "/a\\b", "/a\\..\\b", "/a%252e", "/a%25", "/a%3b", "/a%3Fb",
            "/a%23b", "/a%00", "/a%0a", "/a%0d%0aX:1", "/a%7f", "/a%c2%85", "/a%C0%AF", "/a%c0%ae", "/a%ff", "/a%", "/a%2", "/a%zz", "/a%+1", "/%61",
            "/a\n", "/a\r\nX: 1", "/a\0", "/a b", "/a\tb", "/a\u{7f}", "/a#b", "/a?b#c", "/日", "/a\u{ff0f}b", "/a\"b", "/a<b", "/a|b", "/a{b", "/a^b", "/a[b", "/a`b",
            // Full-width `../`, one character for two or three dots, and other signs that become one of these.
            "/%EF%BC%8E%EF%BC%8E%EF%BC%8Fadmin", "/%E2%80%A5/admin", "/%E2%80%A6/admin", "/a%EF%BC%8Fb", "/a%E2%88%95b", "/a%EF%BC%BCb", "/a%C2%A5b", "/a%EF%BC%852e",
            // Dots beside a space or something unseen.
            "/..%C2%A0/admin", "/..%E2%80%8B/admin", "/%E2%80%8B../admin", "/.%E2%80%8D./admin", "/..%E3%80%80/admin", "/%EF%BB%BF/admin", "/..%C2%AD/admin",
            "/a?b c", "/a?b\n", "/a?b%0a", "/a?%00", "/a?%", "/a?%c0%ae", "/a?日", "/a?b\\c", "/a?b'c",
        ] {
            assert!(!passes("/*", target), "{target:?}");
        }
        let long = |n: usize| format!("/{}", "a".repeat(n - 1));
        assert!(passes("/*", &long(TARGET_MAX)) && !passes("/*", &long(TARGET_MAX + 1)));
    }

    #[test]
    fn the_method_the_body_and_the_port_are_as_allowed() {
        let mut h = rule("/a");
        let ask = |method: &'static str, body| judge(&h, &Wanted { method, body, ..get("/a") }).is_some();
        for (method, body, yes) in [
            ("GET", 0, true), ("GET", 1, false), ("HEAD", 0, true), ("HEAD", 1, false), ("POST", 0, true), ("POST", 10, true), ("POST", 11, false),
            ("PUT", 0, false), ("PATCH", 0, false), ("DELETE", 0, false), ("get", 0, false), ("CONNECT", 0, false), ("TRACE", 0, false),
            ("OPTIONS", 0, false), ("", 0, false), ("POST ", 0, false),
        ] {
            assert_eq!(ask(method, body), yes, "{method} {body}");
        }
        h.port = 8443;
        assert_eq!(judge(&h, &get("/a")).unwrap(), "https://api.example.test:8443/a");
    }

    #[test]
    fn a_caller_sets_only_harmless_headers() {
        let h = rule("/a");
        let ask = |headers| judge(&h, &Wanted { headers, ..get("/a") }).is_some();
        for name in ["Accept", "content-type", "X-GitHub-Api-Version", "If-None-Match", "Idempotency-Key"] {
            assert!(ask(vec![(name, "a, b;c=\"d\"")]), "{name}");
        }
        for name in [
            "Host", "authorization", "Authorization", "Proxy-Authorization", "Proxy-Connection", "Cookie", "Cookie2", "Set-Cookie", "Connection",
            "Content-Length", "Transfer-Encoding", "Content-Encoding", "Upgrade", "Expect", "TE", "Trailer", "Range", "If-Range", "Accept-Encoding", "Forwarded",
            "X-Forwarded-Host", "X-HTTP-Method-Override", "X-Original-URL", "X-Rewrite-URL", "X-Api-Key", "User-Agent", "", " Accept", "Accept ", "Accept:", "A\r\nB-Version",
        ] {
            assert!(!ask(vec![(name, "x")]), "{name}");
        }
        let long = "a".repeat(HEADER_MAX + 1);
        for value in ["a\nb", "a\r\nHost: b", "a\0", "\t", " a", "a ", "日", "\u{7f}", &long] {
            assert!(!ask(vec![("Accept", value)]), "{value:?}");
        }
        assert!(!ask(vec![("Accept", "a"), ("accept", "b")]));
        let names: Vec<_> = (0..=HEADERS_MAX).map(|i| format!("a{i}-version")).collect();
        let many = |n: usize| names[..n].iter().map(|s| (&**s, "1")).collect();
        assert!(ask(many(HEADERS_MAX)) && !ask(many(HEADERS_MAX + 1)));
    }

    #[test]
    fn a_rule_without_one_clear_meaning_is_refused_also_when_stored() {
        assert!(is_valid(&rule("/v1/*")));
        let hosts = [
            "", "localhost", "app.localhost", "example", "127.0.0.1", "0x7f.1", "[::1]", "::1", "API.example.test", "api.example.test.", "*.example.test", "me@example.test",
            "example.test:443", "example.test/a", "a..test", "日本語.jp", "a b.test",
        ];
        for host in hosts {
            let h = Http { host: host.into(), ..rule("/*") };
            assert!(!is_valid(&h) && judge(&h, &get("/a")).is_none(), "{host}");
        }
        for path in ["", "*", "a", "/a*", "/a/*/b", "/*/*", "//*", "/a//*", "/../*", "/a/../*", "/a/%2e%2e", "/a?b", "/a#b", "/a b", "/a/**", "/a;b", "https://a.test/*"] {
            assert!(!is_valid(&rule(path)), "{path}");
        }
        let header = |name: &str| is_valid(&Http { auth: Auth::Header(name.into()), ..rule("/*") });
        for name in ["X-Api-Key", "PRIVATE-TOKEN", "Authorization"] {
            assert!(header(name), "{name}");
        }
        for name in ["", "a b", "a:b", "a\nb", "Host", "Cookie", "Content-Length", "Accept", "Proxy-Authorization", "X-Api-Version", &"a".repeat(41)] {
            assert!(!header(name), "{name:?}");
        }
    }

    #[test]
    fn the_secret_goes_where_the_rule_says() {
        let shown = |auth: Auth, user: &str, secret: &str| {
            credential(&auth, user, secret).map(|((name, value), back)| (name, value.to_string(), back.iter().map(|s| s.to_string()).collect::<Vec<_>>()))
        };
        let some = |name: &str, value: &str, back: &[&str]| Some((name.to_owned(), value.to_owned(), back.iter().map(|s| (*s).to_owned()).collect()));
        assert_eq!(shown(Auth::Bearer, "u", "secret-1"), some("Authorization", "Bearer secret-1", &["secret-1"]));
        assert_eq!(shown(Auth::Header("X-Key".into()), "u", "secret-1"), some("X-Key", "secret-1", &["secret-1"]));
        assert_eq!(shown(Auth::Basic, "me", "pass wörd"), some("Authorization", "Basic bWU6cGFzcyB3w7ZyZA==", &["pass wörd", "bWU6cGFzcyB3w7ZyZA=="]));
        for bad in ["", "short12", "with space", "with\r\nX: header", "nöt-ascii", "tab\ttab-tab", &"a".repeat(limits::SHORT_FIELD + 1)] {
            assert_eq!(shown(Auth::Bearer, "u", bad), None, "{bad:?}");
            assert_eq!(shown(Auth::Header("X-Key".into()), "u", bad), None, "{bad:?}");
        }
        for (user, secret) in [("a:b", "secret-1"), ("a\n", "secret-1"), ("a", "secret-1\n")] {
            assert_eq!(shown(Auth::Basic, user, secret), None);
        }
    }
}
