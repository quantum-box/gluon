//! Which web page may receive which item. Compares parsed origins, never pieces of text.

use url::{Host, Url};
use vault_format::Site;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Scheme {
    Http,
    Https,
}

/// Only made by parsing, so the host is always in its one normal form: lower case, punycode,
/// no trailing dot, IPv6 in brackets.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Origin {
    scheme: Scheme,
    host: String,
    port: u16,
}

impl Origin {
    pub fn scheme(&self) -> Scheme {
        self.scheme
    }
    pub fn host(&self) -> &str {
        &self.host
    }
    pub fn port(&self) -> u16 {
        self.port
    }
}

/// As the owner reads it, with the port only if it is an unusual one.
impl std::fmt::Display for Origin {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let (scheme, usual) = match self.scheme {
            Scheme::Http => ("http", 80),
            Scheme::Https => ("https", 443),
        };
        write!(f, "{scheme}://{}", self.host)?;
        if self.port == usual { Ok(()) } else { write!(f, ":{}", self.port) }
    }
}

/// None unless it is `https`, or `http` on this very machine where the caller allows that.
pub fn parse_origin(url: &str, allow_loopback_http: bool) -> Option<Origin> {
    let url = Url::parse(url).ok()?;
    let scheme = match url.scheme() {
        "https" => Scheme::Https,
        "http" if allow_loopback_http && is_loopback(&url.host()?) => Scheme::Http,
        _ => return None,
    };
    if !url.username().is_empty() || url.password().is_some() {
        return None;
    }
    Some(Origin { scheme, host: normal_host(&url.host()?)?, port: url.port_or_known_default()? })
}

/// Safari may name a page by its host alone, which says nothing of the connection. Taken as `https` at
/// the usual port, though it could be neither. So whoever asks the owner must say that both are unknown.
pub fn from_safari_domain(domain: &str) -> Option<Origin> {
    let host = normal_host(&Host::parse(domain).ok()?)?;
    Some(Origin { scheme: Scheme::Https, host, port: 443 })
}

/// Whether an item saved for `site` may be filled at `origin`.
pub fn matches(site: &Site, origin: &Origin, allow_loopback_http: bool) -> bool {
    parse_origin(&site.url, allow_loopback_http).is_some_and(|saved| {
        let same_domain = || registrable_domain(&saved.host).is_some_and(|d| registrable_domain(&origin.host) == Some(d));
        (saved.scheme, saved.port) == (origin.scheme, origin.port)
            && (without_www(&saved.host) == without_www(&origin.host) || site.whole_site && same_domain())
    })
}

/// The saved address that lets an item be used at `page`, if one does. The page's own comes first:
/// the owner has to be told about any other.
pub fn fitting(sites: &[Site], page: &Origin, allow_loopback_http: bool) -> Option<Origin> {
    let all = || {
        let matching = sites.iter().filter(|s| matches(s, page, allow_loopback_http));
        matching.filter_map(|s| parse_origin(&s.url, allow_loopback_http))
    };
    all().find(|o| o == page).or_else(|| all().next())
}

/// Two addresses with the same answer are the same site to the owner, who is only told that an item is
/// there already. So `http` counts as `https`, which it must never do for filling. What is not the address
/// of a page stays as it is.
pub fn same_for_owner(url: &str) -> String {
    let secure = url.get(..7).filter(|s| s.eq_ignore_ascii_case("http://")).map(|_| format!("https://{}", &url[7..]));
    match parse_origin(secure.as_deref().unwrap_or(url), false) {
        Some(o) => format!("{}:{}", without_www(&o.host), o.port),
        None => url.trim().into(),
    }
}

/// Whether the owner may save this. Imports keep what fails here as text that never matches.
pub fn is_valid(site: &Site, allow_loopback_http: bool) -> bool {
    parse_origin(&site.url, allow_loopback_http)
        .is_some_and(|o| !site.whole_site || registrable_domain(&o.host).is_some())
}

/// The part of a normalised host that one party registered. None for IP addresses, single labels,
/// public suffixes (`co.uk`, and `github.io` from the private section) and suffixes not on the list.
pub fn registrable_domain(host: &str) -> Option<&str> {
    let found = Some(host).filter(|h| is_name(h)).and_then(listed_domain)?;
    // The crate misses that `*.run.app` covers `mtls.run.app`, because `*.mtls.run.app` is listed
    // too. Asking about a label that no rule names shows whether there is such a wildcard.
    (host == found || listed_domain(&format!("_.{found}")) == Some(found)).then_some(found)
}

fn listed_domain(host: &str) -> Option<&str> {
    let found = psl::domain(host.as_bytes())?;
    // For a suffix it does not know, the crate falls back to the last label. That is only a guess.
    found.suffix().is_known().then(|| &host[host.len() - found.as_bytes().len()..])
}

/// Whether the site a passkey is asked for is the one it was made for. No subdomains.
pub fn rp_id_matches(stored: &str, asked: &str) -> bool {
    normal_rp_id(asked).is_some_and(|asked| asked == stored)
}

/// Whether this is a site's name in the only form that may be stored and signed for.
pub fn is_rp_id(rp_id: &str) -> bool {
    normal_rp_id(rp_id).as_deref() == Some(rp_id)
}

fn normal_rp_id(rp_id: &str) -> Option<String> {
    let host = Host::parse(rp_id).ok()?;
    matches!(host, Host::Domain(_)).then(|| normal_host(&host))?
}

/// Both must belong to the same party: `www.kawasaki.jp` is itself a public suffix.
fn without_www(host: &str) -> &str {
    let same_party = |rest: &&str| registrable_domain(rest).is_some_and(|d| registrable_domain(host) == Some(d));
    host.strip_prefix("www.").filter(same_party).unwrap_or(host)
}

fn normal_host<S: AsRef<str>>(host: &Host<S>) -> Option<String> {
    let Host::Domain(name) = host else {
        return Some(host.to_string());
    };
    let name = name.as_ref();
    let name = name.strip_suffix('.').unwrap_or(name);
    is_name(name).then(|| name.into())
}

fn is_name(host: &str) -> bool {
    let is_label = |l: &str| !l.is_empty() && l.bytes().all(|b| matches!(b, b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_'));
    host.len() <= 253 && host.split('.').all(is_label)
}

/// Not `*.localhost`: some systems ask the network for those names.
fn is_loopback(host: &Host<&str>) -> bool {
    match host {
        Host::Domain(name) => *name == "localhost",
        Host::Ipv4(ip) => ip.is_loopback(),
        Host::Ipv6(ip) => ip.is_loopback(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fills(saved: &str, whole_site: bool, page: &str) -> bool {
        let site = Site { url: saved.into(), whole_site };
        parse_origin(page, true).is_some_and(|page| matches(&site, &page, true))
    }

    fn host(url: &str) -> Option<String> {
        parse_origin(url, false).map(|o| o.host)
    }

    #[test]
    fn one_origin_has_one_form() {
        for (url, want) in [
            ("https://example.com", "example.com"),
            ("HTTPS://EXAMPLE.com.:443/login?next=https://evil.test#x", "example.com"),
            ("https://ex%61mple.com", "example.com"),
            ("https://日本語.jp", "xn--wgv71a119e.jp"),
            ("https://ｅｘａｍｐｌｅ。com", "example.com"),
            ("https://0x7f.1", "127.0.0.1"),
            ("https://127.0.0.1.", "127.0.0.1"),
            ("https://[0:0::1]", "[::1]"),
            ("https://my_app.example.com", "my_app.example.com"),
        ] {
            assert_eq!(host(url).as_deref(), Some(want), "{url}");
        }
        let o = parse_origin("https://example.com:8443", false).unwrap();
        assert_eq!((o.scheme(), o.host(), o.port()), (Scheme::Https, "example.com", 8443));
        assert_eq!(parse_origin("https://example.com", false).unwrap().port(), 443);
        assert_eq!(parse_origin("http://localhost", true).unwrap().port(), 80);
        for (url, want) in [
            ("https://EXAMPLE.com:8443/path", "https://example.com:8443"),
            ("https://\u{430}pple.com:443", "https://xn--pple-43d.com"),
            ("HTTP://localhost", "http://localhost"),
            ("http://localhost:443", "http://localhost:443"),
        ] {
            assert_eq!(parse_origin(url, true).unwrap().to_string(), want);
        }
    }

    #[test]
    fn unclear_or_unsafe_addresses_are_refused() {
        for url in [
            "", "null", "example.com", "//example.com", "https://", "https://.", "https://example.com..", "https://a..example.com",
            "https://.example.com", "https://*.example.com", "https://me@example.com", "https://me:pw@example.com",
            "https://:pw@example.com", "https://example.com@evil.test", "https://example.com:99999", "https://exa mple.com",
            "http://example.com", "http://localhost.example.com", "http://127.0.0.1.example.com", "http://a.localhost",
            "http://192.168.0.1", "http://[::ffff:127.0.0.1]", "ftp://example.com", "file:///etc/passwd", "data:text/html,x",
            "javascript:alert(1)", "about:blank", "blob:https://example.com/1", "chrome-extension://abc", "wss://example.com",
        ] {
            assert_eq!(parse_origin(url, true), None, "{url}");
        }
        assert_eq!(host(&format!("https://{}example.com", "a.".repeat(200))), None);
    }

    #[test]
    fn plain_http_is_for_this_machine_and_only_when_allowed() {
        for url in ["http://localhost:3000", "http://LOCALHOST", "http://127.0.0.1", "http://127.9.9.9", "http://[::1]:80"] {
            let site = Site::exact(url);
            let page = parse_origin(url, true).unwrap();
            assert_eq!(page.scheme, Scheme::Http);
            assert!(matches(&site, &page, true) && is_valid(&site, true), "{url}");
            assert!(parse_origin(url, false).is_none() && !matches(&site, &page, false) && !is_valid(&site, false), "{url}");
        }
    }

    #[test]
    fn where_an_item_is_offered() {
        // saved, page, exact, whole site
        for (saved, page, exact, whole) in [
            ("https://example.com/login", "https://example.com/other?x", true, true),
            ("https://example.com", "https://EXAMPLE.com.:443", true, true),
            ("https://www.example.com", "https://example.com", true, true),
            ("https://example.com", "https://www.example.com", true, true),
            ("https://www.a.github.io", "https://a.github.io", true, true),
            ("https://example.com", "https://login.example.com", false, true),
            ("https://a.example.co.jp", "https://b.c.example.co.jp", false, true),
            ("https://www.example.com", "https://www.www.example.com", false, true),
            ("https://日本語.jp", "https://a.xn--wgv71a119e.jp", false, true),
            // another port or scheme
            ("https://example.com", "https://example.com:8443", false, false),
            ("https://localhost", "http://localhost", false, false),
            ("https://localhost:80", "http://localhost", false, false),
            // another party
            ("https://example.com", "https://example.com.evil.com", false, false),
            ("https://example.com", "https://notexample.com", false, false),
            ("https://example.com", "https://example.net", false, false),
            ("https://example.com", "https://evil.test/https://example.com", false, false),
            ("https://example.com", "https://xn--exmple-4nf.com", false, false),
            ("https://a.github.io", "https://b.github.io", false, false),
            ("https://github.io", "https://a.github.io", false, false),
            ("https://a.co.uk", "https://b.co.uk", false, false),
            ("https://a.kawasaki.jp", "https://b.kawasaki.jp", false, false),
            ("https://mtls.run.app", "https://run.app", false, false),
            ("https://ex.futurecms.at", "https://in.futurecms.at", false, false),
            // `www.` that is not a convenience name
            ("https://www.github.io", "https://github.io", false, false),
            ("https://www.co.uk", "https://co.uk", false, false),
            ("https://www.ck", "https://ck", false, false),
            ("https://www.kawasaki.jp", "https://kawasaki.jp", false, false),
            ("https://www.a.kawasaki.jp", "https://a.kawasaki.jp", false, false),
            ("https://www.localhost", "https://localhost", false, false),
            ("https://www.nas.internal", "https://nas.internal", false, false),
            // no registrable domain: only ever the very same host
            ("https://nas.internal", "https://nas.internal", true, true),
            ("https://a.nas.internal", "https://nas.internal", false, false),
            ("https://10.0.0.1", "https://10.0.0.1", true, true),
            ("https://10.0.0.1", "https://11.0.0.1", false, false),
            ("https://[::1]", "https://[::2]", false, false),
            // saved text that is no address
            ("example.com", "https://example.com", false, false),
            ("", "https://example.com", false, false),
        ] {
            assert_eq!((fills(saved, false, page), fills(saved, true, page)), (exact, whole), "{saved} at {page}");
            if parse_origin(saved, true).is_some() {
                assert_eq!((fills(page, false, saved), fills(page, true, saved)), (exact, whole), "{page} at {saved}");
            }
        }
    }

    #[test]
    fn whole_site_can_only_be_saved_for_a_registrable_domain() {
        for (url, exact, whole) in [
            ("https://login.example.com", true, true),
            ("https://a.github.io", true, true),
            ("https://github.io", true, false),
            ("https://co.uk", true, false),
            ("https://nas.internal", true, false),
            ("https://nas", true, false),
            ("https://10.0.0.1", true, false),
            ("https://[::1]", true, false),
            ("http://localhost", true, false),
            ("example.com", false, false),
            ("https://*.example.com", false, false),
        ] {
            let valid = |whole_site| is_valid(&Site { url: url.into(), whole_site }, true);
            assert_eq!((valid(false), valid(true)), (exact, whole), "{url}");
        }
    }

    #[test]
    fn a_bare_host_from_safari_means_https() {
        for (domain, url) in [
            ("example.com", "https://example.com"),
            ("Example.COM.", "https://example.com"),
            ("日本語.jp", "https://日本語.jp"),
            ("[::1]", "https://[::1]"),
            ("10.0.0.1", "https://10.0.0.1"),
        ] {
            assert_eq!(from_safari_domain(domain), parse_origin(url, false), "{domain}");
        }
        for bad in [
            "", ".", "a..b", "https://example.com", "example.com/", "example.com:443", "me@example.com", "example.com#x",
            "example.com?x", "example.com\\x", " example.com", "exam\nple.com", "example.com%2f", "example.com\0",
        ] {
            assert_eq!(from_safari_domain(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn a_passkey_belongs_to_one_exact_name() {
        for asked in ["example.com", "EXAMPLE.com", "example.com."] {
            assert!(rp_id_matches("example.com", asked), "{asked}");
        }
        for asked in ["", "www.example.com", "com", "example.com.evil.com", "https://example.com", "example.com:443", "example.com/"] {
            assert!(!rp_id_matches("example.com", asked), "{asked}");
        }
        assert!(rp_id_matches("localhost", "localhost"));
        for unusable in ["", "Example.com", "example.com.", "127.0.0.1", "[::1]"] {
            assert!(!rp_id_matches(unusable, unusable), "{unusable}");
        }
    }

    #[test]
    fn the_address_that_fits_is_the_pages_own_if_there_is_one() {
        let sites = [
            Site::exact("https://other.test"),
            Site { url: "https://login.example.com".into(), whole_site: true },
            Site::exact("router.local"),
            Site::exact("https://www.example.com/start"),
            Site::exact("https://example.com"),
        ];
        let at = |sites: &[Site], page: &str| fitting(sites, &parse_origin(page, true).unwrap(), true).map(|o| o.to_string());
        assert_eq!(at(&sites, "https://example.com/x").as_deref(), Some("https://example.com"));
        assert_eq!(at(&sites, "https://www.example.com").as_deref(), Some("https://www.example.com"));
        assert_eq!(at(&sites, "https://a.example.com").as_deref(), Some("https://login.example.com"));
        assert_eq!(at(&sites[3..], "https://a.example.com"), None);
        for page in ["https://example.com.evil.test", "https://example.com:444", "https://xn--exmple-cua.com", "http://localhost"] {
            assert_eq!(at(&sites, page), None, "{page}");
        }
        assert_eq!(at(&[], "https://example.com"), None);
    }

    /// https://github.com/publicsuffix/list/blob/main/tests/test_psl.txt (public domain).
    /// Its cases for unlisted suffixes expect the fallback guess, which is refused here.
    #[test]
    fn the_published_suffix_list_cases_hold() {
        let cases = "
            COM -, example.COM example.com, WwW.example.COM example.com,
            .com -, .example -, .example.com -, .example.example -,
            example -, example.example -, b.example.example -, a.b.example.example -,
            biz -, domain.biz domain.biz, b.domain.biz domain.biz, a.b.domain.biz domain.biz,
            com -, example.com example.com, b.example.com example.com, a.b.example.com example.com,
            uk.com -, example.uk.com example.uk.com, b.example.uk.com example.uk.com, a.b.example.uk.com example.uk.com,
            test.ac test.ac, mm -, c.mm -, b.c.mm b.c.mm, a.b.c.mm b.c.mm,
            jp -, test.jp test.jp, www.test.jp test.jp, ac.jp -, test.ac.jp test.ac.jp, www.test.ac.jp test.ac.jp,
            kyoto.jp -, test.kyoto.jp test.kyoto.jp, ide.kyoto.jp -, b.ide.kyoto.jp b.ide.kyoto.jp,
            a.b.ide.kyoto.jp b.ide.kyoto.jp, c.kobe.jp -, b.c.kobe.jp b.c.kobe.jp, a.b.c.kobe.jp b.c.kobe.jp,
            city.kobe.jp city.kobe.jp, www.city.kobe.jp city.kobe.jp,
            ck -, test.ck -, b.test.ck b.test.ck, a.b.test.ck b.test.ck, www.ck www.ck, www.www.ck www.ck,
            us -, test.us test.us, www.test.us test.us, ak.us -, test.ak.us test.ak.us, www.test.ak.us test.ak.us,
            k12.ak.us -, test.k12.ak.us test.k12.ak.us, www.test.k12.ak.us test.k12.ak.us,
            食狮.com.cn xn--85x722f.com.cn, 食狮.公司.cn xn--85x722f.xn--55qx5d.cn, www.食狮.公司.cn xn--85x722f.xn--55qx5d.cn,
            shishi.公司.cn shishi.xn--55qx5d.cn, 公司.cn -, 食狮.中国 xn--85x722f.xn--fiqs8s,
            www.食狮.中国 xn--85x722f.xn--fiqs8s, shishi.中国 shishi.xn--fiqs8s, 中国 -,
            xn--85x722f.com.cn xn--85x722f.com.cn, xn--85x722f.xn--55qx5d.cn xn--85x722f.xn--55qx5d.cn,
            www.xn--85x722f.xn--55qx5d.cn xn--85x722f.xn--55qx5d.cn, shishi.xn--55qx5d.cn shishi.xn--55qx5d.cn,
            xn--55qx5d.cn -, xn--85x722f.xn--fiqs8s xn--85x722f.xn--fiqs8s,
            www.xn--85x722f.xn--fiqs8s xn--85x722f.xn--fiqs8s, shishi.xn--fiqs8s shishi.xn--fiqs8s, xn--fiqs8s -";
        for case in cases.split(',') {
            let (name, want) = case.trim().split_once(' ').unwrap();
            let host = host(&format!("https://{name}"));
            let got = host.as_deref().and_then(registrable_domain);
            assert_eq!(got.unwrap_or("-"), want, "{name}");
        }
    }

    #[test]
    fn the_owner_sees_one_site_where_only_the_way_there_differs() {
        for same in ["https://www.example.com/login", "http://example.com", "HTTP://EXAMPLE.com:443/?a"] {
            assert_eq!(same_for_owner(same), same_for_owner("https://example.com/"), "{same}");
        }
        for other in ["https://a.example.com", "https://example.com:8443", "example.com", "android://x@example.com/", ""] {
            assert_ne!(same_for_owner(other), same_for_owner("https://example.com/"), "{other}");
        }
    }

    /// Every pair of names from a small alphabet, against the rules written a second way.
    #[test]
    fn no_pair_of_hosts_escapes_the_rules() {
        let mut hosts = Vec::new();
        for suffix in ["com", "co.uk", "github.io", "internal", "kawasaki.jp", "ck"] {
            for name in ["", "a.", "b.", "www.", "a.b.", "b.a.", "www.a.", "com."] {
                hosts.push(format!("{name}{suffix}"));
            }
        }
        for saved in &hosts {
            for page in &hosts {
                let url = format!("https://{saved}");
                let (exact, whole) = (fills(&url, false, &format!("https://{page}")), fills(&url, true, &format!("https://{page}")));
                let same_party = registrable_domain(saved).is_some() && registrable_domain(saved) == registrable_domain(page);
                let differ_by_www = *page == format!("www.{saved}") || *saved == format!("www.{page}");
                assert_eq!(exact, saved == page || same_party && differ_by_www, "{saved} at {page}");
                assert_eq!(whole, saved == page || same_party, "{saved} at {page}");
                assert_eq!(rp_id_matches(saved, page), saved == page);
                for other in [format!("https://{page}:444"), format!("http://{page}"), format!("https://{page}.evil.com"), format!("https://x{page}")] {
                    let is_new = !hosts.iter().any(|h| other == format!("https://{h}"));
                    assert!(!(is_new && fills(&url, false, &other)), "{saved} at {other}");
                }
                assert_eq!(exact, fills(&url, false, &format!("HTTPS://{}.:443/x?y#z", page.to_uppercase())));
            }
        }
    }
}
